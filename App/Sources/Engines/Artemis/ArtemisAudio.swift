// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import ArtemisKit
import AVFoundation
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// Artemis sound: one music channel (`splay`/`sstop`/`sfade`/`sxfade`/`span`) and named
/// effect/voice channels (`seplay`/`sestop`/`sefade`/`sepan`), with loops, A-B repeats,
/// fades, pan and 0...1000 gains under the game's master volumes (`s.bgmvol`, `s.sevol`,
/// `s.segain.<id>`). Ogg Vorbis is decoded with ArtemisKit; other formats through AVAudioFile.
@MainActor
final class ArtemisAudio {
    private let output = GameAudioEngine(name: "Artemis")

    /// A playing sound: its tag gain (faded) and pan; the node's volume is gain x master.
    private final class Channel {
        let node: AVAudioPlayerNode
        var gain: Float
        var pan: Float
        var finished = false
        let voiceSpeaker: String?
        let isLoop: Bool
        init(node: AVAudioPlayerNode, gain: Float, pan: Float, voiceSpeaker: String? = nil, isLoop: Bool = false) {
            self.node = node
            self.gain = gain
            self.pan = pan
            self.voiceSpeaker = voiceSpeaker
            self.isLoop = isLoop
        }
    }

    /// Extracts a generic speaker key from a voice path (e.g. `:vo/mtt/man_mtt_000076.ogg` -> `"vo/mtt"`,
    /// or `:vo/rin_0012.ogg` -> `"rin"`), returning nil when ambiguous so unrelated voices stay untouched.
    private static func voiceSpeakerKey(for file: String?) -> String? {
        guard let file, !file.isEmpty else { return nil }
        let norm = file.replacingOccurrences(of: "\\", with: "/").lowercased()
        let parts = norm.split(separator: "/").map { part -> String in
            part.hasPrefix(":") ? String(part.dropFirst()) : String(part)
        }
        if let idx = parts.firstIndex(where: { $0 == "vo" || $0 == "voice" }), idx + 2 < parts.count {
            let folder = parts[idx + 1]
            if !folder.isEmpty, folder != "sys" && folder != "sysvo" && folder != "rnd" {
                return "vo/" + folder
            }
        }
        guard let last = parts.last else { return nil }
        let stem = (last as NSString).deletingPathExtension
        let trimmed = stem.replacingOccurrences(of: #"[_-]?\d+$"#, with: "", options: .regularExpression)
        if trimmed.count >= 2, trimmed != "vo", trimmed != "voice", trimmed != "cv" {
            return trimmed
        }
        return nil
    }

    private var music: Channel?
    private var fadingOutMusic: Channel?
    private var effects: [String: Channel] = [:]
    private var fadingOutEffects: [String: [Channel]] = [:]
    private var voiceEffectIDs: Set<String> = []
    private var currentMusicFile: String?
    private var musicPausedByUser = false
    private var musicDuration: Double = 0
    private var musicADuration: Double = 0
    private var musicStartedAt: CFTimeInterval = 0
    private var musicPausedElapsed: Double = 0
    private var musicLoops = true
    private var musicMainBuffer: AVAudioPCMBuffer?
    private var musicLoopBuffer: AVAudioPCMBuffer?
    private var currentMusicTitle: String?
    private var currentMusicArtist: String?
    private var nowPlayingGameTitle = "Shiori"
    private var customMusicTitles: [String: String] = [:]
    var resolveMusicTitle: ((String) -> String?)?
    var onNowPlayingLog: ((String) -> Void)?
    #if os(iOS)
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var remoteTargets: [(command: MPRemoteCommand, target: Any)] = []

    func setNowPlayingMetadata(gameTitle: String, artwork: UIImage?) {
        let trimmed = gameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { nowPlayingGameTitle = trimmed }
        if let artwork {
            nowPlayingArtwork = Self.makeSquareArtwork(from: artwork)
        }
        if currentMusicFile != nil { updateNowPlayingInfo() }
    }
    #endif

    func setNowPlayingGameTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        nowPlayingGameTitle = trimmed
        #if os(iOS)
        if currentMusicFile != nil { updateNowPlayingInfo() }
        #endif
    }

    func loadCustomMusicTitles(from gameFolder: URL) {
        let url = gameFolder.appendingPathComponent("bgm_titles.json")
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        var map: [String: String] = [:]
        for (key, value) in raw {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let cleanKey = ((key.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
            if !cleanKey.isEmpty { map[cleanKey] = trimmed }
        }
        customMusicTitles = map
    }
    /// When true, voice lines are held until `releaseDeferredVoices()` runs after the
    /// first rendered frame lifts the launch cover. BGM keeps playing immediately.
    var isVoiceDeferred = false
    private var deferredVoices: [String: (tag: ArtemisTag, data: Data)] = [:]
    var onBootAudio: ((String) -> Void)?
    private var bootAudioLogs = 0
    /// Master volume (0...1) for the music (nil) or an effect id, read every frame.
    var masterVolume: @MainActor (String?) -> Float = { _ in 1 }

    init() {
        output.isNodePaused = { [weak self] node in
            guard let self else { return false }
            return self.musicPausedByUser && self.music?.node === node
        }
        output.shouldKeepEnginePaused = { [weak self] in
            guard let self else { return false }
            return self.musicPausedByUser && !self.hasActiveNonMusicAudio()
        }
    }

    func releaseDeferredVoices() {
        guard isVoiceDeferred else { return }
        isVoiceDeferred = false
        let pending = deferredVoices
        deferredVoices = [:]
        for (id, entry) in pending {
            stop(effects[id], fadeMs: 0)
            let gain = entry.tag["gain"].map { _ in entry.tag.number("gain", default: 1000) }
            let pan = entry.tag["pan"].map { _ in entry.tag.number("pan") }
            effects[id] = play(
                entry.tag["file"],
                loop: entry.tag["loop"] == "1",
                fadeIn: entry.tag.number("time"),
                gain: gain ?? 1000,
                pan: pan ?? 0,
                data: { _ in entry.data }
            )
        }
    }

    private func isVoiceTag(_ tag: ArtemisTag, id: String) -> Bool {
        if tag.name == "voice" { return true }
        let lid = id.lowercased()
        if lid == "vo" || lid.hasPrefix("vo") || lid.contains("voice") || lid.hasPrefix("cv") { return true }
        if lid.count >= 2, lid.hasPrefix("v"), lid.dropFirst().allSatisfy(\.isNumber) { return true }
        let file = (tag["file"] ?? "").replacingOccurrences(of: "\\", with: "/").lowercased()
        if file.contains("/vo/") || file.contains("/voice/") || file.contains(":vo/") || file.contains(":voice/") { return true }
        let leaf = (file as NSString).lastPathComponent
        return leaf.hasPrefix("vo_") || leaf.contains("_vo_") || leaf.hasPrefix("voice_")
    }

    func isPlaying(_ id: String) -> Bool {
        guard let channel = effects[id] else { return false }
        return channel.node.isPlaying && !channel.finished
    }

    /// For `get_sound_info`.
    func info(_ id: String?) -> (playing: Bool, gain: Double, pan: Double)? {
        guard let channel = id.map({ effects[$0] }) ?? music else { return (false, 0, 0) }
        return (channel.node.isPlaying && !channel.finished, Double(channel.gain * 1000), Double(channel.pan * 1000))
    }

    var effectIDs: [String] { effects.keys.sorted() }

    private struct Fade {
        let channel: Channel
        let from: Float
        let to: Float
        let pan: Bool
        let began: CFTimeInterval
        let duration: CFTimeInterval
        let completion: (() -> Void)?
    }

    /// Running gain and pan fades, advanced by `tick()` every frame.
    private var fades: [String: Fade] = [:]

    func handle(_ tag: ArtemisTag, data: (String) -> Data?) {
        let gain = tag["gain"].map { _ in tag.number("gain", default: 1000) }
        let pan = tag["pan"].map { _ in tag.number("pan") }
        switch tag.name {
        case "splay", "sfadein":
            if let oldFade = fadingOutMusic { remove(oldFade); fadingOutMusic = nil }
            stop(music, fadeMs: 0)
            music = play(tag["file"], loop: tag["loop"] != "0", fadeIn: tag.number("time"), gain: gain ?? 1000, pan: pan ?? 0, isMusic: true, data: data)
        case "sxfade":
            // Keep at most one fading-out BGM buffer so rapid skipping doesn't pile up 50 MB PCM tracks.
            if let oldFade = fadingOutMusic { remove(oldFade); fadingOutMusic = nil }
            if let prev = music {
                let ms = tag.number("time")
                if ms > 0 { fadingOutMusic = prev }
                stop(prev, fadeMs: ms)
            }
            music = play(tag["file"], loop: tag["loop"] != "0", fadeIn: tag.number("time"), gain: gain ?? 1000, pan: pan ?? 0, isMusic: true, data: data)
        case "sstop", "sfadeout":
            if let oldFade = fadingOutMusic { remove(oldFade); fadingOutMusic = nil }
            stop(music, fadeMs: tag.number("time"))
            music = nil
            currentMusicFile = nil
            currentMusicTitle = nil
            currentMusicArtist = nil
            musicMainBuffer = nil
            musicLoopBuffer = nil
            musicADuration = 0
            musicDuration = 0
            musicPausedElapsed = 0
            #if os(iOS)
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            #endif
        case "sfade":
            fade(music, to: Float((gain ?? 1000) / 1000), ms: tag.number("time"), key: "music")
        case "span":
            fade(music, to: Float((pan ?? 0) / 1000), ms: tag.number("time"), key: "music.pan", pan: true)
        case "seplay", "voice", "sefadein":
            let id = tag["id"] ?? "0"
            let isVoice = isVoiceTag(tag, id: id)
            let deferThis = isVoiceDeferred && isVoice
            if isVoiceDeferred && bootAudioLogs < 12 {
                bootAudioLogs += 1
                onBootAudio?("[AudioBoot] tag=\(tag.name) id=\(id) file=\(tag["file"] ?? "") deferred=\(deferThis)")
            }
            if deferThis {
                if let file = tag["file"], let resolved = data(file) {
                    deferredVoices[id] = (tag, resolved)
                }
                return
            }
            let isLoop = (tag["loop"] == "1")
            let speakerKey = (isVoice && !isLoop) ? Self.voiceSpeakerKey(for: tag["file"]) : nil
            if let speakerKey {
                stopSameSpeakerVoices(speakerKey, excludingID: id)
            }
            stopFadingOut(id: id)
            stop(effects[id], fadeMs: 0)
            if let ch = play(tag["file"], loop: isLoop, fadeIn: tag.number("time"), gain: gain ?? 1000, pan: pan ?? 0, voiceSpeaker: speakerKey, data: data) {
                effects[id] = ch
                if isVoice { voiceEffectIDs.insert(id) } else { voiceEffectIDs.remove(id) }
            } else {
                effects[id] = nil
                voiceEffectIDs.remove(id)
            }
        case "sestop", "vstop", "sefadeout":
            let fadeMs = tag.number("time")
            if tag.name == "vstop", tag["id"] == nil {
                for vid in Array(voiceEffectIDs) {
                    deferredVoices.removeValue(forKey: vid)
                    stopEffect(id: vid, fadeMs: fadeMs)
                }
            } else {
                let id = tag["id"] ?? "0"
                deferredVoices.removeValue(forKey: id)
                stopEffect(id: id, fadeMs: fadeMs)
            }
        case "sefade":
            let id = tag["id"] ?? "0"
            fade(effects[id], to: Float((gain ?? 1000) / 1000), ms: tag.number("time"), key: "se." + id)
        case "sepan":
            let id = tag["id"] ?? "0"
            fade(effects[id], to: Float((pan ?? 0) / 1000), ms: tag.number("time"), key: "se.pan." + id, pan: true)
        default:
            break
        }
    }

    // MARK: Movie sound

    private var stream: AVAudioPlayerNode?
    private var streamFormat: AVAudioFormat?

    /// Starts a stream for a movie's soundtrack (interleaved stereo floats fed by `enqueue`).
    func startStream(sampleRate: Int) {
        stopStream()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 2, interleaved: false) else { return }
        let node = AVAudioPlayerNode()
        output.attach(node, format: format, resume: .stream)
        node.play()
        stream = node
        streamFormat = format
    }

    func enqueue(_ interleaved: [Float]) {
        guard let node = stream, let format = streamFormat, !interleaved.isEmpty else { return }
        let frames = interleaved.count / 2
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let left = buffer.floatChannelData![0], right = buffer.floatChannelData![1]
        for i in 0 ..< frames {
            left[i] = interleaved[2 * i]
            right[i] = interleaved[2 * i + 1]
        }
        node.scheduleBuffer(buffer)
    }

    func stopStream() {
        if let stream { output.detach(stream) }
        stream = nil
        streamFormat = nil
    }

    func stopAll() {
        stopStream()
        if let oldFade = fadingOutMusic { remove(oldFade); fadingOutMusic = nil }
        stop(music, fadeMs: 0)
        music = nil
        currentMusicFile = nil
        currentMusicTitle = nil
        currentMusicArtist = nil
        musicMainBuffer = nil
        musicLoopBuffer = nil
        musicADuration = 0
        musicPausedByUser = false
        musicDuration = 0
        musicPausedElapsed = 0
        #if os(iOS)
        teardownNowPlaying()
        #endif
        deferredVoices.removeAll()
        for channel in effects.values { stop(channel, fadeMs: 0) }
        effects.removeAll()
        for list in fadingOutEffects.values {
            for channel in list { remove(channel) }
        }
        fadingOutEffects.removeAll()
        voiceEffectIDs.removeAll()
        output.engine.stop()
    }

    // MARK: -

    private func buffer(_ file: String, readMetadata: Bool = false, data: (String) -> Data?) -> (buffer: AVAudioPCMBuffer, meta: ArtemisAudioMetadata?)? {
        for candidate in [file, file + ".ogg", file + ".wav", file + ".m4a", file + ".mp3"] {
            guard let bytes = data(candidate) else { continue }
            if let pcm = decodeOggVorbis(bytes) {
                let meta = readMetadata ? readOggVorbisMetadata(bytes) : nil
                return Self.buffer(from: pcm).map { ($0, meta) }
            }
            // Not Ogg: let AVFoundation read it from a temporary file.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("artemis-sound." + ((candidate as NSString).pathExtension.isEmpty ? "wav" : (candidate as NSString).pathExtension))
            guard (try? bytes.write(to: url)) != nil, let audioFile = try? AVAudioFile(forReading: url),
                  let buffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(audioFile.length))
            else { continue }
            try? audioFile.read(into: buffer)
            return (buffer, nil)
        }
        return nil
    }

    private static func buffer(from pcm: ArtemisPCM) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(pcm.sampleRate), channels: AVAudioChannelCount(pcm.channels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.frameCount))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(pcm.frameCount)
        let channels = pcm.channels
        let count = pcm.frameCount
        let scale: Float = 1.0 / 32768.0
        pcm.samples.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress, let channelData = buffer.floatChannelData else { return }
            if channels == 2 {
                let left = channelData[0], right = channelData[1]
                var src = base
                for frame in 0 ..< count {
                    left[frame] = Float(src[0]) * scale
                    right[frame] = Float(src[1]) * scale
                    src = src.advanced(by: 2)
                }
            } else {
                for channel in 0 ..< channels {
                    let out = channelData[channel]
                    for frame in 0 ..< count {
                        out[frame] = Float(base[frame * channels + channel]) * scale
                    }
                }
            }
        }
        return buffer
    }

    private func play(_ file: String?, loop: Bool, fadeIn: Double, gain: Double, pan: Double, isMusic: Bool = false, voiceSpeaker: String? = nil, data: (String) -> Data?) -> Channel? {
        guard let file, !file.isEmpty, let loaded = buffer(file, readMetadata: isMusic, data: data) else { return nil }
        let buffer = loaded.buffer
        let meta = loaded.meta
        let node = AVAudioPlayerNode()
        let channel = Channel(node: node, gain: fadeIn > 0 ? 0 : Float(gain / 1000), pan: Float(pan / 1000), voiceSpeaker: voiceSpeaker, isLoop: loop)
        node.pan = channel.pan
        let shouldStartEngine = !(isMusic && musicPausedByUser && !hasActiveNonMusicAudio())
        var resolvedLoopPart: AVAudioPCMBuffer?
        // A-B repeat: "<name>_a" plays once, then "<name>_b" loops (when it exists).
        if loop, file.hasSuffix("_a"), let loopPart = self.buffer(String(file.dropLast(2)) + "_b", data: data)?.buffer,
           loopPart.format == buffer.format {
            resolvedLoopPart = loopPart
            output.attach(node, format: buffer.format, resume: .loop(loopPart), start: shouldStartEngine)
            node.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
            node.scheduleBuffer(loopPart, at: nil, options: [.loops], completionHandler: nil)
        } else if loop {
            output.attach(node, format: buffer.format, resume: .loop(buffer), start: shouldStartEngine)
            node.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        } else {
            let key = ObjectIdentifier(channel)
            // After an audio restart the rest plays on and ends the sound (stopping the node
            // for the restart calls this handler early, so it is ignored then).
            output.attach(node, format: buffer.format, resume: .once(buffer) { [weak self] in self?.markFinished(key) }, start: shouldStartEngine)
            let restart = output.restarts
            node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.output.restarts == restart else { return }
                    self.markFinished(key)
                }
            }
        }
        if isMusic {
            currentMusicFile = file
            let stem = Self.musicStem(for: file)
            let customOrTag = customMusicTitles[stem.lowercased()] ?? meta?.title
            currentMusicTitle = customOrTag ?? Self.displayTitle(forMusicPath: file)
            currentMusicArtist = meta?.artist
            musicLoops = loop
            musicMainBuffer = buffer
            musicLoopBuffer = resolvedLoopPart
            musicADuration = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
            musicDuration = resolvedLoopPart.map { Double($0.frameLength) / max(1.0, $0.format.sampleRate) } ?? musicADuration
            musicStartedAt = CACurrentMediaTime()
            musicPausedElapsed = 0
            if !musicPausedByUser {
                output.ensureRunning()
                node.play()
            }
            onNowPlayingLog?("[NowPlaying] play file=\(file) paused=\(musicPausedByUser) engine=\(output.engine.isRunning)")
            #if os(iOS)
            let expectedFile = file
            let needsLuaTitle = (customOrTag == nil)
            Task { @MainActor [weak self] in
                guard let self, self.currentMusicFile == expectedFile else { return }
                if needsLuaTitle, let luaTitle = self.resolveMusicTitle?(expectedFile) {
                    self.currentMusicTitle = luaTitle
                }
                self.configureRemoteCommandsIfNeeded()
                self.updateNowPlayingInfo()
            }
            #endif
        } else {
            node.play()
        }
        if fadeIn > 0 { fade(channel, to: Float(gain / 1000), ms: fadeIn, key: "in." + String(UInt(bitPattern: ObjectIdentifier(channel).hashValue))) }
        apply()
        return channel
    }

    private func markFinished(_ key: ObjectIdentifier) {
        for channel in Array(effects.values) + [music].compactMap({ $0 }) where ObjectIdentifier(channel) == key {
            channel.finished = true
        }
    }

    private func stop(_ channel: Channel?, fadeMs: Double) {
        guard let channel else { return }
        if fadeMs > 0 {
            fade(channel, to: 0, ms: fadeMs, key: "out." + String(UInt(bitPattern: ObjectIdentifier(channel).hashValue))) { [weak self] in
                self?.remove(channel)
            }
        } else {
            remove(channel)
        }
    }

    private func stopEffect(id: String, fadeMs: Double) {
        if fadeMs <= 0 {
            stopFadingOut(id: id)
            if let ch = effects.removeValue(forKey: id) {
                remove(ch)
            }
            voiceEffectIDs.remove(id)
            return
        }
        if let ch = effects.removeValue(forKey: id) {
            fadingOutEffects[id, default: []].append(ch)
            stop(ch, fadeMs: fadeMs)
        }
        voiceEffectIDs.remove(id)
    }

    private func stopSameSpeakerVoices(_ speakerKey: String, excludingID: String) {
        for (otherID, ch) in Array(effects) where otherID != excludingID {
            if !ch.isLoop, ch.voiceSpeaker == speakerKey {
                effects.removeValue(forKey: otherID)
                voiceEffectIDs.remove(otherID)
                remove(ch)
            }
        }
        for (otherID, list) in Array(fadingOutEffects) {
            for ch in list where !ch.isLoop && ch.voiceSpeaker == speakerKey {
                remove(ch)
            }
            if fadingOutEffects[otherID] == nil {
                voiceEffectIDs.remove(otherID)
            }
        }
    }

    private func stopFadingOut(id: String) {
        guard let list = fadingOutEffects.removeValue(forKey: id) else { return }
        for ch in list { remove(ch) }
    }

    private func remove(_ channel: Channel) {
        fades = fades.filter { $0.value.channel !== channel }
        if fadingOutMusic === channel { fadingOutMusic = nil }
        for (id, list) in fadingOutEffects {
            let remaining = list.filter { $0 !== channel }
            if remaining.isEmpty {
                fadingOutEffects.removeValue(forKey: id)
            } else if remaining.count != list.count {
                fadingOutEffects[id] = remaining
            }
        }
        output.detach(channel.node)
    }

    private func fade(_ channel: Channel?, to target: Float, ms: Double, key: String, pan: Bool = false, completion: (() -> Void)? = nil) {
        guard let channel else { return }
        guard ms > 0 else {
            fades[key] = nil
            if pan { channel.pan = target } else { channel.gain = target }
            apply()
            completion?()
            return
        }
        fades[key] = Fade(channel: channel, from: pan ? channel.pan : channel.gain, to: target, pan: pan,
                          began: CACurrentMediaTime(), duration: ms / 1000, completion: completion)
    }

    /// Node volumes and pans from the channels' gains and the master volumes.
    private func apply() {
        if let music {
            music.node.volume = music.gain * masterVolume(nil)
            music.node.pan = music.pan
        }
        for (id, channel) in effects {
            channel.node.volume = channel.gain * masterVolume(id)
            channel.node.pan = channel.pan
        }
    }

    /// Advances fades and follows master volume changes; call every frame.
    func tick() {
        let now = CACurrentMediaTime()
        for (key, fade) in fades {
            let t = Float(min(1, (now - fade.began) / fade.duration))
            let value = fade.from + t * (fade.to - fade.from)
            if fade.pan { fade.channel.pan = value } else { fade.channel.gain = value }
            if t >= 1 {
                fades[key] = nil
                fade.completion?()
            }
        }
        if musicPausedByUser {
            if let music, music.node.isPlaying {
                music.node.stop()
            }
            if output.engine.isRunning && !hasActiveNonMusicAudio() {
                output.stopEngine()
                onNowPlayingLog?("[NowPlaying] tick stopped engine after non-music finished (engine=\(output.engine.isRunning))")
            }
        }
        apply()
    }

    private func hasActiveNonMusicAudio() -> Bool {
        if stream != nil { return true }
        if effects.values.contains(where: { $0.node.isPlaying && !$0.finished }) { return true }
        let musicNode = music?.node
        return fades.values.contains(where: { $0.channel.node !== musicNode })
    }

    private func rawMusicElapsed() -> Double {
        musicPausedByUser ? musicPausedElapsed : max(0, CACurrentMediaTime() - musicStartedAt)
    }

    private func currentMusicElapsed() -> Double {
        let raw = rawMusicElapsed()
        if let _ = musicLoopBuffer {
            if raw < musicADuration { return raw }
            return musicDuration > 0 ? (raw - musicADuration).truncatingRemainder(dividingBy: musicDuration) : 0
        }
        if musicLoops, musicDuration > 0 {
            return raw.truncatingRemainder(dividingBy: musicDuration)
        }
        return musicDuration > 0 ? min(raw, musicDuration) : raw
    }

    private static func sliceBuffer(_ src: AVAudioPCMBuffer, from startFrame: AVAudioFramePosition) -> AVAudioPCMBuffer? {
        let total = AVAudioFramePosition(src.frameLength)
        guard startFrame > 0, startFrame < total else { return startFrame <= 0 ? src : nil }
        let rem = AVAudioFrameCount(total - startFrame)
        guard let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: rem) else { return nil }
        dst.frameLength = rem
        let channels = Int(src.format.channelCount)
        if let sData = src.floatChannelData, let dData = dst.floatChannelData {
            let offset = Int(startFrame)
            let byteCount = Int(rem) * MemoryLayout<Float>.size
            for ch in 0 ..< channels {
                memcpy(dData[ch], sData[ch].advanced(by: offset), byteCount)
            }
        }
        return dst
    }

    private func rescheduleMusic(_ channel: Channel, fromRawElapsed raw: Double) {
        guard let main = musicMainBuffer else { return }
        channel.node.stop()
        if let loopPart = musicLoopBuffer {
            if raw < musicADuration {
                let startFrame = AVAudioFramePosition(raw * main.format.sampleRate)
                if let tail = Self.sliceBuffer(main, from: startFrame) {
                    channel.node.scheduleBuffer(tail, at: nil, options: [], completionHandler: nil)
                }
                channel.node.scheduleBuffer(loopPart, at: nil, options: [.loops], completionHandler: nil)
            } else {
                let loopElapsed = musicDuration > 0 ? (raw - musicADuration).truncatingRemainder(dividingBy: musicDuration) : 0
                let startFrame = AVAudioFramePosition(loopElapsed * loopPart.format.sampleRate)
                if startFrame > 0, let tail = Self.sliceBuffer(loopPart, from: startFrame) {
                    channel.node.scheduleBuffer(tail, at: nil, options: [], completionHandler: nil)
                }
                channel.node.scheduleBuffer(loopPart, at: nil, options: [.loops], completionHandler: nil)
            }
        } else if musicLoops {
            let loopElapsed = musicDuration > 0 ? raw.truncatingRemainder(dividingBy: musicDuration) : 0
            let startFrame = AVAudioFramePosition(loopElapsed * main.format.sampleRate)
            if startFrame > 0, let tail = Self.sliceBuffer(main, from: startFrame) {
                channel.node.scheduleBuffer(tail, at: nil, options: [], completionHandler: nil)
            }
            channel.node.scheduleBuffer(main, at: nil, options: [.loops], completionHandler: nil)
        } else {
            let startFrame = AVAudioFramePosition(raw * main.format.sampleRate)
            if let tail = Self.sliceBuffer(main, from: startFrame) {
                let key = ObjectIdentifier(channel)
                let restart = output.restarts
                channel.node.scheduleBuffer(tail, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.output.restarts == restart else { return }
                        self.markFinished(key)
                    }
                }
            }
        }
    }

    private static func musicStem(for path: String) -> String {
        let cleaned = path.replacingOccurrences(of: "\\", with: "/")
        let last = (cleaned as NSString).lastPathComponent
        var stem = (last as NSString).deletingPathExtension
        if stem.hasSuffix("_a") || stem.hasSuffix("_b") { stem = String(stem.dropLast(2)) }
        return stem
    }

    private static func displayTitle(forMusicPath path: String) -> String {
        let stem = musicStem(for: path)
        guard !stem.isEmpty else { return "Background Music" }
        let lower = stem.lowercased()
        if lower.hasPrefix("bgm"), lower.count > 3 {
            let suffix = stem.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
            if suffix.allSatisfy(\.isNumber) { return "BGM \(suffix)" }
        }
        return stem.replacingOccurrences(of: "_", with: " ")
    }

    #if os(iOS)
    private static func makeSquareArtwork(from image: UIImage) -> MPMediaItemArtwork {
        let side: CGFloat = 512
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let iw = max(1, image.size.width), ih = max(1, image.size.height)
            let scale = max(side / iw, side / ih)
            let dw = iw * scale, dh = ih * scale
            image.draw(in: CGRect(x: (side - dw) / 2, y: (side - dh) / 2, width: dw, height: dh))
        }
        return Self.wrapArtwork(rendered, size: size)
    }

    nonisolated private static func wrapArtwork(_ image: UIImage, size: CGSize) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: size) { _ in image }
    }
    #endif

    #if os(iOS)
    private func pauseMusicByUser(source: String = "cmd") {
        if !musicPausedByUser {
            musicPausedElapsed = rawMusicElapsed()
        }
        musicPausedByUser = true
        music?.node.stop()
        let nonMusic = hasActiveNonMusicAudio()
        if !nonMusic {
            output.stopEngine()
        }
        updateNowPlayingInfo()
        onNowPlayingLog?("[NowPlaying] \(source)->pause nonMusic=\(nonMusic) effects=\(effects.keys.sorted()) engineRunning=\(output.engine.isRunning)")
    }

    private func resumeMusicByUser(source: String = "cmd") {
        let wasPaused = musicPausedByUser
        musicPausedByUser = false
        if wasPaused {
            musicStartedAt = CACurrentMediaTime() - musicPausedElapsed
        }
        if let music {
            output.ensureRunning()
            if !music.node.isPlaying {
                rescheduleMusic(music, fromRawElapsed: musicPausedElapsed)
            }
            music.node.play()
        }
        apply()
        updateNowPlayingInfo()
        onNowPlayingLog?("[NowPlaying] \(source)->resume musicPlaying=\(music?.node.isPlaying ?? false) engineRunning=\(output.engine.isRunning)")
    }

    private func configureRemoteCommandsIfNeeded() {
        guard remoteTargets.isEmpty else { return }
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true

        remoteTargets = Self.registerRemoteCommands(on: center, owner: self)
    }

    nonisolated private static func registerRemoteCommands(
        on center: MPRemoteCommandCenter,
        owner: ArtemisAudio
    ) -> [(command: MPRemoteCommand, target: Any)] {
        let playTarget = center.playCommand.addTarget { [weak owner] _ in
            guard let owner else { return .commandFailed }
            if Thread.isMainThread {
                MainActor.assumeIsolated { owner.resumeMusicByUser(source: "playCmd") }
            } else {
                Task { @MainActor in owner.resumeMusicByUser(source: "playCmd") }
            }
            return .success
        }
        let pauseTarget = center.pauseCommand.addTarget { [weak owner] _ in
            guard let owner else { return .commandFailed }
            if Thread.isMainThread {
                MainActor.assumeIsolated { owner.pauseMusicByUser(source: "pauseCmd") }
            } else {
                Task { @MainActor in owner.pauseMusicByUser(source: "pauseCmd") }
            }
            return .success
        }
        let toggleTarget = center.togglePlayPauseCommand.addTarget { [weak owner] _ in
            guard let owner else { return .commandFailed }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    if owner.musicPausedByUser { owner.resumeMusicByUser(source: "toggleCmd") } else { owner.pauseMusicByUser(source: "toggleCmd") }
                }
            } else {
                Task { @MainActor in
                    if owner.musicPausedByUser { owner.resumeMusicByUser(source: "toggleCmd") } else { owner.pauseMusicByUser(source: "toggleCmd") }
                }
            }
            return .success
        }
        return [
            (center.playCommand, playTarget),
            (center.pauseCommand, pauseTarget),
            (center.togglePlayPauseCommand, toggleTarget),
        ]
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let file = currentMusicFile else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentMusicTitle ?? Self.displayTitle(forMusicPath: file),
            MPMediaItemPropertyArtist: currentMusicArtist ?? nowPlayingGameTitle,
            MPMediaItemPropertyAlbumTitle: nowPlayingGameTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentMusicElapsed(),
            MPNowPlayingInfoPropertyPlaybackRate: musicPausedByUser ? 0.0 : 1.0,
        ]
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        if musicDuration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = musicDuration
        }
        center.nowPlayingInfo = info
        center.playbackState = musicPausedByUser ? .paused : .playing
    }

    private func teardownNowPlaying() {
        for entry in remoteTargets {
            entry.command.removeTarget(entry.target)
        }
        remoteTargets.removeAll()
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        UIApplication.shared.endReceivingRemoteControlEvents()
    }
    #endif
}

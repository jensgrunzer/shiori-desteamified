// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Observation
import OSLog
import UIKit

private let log = Logger(subsystem: "com.owencramer.vnhub", category: "playtime")

/// Tracks active foreground play time per game and writes `<game>/saves/shiori_playtime.json`
/// so external sync tools (Syncthing, iCloud Drive) can feed cumulative seconds into Playnite
/// without touching save slots or overwriting PC playtime.
@MainActor @Observable
final class PlaytimeTracker {
    static let shared = PlaytimeTracker()
    nonisolated static let fileName = "shiori_playtime.json"

    struct DeviceRecord: Codable, Equatable, Sendable {
        var seconds: Int64
        var lastPlayed: Date
        var model: String
    }

    struct Record: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        var appID: UInt32
        var steamAppID: UInt32?
        var vndbID: String?
        var name: String
        var engine: String?
        var ipadSeconds: Int64
        var lastPlayed: Date
        var updatedAt: Date
        var devices: [String: DeviceRecord]

        enum CodingKeys: String, CodingKey {
            case schemaVersion, appID, steamAppID, vndbID, name, engine
            case ipadSeconds, lastPlayed, updatedAt, devices
        }

        init(
            schemaVersion: Int = 1,
            appID: UInt32,
            steamAppID: UInt32?,
            vndbID: String?,
            name: String,
            engine: String?,
            ipadSeconds: Int64,
            lastPlayed: Date,
            updatedAt: Date,
            devices: [String: DeviceRecord]
        ) {
            self.schemaVersion = schemaVersion
            self.appID = appID
            self.steamAppID = steamAppID
            self.vndbID = vndbID
            self.name = name
            self.engine = engine
            self.ipadSeconds = ipadSeconds
            self.lastPlayed = lastPlayed
            self.updatedAt = updatedAt
            self.devices = devices
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            appID = try c.decode(UInt32.self, forKey: .appID)
            steamAppID = try c.decodeIfPresent(UInt32.self, forKey: .steamAppID)
            vndbID = try c.decodeIfPresent(String.self, forKey: .vndbID)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            engine = try c.decodeIfPresent(String.self, forKey: .engine)
            ipadSeconds = try c.decodeIfPresent(Int64.self, forKey: .ipadSeconds) ?? 0
            lastPlayed = try c.decodeIfPresent(Date.self, forKey: .lastPlayed) ?? .now
            updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? lastPlayed
            devices = try c.decodeIfPresent([String: DeviceRecord].self, forKey: .devices) ?? [:]
        }
    }

    /// App ID -> cumulative total seconds (all devices when known, else this device's mirror).
    private(set) var totalSeconds: [UInt32: Int64] = [:]

    @ObservationIgnored private var active: ActiveSession?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSeconds: Double = 0
    @ObservationIgnored private var ticksSinceFlush = 0
    @ObservationIgnored nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    private static let tickInterval: Duration = .seconds(1)
    private static let maxTickDelta: TimeInterval = 5.0
    private static let flushEveryTicks = 60
    private static let deviceIDKey = "playtime.deviceID"

    private struct ActiveSession {
        let appID: UInt32
        let savesFolder: URL
        let name: String
        let engine: String?
        let steamAppID: UInt32?
        let vndbID: String?
        var lastTickUptime: TimeInterval?
    }

    private static var isWindowCurrentlyFocused: Bool {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable else {
            return false
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if !scenes.isEmpty {
            return scenes.contains { $0.activationState == .foregroundActive }
        }
        return true
        #else
        return UIApplication.shared.applicationState == .active
        #endif
    }

    init() {
        let center = NotificationCenter.default
        var appPauseNames: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ]
        #if os(iOS)
        appPauseNames.append(UIApplication.protectedDataWillBecomeUnavailableNotification)
        #endif
        for name in appPauseNames {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseAndFlush() }
            })
        }
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let sceneID = (note.object as? UIWindowScene)?.session.persistentIdentifier
                MainActor.assumeIsolated { self?.handleSceneDeactivated(sceneID: sceneID) }
            })
        }
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeIfActive() }
            })
        }
    }

    private func handleSceneDeactivated(sceneID: String?) {
        guard let sceneID else {
            pauseAndFlush()
            return
        }
        let otherActive = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.session.persistentIdentifier != sceneID && $0.activationState == .foregroundActive }
        if !otherActive {
            pauseAndFlush()
        }
    }

    deinit {
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private static var deviceID: String {
        if let existing = UserDefaults.standard.string(forKey: deviceIDKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: deviceIDKey)
        return created
    }

    private static var deviceModel: String { UIDevice.current.model }

    private static var isScreenshotLibrary: Bool {
        #if DEBUG
        ScreenshotLibrary.isOn
        #else
        false
        #endif
    }

    private static func secondsKey(_ appID: UInt32) -> String { "playtime.deviceSeconds.\(appID)" }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Lifecycle

    func start(
        appID: UInt32,
        name: String,
        engine: String?,
        steamAppID: UInt32?,
        vndbID: String?,
        gameFolder: URL,
        isAppActive: Bool
    ) {
        guard appID != 0, !Self.isScreenshotLibrary else { return }
        let activeNow = isAppActive && Self.isWindowCurrentlyFocused
        if let current = active {
            if current.appID == appID {
                if activeNow, current.lastTickUptime == nil { resume(activeGameID: appID) }
                return
            }
            end(appID: current.appID)
        }
        pendingSeconds = 0
        ticksSinceFlush = 0
        let saves = gameFolder.appendingPathComponent("saves", isDirectory: true)
        active = ActiveSession(
            appID: appID,
            savesFolder: saves,
            name: name,
            engine: engine,
            steamAppID: steamAppID,
            vndbID: vndbID,
            lastTickUptime: activeNow ? ProcessInfo.processInfo.systemUptime : nil
        )
        if activeNow { startTickLoop() }
    }

    func resume(activeGameID: UInt32?) {
        guard Self.isWindowCurrentlyFocused,
              var session = active, activeGameID == session.appID, !Self.isScreenshotLibrary else { return }
        if session.lastTickUptime == nil {
            session.lastTickUptime = ProcessInfo.processInfo.systemUptime
            active = session
            startTickLoop()
        }
    }

    private func resumeIfActive() {
        guard let session = active else { return }
        resume(activeGameID: session.appID)
    }

    func pauseAndFlush() {
        tickTask?.cancel()
        tickTask = nil
        guard var session = active else { return }
        if let last = session.lastTickUptime {
            let dt = ProcessInfo.processInfo.systemUptime - last
            if dt > 0, dt <= Self.maxTickDelta {
                pendingSeconds += dt
            }
            session.lastTickUptime = nil
            active = session
        }
        if pendingSeconds > 0 {
            flush(forceWrite: true)
        }
    }

    func end(appID: UInt32) {
        guard let session = active, session.appID == appID else { return }
        pauseAndFlush()
        flush(forceWrite: true)
        active = nil
        pendingSeconds = 0
        ticksSinceFlush = 0
    }

    // MARK: - Reading

    func seconds(for appID: UInt32) -> Int64 {
        if let cached = totalSeconds[appID] { return cached }
        return Int64(UserDefaults.standard.double(forKey: Self.secondsKey(appID)).rounded(.down))
    }

    func refresh(appID: UInt32, gameFolder: URL) async {
        guard appID != 0, !Self.isScreenshotLibrary else { return }
        let fileURL = gameFolder
            .appendingPathComponent("saves", isDirectory: true)
            .appendingPathComponent(Self.fileName)
        let localFloor = Int64(UserDefaults.standard.double(forKey: Self.secondsKey(appID)).rounded(.down))
        let diskTotal = await Task.detached(priority: .utility) { () -> Int64? in
            guard let data = try? Data(contentsOf: fileURL),
                  let record = try? Self.makeDecoder().decode(Record.self, from: data) else { return nil }
            if record.devices.isEmpty { return record.ipadSeconds }
            return record.devices.values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        }.value
        let resolved = max(localFloor, diskTotal ?? 0)
        if totalSeconds[appID] != resolved {
            totalSeconds[appID] = resolved
        }
    }

    static func format(seconds: Int64) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(secs)s"
    }

    struct DeviceEntry: Identifiable, Sendable {
        let id: String
        let seconds: Int64
        let lastPlayed: Date
        let model: String
        let isCurrentDevice: Bool
        var isPlaynite: Bool { id.lowercased().hasPrefix("playnite-") }
    }

    func deviceEntries(appID: UInt32, gameFolder: URL) -> [DeviceEntry] {
        let currentID = Self.deviceID
        let localFloor = Int64(UserDefaults.standard.double(forKey: Self.secondsKey(appID)).rounded(.down))
        let record = loadRecord(gameFolder: gameFolder)
        var devices = record?.devices ?? [:]
        if devices[currentID] == nil, localFloor > 0 {
            devices[currentID] = DeviceRecord(seconds: localFloor, lastPlayed: .now, model: Self.deviceModel)
        }
        return devices.map { key, val in
            DeviceEntry(
                id: key,
                seconds: max(0, val.seconds),
                lastPlayed: val.lastPlayed,
                model: val.model,
                isCurrentDevice: key == currentID
            )
        }.sorted { lhs, rhs in
            if lhs.isCurrentDevice != rhs.isCurrentDevice { return lhs.isCurrentDevice }
            if lhs.isPlaynite != rhs.isPlaynite { return !lhs.isPlaynite }
            return lhs.lastPlayed > rhs.lastPlayed
        }
    }

    func loadRecord(gameFolder: URL) -> Record? {
        let fileURL = gameFolder
            .appendingPathComponent("saves", isDirectory: true)
            .appendingPathComponent(Self.fileName)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? Self.makeDecoder().decode(Record.self, from: data)
    }

    /// Directly sets this device's tracked seconds (including lowering it) and optionally removes
    /// stale device UUID entries from `shiori_playtime.json`.
    func setDeviceSeconds(
        appID: UInt32,
        name: String,
        engine: String?,
        steamAppID: UInt32?,
        vndbID: String?,
        gameFolder: URL,
        seconds newSeconds: Int64,
        removeDeviceIDs: Set<String> = []
    ) throws {
        guard appID != 0, !Self.isScreenshotLibrary else { return }
        let clamped = max(0, newSeconds)
        let now = Date.now
        let currentID = Self.deviceID
        let savesFolder = gameFolder.appendingPathComponent("saves", isDirectory: true)
        let fileURL = savesFolder.appendingPathComponent(Self.fileName)

        let existing = loadRecord(gameFolder: gameFolder)
        var devices = existing?.devices ?? [:]
        for rid in removeDeviceIDs where rid != currentID && !rid.lowercased().hasPrefix("playnite-") {
            devices.removeValue(forKey: rid)
        }
        if clamped > 0 {
            devices[currentID] = DeviceRecord(seconds: clamped, lastPlayed: now, model: Self.deviceModel)
        } else {
            devices.removeValue(forKey: currentID)
        }

        UserDefaults.standard.set(Double(clamped), forKey: Self.secondsKey(appID))
        if var session = active, session.appID == appID {
            pendingSeconds = 0
            ticksSinceFlush = 0
            if session.lastTickUptime != nil {
                session.lastTickUptime = ProcessInfo.processInfo.systemUptime
            }
            active = session
        }

        let total = devices.values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        let nonPlayniteTotal = devices.filter { !$0.key.lowercased().hasPrefix("playnite-") }
            .values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        let latest = devices.values.map(\.lastPlayed).max() ?? now
        let record = Record(
            appID: appID,
            steamAppID: steamAppID ?? existing?.steamAppID,
            vndbID: vndbID ?? existing?.vndbID,
            name: name,
            engine: engine ?? existing?.engine,
            ipadSeconds: nonPlayniteTotal,
            lastPlayed: latest,
            updatedAt: now,
            devices: devices
        )

        try FileManager.default.createDirectory(at: savesFolder, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(record)
        try data.write(to: fileURL, options: .atomic)
        totalSeconds[appID] = total
    }

    // MARK: - Internal

    private func startTickLoop() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard !Task.isCancelled else { break }
                self?.tick()
            }
        }
    }

    private func tick() {
        guard var session = active, !Self.isScreenshotLibrary else {
            tickTask?.cancel()
            tickTask = nil
            return
        }
        guard Self.isWindowCurrentlyFocused else {
            // Lost focus without a prior notification: discard any gap and stop immediately.
            tickTask?.cancel()
            tickTask = nil
            session.lastTickUptime = nil
            active = session
            if pendingSeconds > 0 { flush(forceWrite: true) }
            return
        }
        let uptimeNow = ProcessInfo.processInfo.systemUptime
        if let last = session.lastTickUptime {
            let dt = uptimeNow - last
            if dt > 0, dt <= Self.maxTickDelta {
                pendingSeconds += dt
            }
        }
        session.lastTickUptime = uptimeNow
        active = session
        ticksSinceFlush += 1
        if ticksSinceFlush >= Self.flushEveryTicks {
            ticksSinceFlush = 0
            flush(forceWrite: false)
        }
    }

    private func flush(forceWrite: Bool) {
        guard let session = active, !Self.isScreenshotLibrary else { return }
        let now = Date.now
        let added = max(0, pendingSeconds)
        pendingSeconds = 0
        ticksSinceFlush = 0

        let fm = FileManager.default
        let fileURL = session.savesFolder.appendingPathComponent(Self.fileName)
        let existing: Record? = (try? Data(contentsOf: fileURL))
            .flatMap { try? Self.makeDecoder().decode(Record.self, from: $0) }

        var devices = existing?.devices ?? [:]
        if devices.isEmpty, let legacySeconds = existing?.ipadSeconds, legacySeconds > 0 {
            devices["legacy"] = DeviceRecord(
                seconds: legacySeconds,
                lastPlayed: existing?.lastPlayed ?? now,
                model: "unknown"
            )
        }

        let id = Self.deviceID
        let prevDeviceInt = devices[id]?.seconds ?? 0
        let storedLocal = UserDefaults.standard.double(forKey: Self.secondsKey(session.appID))
        let newLocal = max(storedLocal, Double(prevDeviceInt)) + added
        let newDeviceInt = Int64(newLocal.rounded(.down))

        if added > 0 || newLocal > storedLocal {
            UserDefaults.standard.set(newLocal, forKey: Self.secondsKey(session.appID))
        }

        guard newDeviceInt > 0 || !devices.isEmpty else { return }
        let deviceChanged = newDeviceInt != prevDeviceInt
        let metadataChanged = existing?.steamAppID != (session.steamAppID ?? existing?.steamAppID)
            || existing?.vndbID != (session.vndbID ?? existing?.vndbID)
        if existing != nil, !deviceChanged, !metadataChanged, !forceWrite { return }
        if existing != nil, !deviceChanged, !metadataChanged, added < 1 { return }

        if newDeviceInt > 0 {
            devices[id] = DeviceRecord(seconds: newDeviceInt, lastPlayed: now, model: Self.deviceModel)
        }

        let total = devices.values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        let nonPlayniteTotal = devices.filter { !$0.key.lowercased().hasPrefix("playnite-") }
            .values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        let latest = devices.values.map(\.lastPlayed).max() ?? now
        let record = Record(
            appID: session.appID,
            steamAppID: session.steamAppID ?? existing?.steamAppID,
            vndbID: session.vndbID ?? existing?.vndbID,
            name: session.name,
            engine: session.engine ?? existing?.engine,
            ipadSeconds: nonPlayniteTotal,
            lastPlayed: latest,
            updatedAt: now,
            devices: devices
        )

        do {
            try fm.createDirectory(at: session.savesFolder, withIntermediateDirectories: true)
            let data = try Self.makeEncoder().encode(record)
            try data.write(to: fileURL, options: .atomic)
            totalSeconds[session.appID] = total
            log.debug("Playtime \(session.appID): +\(Int(added))s (total \(total)s)")
        } catch {
            log.error("Couldn't write \(Self.fileName, privacy: .public) for \(session.appID): \(error.localizedDescription, privacy: .public)")
        }
    }

}
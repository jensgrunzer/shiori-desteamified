// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import ArtemisKit
import AVFoundation
import GameController
import Metal
import OSLog
import SwiftUI
import UIKit

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}

/// Plays an Artemis game with ArtemisKit: the stage drawn with Metal (`ArtemisMetalRenderer`),
/// letterboxed to the screen, taps in stage coordinates. Unlike Ren'Py this runs in our own
/// code, so leaving returns to the library instead of closing the app.
final class ArtemisGameViewController: UIViewController, ArtemisMediaDelegate, UIGestureRecognizerDelegate {
    private let gameFolder: URL
    private let appID: UInt32
    private let autoLoadSave: String?
    private let gameTitle: String?
    private let coverImage: UIImage?
    private let onExit: () -> Void
    /// Lifts the launch cover; called once, after the first frame the display link draws.
    private var onFirstFrame: (() -> Void)?
    private var bootWallTime: CFAbsoluteTime = 0
    private var firstFrameCommitted = false
    private var player: ArtemisPlayer?
    /// The letterboxed stage, in stage pixels (taps convert through it); the Metal layer fills it.
    private let stageLayer = CALayer()
    private let metalLayer = CAMetalLayer()
    private let renderer = ArtemisMetalRenderer()
    /// The rendered stage without the text above it, kept between frames: the screen only
    /// changes at a flip, a tween or a video frame, and text types over it every frame.
    private var stageTexture: MTLTexture?
    /// The outgoing frame while a transition dissolves it.
    private var oldTexture: MTLTexture?
    private var transition: (start: CFTimeInterval, duration: CFTimeInterval, rule: CGImage?, vague: Double)?
    private var lastTextState = ""
    private var needsStage = true
    private var lastPresentation = -1
    private var lastTweenRevision = -1
    private var reportedFailure = false
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var videoLayer: AVPlayerLayer?
    private var videoFinished: (() -> Void)?
    private var videoObserver: NSObjectProtocol?
    private var videoStatusObserver: NSKeyValueObservation?
    /// AVPlayer pauses when its output goes away (a controller's speaker, headphones) or a
    /// call interrupts; the game can't pause a movie, so it plays on.
    private var videoAudioObservers: [NSObjectProtocol] = []
    /// A movie AVFoundation can't play (MPEG-1, Theora), decoded by ArtemisKit.
    private var softwareVideo: ArtemisVideo?
    private var softwareVideoLayer: CALayer?
    private var softwareVideoStart: CFTimeInterval = 0
    private var lastVideoRevision = -1
    let audio = ArtemisAudio()

    init(gameFolder: URL, autoLoadSave: String? = nil, gameTitle: String? = nil, coverImage: UIImage? = nil, onFirstFrame: @escaping () -> Void = {}, onExit: @escaping () -> Void) {
        self.gameFolder = gameFolder
        let slug = gameFolder.lastPathComponent
        if let dash = slug.firstIndex(of: "-"), let parsed = UInt32(slug[..<dash]) {
            self.appID = parsed
        } else {
            self.appID = 0
        }
        self.autoLoadSave = autoLoadSave
        self.gameTitle = gameTitle
        self.coverImage = coverImage
        self.onFirstFrame = onFirstFrame
        self.onExit = onExit
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(tvOS)
    private var pointer: RemotePointer?

    @objc private func playPausePressed(_ recognizer: UITapGestureRecognizer) {
        if backlogView != nil { return }
        guard let player else { return }
        player.setAutoMode(!player.autoMode)
    }

    @objc private func playPauseHeld(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        if backlogView != nil { closeBacklog() } else { presentBacklog() }
    }
    #else
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true
        stageLayer.masksToBounds = true
        stageLayer.backgroundColor = UIColor.black.cgColor
        stageLayer.anchorPoint = .zero
        view.layer.addSublayer(stageLayer)
        renderer?.upscaler = ArtemisUpscaler.current
        renderer?.sharpness = ArtemisUpscaler.currentSharpness
        metalLayer.device = renderer?.device
        metalLayer.pixelFormat = ArtemisMetalRenderer.pixelFormat
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        metalLayer.anchorPoint = .zero
        stageLayer.addSublayer(metalLayer)

        // Gestures from the game's own mobile controls: tap reads on, two-finger tap opens
        // the system menu (right-click), swipe left backs out or hides the text, swipe right
        // skips, holding for a second toggles auto mode. A two-finger hold leaves the game.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        view.addGestureRecognizer(tap)
        #if os(tvOS)
        // The Siri Remote: the touch surface moves a pointer and a click lands at it; Menu is
        // the right-click (held, it leaves the game); Play/Pause toggles auto (held, the
        // backlog).
        pointer = RemotePointer(in: view)
        let menuHold = UILongPressGestureRecognizer(target: self, action: #selector(askToLeave(_:)))
        menuHold.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menuHold.minimumPressDuration = 0.8
        view.addGestureRecognizer(menuHold)
        let menuPress = UITapGestureRecognizer(target: self, action: #selector(rightClick(_:)))
        menuPress.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menuPress.require(toFail: menuHold)
        view.addGestureRecognizer(menuPress)
        let playHold = UILongPressGestureRecognizer(target: self, action: #selector(playPauseHeld(_:)))
        playHold.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        playHold.minimumPressDuration = 0.8
        view.addGestureRecognizer(playHold)
        let playPress = UITapGestureRecognizer(target: self, action: #selector(playPausePressed(_:)))
        playPress.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        playPress.require(toFail: playHold)
        view.addGestureRecognizer(playPress)
        #else
        let menu = UITapGestureRecognizer(target: self, action: #selector(rightClick(_:)))
        menu.numberOfTouchesRequired = 2
        view.addGestureRecognizer(menu)
        let back = UISwipeGestureRecognizer(target: self, action: #selector(swipedBack(_:)))
        back.direction = .left
        back.fingersOnly()
        view.addGestureRecognizer(back)
        let skip = UISwipeGestureRecognizer(target: self, action: #selector(swipedSkip(_:)))
        skip.direction = .right
        skip.fingersOnly()
        view.addGestureRecognizer(skip)
        let history = UISwipeGestureRecognizer(target: self, action: #selector(showBacklog(_:)))
        history.direction = .down
        history.fingersOnly()
        view.addGestureRecognizer(history)
        // The shared two-finger swipes (spec, Touch): right skips, up toggles auto, down the
        // backlog, as in every engine.
        view.addSwipe(.right, fingers: 2, target: self, action: #selector(swipedSkip(_:)))
        view.addSwipe(.up, fingers: 2, target: self, action: #selector(swipedAuto(_:)))
        view.addSwipe(.down, fingers: 2, target: self, action: #selector(showBacklog(_:)))
        // A trackpad or mouse plays like the PC: the pointer rolls buttons over, a secondary
        // click is the right button, and scrolling up (the wheel) opens the backlog.
        let secondaryClick = view.addSecondaryClick(target: self, action: #selector(rightClick(_:)))
        view.addHover(target: self, action: #selector(hovered(_:)))
        scrollRecognizer = view.addScroll(target: self, action: #selector(scrolled(_:)))
        LaptopPad.shared.game = self
        // Drags (sliders) only start on layers that take them, so swipes still work.
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        view.addGestureRecognizer(drag)
        back.require(toFail: drag)
        history.require(toFail: drag)
        skip.require(toFail: drag)
        let auto = UILongPressGestureRecognizer(target: self, action: #selector(heldForAuto(_:)))
        auto.minimumPressDuration = 1
        auto.fingersOnly()
        view.addGestureRecognizer(auto)
        let leave = UILongPressGestureRecognizer(target: self, action: #selector(askToLeave(_:)))
        leave.numberOfTouchesRequired = 2
        leave.minimumPressDuration = 0.8
        view.addGestureRecognizer(leave)
        backlogCloseRecognizers = [menu, secondaryClick, leave]
        for recognizer in view.gestureRecognizers ?? [] where !backlogCloseRecognizers.contains(where: { $0 === recognizer }) {
            recognizer.delegate = self
        }
        #endif

        do {
            let base = gameFolder.appendingPathComponent("base", isDirectory: true)
            let patch = gameFolder.appendingPathComponent("patch", isDirectory: true)
            let player = try ArtemisPlayer(gameRoot: base, patchRoot: patch)
            player.media = self
            player.savePath = gameFolder.appendingPathComponent("saves", isDirectory: true)
            let debugLogURL = gameFolder.appendingPathComponent("saves/artemis_debug.log")
            try? FileManager.default.createDirectory(at: debugLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data().write(to: debugLogURL)
            let artemisLogger = Logger(subsystem: "com.owencramer.vnhub", category: "artemis")
            player.onLog = { message in
                if !message.hasPrefix("debug:") {
                    artemisLogger.notice("\(message, privacy: .public)")
                    if let line = (message + "\n").data(using: .utf8),
                       let handle = try? FileHandle(forWritingTo: debugLogURL) {
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: line)
                        try? handle.close()
                    }
                }
            }
            self.player = player
            #if os(iOS)
            let resolvedTitle = gameTitle.flatMap { $0.isEmpty ? nil : $0 } ?? Self.gameDisplayTitle(in: gameFolder)
            audio.loadCustomMusicTitles(from: gameFolder)
            audio.setNowPlayingMetadata(gameTitle: resolvedTitle, artwork: coverImage)
            audio.resolveMusicTitle = { [weak player] file in player?.musicTitle(forFile: file) }
            audio.onNowPlayingLog = { [weak player] msg in player?.log(msg) }
            #endif
            #if DEBUG
            // `-ShioriArtemisTrace YES` logs every wait the script stops at.
            player.traceWaits = UserDefaults.standard.bool(forKey: "ShioriArtemisTrace")
            #endif
            // The game's master volumes (0...1000), followed live (config sliders).
            audio.masterVolume = { @MainActor [weak player] id in
                guard let player else { return 1 }
                let names = id.map { ["s.sevol", "s.segain.\($0)"] } ?? ["s.bgmvol"]
                return names.reduce(Float(1)) { volume, name in
                    volume * Float(player.interpreter.value(of: name).flatMap(Double.init) ?? 1000) / 1000
                }
            }
            stageLayer.bounds = CGRect(x: 0, y: 0, width: player.stage.width, height: player.stage.height)
            metalLayer.frame = stageLayer.bounds
            audio.onBootAudio = { [weak player] line in player?.log(line) }
            audio.isVoiceDeferred = true
            let tStart = CFAbsoluteTimeGetCurrent()
            bootWallTime = tStart
            player.pendingAutoLoadFile = autoLoadSave
            try player.start()
            let startMs = (CFAbsoluteTimeGetCurrent() - tStart) * 1000
            player.log(String(format: "[ArtemisPerf] player.start() took %.0f ms", startMs))
            if player.pendingAutoLoadFile != nil {
                let tLoad = CFAbsoluteTimeGetCurrent()
                player.tryAutoLoadPendingSave(now: 0)
                let loadMs = (CFAbsoluteTimeGetCurrent() - tLoad) * 1000
                player.log(String(format: "[ArtemisPerf] initial tryAutoLoad took %.0f ms (pending=%@)", loadMs, player.pendingAutoLoadFile ?? "nil"))
            }
        } catch {
            NSLog("Artemis: couldn't start: %@", String(describing: error))
            reportedFailure = true
            let message = String(describing: error)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let alert = UIAlertController(title: "Couldn't start Artemis game", message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Leave", style: .destructive) { _ in self.leave() })
                self.present(alert, animated: true)
            }
        }
        #if os(iOS)
        // The engine reads keyboard, mouse and touch only, so the pad plays the mouse: the left
        // stick moves a pointer, the d-pad jumps it between buttons, A clicks (see `pad(_:)`).
        stickPointer.attach(to: view)
        ControllerInput.gameReceiver = { [weak self] pad in self?.pad(pad) }
        #else
        // On Apple TV the pad comes as UIKit presses (the remote's pointer); keep it away from
        // the launcher and say so when it's used.
        ControllerInput.unsupportedGame = { [weak self] in self?.showControllerNotice() }
        if GCController.current?.extendedGamepad != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                MainActor.assumeIsolated { self?.showControllerNotice() }
            }
        }
        #endif
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            // The game's slots are its own (saved from its screens); what the game keeps
            // between slots (the g. variables) is written now, and the background save syncs it.
            MainActor.assumeIsolated {
                self?.player?.saveGlobals()
                NSLog("Artemis: saved globals for the background")
            }
        }
        startTime = CACurrentMediaTime()
        #if DEBUG
        // `-ShioriArtemisTaps "25:1135,151;30:640,300"`: taps at stage points, seconds from start.
        for step in (UserDefaults.standard.string(forKey: "ShioriArtemisTaps") ?? "").split(separator: ";") {
            let parts = step.split(separator: ":")
            if parts.count == 2, parts[1] == "B", let delay = Double(parts[0]) {
                let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.presentBacklog() }
                }
                RunLoop.main.add(timer, forMode: .common)
                continue
            }
            #if os(iOS)
            // `seconds:key-down`, `seconds:pad-a` (`pad-rb` holds for a second): the keys and
            // the pad, to check them in the simulator.
            if parts.count == 2, let delay = Double(parts[0]), let input = DebugInput(String(parts[1])) {
                let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        NSLog("Artemis: scripted %@", String(parts[1]))
                        self?.debugInput(input)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                continue
            }
            #endif
            let xy = parts.count == 2 ? parts[1].split(separator: ",").compactMap { Double($0) } : []
            guard parts.count == 2, let delay = Double(parts[0]), xy.count == 2 else { continue }
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    NSLog("Artemis: scripted tap %.0f,%.0f", xy[0], xy[1])
                    self?.player?.tap(at: CGPoint(x: xy[0], y: xy[1]))
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        #endif
        let link = CADisplayLink(target: self, selector: #selector(frame))
        #if os(iOS)
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        #endif
        link.add(to: .main, forMode: .common)
        displayLink = link
        frame()
    }

    #if os(iOS)
    override var canBecomeFirstResponder: Bool { true }

    /// The PC's keys: Enter and Space read on (or press the button the arrows picked), the
    /// arrows run the game's own arrow-key handlers or move between buttons, Ctrl held skips,
    /// Escape is the right click (the menu, or back out of a screen), Page Up the backlog.
    private static let gameKeys: Set<UIKeyboardHIDUsage> = [
        .keyboardEscape, .keyboardReturnOrEnter, .keypadEnter, .keyboardSpacebar,
        .keyboardUpArrow, .keyboardDownArrow, .keyboardLeftArrow, .keyboardRightArrow,
        .keyboardLeftControl, .keyboardRightControl, .keyboardPageUp, .keyboardPageDown,
    ]

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let (keys, rest) = presses.splitKeys { Self.gameKeys.contains($0) }
        for key in keys { keyDown(key) }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let (keys, rest) = presses.splitKeys { Self.gameKeys.contains($0) }
        for key in keys where key == .keyboardLeftControl || key == .keyboardRightControl { holdSkip(false) }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    private func keyDown(_ key: UIKeyboardHIDUsage) {
        guard presentedViewController == nil else { return }
        switch key {
        case .keyboardEscape: back()
        case .keyboardReturnOrEnter, .keypadEnter, .keyboardSpacebar: decide()
        case .keyboardUpArrow: arrow(dx: 0, dy: -1, key: "38")
        case .keyboardDownArrow: arrow(dx: 0, dy: 1, key: "40")
        case .keyboardLeftArrow: arrow(dx: -1, dy: 0, key: "37")
        case .keyboardRightArrow: arrow(dx: 1, dy: 0, key: "39")
        case .keyboardLeftControl, .keyboardRightControl: holdSkip(true)
        case .keyboardPageUp:
            if let smooth = smoothBacklogView { smooth.scrollBy(fraction: -0.8) } else { presentBacklog() }
        case .keyboardPageDown:
            if smoothBacklogView != nil { dismissSmoothBacklogAndCloseGame() } else { closeBacklog() }
        default: break
        }
    }

    /// Enter, Space or A: the button the pointer is on, or a click on nothing (read on).
    private func decide() {
        if smoothBacklogView != nil { return }
        if backlogView != nil { closeBacklog(); return }
        if let videoFinished {
            stopVideo()
            videoFinished()
            return
        }
        guard let player else { return }
        if stickPointer.isShown {
            let point = stageLayer.convert(stickPointer.location, from: view.layer)
            if player.focusTargets().contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) {
                player.tap(at: point)
                return
            }
        }
        player.decide()
    }

    /// Escape, B: closes Shiori's backlog, or the right click.
    private func back() {
        if smoothBacklogView != nil { dismissSmoothBacklogAndCloseGame() } else if backlogView != nil { closeBacklog() } else { player?.rightClick() }
    }

    /// Ctrl or RB held: skip, read or not (the engine's control skip), until let go.
    private func holdSkip(_ on: Bool) {
        guard let player else { return }
        if on { player.setSkipMode(true, force: true) } else if player.forceSkip { player.setSkipMode(false) }
    }

    /// An arrow key or the d-pad: the game's own handler for that key if it set one (Ne no
    /// Kami's up and down open its backlog), else the pointer jumps to the nearest button
    /// that way, which rolls over as under the mouse.
    private func arrow(dx: Int, dy: Int, key: String) {
        if let smooth = smoothBacklogView { if dy != 0 { smooth.scrollBy(fraction: CGFloat(dy) * 0.25) }; return }
        guard backlogView == nil, let player else { return }
        if player.press(key: key) { return }
        let targets = player.focusTargets().map { stageLayer.convert($0, to: view.layer) }
        guard !targets.isEmpty else { return }
        let centres = targets.map { CGPoint(x: $0.midX, y: $0.midY) }
        var next: CGPoint?
        if stickPointer.isShown {
            let from = stickPointer.location
            var best = CGFloat.infinity
            for p in centres {
                let along = (p.x - from.x) * CGFloat(dx) + (p.y - from.y) * CGFloat(dy)
                let across = dx != 0 ? abs(p.y - from.y) : abs(p.x - from.x)
                guard along > 4 else { continue }
                if along + across * 2.5 < best { best = along + across * 2.5; next = p }
            }
        } else {
            next = centres.sorted { abs($0.y - $1.y) > 8 ? $0.y < $1.y : $0.x < $1.x }.first
        }
        guard let next else { return }
        stickPointer.place(at: next, in: view.bounds)
        player.hover(at: stageLayer.convert(next, from: view.layer))
    }

    #if DEBUG
    private enum DebugInput {
        case key(UIKeyboardHIDUsage), pad(GamePadReader.Button)

        init?(_ name: String) {
            let keys: [String: UIKeyboardHIDUsage] = [
                "key-up": .keyboardUpArrow, "key-down": .keyboardDownArrow, "key-left": .keyboardLeftArrow,
                "key-right": .keyboardRightArrow, "key-enter": .keyboardReturnOrEnter, "key-escape": .keyboardEscape,
                "key-ctrl": .keyboardLeftControl, "key-pageup": .keyboardPageUp,
            ]
            let pads: [String: GamePadReader.Button] = [
                "pad-up": .up, "pad-down": .down, "pad-left": .left, "pad-right": .right, "pad-a": .a, "pad-b": .b,
                "pad-x": .x, "pad-y": .y, "pad-lb": .lb, "pad-rb": .rb, "pad-menu": .menu, "pad-options": .options,
            ]
            if let key = keys[name] { self = .key(key) } else if let pad = pads[name] { self = .pad(pad) } else { return nil }
        }
    }

    private func debugInput(_ input: DebugInput) {
        switch input {
        case .key(let key):
            keyDown(key)
            if key == .keyboardLeftControl {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.holdSkip(false) }
            }
        case .pad(let button):
            if button == .options {
                presentLeaveQuestion()
                return
            }
            padButton(button, down: true)
            if button == .rb {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.padButton(.rb, down: false) }
            }
        }
    }
    #endif

    // MARK: Controller

    private var padReader = GamePadReader()
    private var lastPad: CFTimeInterval?
    private let stickPointer = StickPointer()
    private weak var leaveAlert: UIAlertController?

    /// The pad as the PC's mouse and keys: the left stick moves a pointer (rolling buttons
    /// over), the d-pad jumps it between buttons, A clicks (or reads on), B is the right
    /// click, Y and LB the backlog, RB or RT held skips, X toggles auto, Menu the right
    /// click's menu, Options asks to leave (there A leaves, B stays).
    private func pad(_ pad: GCExtendedGamepad) {
        let now = CACurrentMediaTime()
        let dt = min(0.05, now - (lastPad ?? now))
        lastPad = now
        if let alert = leaveAlert, presentedViewController === alert {
            for (button, down) in padReader.read(pad) where down {
                if button == .a { alert.dismiss(animated: true) { [weak self] in self?.leave() } }
                if button == .b { alert.dismiss(animated: true) }
            }
            return
        }
        guard presentedViewController == nil, let player else {
            padReader.absorb(pad)
            return
        }
        if backlogView == nil, stickPointer.move(x: pad.leftThumbstick.xAxis.value, y: pad.leftThumbstick.yAxis.value,
                                                 dt: dt, in: view.bounds) {
            player.hover(at: stageLayer.convert(stickPointer.location, from: view.layer))
        }
        for (button, down) in padReader.read(pad, stick: false) {
            padButton(button, down: down)
        }
    }

    private func padButton(_ button: GamePadReader.Button, down: Bool) {
        guard let player else { return }
        if button == .rb { holdSkip(down) }
        guard down else { return }
        switch button {
        case .up: arrow(dx: 0, dy: -1, key: "38")
        case .down: arrow(dx: 0, dy: 1, key: "40")
        case .left: arrow(dx: -1, dy: 0, key: "37")
        case .right: arrow(dx: 1, dy: 0, key: "39")
        case .a: decide()
        case .b, .menu: back()
        case .x: if backlogView == nil { player.setAutoMode(!player.autoMode) }
        case .y, .lb: if backlogView != nil { closeBacklog() } else { presentBacklog() }
        case .options: presentLeaveQuestion()
        case .rb: break
        }
    }
    #endif

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        #if os(iOS)
        // Keys from a hardware keyboard come here, not to UIKit (Escape would close the cover).
        becomeFirstResponder()
        #endif
        #if os(iOS)
        requestOrientations(.landscape)
        #endif
    }

    #if os(iOS)
    private func requestOrientations(_ mask: UIInterfaceOrientationMask) {
        OrientationLock.set(mask, in: view.window?.windowScene)
    }
    #endif

    private var lastStageSize: CGSize = .zero
    private var lastViewSize: CGSize = .zero
    private var lastDisplayScaling: DisplayScaling = DisplayScaling.current

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateStageLayout()
    }

    private func updateStageLayout() {
        guard let player else { return }
        let size = view.bounds.size
        let stageW = player.stage.width
        let stageH = player.stage.height
        guard size.width > 0, size.height > 0, stageW > 0, stageH > 0 else { return }
        lastStageSize = CGSize(width: stageW, height: stageH)
        lastViewSize = size
        renderer?.upscaler = ArtemisUpscaler.current
        renderer?.sharpness = ArtemisUpscaler.currentSharpness
        let scaling = DisplayScaling.current
        let scale = DisplayScaling.scale(contentSize: CGSize(width: stageW, height: stageH), in: size, mode: scaling)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageLayer.anchorPoint = .zero
        stageLayer.setAffineTransform(.identity)
        stageLayer.bounds = CGRect(x: 0, y: 0, width: stageW, height: stageH)
        metalLayer.frame = stageLayer.bounds
        stageLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        stageLayer.position = CGPoint(x: (size.width - stageW * scale) / 2,
                                      y: (size.height - stageH * scale) / 2)
        videoLayer?.frame = view.bounds
        videoLayer?.videoGravity = scaling.isFill ? .resizeAspectFill : .resizeAspect
        softwareVideoLayer?.frame = view.bounds
        softwareVideoLayer?.contentsGravity = scaling.isFill ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
        #if os(iOS)
        let backlog = backlogLayout(for: player)
        smoothBacklogView?.frame = view.bounds
        smoothBacklogView?.updateLayout(
            stageFrame: backlog.frame,
            stageScale: backlog.scale,
            displayScale: view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
        )
        #endif
        // Draw at the screen's pixels: textures and text at the new size.
        let pixels = scale * (view.window?.screen.scale ?? 2)
        let width = Int((stageW * pixels).rounded()), height = Int((stageH * pixels).rounded())
        guard width > 0, height > 0 else { return }
        if metalLayer.drawableSize != CGSize(width: width, height: height) || stageTexture == nil {
            metalLayer.drawableSize = CGSize(width: width, height: height)
            stageTexture = renderer?.makeTarget(width: width, height: height)
            oldTexture = renderer?.makeTarget(width: width, height: height)
            needsStage = true
            lastTextState = ""
            lastBuiltMsgRevision = -1
        }
        lastFitUIKey = ""
        syncFitUI(player)
    }

    #if os(iOS)
    private static func gameDisplayTitle(in folder: URL) -> String {
        let meta = folder.appendingPathComponent("game.json")
        if let data = try? Data(contentsOf: meta),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let name = obj["name"] as? String, !name.isEmpty {
            return name
        }
        let slug = folder.lastPathComponent
        if let dash = slug.firstIndex(of: "-"), slug[..<dash].allSatisfy(\.isNumber) {
            return slug[slug.index(after: dash)...].replacingOccurrences(of: "-", with: " ").capitalized
        }
        return slug
    }
    #endif

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        displayLink?.invalidate()
        displayLink = nil
        audio.stopAll()
    }

    // MARK: Frames

    @objc private func frame() {
        guard let player else { return }
        let tFrame0 = CACurrentMediaTime()
        let currentStage = CGSize(width: player.stage.width, height: player.stage.height)
        let currentScaling = DisplayScaling.current
        if currentStage != lastStageSize || view.bounds.size != lastViewSize || currentScaling != lastDisplayScaling {
            lastDisplayScaling = currentScaling
            updateStageLayout()
        }
        // onFirstFrame lifted in draw() after the first real Metal frame commits.
        player.advanceThroughVoice = DisplayScaling.advanceThroughVoice
        player.autoWaitForVoice = DisplayScaling.autoWaitForVoice
        player.autoNoVoiceDelayMs = DisplayScaling.autoNoVoiceDelay * 1000.0
        let elapsed = (CACurrentMediaTime() - startTime) * 1000
        let tUpd0 = CACurrentMediaTime()
        player.update(time: elapsed)
        perfUpdMs = (CACurrentMediaTime() - tUpd0) * 1000
        if player.pendingAutoLoadFile != nil {
            _ = player.tryAutoLoadPendingSave(now: elapsed)
            if player.pendingAutoLoadFile != nil { return }
        }
        audio.tick()
        if player.interpreter.state == .finished {
            leave()
            return
        }
        if let failure = player.failure, presentedViewController == nil, !reportedFailure {
            reportedFailure = true
            let alert = UIAlertController(title: "The game stopped", message: failure, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Leave", style: .destructive) { [weak self] _ in self?.leave() })
            present(alert, animated: true)
        }
        if player.stage.presentationCount != lastPresentation {
            lastPresentation = player.stage.presentationCount
            if let last = player.stage.lastTransition, last.duration > 0, !player.skipMode {
                // Keep the outgoing frame to dissolve: plainly, or through a rule image.
                let rule = last.type == "2" ? last.rule.flatMap { player.stage.image($0) } : nil
                transition = (CACurrentMediaTime(), max(0.01, last.duration / 1000), rule, last.vague)
                if let renderer, let stageTexture, let oldTexture, let buffer = renderer.queue.makeCommandBuffer() {
                    renderer.copy(stageTexture, to: oldTexture, commandBuffer: buffer)
                    buffer.commit()
                }
            }
            needsStage = true
        } else if player.stage.tweenRevision != lastTweenRevision || player.stage.videoRevision != lastVideoRevision
                    || player.stage.shadersActive {
            // Tweens, video layers and animated shaders change the visible screen, including
            // layers no flip has shown yet.
            needsStage = true
        }
        lastTweenRevision = player.stage.tweenRevision
        lastVideoRevision = player.stage.videoRevision
        let tBg0 = CACurrentMediaTime()
        #if os(iOS)
        syncSmoothBacklog(player)
        #endif
        let tFit0 = CACurrentMediaTime()
        perfBgMs = (tFit0 - tBg0) * 1000
        let tweenBeforeFit = player.stage.tweenRevision
        syncFitUI(player)
        if player.stage.tweenRevision != tweenBeforeFit { needsStage = true }
        let tTb0 = CACurrentMediaTime()
        perfFitMs = (tTb0 - tFit0) * 1000
        if player.updateToolbarBackdrop(mode: DisplayScaling.toolbarContrastMode(for: appID).intValue) {
            needsStage = true
        }
        perfTbMs = (CACurrentMediaTime() - tTb0) * 1000
        stepSoftwareVideo()
        draw(player, frameStart: tFrame0)
    }

    private var lastFitUIKey = ""

    private func syncFitUI(_ player: ArtemisPlayer) {
        let mode = DisplayScaling.current
        guard mode == .fillFitUI, view.bounds.width > 0, view.bounds.height > 0 else {
            if lastFitUIKey != "off" {
                lastFitUIKey = "off"
                player.updateFitUITransforms(enabled: false, visibleRect: .zero)
                needsStage = true
            }
            return
        }
        #if os(iOS)
        let suppressMenu = (smoothBacklogView != nil) || waitingForJumpDialog
        #else
        let suppressMenu = false
        #endif
        let menuBGMode = DisplayScaling.menuBackgroundMode
        let visible = stageLayer.convert(view.bounds, from: view.layer)
        let mwOffset = DisplayScaling.resolvedMessageWindowOffset(
            stageSize: CGSize(width: player.stage.width, height: player.stage.height),
            visibleRect: visible
        )
        let textScale = DisplayScaling.resolvedMessageTextScale(
            stageSize: CGSize(width: player.stage.width, height: player.stage.height),
            visibleRect: visible
        )
        let textKey = Int((textScale * 1000).rounded())
        let spriteMode = DisplayScaling.spriteScaleMode
        let spriteCustom = DisplayScaling.spriteCustomScale
        let spriteKey = "\(spriteMode.rawValue)|\(Int((spriteCustom * 1000).rounded()))"
        let mwExtend = DisplayScaling.messageWindowExtendToBottom
        let mwKey = Int((mwOffset * 1000).rounded())
        let key = "\(player.stage.structureRevision)|\(suppressMenu)|\(menuBGMode.rawValue)|\(mwKey)|\(mwExtend)|\(textKey)|\(spriteKey)|\(Int(visible.minX.rounded()))x\(Int(visible.minY.rounded()))x\(Int(visible.width.rounded()))x\(Int(visible.height.rounded()))"
        guard key != lastFitUIKey else { return }
        lastFitUIKey = key
        player.updateTextScale(textScale)
        player.updateFitUITransforms(enabled: true, visibleRect: visible,
                                     suppressMenuLayer: suppressMenu,
                                     menuBackgroundMode: menuBGMode.intValue,
                                     messageWindowOffset: mwOffset,
                                     extendMessageWindowToBottom: mwExtend,
                                     spriteScaleMode: spriteMode.intValue,
                                     spriteCustomScale: spriteCustom)
    }

    // MARK: Drawing

    /// Renders the frame when something on screen changed: the stage (when it did) into its
    /// texture, then on the drawable the stage, a transition's outgoing frame, and the text.
    private var cachedMetalTexts: [ArtemisMetalRenderer.Text] = []
    private var cachedOverlayIDs: Set<String> = []
    private var lastBuiltMsgRevision = -1
    private var lastBuiltStructureRevision = -1
    private var lastBuiltTextPixelScale = 0.0
    private var lastBuiltMsgVisible = true
    private var lastBuiltWasRevealing = false

    private func draw(_ player: ArtemisPlayer, frameStart: CFTimeInterval = CACurrentMediaTime()) {
        guard let renderer, let stageTexture, let oldTexture else { return }
        let tDraw0 = CACurrentMediaTime()
        let pixels = Double(stageTexture.width) / player.stage.width
        let revealing = player.messages.isRevealing
        let msgRev = player.messages.revision
        let structRev = player.stage.structureRevision
        let textVisible = player.messageTextVisible

        let shouldRebuildText = needsStage
            || transition != nil
            || msgRev != lastBuiltMsgRevision
            || structRev != lastBuiltStructureRevision
            || revealing
            || lastBuiltWasRevealing
            || textVisible != lastBuiltMsgVisible
            || abs(pixels - lastBuiltTextPixelScale) > 0.001

        let texts: [ArtemisMetalRenderer.Text]
        let overlayIDs: Set<String>
        let textState: String
        if shouldRebuildText {
            lastBuiltMsgRevision = msgRev
            lastBuiltStructureRevision = structRev
            lastBuiltTextPixelScale = pixels
            lastBuiltMsgVisible = textVisible
            lastBuiltWasRevealing = revealing

            texts = player.metalTexts(scale: pixels)
            let stageSize = CGSize(width: player.stage.width, height: player.stage.height)
            var nextOverlay: Set<String> = []
            for t in texts where t.layered && !nextOverlay.contains(t.id) {
                let bounds = CGRect(origin: t.origin, size: t.size ?? stageSize)
                if player.stage.canOverlayMessageLayer(t.id, textBounds: bounds) {
                    nextOverlay.insert(t.id)
                }
            }
            overlayIDs = nextOverlay
            cachedMetalTexts = texts
            cachedOverlayIDs = overlayIDs

            textState = texts.map { "\($0.id):\(ObjectIdentifier($0.image).hashValue):\($0.reveal?.count ?? -1):\($0.reveal?.last.map { "\($0)" } ?? "")" }
                .joined(separator: "|") + "|\(textVisible)"
            let layeredState = texts.filter { $0.layered && !overlayIDs.contains($0.id) }
                .map { "\($0.id):\(ObjectIdentifier($0.image).hashValue):\($0.reveal?.last.map { "\($0)" } ?? "")" }
                .joined()
            if layeredState != lastLayeredState {
                lastLayeredState = layeredState
                needsStage = true
            }
        } else {
            texts = cachedMetalTexts
            overlayIDs = cachedOverlayIDs
            textState = lastTextState
        }
        var progress: Double?
        if let transition {
            let value = (CACurrentMediaTime() - transition.start) / transition.duration
            var waitEnded = true
            if case .time = player.wait { waitEnded = false }
            // Done, cut short by a tap (the trans wait ended early), or skip mode.
            if value >= 1 || waitEnded || player.skipMode {
                self.transition = nil
            } else {
                progress = value
            }
        }
        let transitionEnded = transitionJustEnded(progress)
        guard needsStage || textState != lastTextState || progress != nil || transitionEnded else { return }
        lastTextState = textState
        guard let drawable = metalLayer.nextDrawable(), let buffer = renderer.queue.makeCommandBuffer() else { return }
        if player.traceWaits, needsStage {
            NSLog("Artemis: draw stage %dx%d into %dx%d, %d top layers, transition %@", Int(player.stage.width), Int(player.stage.height),
                  drawable.texture.width, drawable.texture.height, player.stage.root.children.count, progress.map { "\($0)" } ?? "none")
        }
        #if DEBUG
        if player.traceWaits, needsStage, let target = renderer.makeTarget(width: stageTexture.width, height: stageTexture.height, readable: true),
           let dump = renderer.queue.makeCommandBuffer() {
            // `-ShioriArtemisTrace YES`: the latest stage as rendered, in tmp/artemis-stage.png.
            renderer.render(stage: player.stage, texts: texts, textsVisible: false, into: target, commandBuffer: dump)
            dump.commit()
            dump.waitUntilCompleted()
            if let image = ArtemisMetalRenderer.image(from: target) {
                try? UIImage(cgImage: image).pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("artemis-stage.png"))
            }
        }
        #endif
        let didStage = needsStage
        var renderMs = 0.0
        if needsStage {
            needsStage = false
            let tR0 = CACurrentMediaTime()
            renderer.prefetch(player.stage.animeFrameImages)
            renderer.render(stage: player.stage, texts: texts, textsVisible: false, into: stageTexture,
                            commandBuffer: buffer, skipLayeredTextIDs: overlayIDs)
            renderMs = (CACurrentMediaTime() - tR0) * 1000
        }
        let tP0 = CACurrentMediaTime()
        renderer.presentStage(stageTexture, into: drawable.texture, commandBuffer: buffer)
        if let progress, let transition {
            renderer.dissolve(old: oldTexture, over: drawable.texture, progress: progress, rule: transition.rule,
                              vague: transition.vague, commandBuffer: buffer)
        }
        let tT0 = CACurrentMediaTime()
        if player.messageTextVisible {
            renderer.renderTexts(texts, stageSize: CGSize(width: player.stage.width, height: player.stage.height),
                                 stage: player.stage, overlayLayeredIDs: overlayIDs,
                                 into: drawable.texture, commandBuffer: buffer)
        }
        let nowWall = CACurrentMediaTime()
        let presMs = (tT0 - tP0) * 1000
        let tdrawMs = (nowWall - tT0) * 1000
        let totalMs = (nowWall - frameStart) * 1000
        let txtBuildMs = (tP0 - tDraw0) * 1000 - renderMs
        let gapMs = lastPerfFrameAt > 0 ? (frameStart - lastPerfFrameAt) * 1000 : 16.6
        lastPerfFrameAt = frameStart
        perfFrames += 1
        if (perfFrames == 60 || totalMs > 16.0 || gapMs > 28.0), (nowWall - lastPerfLogAt) >= 1.5 {
            lastPerfLogAt = nowWall
            player.log(String(format: "[Perf] tot=%.1fms gap=%.1fms upd=%.1f bg=%.1f fit=%.1f tb=%.1f txt=%.1f rnd=%.1f pres=%.1f td=%.1f didSt=%@ rev=%@ ov=%d ups=%@",
                              totalMs, gapMs, perfUpdMs, perfBgMs, perfFitMs, perfTbMs, txtBuildMs, renderMs, presMs, tdrawMs,
                              didStage ? "Y" : "N", revealing ? "Y" : "N", overlayIDs.count, renderer.upscaler.rawValue))
        }
        let shouldLift = !firstFrameCommitted && onFirstFrame != nil
            && player.pendingAutoLoadFile == nil
            && view.bounds.width > 0 && view.bounds.height > 0
        if shouldLift {
            firstFrameCommitted = true
            buffer.addCompletedHandler { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let lift = self.onFirstFrame else { return }
                    self.onFirstFrame = nil
                    let wallMs = self.bootWallTime > 0 ? (CFAbsoluteTimeGetCurrent() - self.bootWallTime) * 1000 : 0
                    self.player?.log(String(format: "[ArtemisPerf] first Metal frame presented in %.0f ms", wallMs))
                    lift()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.audio.releaseDeferredVoices()
                    }
                }
            }
        }
        buffer.present(drawable)
        buffer.commit()
    }
    private var lastLayeredState = ""
    private var hadTransition = false

    /// One more frame once a transition ends, to clear its last step.
    private func transitionJustEnded(_ progress: Double?) -> Bool {
        defer { hadTransition = progress != nil }
        return hadTransition && progress == nil
    }

    // MARK: Input

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        #if os(iOS)
        if smoothBacklogView != nil { return }
        #endif
        if backlogView != nil { return }
        if let videoFinished {
            stopVideo()
            videoFinished()
            return
        }
        #if os(tvOS)
        let point = pointer?.location ?? recognizer.location(in: view)
        #else
        let point = recognizer.location(in: view)
        stickPointer.hide()
        #endif
        let stagePoint = stageLayer.convert(point, from: view.layer)
        if player?.traceWaits == true { NSLog("Artemis: tap at stage %.0f,%.0f", stagePoint.x, stagePoint.y) }
        player?.tap(at: stagePoint)
    }

    @objc private func askToLeave(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        presentLeaveQuestion()
    }

    private func presentLeaveQuestion() {
        guard presentedViewController == nil else { return }
        // Only the game's own saves are kept.
        let lost = "Progress since your last save is lost."
        let message = GCController.current?.extendedGamepad != nil ? lost + " Ⓐ Leave, Ⓑ Keep Playing." : lost
        let alert = UIAlertController(title: "Leave the game?", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Keep Playing", style: .cancel))
        alert.addAction(UIAlertAction(title: "Leave", style: .destructive) { [weak self] _ in self?.leave() })
        #if os(iOS)
        leaveAlert = alert
        #endif
        present(alert, animated: true)
    }

    private func stagePoint(_ recognizer: UIGestureRecognizer) -> CGPoint {
        stageLayer.convert(recognizer.location(in: view), from: view.layer)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        #if os(iOS)
        if let overlay = smoothBacklogView,
           recognizer !== scrollRecognizer,
           !backlogCloseRecognizers.contains(where: { $0 === recognizer }),
           touch.view?.isDescendant(of: overlay) == true {
            return false
        }
        #endif
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer is UIPanGestureRecognizer, recognizer !== scrollRecognizer, let player else { return true }
        return player.canDrag(at: stagePoint(recognizer))
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        let point = stagePoint(recognizer)
        switch recognizer.state {
        case .began:
            player?.touch(0, at: point)
            player?.drag(.began, at: point)
        case .changed:
            player?.touch(0, at: point)
            player?.drag(.moved, at: point)
        case .ended, .cancelled, .failed:
            player?.drag(.ended, at: point)
            player?.touch(0, at: nil)
        default: break
        }
    }

    // MARK: Controller notice

    private var controllerNotice: UIView?

    /// "No controller support" in a pill at the top, for a few seconds.
    private func showControllerNotice() {
        guard controllerNotice == nil else { return }
        let label = UILabel()
        label.text = "This game doesn't support controllers."
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .white
        label.textAlignment = .center
        let pill = UIVisualEffectView(effect: UIBlurEffect(style: Self.noticeBlur))
        pill.layer.cornerRadius = 18
        pill.clipsToBounds = true
        pill.contentView.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pill)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 18),
            label.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -18),
            label.topAnchor.constraint(equalTo: pill.contentView.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor, constant: -9),
            pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
        ])
        pill.alpha = 0
        controllerNotice = pill
        UIView.animate(withDuration: 0.25) { pill.alpha = 1 }
        UIView.animate(withDuration: 0.4, delay: 3, options: []) { pill.alpha = 0 } completion: { [weak self] _ in
            pill.removeFromSuperview()
            self?.controllerNotice = nil
        }
    }

    // MARK: Backlog

    private var backlogView: UIView?
    #if os(iOS)
    private var smoothBacklogView: ArtemisBacklogOverlayView?
    private var backlogCloseRecognizers: [UIGestureRecognizer] = []
    private var dismissedBacklogForDialog = false
    private var waitingForJumpDialog = false
    private var jumpRequestedAt: CFAbsoluteTime = 0
    private var lastBacklogDiag = ""
    private var lastBacklogProbeKey = ""
    private var perfFrames = 0
    private var lastPerfLogAt: CFTimeInterval = 0
    private var lastPerfFrameAt: CFTimeInterval = 0
    private var perfUpdMs = 0.0
    private var perfBgMs = 0.0
    private var perfFitMs = 0.0
    private var perfTbMs = 0.0

    private func backlogLayout(for player: ArtemisPlayer) -> (frame: CGRect, scale: CGFloat) {
        let stageSize = CGSize(width: max(1, player.stage.width), height: max(1, player.stage.height))
        let fitted = DisplayScaling.rect(contentSize: stageSize, in: view.bounds, mode: .fit)
        return (fitted, fitted.width / stageSize.width)
    }

    private func syncSmoothBacklog(_ player: ArtemisPlayer) {
        let dragPresent = player.stage.layer("500.0.drag") != nil
        let probeKey = "\(player.wait)|\(player.stage.structureRevision)|\(dragPresent)|\(waitingForJumpDialog)"
        if smoothBacklogView == nil && !waitingForJumpDialog && probeKey == lastBacklogProbeKey {
            return
        }
        lastBacklogProbeKey = probeKey
        if player.wait == .stop || dragPresent {
            let diag = player.smoothBacklogDiag
            if diag != lastBacklogDiag {
                lastBacklogDiag = diag
                player.log("[SmoothBacklog] " + diag)
            }
        } else if !lastBacklogDiag.isEmpty {
            lastBacklogDiag = ""
        }
        if player.isNativeBacklogOpen {
            if waitingForJumpDialog {
                let elapsedJump = CFAbsoluteTimeGetCurrent() - jumpRequestedAt
                let inDialog = player.interpreter.evalLuaString("local d1 = flg and flg.dlg and (type(flg.dlg) ~= 'table' or next(flg.dlg) ~= nil); local d2 = flg and flg.dlg2 and (type(flg.dlg2) ~= 'table' or next(flg.dlg2) ~= nil); return ((btn and btn.name == 'dlg') or d1 or d2) and '1' or '0'") == "1"
                if !inDialog && elapsedJump > 0.25 {
                    // User cancelled the jump dialog; reopen our smooth backlog instead of old chrome.
                    waitingForJumpDialog = false
                    dismissedBacklogForDialog = false
                }
            }
            if smoothBacklogView == nil, !dismissedBacklogForDialog, backlogView == nil, presentedViewController == nil,
               let snapshot = player.nativeBacklogSnapshot() {
                let stageCG = CGSize(width: max(1, player.stage.width), height: max(1, player.stage.height))
                let visRect = (DisplayScaling.current == .fillFitUI && view.bounds.width > 0 && view.bounds.height > 0)
                    ? stageLayer.convert(view.bounds, from: view.layer)
                    : CGRect(origin: .zero, size: stageCG)
                let userTextScale = DisplayScaling.resolvedMessageTextScale(stageSize: stageCG, visibleRect: visRect)
                let blogBase = max(1.0, snapshot.textFont.size)
                let tbBase = player.dialogueFontSize ?? blogBase
                let matchedScale = max(0.75, min(2.20, (tbBase / blogBase) * userTextScale))
                player.log(String(format: "[BacklogFont] tb=%.1f blog=%.1f userScale=%.2f effScale=%.2f", tbBase, blogBase, userTextScale, matchedScale))
                let overlay = ArtemisBacklogOverlayView(
                    snapshot: snapshot,
                    player: player,
                    textScale: matchedScale,
                    onClose: { [weak self] in self?.dismissSmoothBacklogAndCloseGame() },
                    onJump: { [weak self] index in
                        guard let self, !self.waitingForJumpDialog, let player = self.player else { return }
                        player.log("[BacklogJump] UI onJump idx=\(index) wait=\(player.wait)")
                        // Keep 500.z (original discrete backlog) hidden behind the jump confirmation dialog.
                        self.waitingForJumpDialog = true
                        self.jumpRequestedAt = CFAbsoluteTimeGetCurrent()
                        guard player.jumpToBacklogEntry(index: index) else {
                            self.waitingForJumpDialog = false
                            return
                        }
                        self.dismissedBacklogForDialog = true
                        self.removeSmoothBacklog(animated: false)
                        player.stage.present(transition: nil)
                        self.needsStage = true
                    }
                )
                player.setNativeBacklogChromeHidden(true, rootID: snapshot.rootID)
                needsStage = true
                overlay.frame = view.bounds
                overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                let backlog = backlogLayout(for: player)
                overlay.updateLayout(
                    stageFrame: backlog.frame,
                    stageScale: backlog.scale,
                    displayScale: view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
                )
                overlay.alpha = 0
                view.addSubview(overlay)
                smoothBacklogView = overlay
                overlay.scrollToBottom(animated: false)
                UIView.animate(withDuration: 0.14) { overlay.alpha = 1 }
            }
        } else {
            dismissedBacklogForDialog = false
            if waitingForJumpDialog {
                let elapsedJump = CFAbsoluteTimeGetCurrent() - jumpRequestedAt
                let inDialog = player.interpreter.evalLuaString("local d1 = flg and flg.dlg and (type(flg.dlg) ~= 'table' or next(flg.dlg) ~= nil); local d2 = flg and flg.dlg2 and (type(flg.dlg2) ~= 'table' or next(flg.dlg2) ~= nil); return ((btn and btn.name == 'dlg') or d1 or d2) and '1' or '0'") == "1"
                if !inDialog && elapsedJump > 0.25 {
                    waitingForJumpDialog = false
                }
            }
            if smoothBacklogView != nil {
                removeSmoothBacklog(animated: true)
            }
        }
    }

    private func dismissSmoothBacklogAndCloseGame() {
        dismissedBacklogForDialog = true
        removeSmoothBacklog(animated: true)
        player?.closeNativeBacklog()
    }

    private func removeSmoothBacklog(animated: Bool) {
        guard let overlay = smoothBacklogView else { return }
        smoothBacklogView = nil
        if animated {
            UIView.animate(withDuration: 0.14, animations: { overlay.alpha = 0 }) { _ in overlay.removeFromSuperview() }
        } else {
            overlay.removeFromSuperview()
        }
    }
    #endif

    /// Swipe down: the pages read so far, newest at the bottom. A tap closes it.
    @objc private func showBacklog(_ recognizer: UISwipeGestureRecognizer) {
        #if os(iOS)
        if smoothBacklogView != nil { return }
        #endif
        presentBacklog()
    }

    private func presentBacklog() {
        guard backlogView == nil, let player else { return }
        // The game's own backlog when it has one (bound to the wheel or arrow keys).
        if player.requestBacklog() { return }
        guard !player.backlog.isEmpty else { return }
        let container = UIView(frame: view.bounds)
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.backgroundColor = UIColor.black.withAlphaComponent(0.82)
        let text = UITextView(frame: container.bounds.insetBy(dx: max(24, view.safeAreaInsets.left), dy: 20))
        text.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        text.backgroundColor = .clear
        #if os(iOS)
        text.isEditable = false
        #endif
        text.isSelectable = false
        let body = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 18
        for page in player.backlog {
            if let speaker = page.speaker {
                body.append(NSAttributedString(string: speaker + "\n", attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold),
                    .foregroundColor: UIColor.systemTeal, .paragraphStyle: NSParagraphStyle.default,
                ]))
            }
            // A page's line breaks are layout, not paragraphs.
            let flowing = page.text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            body.append(NSAttributedString(string: flowing + "\n", attributes: [
                .font: UIFont.preferredFont(forTextStyle: .body),
                .foregroundColor: UIColor.white, .paragraphStyle: paragraph,
            ]))
        }
        text.attributedText = body
        container.addSubview(text)
        let close = UITapGestureRecognizer(target: self, action: #selector(closeBacklog))
        container.addGestureRecognizer(close)
        container.alpha = 0
        view.addSubview(container)
        backlogView = container
        text.layoutIfNeeded()
        text.scrollRangeToVisible(NSRange(location: max(0, body.length - 1), length: 1))
        UIView.animate(withDuration: 0.2) { container.alpha = 1 }
    }

    @objc private func closeBacklog() {
        guard let backlog = backlogView else { return }
        backlogView = nil
        UIView.animate(withDuration: 0.2, animations: { backlog.alpha = 0 }) { _ in backlog.removeFromSuperview() }
    }

    /// The trackpad's scroll recognizer, which isn't a drag (gestureRecognizerShouldBegin).
    private var scrollRecognizer: UIPanGestureRecognizer?
    #if os(iOS)
    private var scrolledBack = false
    private var lastScrollY: CGFloat = 0
    private var scrollAccumY: CGFloat = 0

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard smoothBacklogView == nil, backlogView == nil, recognizer.state == .began || recognizer.state == .changed else { return }
        stickPointer.hide()
        player?.hover(at: stagePoint(recognizer))
    }

    /// Scrolling up while reading opens the backlog once per gesture; inside the game's
    /// backlog (or another wheel-aware UI), continuous scroll deltas step wheel keys 136/137.
    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        guard backlogView == nil, let player else { return }
        switch recognizer.state {
        case .began:
            scrolledBack = false
            lastScrollY = 0
            scrollAccumY = 0
        case .changed:
            let y = recognizer.translation(in: view).y
            let dy = y - lastScrollY
            lastScrollY = y
            scrollAccumY += dy
            if player.wait == .stop {
                let stepSize: CGFloat = 40
                let steps = Int(scrollAccumY / stepSize)
                if steps != 0 {
                    scrollAccumY -= CGFloat(steps) * stepSize
                    _ = player.wheel(steps: steps)
                }
            } else if !scrolledBack, scrollAccumY > 40 {
                scrolledBack = true
                presentBacklog()
            }
        default: break
        }
    }
    #endif

    @objc private func rightClick(_ recognizer: UITapGestureRecognizer) {
        #if os(iOS)
        if smoothBacklogView != nil { dismissSmoothBacklogAndCloseGame(); return }
        #endif
        if backlogView != nil { return }
        player?.rightClick()
    }

    @objc private func swipedBack(_ recognizer: UISwipeGestureRecognizer) {
        if backlogView != nil { return }
        guard let player else { return }
        // In a menu (waiting on buttons) back out like a right-click; while reading, hide.
        if player.wait == .stop { player.rightClick() } else { player.toggleHide() }
    }

    @objc private func swipedSkip(_ recognizer: UISwipeGestureRecognizer) {
        if backlogView != nil { return }
        guard let player else { return }
        player.setSkipMode(!player.skipMode)
    }

    @objc private func swipedAuto(_ recognizer: UISwipeGestureRecognizer) {
        if backlogView != nil { return }
        guard let player else { return }
        player.setAutoMode(!player.autoMode)
    }

    @objc private func heldForAuto(_ recognizer: UILongPressGestureRecognizer) {
        if backlogView != nil { return }
        guard recognizer.state == .began, let player else { return }
        player.setAutoMode(!player.autoMode)
    }

    func presentDialog(title: String, message: String, cancellable: Bool, textField: Bool,
                       answer: @escaping (Bool, String?) -> Void) {
        let alert = UIAlertController(title: title.isEmpty ? nil : title, message: message, preferredStyle: .alert)
        if textField { alert.addTextField() }
        if cancellable {
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer(false, nil) })
        }
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in
            answer(true, alert?.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    private func leave() {
        player?.saveGlobals()
        displayLink?.invalidate()
        displayLink = nil
        audio.stopAll()
        ControllerInput.unsupportedGame = nil
        ControllerInput.gameReceiver = nil
        #if os(iOS)
        requestOrientations(.all)
        #endif
        onExit()
    }

    // MARK: ArtemisMediaDelegate

    func soundTag(_ tag: ArtemisTag, data: (String) -> Data?) {
        audio.handle(tag, data: data)
    }

    func isSoundPlaying(_ id: String) -> Bool {
        audio.isPlaying(id)
    }

    func soundInfo(_ id: String?) -> (playing: Bool, gain: Double, pan: Double)? {
        audio.info(id)
    }

    var soundChannels: [String] { audio.effectIDs }

    func openURL(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        UIApplication.shared.open(url)
    }

    #if os(tvOS)
    private static let noticeBlur = UIBlurEffect.Style.dark
    /// Apple TV has neither haptics nor a pasteboard.
    func vibrate() {}
    func copyToClipboard(_ text: String) {}
    #else
    private static let noticeBlur = UIBlurEffect.Style.systemThinMaterialDark
    func vibrate() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
    }
    #endif

    func playVideo(_ source: ArtemisVideoSource, finished: @escaping () -> Void) -> Bool {
        switch source.fileExtension {
        case "mp4", "m4v", "mov":
            return playSystemVideo(source, finished: finished)
        default:
            return playSoftwareVideo(source, finished: finished)
        }
    }

    /// MPEG-4 and friends through AVPlayer. A movie that fails to load ends at once, so the
    /// game never waits on a picture that won't come.
    private func playSystemVideo(_ source: ArtemisVideoSource, finished: @escaping () -> Void) -> Bool {
        let url: URL
        switch source {
        case let .file(file):
            url = file
        case let .data(data, ext):
            url = FileManager.default.temporaryDirectory.appendingPathComponent("artemis-video.\(ext)")
            guard (try? data.write(to: url)) != nil else { return false }
        }
        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        let layer = AVPlayerLayer(player: avPlayer)
        layer.frame = view.bounds
        layer.videoGravity = DisplayScaling.current.isFill ? .resizeAspectFill : .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(layer)
        videoLayer = layer
        videoFinished = finished
        videoObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.endVideo() }
        }
        videoStatusObserver = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSLog("[Artemis] movie failed: %@", item.error?.localizedDescription ?? "unknown")
                    self?.endVideo()
                }
            }
        }
        let session = AVAudioSession.sharedInstance()
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
                     AVAudioSession.mediaServicesWereResetNotification, UIApplication.didBecomeActiveNotification] {
            videoAudioObservers.append(NotificationCenter.default.addObserver(forName: name, object: name == UIApplication.didBecomeActiveNotification ? nil : session, queue: .main) { [weak self] note in
                let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
                let reason = note.name.rawValue
                MainActor.assumeIsolated {
                    guard !began, let self, self.videoFinished != nil, let player = self.videoLayer?.player, player.rate == 0,
                          UIApplication.shared.applicationState == .active else { return }
                    NSLog("[Artemis] movie plays on after %@", reason)
                    try? AVAudioSession.sharedInstance().setActive(true)
                    player.play()
                }
            })
        }
        avPlayer.play()
        return true
    }

    /// MPEG-1 and Ogg Theora, decoded in software on the display clock, with the MP2
    /// soundtrack streamed to the audio engine.
    private func playSoftwareVideo(_ source: ArtemisVideoSource, finished: @escaping () -> Void) -> Bool {
        let video: ArtemisVideo?
        switch source {
        case let .file(url): video = ArtemisVideo(url: url)
        case let .data(data, ext): video = ArtemisVideo(data: data, fileExtension: ext)
        }
        guard let video else {
            NSLog("[Artemis] movie format not supported; skipped")
            return false
        }
        let layer = CALayer()
        layer.frame = view.bounds
        layer.contentsGravity = DisplayScaling.current.isFill ? .resizeAspectFill : .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(layer)
        softwareVideo = video
        softwareVideoLayer = layer
        softwareVideoStart = CACurrentMediaTime()
        videoFinished = finished
        if video.hasAudio { audio.startStream(sampleRate: video.audioSampleRate) }
        stepSoftwareVideo()
        return true
    }

    private func stepSoftwareVideo() {
        guard let video = softwareVideo, let layer = softwareVideoLayer else { return }
        let seconds = CACurrentMediaTime() - softwareVideoStart
        if video.update(time: seconds * 1000) { layer.contents = video.image }
        // Keep half a second of sound queued ahead of the picture.
        if video.hasAudio { audio.enqueue(video.audio(upTo: seconds + 0.5)) }
        if video.isFinished { endVideo() }
    }

    private func endVideo() {
        guard let finished = videoFinished else { return }
        stopVideo()
        finished()
    }

    private func stopVideo() {
        videoLayer?.player?.pause()
        videoLayer?.removeFromSuperlayer()
        videoLayer = nil
        videoFinished = nil
        if let videoObserver { NotificationCenter.default.removeObserver(videoObserver) }
        videoObserver = nil
        videoStatusObserver = nil
        for observer in videoAudioObservers { NotificationCenter.default.removeObserver(observer) }
        videoAudioObservers.removeAll()
        softwareVideoLayer?.removeFromSuperlayer()
        softwareVideoLayer = nil
        if softwareVideo?.hasAudio == true { audio.stopStream() }
        softwareVideo = nil
    }
}

/// SwiftUI wrapper for presenting a game full screen.
struct ArtemisGameView: UIViewControllerRepresentable {
    let gameFolder: URL
    var autoLoadSave: String? = nil
    var gameTitle: String? = nil
    var coverImage: UIImage? = nil
    var onFirstFrame: () -> Void = {}
    let onExit: () -> Void

    func makeUIViewController(context: Context) -> ArtemisGameViewController {
        ArtemisGameViewController(gameFolder: gameFolder, autoLoadSave: autoLoadSave, gameTitle: gameTitle, coverImage: coverImage, onFirstFrame: onFirstFrame, onExit: onExit)
    }

    func updateUIViewController(_ controller: ArtemisGameViewController, context: Context) {}
}

#if os(iOS)
/// Laptop mode's trackpad and controls, as the PC's mouse and the shared gestures.
extension ArtemisGameViewController: LaptopInput {
    func laptopPointer(at point: CGPoint) -> Bool {
        guard backlogView == nil else { return false }
        stickPointer.hide()
        player?.hover(at: stageLayer.convert(point, from: view.layer))
        return false
    }

    func laptopClick(at point: CGPoint) {
        if smoothBacklogView != nil { return }
        if backlogView != nil {
            closeBacklog()
            return
        }
        if let videoFinished {
            stopVideo()
            videoFinished()
            return
        }
        stickPointer.hide()
        player?.tap(at: stageLayer.convert(point, from: view.layer))
    }

    func laptopSecondaryClick(at point: CGPoint) {
        if smoothBacklogView != nil {
            dismissSmoothBacklogAndCloseGame()
            return
        }
        if backlogView != nil {
            closeBacklog()
            return
        }
        player?.rightClick()
    }

    func laptopScroll(_ steps: Int, at point: CGPoint) {
        if let smooth = smoothBacklogView {
            smooth.scrollBy(fraction: CGFloat(-steps) * 0.2)
            return
        }
        guard backlogView == nil, let player else { return }
        if player.wait == .stop { _ = player.wheel(steps: steps) }
        else if steps > 0 { presentBacklog() }
    }

    func laptopSkip() {
        guard smoothBacklogView == nil, backlogView == nil, let player else { return }
        player.setSkipMode(!player.skipMode)
    }

    func laptopAuto() {
        guard smoothBacklogView == nil, backlogView == nil, let player else { return }
        player.setAutoMode(!player.autoMode)
    }

    func laptopBacklog() {
        if smoothBacklogView != nil { dismissSmoothBacklogAndCloseGame() }
        else if backlogView != nil { closeBacklog() }
        else { presentBacklog() }
    }
    func laptopLeave() { presentLeaveQuestion() }
}
#endif

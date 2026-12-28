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
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    private static let flushInterval: Duration = .seconds(60)
    private static let deviceIDKey = "playtime.deviceID"

    private struct ActiveSession {
        let appID: UInt32
        let savesFolder: URL
        let name: String
        let engine: String?
        let steamAppID: UInt32?
        let vndbID: String?
        /// Uses `ProcessInfo.processInfo.systemUptime` (freezes while device sleeps).
        var segmentStartUptime: TimeInterval?
    }

    private static var isAppCurrentlyActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    init() {
        let center = NotificationCenter.default
        var pauseNames: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ]
        #if os(iOS)
        pauseNames.append(UIApplication.protectedDataWillBecomeUnavailableNotification)
        #endif
        for name in pauseNames {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseAndFlush() }
            })
        }
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeIfActive() }
        })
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
        let activeNow = isAppActive && Self.isAppCurrentlyActive
        if let current = active {
            if current.appID == appID {
                if activeNow, current.segmentStartUptime == nil { resume(activeGameID: appID) }
                return
            }
            end(appID: current.appID)
        }
        let saves = gameFolder.appendingPathComponent("saves", isDirectory: true)
        active = ActiveSession(
            appID: appID,
            savesFolder: saves,
            name: name,
            engine: engine,
            steamAppID: steamAppID,
            vndbID: vndbID,
            segmentStartUptime: activeNow ? ProcessInfo.processInfo.systemUptime : nil
        )
        if activeNow { startPeriodicFlush() }
    }

    func resume(activeGameID: UInt32?) {
        guard Self.isAppCurrentlyActive,
              var session = active, activeGameID == session.appID, !Self.isScreenshotLibrary else { return }
        if session.segmentStartUptime == nil {
            session.segmentStartUptime = ProcessInfo.processInfo.systemUptime
            active = session
            startPeriodicFlush()
        }
    }

    private func resumeIfActive() {
        guard let session = active else { return }
        resume(activeGameID: session.appID)
    }

    func pauseAndFlush() {
        flushTask?.cancel()
        flushTask = nil
        guard active?.segmentStartUptime != nil else { return }
        flush(clearSegment: true, forceWrite: true)
    }

    func end(appID: UInt32) {
        guard let session = active, session.appID == appID else { return }
        flushTask?.cancel()
        flushTask = nil
        flush(clearSegment: true, forceWrite: true)
        active = nil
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
        if var session = active, session.appID == appID, session.segmentStartUptime != nil {
            session.segmentStartUptime = ProcessInfo.processInfo.systemUptime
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

    private func startPeriodicFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.flushInterval)
                guard !Task.isCancelled else { break }
                self?.flush(clearSegment: false, forceWrite: false)
            }
        }
    }

    private func flush(clearSegment: Bool, forceWrite: Bool) {
        guard var session = active, !Self.isScreenshotLibrary else { return }
        let now = Date.now
        let shouldClear = clearSegment || !Self.isAppCurrentlyActive
        var added = 0.0
        if let start = session.segmentStartUptime {
            let uptimeNow = ProcessInfo.processInfo.systemUptime
            added = max(0, uptimeNow - start)
            session.segmentStartUptime = shouldClear ? nil : uptimeNow
            active = session
        }
        if shouldClear, !clearSegment {
            flushTask?.cancel()
            flushTask = nil
        }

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
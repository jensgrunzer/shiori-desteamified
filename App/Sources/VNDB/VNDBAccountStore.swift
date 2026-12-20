// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "com.owencramer.vnhub", category: "vndb")

/// Single source of truth for local disk games, cached VNDB metadata, and optional
/// VNDB account/list integration. Token syncs via iCloud Keychain (`SyncedKeychain`).
@MainActor @Observable
final class VNDBAccountStore {
    private static let tokenAccount = "vndbToken"
    private static let nextIDDefaultsKey = "vndbNextLocalID"
    private static var stateURL: URL { URL.shioriSupport.appendingPathComponent("vndb-library.json") }

    private(set) var state: VNDBStoreState
    private(set) var auth: VNDBAuthInfo?
    private(set) var isAuthenticating = false
    private(set) var isSyncingList = false
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?

    @ObservationIgnored private let client = VNDBClient()
    @ObservationIgnored var onLibraryChanged: ([LibraryGame]) -> Void = { _ in }

    var hasToken: Bool { Self.readToken() != nil }

    var blurNSFW: Bool {
        get { state.blurNSFW }
        set {
            state.blurNSFW = newValue
            save()
            pushLibrary()
        }
    }

    init() {
        if let data = try? Data(contentsOf: Self.stateURL),
           let loaded = try? JSONDecoder().decode(VNDBStoreState.self, from: data) {
            state = loaded
        } else {
            state = VNDBStoreState()
        }
        let token = Self.readToken()
        Task {
            await client.setToken(token)
            if token != nil { await validateToken(silent: true) }
        }
    }

    // MARK: - Library projection & disk repair

    var libraryGames: [LibraryGame] {
        state.localGames.map { entry in
            let vn = vndbEntry(for: entry.appID)
            return LibraryGame(
                appID: entry.appID,
                name: vn?.englishTitle ?? entry.name,
                isVisualNovel: true,
                capsule: vn?.coverURL(blurNSFW: state.blurNSFW),
                capsuleLarge: vn?.coverURL(blurNSFW: state.blurNSFW),
                hero: vn?.heroURL(blurNSFW: state.blurNSFW),
                logo: nil,
                header: vn?.heroURL(blurNSFW: state.blurNSFW),
                estimatedSize: entry.sizeBytes,
                developer: vn?.developerName,
                publisher: nil,
                franchise: nil,
                releaseDate: VNDBText.parseDate(vn?.released)
            )
        }
    }

    func pushLibrary() { onLibraryChanged(libraryGames) }

    func vndbID(for appID: UInt32) -> String? { state.vndbIDByAppID[String(appID)] }

    func vndbEntry(for appID: UInt32) -> VNDBVN? {
        guard let id = vndbID(for: appID) else { return nil }
        return state.cachedVNs[id]
    }

    func listEntry(for vnID: String) -> VNDBListEntry? { state.listEntries[vnID] }

    /// Ensures every local game folder in `Documents/Games/` has a unique LocalGameID
    /// (fixing any existing 3221225472 collisions) and is tracked in `state.localGames`.
    func repairAndSyncDiskFolders() {
        let fm = FileManager.default
        let root = GameLibrary.gamesDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }

        var seenIDs = Set<UInt32>()
        var nextFree = max(
            state.nextLocalID,
            UInt32(max(0, UserDefaults.standard.integer(forKey: Self.nextIDDefaultsKey))),
            LocalGameID.firstUnlinkedID
        )

        var diskRecords: [(folder: URL, record: GameRecord)] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let jsonURL = folder.appendingPathComponent("game.json")
            guard let data = try? Data(contentsOf: jsonURL),
                  let record = try? GameLibrary.decodeRecord(data),
                  LocalGameID.isLocal(record.appID) else { continue }
            diskRecords.append((folder, record))
            nextFree = max(nextFree, record.appID &+ 1)
        }

        var changed = false
        for (folder, var record) in diskRecords {
            if seenIDs.contains(record.appID) {
                let newID = nextFree
                nextFree = newID &+ 1
                let newFolderName = "\(newID)-\(GameLibrary.slug(record.name))"
                let newFolder = root.appendingPathComponent(newFolderName, isDirectory: true)
                record.appID = newID
                if let encoded = try? GameLibrary.encodeRecord(record) {
                    try? encoded.write(to: folder.appendingPathComponent("game.json"), options: .atomic)
                }
                if folder != newFolder, !fm.fileExists(atPath: newFolder.path) {
                    try? fm.moveItem(at: folder, to: newFolder)
                }
                changed = true
            }
            seenIDs.insert(record.appID)

            if let idx = state.localGames.firstIndex(where: { $0.appID == record.appID }) {
                if state.localGames[idx].sizeBytes != record.sizeBytes {
                    state.localGames[idx].sizeBytes = record.sizeBytes
                    changed = true
                }
            } else {
                state.localGames.append(LocalGameEntry(
                    appID: record.appID,
                    name: record.name,
                    vndbID: state.vndbIDByAppID[String(record.appID)],
                    steamAppID: nil,
                    sizeBytes: record.sizeBytes,
                    addedAt: record.installedAt
                ))
                changed = true
            }
        }

        state.nextLocalID = max(state.nextLocalID, nextFree)
        UserDefaults.standard.set(Int(state.nextLocalID), forKey: Self.nextIDDefaultsKey)
        if changed {
            save()
            pushLibrary()
        }
    }

    func allocateLocalAppID() -> UInt32 {
        var highest = max(
            state.nextLocalID,
            UInt32(max(0, UserDefaults.standard.integer(forKey: Self.nextIDDefaultsKey))),
            (state.localGames.map(\.appID).max() ?? 0) &+ 1,
            LocalGameID.firstUnlinkedID
        )
        let root = GameLibrary.gamesDirectory
        if let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
            for name in names where !name.hasPrefix(".") {
                let jsonURL = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent("game.json")
                if let data = try? Data(contentsOf: jsonURL),
                   let record = try? GameLibrary.decodeRecord(data),
                   LocalGameID.isLocal(record.appID) {
                    highest = max(highest, record.appID &+ 1)
                }
            }
        }
        state.nextLocalID = highest &+ 1
        UserDefaults.standard.set(Int(state.nextLocalID), forKey: Self.nextIDDefaultsKey)
        save()
        return highest
    }

    func registerLocalGame(_ entry: LocalGameEntry) {
        if let idx = state.localGames.firstIndex(where: { $0.appID == entry.appID }) {
            state.localGames[idx] = entry
        } else {
            state.localGames.append(entry)
        }
        if let vnID = entry.vndbID {
            state.vndbIDByAppID[String(entry.appID)] = vnID
        }
        save()
        pushLibrary()
    }

    func removeLocalGame(appID: UInt32) {
        state.localGames.removeAll { $0.appID == appID }
        state.vndbIDByAppID[String(appID)] = nil
        save()
        pushLibrary()
    }

    func reloadFromDiskAndKeychain() {
        let token = Self.readToken()
        Task {
            await client.setToken(token)
            if token == nil {
                auth = nil
            } else if auth == nil {
                await validateToken(silent: true)
            }
        }
    }

    // MARK: - Metadata lookup & linking (no auth required)

    func searchVN(query: String) async throws -> [VNDBVN] {
        try await client.searchVN(query: query)
    }

    func link(appID: UInt32, to vn: VNDBVN, games: GameLibrary? = nil) async {
        state.vndbIDByAppID[String(appID)] = vn.id
        state.cachedVNs[vn.id] = vn
        if let idx = state.localGames.firstIndex(where: { $0.appID == appID }) {
            state.localGames[idx].vndbID = vn.id
            state.localGames[idx].name = vn.englishTitle
        }
        if LocalGameID.isLocal(appID) {
            Self.renameLocalFolder(appID: appID, newName: vn.englishTitle, games: games)
        }
        save()
        pushLibrary()
        if let steamID = try? await client.findSteamAppID(forVN: vn.id),
           let idx = state.localGames.firstIndex(where: { $0.appID == appID }) {
            state.localGames[idx].steamAppID = steamID
            save()
        }
    }

    private static func renameLocalFolder(appID: UInt32, newName: String, games: GameLibrary?) {
        let fm = FileManager.default
        let root = GameLibrary.gamesDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: root.path),
              let currentName = names.first(where: { $0.hasPrefix("\(appID)-") }) else { return }
        let oldFolder = root.appendingPathComponent(currentName, isDirectory: true)
        let newFolder = root.appendingPathComponent("\(appID)-\(GameLibrary.slug(newName))", isDirectory: true)
        let jsonURL = oldFolder.appendingPathComponent("game.json")
        var updatedRecord: GameRecord?
        if let data = try? Data(contentsOf: jsonURL),
           var record = try? GameLibrary.decodeRecord(data) {
            record.name = newName
            if let encoded = try? GameLibrary.encodeRecord(record) {
                try? encoded.write(to: jsonURL, options: .atomic)
            }
            updatedRecord = record
        }
        if oldFolder != newFolder, !fm.fileExists(atPath: newFolder.path) {
            try? fm.moveItem(at: oldFolder, to: newFolder)
        }
        if let updatedRecord {
            games?.registerLocalInstall(updatedRecord)
        }
    }

    func unlink(appID: UInt32) {
        state.vndbIDByAppID[String(appID)] = nil
        if let idx = state.localGames.firstIndex(where: { $0.appID == appID }) {
            state.localGames[idx].vndbID = nil
        }
        save()
        pushLibrary()
    }

    func refreshMetadata(for appID: UInt32) async {
        guard let vnID = vndbID(for: appID) else { return }
        do {
            if let vn = try await client.fetchVN(id: vnID) {
                state.cachedVNs[vnID] = vn
                save()
                pushLibrary()
            }
        } catch {
            log.notice("VNDB refresh failed for \(vnID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Token & list sync

    func signIn(token rawToken: String) async {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            lastError = "Paste a personal access token from vndb.org/u/tokens."
            return
        }
        isAuthenticating = true
        lastError = nil
        defer { isAuthenticating = false }
        await client.setToken(token)
        do {
            let info = try await client.authInfo()
            Self.writeToken(token)
            auth = info
            if info.canReadList { await syncList() }
        } catch {
            await client.setToken(nil)
            lastError = error.localizedDescription
        }
    }

    func validateToken(silent: Bool) async {
        guard let token = Self.readToken() else {
            auth = nil
            return
        }
        await client.setToken(token)
        do {
            auth = try await client.authInfo()
        } catch {
            if !silent { lastError = error.localizedDescription }
            if case VNDBError.httpStatus(401, _) = error {
                Self.writeToken(nil)
                await client.setToken(nil)
                auth = nil
            }
        }
    }

    func signOut() {
        Self.writeToken(nil)
        auth = nil
        state.listEntries = [:]
        state.labels = []
        lastError = nil
        save()
        Task { await client.setToken(nil) }
    }

    func syncList() async {
        guard let userID = auth?.id, !isSyncingList else { return }
        isSyncingList = true
        lastError = nil
        defer { isSyncingList = false }
        do {
            async let labelsTask = client.fetchLabels(userID: userID)
            async let entriesTask = client.fetchListEntries(userID: userID)
            let (labels, entries) = try await (labelsTask, entriesTask)
            state.labels = labels
            state.listEntries = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            lastSyncedAt = .now
            save()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateListEntry(
        vnID: String,
        statusLabelID: Int?,
        vote: Int?,
        clearVote: Bool = false,
        started: String? = nil,
        finished: String? = nil,
        notes: String? = nil
    ) async throws {
        var setIDs: [Int] = []
        var unsetIDs: [Int] = []
        if let statusLabelID {
            setIDs = [statusLabelID]
            unsetIDs = Array(VNDBLabel.standardStatusIDs.subtracting([statusLabelID]))
        }
        try await client.updateListEntry(
            vnID: vnID,
            labelsSet: setIDs,
            labelsUnset: unsetIDs,
            vote: vote,
            clearVote: clearVote,
            started: started,
            finished: finished,
            notes: notes
        )
        var entry = state.listEntries[vnID] ?? VNDBListEntry(id: vnID, labels: [])
        if let statusLabelID {
            let labelName = state.labels.first(where: { $0.id == statusLabelID })?.label
            entry.labels.removeAll { VNDBLabel.standardStatusIDs.contains($0.id) }
            entry.labels.append(VNDBListLabelRef(id: statusLabelID, label: labelName))
        }
        if clearVote { entry.vote = nil } else if let vote { entry.vote = vote }
        if let started { entry.started = started.isEmpty ? nil : started }
        if let finished { entry.finished = finished.isEmpty ? nil : finished }
        if let notes { entry.notes = notes.isEmpty ? nil : notes }
        state.listEntries[vnID] = entry
        save()
    }

    // MARK: - Persistence

    private func save() {
        try? FileManager.default.createDirectory(
            at: Self.stateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? JSONEncoder().encode(state).write(to: Self.stateURL, options: .atomic)
    }

    private static func readToken() -> String? {
        guard let data = SyncedKeychain.data(account: tokenAccount),
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }

    private static func writeToken(_ token: String?) {
        SyncedKeychain.set(token.map { Data($0.utf8) }, account: tokenAccount)
    }
}

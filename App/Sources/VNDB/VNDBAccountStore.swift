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

    // MARK: - Library projection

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

    func allocateLocalAppID() -> UInt32 {
        let id = max(state.nextLocalID, LocalGameID.firstUnlinkedID)
        state.nextLocalID = id &+ 1
        save()
        return id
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

    func link(appID: UInt32, to vn: VNDBVN) async {
        state.vndbIDByAppID[String(appID)] = vn.id
        state.cachedVNs[vn.id] = vn
        if let idx = state.localGames.firstIndex(where: { $0.appID == appID }) {
            state.localGames[idx].vndbID = vn.id
            state.localGames[idx].name = vn.englishTitle
        }
        save()
        pushLibrary()
        if let steamID = try? await client.findSteamAppID(forVN: vn.id),
           let idx = state.localGames.firstIndex(where: { $0.appID == appID }) {
            state.localGames[idx].steamAppID = steamID
            save()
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

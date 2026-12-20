#!/usr/bin/env python3
"""
Round-2 automated fixes for shiori-desteamified (zero manual edits required).

Fixes:
  1. Auto-repairs duplicate 3221225472 local IDs on disk at launch and prevents
     future collisions (LocalGameImporter @MainActor fix + UserDefaults/disk scan).
  2. Syncs folder names + game.json when linking a VNDB title.
  3. Fixes crushed Home empty-state text (HomeView.swift).
  4. Keeps the Add Game / VNDB linker sheet alive after importing the first game
     (ShowcaseShell.swift + HomePlaceholder.swift + LibraryGridPlaceholder.swift).
  5. Adds Hide Keyboard + Enter toolbar for Ren'Py / DDLC on iPad (RenPyRuntime.m).
  6. Displays Artemis startup errors on screen instead of only NSLog (ArtemisGameView.swift).

Usage:
    python3 apply_round2_fixes.py --dry-run
    python3 apply_round2_fixes.py
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path


LOCAL_GAME_IMPORTER_SWIFT = r"""// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

enum LocalGameImportError: LocalizedError {
    case unsupportedFile

    var errorDescription: String? {
        switch self {
        case .unsupportedFile: "Pick a game folder or a .zip archive."
        }
    }
}

/// Imports local game folders or .zip archives into Documents/Games/<localID>-<slug>/
/// using Shiori's layout (`base/`, `patch/game/`, `saves/`, `game.json`).
enum LocalGameImporter {
    typealias Progress = @Sendable (_ fraction: Double, _ detail: String) -> Void

    /// Lists folders dropped directly into `Documents/Games/` that lack a `game.json`.
    @MainActor
    static func unregisteredFolders() -> [URL] {
        let fm = FileManager.default
        let root = GameLibrary.gamesDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name in
            guard !name.hasPrefix(".") else { return nil }
            let url = root.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            guard !fm.fileExists(atPath: url.appendingPathComponent("game.json").path) else { return nil }
            return url
        }
    }

    /// Copies a picked folder or extracts a `.zip` archive into a managed Shiori game folder.
    @MainActor
    static func importPickedItem(
        from sourceURL: URL,
        appID: UInt32,
        displayName: String? = nil,
        progress: @escaping Progress
    ) async throws -> (record: GameRecord, entry: LocalGameEntry) {
        let rawName = sourceURL.deletingPathExtension().lastPathComponent
        let name = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? rawName
        let folderName = "\(appID)-\(GameLibrary.slug(name))"
        let gameFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)

        return try await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

            let fm = FileManager.default
            let isDir = (try sourceURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let isZip = !isDir && sourceURL.pathExtension.lowercased() == "zip"
            guard isDir || isZip else { throw LocalGameImportError.unsupportedFile }

            let baseFolder = gameFolder.appendingPathComponent("base", isDirectory: true)
            try prepareLayout(at: gameFolder)

            if isZip {
                progress(0.05, "Extracting \(sourceURL.lastPathComponent)…")
                _ = try ZipExtractor.extract(sourceURL, to: baseFolder) { written, total, file in
                    let fraction = total > 0 ? Double(written) / Double(total) : 0
                    progress(min(0.95, 0.05 + fraction * 0.9), (file as NSString).lastPathComponent)
                }
            } else {
                progress(0.1, "Copying game files…")
                try copyContents(of: sourceURL, into: baseFolder, fm: fm)
            }

            unwrapSingleTopFolder(in: baseFolder, fm: fm)
            progress(0.97, "Detecting engine…")
            let record = try writeRecord(appID: appID, name: name, gameFolder: gameFolder, baseFolder: baseFolder)
            let entry = LocalGameEntry(
                appID: appID, name: name, vndbID: nil, steamAppID: nil,
                sizeBytes: record.sizeBytes, addedAt: record.installedAt
            )
            progress(1.0, "Done")
            return (record, entry)
        }.value
    }

    /// Adopts a folder already placed in `Documents/Games/<Name>/`.
    @MainActor
    static func adoptDroppedFolder(
        _ droppedURL: URL,
        appID: UInt32
    ) async throws -> (record: GameRecord, entry: LocalGameEntry) {
        let name = droppedURL.lastPathComponent
        let folderName = "\(appID)-\(GameLibrary.slug(name))"
        let targetFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let baseFolder = targetFolder.appendingPathComponent("base", isDirectory: true)
            try prepareLayout(at: targetFolder)

            let existingBase = droppedURL.appendingPathComponent("base", isDirectory: true)
            var hasBase: ObjCBool = false
            if fm.fileExists(atPath: existingBase.path, isDirectory: &hasBase), hasBase.boolValue {
                try moveContents(of: existingBase, into: baseFolder, fm: fm)
                for sub in ["saves", "patch"] {
                    let oldSub = droppedURL.appendingPathComponent(sub, isDirectory: true)
                    if fm.fileExists(atPath: oldSub.path) {
                        try? moveContents(of: oldSub, into: targetFolder.appendingPathComponent(sub, isDirectory: true), fm: fm)
                    }
                }
            } else {
                try moveContents(of: droppedURL, into: baseFolder, fm: fm)
            }
            try? fm.removeItem(at: droppedURL)

            unwrapSingleTopFolder(in: baseFolder, fm: fm)
            let record = try writeRecord(appID: appID, name: name, gameFolder: targetFolder, baseFolder: baseFolder)
            let entry = LocalGameEntry(
                appID: appID, name: name, vndbID: nil, steamAppID: nil,
                sizeBytes: record.sizeBytes, addedAt: record.installedAt
            )
            return (record, entry)
        }.value
    }

    // MARK: - Helpers

    private static func prepareLayout(at folder: URL) throws {
        let fm = FileManager.default
        for sub in ["base", "patch/game", "saves"] {
            try fm.createDirectory(at: folder.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        var base = folder.appendingPathComponent("base", isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? base.setResourceValues(values)
    }

    private static func copyContents(of src: URL, into dst: URL, fm: FileManager) throws {
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: item, to: target)
        }
    }

    private static func moveContents(of src: URL, into dst: URL, fm: FileManager) throws {
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: item, to: target)
        }
    }

    /// Unwraps redundant single wrapper folders (e.g. `MyVN.zip` extracting to `base/MyVN/...`).
    private static func unwrapSingleTopFolder(in base: URL, fm: FileManager) {
        for _ in 0..<3 {
            guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
                  items.count == 1,
                  let only = items.first,
                  (try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  only.lastPathComponent.lowercased() != "game",
                  let children = try? fm.contentsOfDirectory(at: only, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
                  !children.isEmpty
            else { return }
            for child in children {
                try? fm.moveItem(at: child, to: base.appendingPathComponent(child.lastPathComponent))
            }
            try? fm.removeItem(at: only)
        }
    }

    private static func folderSize(of url: URL) -> UInt64 {
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: UInt64 = 0
        for case let file as URL in en {
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { continue }
            total += UInt64(vals.fileSize ?? 0)
        }
        return total
    }

    private static func writeRecord(appID: UInt32, name: String, gameFolder: URL, baseFolder: URL) throws -> GameRecord {
        let record = GameRecord(
            appID: appID,
            name: name,
            engine: EngineDetection.detect(gameRoot: baseFolder),
            depots: [],
            installedAt: .now,
            sizeBytes: folderSize(of: baseFolder),
            branch: nil
        )
        let data = try GameLibrary.encodeRecord(record)
        try data.write(to: gameFolder.appendingPathComponent("game.json"), options: .atomic)
        return record
    }
}
"""

VNDB_ACCOUNT_STORE_SWIFT = r"""// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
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
"""

HOME_PLACEHOLDER_SWIFT = r"""// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// What Home shows before there's anything to put on it.
struct HomePlaceholder: View {
    @Environment(SteamModel.self) private var steam
    @Environment(ShellModel.self) private var shell

    var body: some View {
        if steam.loadingLibrary {
            ProgressView("Loading Library")
        } else if let error = steam.libraryError {
            ContentUnavailableView {
                Label("Couldn't Load Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await steam.refreshLibrary() } }
            }
        } else {
            ContentUnavailableView {
                Label("No Games Yet", systemImage: "books.vertical")
            } description: {
                Text("Add a game folder or .zip from Files, or optionally sign in to Steam in Settings.")
            } actions: {
                Button("Add Game from Files", systemImage: "folder.badge.plus", action: shell.addGame)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
#endif
"""

LIBRARY_GRID_PLACEHOLDER_SWIFT = r"""// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// What the grid shows before it has games: loading, Steam error, or Add Game CTA.
struct LibraryGridPlaceholder: View {
    let section: LibrarySection
    @Environment(SteamModel.self) private var steam
    @Environment(ShellModel.self) private var shell

    var body: some View {
        Group {
            switch section {
            case .visualNovels:
                if steam.loadingLibrary {
                    ProgressView("Loading Library")
                } else if let error = steam.libraryError {
                    ContentUnavailableView {
                        Label("Couldn't Load Library", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await steam.refreshLibrary() } }
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Games Yet", systemImage: "books.vertical")
                    } description: {
                        Text("Add a game folder or .zip from Files.")
                    } actions: {
                        Button("Add Game from Files", systemImage: "folder.badge.plus", action: shell.addGame)
                            .buttonStyle(.borderedProminent)
                    }
                }
            case .installed:
                ContentUnavailableView("Nothing Installed", systemImage: "arrow.down.circle",
                                       description: Text("Add a game from Files or install an owned Steam game."))
            case .recentlyPlayed:
                ContentUnavailableView("Nothing Played Yet", systemImage: "clock",
                                       description: Text("Games you play or save in appear here."))
            case .engine:
                ContentUnavailableView("No Games", systemImage: "cpu")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
"""


def replace_exact(text: str, old: str, new: str, path: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f"[{path}] anchor '{label}' matched {count} times (expected 1).\n"
            f"--- anchor ---\n{old}\n--------------"
        )
    return text.replace(old, new, 1)


def apply_edits(root: Path, dry_run: bool) -> None:
    overwrites: dict[str, str] = {
        "App/Sources/VNDB/LocalGameImporter.swift": LOCAL_GAME_IMPORTER_SWIFT,
        "App/Sources/VNDB/VNDBAccountStore.swift": VNDB_ACCOUNT_STORE_SWIFT,
        "App/Sources/Library/HomePlaceholder.swift": HOME_PLACEHOLDER_SWIFT,
        "App/Sources/Library/LibraryGridPlaceholder.swift": LIBRARY_GRID_PLACEHOLDER_SWIFT,
    }

    edits: dict[str, list[tuple[str, str, str]]] = {
        "App/Sources/GameLibrary.swift": [
            (
                "add decodeRecord helper",
                "    nonisolated static func encodeRecord(_ record: GameRecord) throws -> Data {\n"
                "        try encoder.encode(record)\n"
                "    }",
                "    nonisolated static func encodeRecord(_ record: GameRecord) throws -> Data {\n"
                "        try encoder.encode(record)\n"
                "    }\n\n"
                "    nonisolated static func decodeRecord(_ data: Data) throws -> GameRecord {\n"
                "        try decoder.decode(GameRecord.self, from: data)\n"
                "    }",
            ),
        ],
        "App/Sources/ShioriApp.swift": [
            (
                "repair duplicate disk folders before GameLibrary scans",
                "        vndb.onLibraryChanged = { [weak steam] items in steam?.localLibrary = items }\n"
                "        steam.localLibrary = vndb.libraryGames",
                "        vndb.onLibraryChanged = { [weak steam] items in steam?.localLibrary = items }\n"
                "        vndb.repairAndSyncDiskFolders()\n"
                "        steam.localLibrary = vndb.libraryGames",
            ),
        ],
        "App/Sources/VNDB/VNDBViews.swift": [
            (
                "inject GameLibrary into VNDBSearchSheet",
                "struct VNDBSearchSheet: View {\n"
                "    let game: LibraryGame\n"
                "    @Environment(VNDBAccountStore.self) private var vndb",
                "struct VNDBSearchSheet: View {\n"
                "    let game: LibraryGame\n"
                "    @Environment(VNDBAccountStore.self) private var vndb\n"
                "    @Environment(GameLibrary.self) private var games",
            ),
            (
                "pass games to vndb.link",
                "                                await vndb.link(appID: game.appID, to: vn)",
                "                                await vndb.link(appID: game.appID, to: vn, games: games)",
            ),
        ],
        "App/Sources/Library/AddVisualNovelView.swift": [
            (
                "pass games to VNDBSearchSheet",
                "            .sheet(item: $linkAfterImport, onDismiss: { dismiss() }) { game in\n"
                "                VNDBSearchSheet(game: game)\n"
                "                    .environment(vndb)\n"
                "            }",
                "            .sheet(item: $linkAfterImport, onDismiss: { dismiss() }) { game in\n"
                "                VNDBSearchSheet(game: game)\n"
                "                    .environment(vndb)\n"
                "                    .environment(games)\n"
                "            }",
            ),
        ],
        "App/Sources/GamePage/GameDetailView.swift": [
            (
                "pass games to VNDBSearchSheet",
                "        .sheet(isPresented: $model.linkingVNDB) {\n"
                "            VNDBSearchSheet(game: game)\n"
                "                .environment(vndb)\n"
                "        }",
                "        .sheet(isPresented: $model.linkingVNDB) {\n"
                "            VNDBSearchSheet(game: game)\n"
                "                .environment(vndb)\n"
                "                .environment(games)\n"
                "        }",
            ),
        ],
        "App/Sources/Library/HomeView.swift": [
            (
                "branch on shelves.isEmpty before ScrollView",
                "        LibraryStack(path: $path) {\n"
                "            ScrollView {",
                "        LibraryStack(path: $path) {\n"
                "            Group {\n"
                "                if shelves.isEmpty {\n"
                "                    HomePlaceholder()\n"
                "                        .frame(maxWidth: .infinity, maxHeight: .infinity)\n"
                "                } else {\n"
                "                    ScrollView {",
            ),
            (
                "close Group and remove narrow overlay",
                "            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }\n"
                "            .overlay {\n"
                "                if shelves.isEmpty { HomePlaceholder().frame(maxWidth: .infinity, maxHeight: .infinity) }\n"
                "            }\n"
                "            .background {",
                "            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }\n"
                "                }\n"
                "            }\n"
                "            .background {",
            ),
        ],
        "App/Sources/Library/ShowcaseShell.swift": [
            (
                "add vndb env to ShowcaseShell",
                "    @Environment(CompatibilityStore.self) private var compatibility",
                "    @Environment(CompatibilityStore.self) private var compatibility\n"
                "    @Environment(VNDBAccountStore.self) private var vndb",
            ),
            (
                "pass full environment to AddVisualNovelView sheet",
                "        .sheet(isPresented: $shell.showingAddGame) { AddVisualNovelView().environment(shell) }",
                "        .sheet(isPresented: $shell.showingAddGame) {\n"
                "            AddVisualNovelView()\n"
                "                .environment(shell)\n"
                "                .environment(steam)\n"
                "                .environment(games)\n"
                "                .environment(vndb)\n"
                "                .environment(curation)\n"
                "        }",
            ),
        ],
        "App/RenPy/RenPyRuntime.m": [
            (
                "add Hide Keyboard + Enter toolbar above FilterMultiFingerTouches",
                "static void FilterMultiFingerTouches(void) {",
                "#if !TARGET_OS_TV\n"
                "static BOOL keyboardDismissedByUser = NO;\n\n"
                "static UITextField *FindTextField(UIView *root) {\n"
                "    if ([root isKindOfClass:UITextField.class]) return (UITextField *)root;\n"
                "    for (UIView *sub in root.subviews) {\n"
                "        UITextField *found = FindTextField(sub);\n"
                "        if (found) return found;\n"
                "    }\n"
                "    return nil;\n"
                "}\n\n"
                "@interface ShioriKeyboardToolbar : NSObject\n"
                "@end\n\n"
                "@implementation ShioriKeyboardToolbar\n\n"
                "+ (instancetype)shared {\n"
                "    static ShioriKeyboardToolbar *shared;\n"
                "    static dispatch_once_t once;\n"
                "    dispatch_once(&once, ^{ shared = [ShioriKeyboardToolbar new]; });\n"
                "    return shared;\n"
                "}\n\n"
                "- (void)hideKeyboard:(id)sender {\n"
                "    keyboardDismissedByUser = YES;\n"
                "    UIWindow *w = gameWindow;\n"
                "    [w endEditing:YES];\n"
                "}\n\n"
                "- (void)submitReturn:(id)sender {\n"
                "    keyboardDismissedByUser = NO;\n"
                "    PressKey(ScancodeReturn);\n"
                "}\n\n"
                "@end\n\n"
                "static void InstallKeyboardDismissToolbar(void) {\n"
                "    static dispatch_once_t once;\n"
                "    dispatch_once(&once, ^{\n"
                "        Class view = RuntimeClass(\"SDL_uikitview\");\n"
                "        SEL showSel = NSSelectorFromString(@\"showKeyboard\");\n"
                "        Method showMethod = view ? class_getInstanceMethod(view, showSel) : NULL;\n"
                "        if (showMethod) {\n"
                "            IMP origShow = method_getImplementation(showMethod);\n"
                "            method_setImplementation(showMethod, imp_implementationWithBlock(^(UIView *self) {\n"
                "                if (keyboardDismissedByUser) return;\n"
                "                ((void (*)(id, SEL))origShow)(self, showSel);\n"
                "            }));\n"
                "        }\n\n"
                "        [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillShowNotification\n"
                "                                                      object:nil\n"
                "                                                       queue:NSOperationQueue.mainQueue\n"
                "                                                  usingBlock:^(NSNotification *note) {\n"
                "            UIWindow *w = gameWindow;\n"
                "            if (!running || !w) return;\n"
                "            if (keyboardDismissedByUser) {\n"
                "                dispatch_async(dispatch_get_main_queue(), ^{ [w endEditing:YES]; });\n"
                "                return;\n"
                "            }\n"
                "            UITextField *field = FindTextField(w);\n"
                "            if (!field || field.inputAccessoryView) return;\n"
                "            UIToolbar *bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, w.bounds.size.width, 44)];\n"
                "            bar.barStyle = UIBarStyleBlack;\n"
                "            UIBarButtonItem *hide = [[UIBarButtonItem alloc] initWithTitle:@\"Hide Keyboard\"\n"
                "                                                                     style:UIBarButtonItemStylePlain\n"
                "                                                                    target:[ShioriKeyboardToolbar shared]\n"
                "                                                                    action:@selector(hideKeyboard:)];\n"
                "            UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace\n"
                "                                                                                  target:nil\n"
                "                                                                                  action:nil];\n"
                "            UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@\"Enter\"\n"
                "                                                                     style:UIBarButtonItemStyleDone\n"
                "                                                                    target:[ShioriKeyboardToolbar shared]\n"
                "                                                                    action:@selector(submitReturn:)];\n"
                "            bar.items = @[hide, flex, done];\n"
                "            field.inputAccessoryView = bar;\n"
                "            [field reloadInputViews];\n"
                "        }];\n"
                "    });\n"
                "}\n"
                "#else\n"
                "static void InstallKeyboardDismissToolbar(void) {}\n"
                "#endif\n\n"
                "static void FilterMultiFingerTouches(void) {",
            ),
            (
                "re-allow keyboard when user taps the game view",
                "                if (began) [forwardedTouches unionSet:touches];",
                "                if (began) {\n"
                "#if !TARGET_OS_TV\n"
                "                    keyboardDismissedByUser = NO;\n"
                "#endif\n"
                "                    [forwardedTouches unionSet:touches];\n"
                "                }",
            ),
            (
                "install keyboard toolbar when Ren'Py starts",
                "    LimitKeyboardSlide();\n"
                "    RequestSteadyFrameRate();",
                "#if !TARGET_OS_TV\n"
                "    keyboardDismissedByUser = NO;\n"
                "#endif\n"
                "    InstallKeyboardDismissToolbar();\n"
                "    LimitKeyboardSlide();\n"
                "    RequestSteadyFrameRate();",
            ),
        ],
        "App/Sources/Engines/Artemis/ArtemisGameView.swift": [
            (
                "show alert when ArtemisPlayer fails to start",
                "        } catch {\n"
                "            NSLog(\"Artemis: couldn't start: %@\", String(describing: error))\n"
                "        }",
                "        } catch {\n"
                "            NSLog(\"Artemis: couldn't start: %@\", String(describing: error))\n"
                "            reportedFailure = true\n"
                "            let message = String(describing: error)\n"
                "            DispatchQueue.main.async { [weak self] in\n"
                "                guard let self else { return }\n"
                "                let alert = UIAlertController(title: \"Couldn't start Artemis game\", message: message, preferredStyle: .alert)\n"
                "                alert.addAction(UIAlertAction(title: \"Leave\", style: .destructive) { _ in self.leave() })\n"
                "                self.present(alert, animated: true)\n"
                "            }\n"
                "        }",
            ),
        ],
    }

    staged: dict[Path, str] = {}
    for rel, content in overwrites.items():
        path = root / rel
        if not path.is_file():
            raise FileNotFoundError(f"Missing expected file: {path}")
        staged[path] = content

    for rel, replacements in edits.items():
        path = root / rel
        if not path.is_file():
            raise FileNotFoundError(f"Missing expected file: {path}")
        text = path.read_text(encoding="utf-8")
        for label, old, new in replacements:
            text = replace_exact(text, old, new, rel, label)
        staged[path] = text

    action = "Would write" if dry_run else "Wrote"
    for path, content in staged.items():
        rel = path.relative_to(root)
        if not dry_run:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
        print(f"  {action}: {rel}")

    print(f"\nSuccess ({'dry run' if dry_run else 'applied'}): {len(staged)} files.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Apply round-2 fixes to shiori-desteamified.")
    parser.add_argument("--dry-run", action="store_true", help="Validate all anchors without writing.")
    parser.add_argument("--repo", default=".", help="Path to repo root (default: current directory).")
    args = parser.parse_args()

    root = Path(args.repo).resolve()
    if not (root / "project.yml").is_file():
        print(f"Error: {root} does not look like the shiori repo root.", file=sys.stderr)
        return 1

    try:
        apply_edits(root, dry_run=args.dry_run)
    except Exception as exc:
        print(f"\nABORTED (no files were modified): {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
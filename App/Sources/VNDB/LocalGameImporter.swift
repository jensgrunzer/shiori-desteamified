// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import Foundation

/// Brings a user-supplied visual novel (folder, `.zip`, `.7z`, `.rar`, or disc image) into
/// `Documents/Games/<localID>-<slug>/` with Shiori's layout (`base/`, `patch/game/`, `saves/`,
/// `game.json`) and registers it in both `GameLibrary` and `VNDBAccountStore`.
@MainActor
enum LocalGameImporter {
    enum ImportError: LocalizedError {
        case notAFolderOrArchive
        case noEngineFound
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .notAFolderOrArchive:
                "Pick a game folder, a .zip/.7z/.rar archive, or a disc image."
            case .noEngineFound:
                "No supported visual novel engine was found in those files. Shiori runs Ren'Py, KiriKiri, Artemis, Siglus, CatSystem2, and LUCA."
            case let .unreadable(reason):
                "Could not read those files: \(reason)"
            }
        }
    }

    nonisolated static func cleanDisplayName(from raw: String) -> String {
        var name = raw
        let lower = name.lowercased()
        let stripSuffixes = [
            ".tar.gz", ".part1.rar", ".part01.rar", ".7z.001", ".zip.001",
            ".mds", ".mdf", ".iso", ".bin", ".cue", ".zip", ".7z", ".rar"
        ]
        for s in stripSuffixes where lower.hasSuffix(s) {
            name = String(name.dropLast(s.count))
            break
        }
        name = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? raw : name
    }

    static func importFromPicker(
        _ url: URL,
        games: GameLibrary,
        vndb: VNDBAccountStore,
        curation: LibraryCuration,
        progress: (@Sendable (_ status: String) -> Void)? = nil
    ) async throws -> LibraryGame {
        let appID = vndb.allocateLocalAppID()
        let displayName = cleanDisplayName(from: url.lastPathComponent)
        let folderName = "\(appID)-\(GameLibrary.slug(displayName))"
        let gameFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)
        let baseFolder = gameFolder.appendingPathComponent("base", isDirectory: true)

        progress?("Preparing \(url.lastPathComponent)...")
        let (record, entry) = try await Task.detached(priority: .userInitiated) { () throws -> (GameRecord, LocalGameEntry) in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            let isDirectory = values?.isDirectory ?? false
            let ext = url.pathExtension.lowercased()
            let isArchive = ["zip", "7z", "rar"].contains(ext)
            let isDisc = DiscImageExtractor.supportedExtensions.contains(ext)
            guard isDirectory || isArchive || isDisc else {
                throw ImportError.notAFolderOrArchive
            }

            let fm = FileManager.default
            if fm.fileExists(atPath: gameFolder.path) { try fm.removeItem(at: gameFolder) }
            try prepareLayout(at: gameFolder, fm: fm)

            do {
                if isDirectory {
                    progress?("Copying game folder...")
                    try copyContents(of: url, into: baseFolder, fm: fm)
                } else if ext == "zip" {
                    progress?("Unpacking \(url.lastPathComponent)...")
                    _ = try ZipExtractor.extract(url, to: baseFolder)
                } else if ext == "7z" || ext == "rar" {
                    progress?("Unpacking \(url.lastPathComponent)...")
                    _ = try ArchiveExtractor.extract(url, to: baseFolder)
                } else {
                    progress?("Unpacking \(url.lastPathComponent)...")
                    _ = try DiscImageExtractor.extract(primaryURL: url, to: baseFolder)
                }
                unwrapSingleFolder(at: baseFolder, fm: fm)
            } catch {
                try? fm.removeItem(at: gameFolder)
                throw ImportError.unreadable(error.localizedDescription)
            }

            guard let engine = EngineDetection.detect(gameRoot: baseFolder) else {
                try? fm.removeItem(at: gameFolder)
                throw ImportError.noEngineFound
            }

            let record = try writeRecord(appID: appID, name: displayName, engine: engine, gameFolder: gameFolder, baseFolder: baseFolder)
            let entry = LocalGameEntry(
                appID: appID,
                name: displayName,
                vndbID: nil,
                steamAppID: nil,
                sizeBytes: record.sizeBytes,
                addedAt: record.installedAt
            )
            return (record, entry)
        }.value

        games.registerLocalInstall(record)
        vndb.registerLocalGame(entry)
        let game = LibraryGame(appID: entry.appID, name: entry.name, isVisualNovel: true, estimatedSize: entry.sizeBytes)
        curation.add(game)
        return game
    }

    /// Moves an already-unpacked playable folder into `Documents/Games/<localID>-<slug>/base`.
    static func importPreparedFolder(
        _ preparedURL: URL,
        title: String,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration
    ) async throws -> LibraryGame {
        let appID = vndb.allocateLocalAppID()
        let displayName = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? cleanDisplayName(from: preparedURL.lastPathComponent)
            : title
        let folderName = "\(appID)-\(GameLibrary.slug(displayName))"
        let gameFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)
        let baseFolder = gameFolder.appendingPathComponent("base", isDirectory: true)

        let (record, entry) = try await Task.detached(priority: .userInitiated) { () throws -> (GameRecord, LocalGameEntry) in
            let fm = FileManager.default
            if fm.fileExists(atPath: gameFolder.path) { try fm.removeItem(at: gameFolder) }
            try prepareLayout(at: gameFolder, fm: fm)
            do {
                try fm.removeItem(at: baseFolder)
                try fm.moveItem(at: preparedURL, to: baseFolder)
            } catch {
                try? fm.createDirectory(at: baseFolder, withIntermediateDirectories: true)
                try copyContents(of: preparedURL, into: baseFolder, fm: fm)
                try? fm.removeItem(at: preparedURL)
            }
            excludeFromBackup(baseFolder)
            unwrapSingleFolder(at: baseFolder, fm: fm)

            guard let engine = EngineDetection.detect(gameRoot: baseFolder) else {
                try? fm.removeItem(at: gameFolder)
                throw ImportError.noEngineFound
            }

            let record = try writeRecord(appID: appID, name: displayName, engine: engine, gameFolder: gameFolder, baseFolder: baseFolder)
            let entry = LocalGameEntry(
                appID: appID,
                name: displayName,
                vndbID: nil,
                steamAppID: nil,
                sizeBytes: record.sizeBytes,
                addedAt: record.installedAt
            )
            return (record, entry)
        }.value

        games.registerLocalInstall(record)
        vndb.registerLocalGame(entry)
        let game = LibraryGame(appID: entry.appID, name: entry.name, isVisualNovel: true, estimatedSize: entry.sizeBytes)
        curation.add(game)
        return game
    }

    static func adoptExistingFolder(
        _ droppedURL: URL,
        games: GameLibrary,
        vndb: VNDBAccountStore,
        curation: LibraryCuration
    ) async throws -> LibraryGame {
        let appID = vndb.allocateLocalAppID()
        let displayName = droppedURL.lastPathComponent
        let folderName = "\(appID)-\(GameLibrary.slug(displayName))"
        let targetFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)
        let baseFolder = targetFolder.appendingPathComponent("base", isDirectory: true)

        let (record, entry) = try await Task.detached(priority: .userInitiated) { () throws -> (GameRecord, LocalGameEntry) in
            let fm = FileManager.default
            if fm.fileExists(atPath: targetFolder.path) { try fm.removeItem(at: targetFolder) }
            try prepareLayout(at: targetFolder, fm: fm)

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
            unwrapSingleFolder(at: baseFolder, fm: fm)

            guard let engine = EngineDetection.detect(gameRoot: baseFolder) else {
                throw ImportError.noEngineFound
            }

            let record = try writeRecord(appID: appID, name: displayName, engine: engine, gameFolder: targetFolder, baseFolder: baseFolder)
            let entry = LocalGameEntry(
                appID: appID,
                name: displayName,
                vndbID: nil,
                steamAppID: nil,
                sizeBytes: record.sizeBytes,
                addedAt: record.installedAt
            )
            return (record, entry)
        }.value

        games.registerLocalInstall(record)
        vndb.registerLocalGame(entry)
        let game = LibraryGame(appID: entry.appID, name: entry.name, isVisualNovel: true, estimatedSize: entry.sizeBytes)
        curation.add(game)
        return game
    }

    /// Lists folders dropped directly into `Documents/Games/` that lack a `game.json`.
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

    // MARK: - Helpers

    nonisolated static func prepareLayout(at folder: URL, fm: FileManager) throws {
        for sub in ["base", "patch/game", "saves"] {
            try fm.createDirectory(at: folder.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        excludeFromBackup(folder.appendingPathComponent("base", isDirectory: true))
    }

    nonisolated static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    nonisolated static func writeRecord(
        appID: UInt32,
        name: String,
        engine: EngineMatch?,
        gameFolder: URL,
        baseFolder: URL
    ) throws -> GameRecord {
        let record = GameRecord(
            appID: appID,
            name: name,
            engine: engine,
            depots: [],
            installedAt: .now,
            sizeBytes: directorySize(baseFolder),
            branch: nil
        )
        let data = try GameLibrary.encodeRecord(record)
        try data.write(to: gameFolder.appendingPathComponent("game.json"), options: .atomic)
        return record
    }

    nonisolated private static func copyContents(of src: URL, into dst: URL, fm: FileManager) throws {
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: item, to: target)
        }
    }

    nonisolated private static func moveContents(of src: URL, into dst: URL, fm: FileManager) throws {
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: item, to: target)
        }
    }

    nonisolated private static func unwrapSingleFolder(at base: URL, fm: FileManager) {
        for _ in 0 ..< 3 {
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

    nonisolated static func directorySize(_ url: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let size = vals.fileSize else { continue }
            total += UInt64(max(0, size))
        }
        return total
    }
}
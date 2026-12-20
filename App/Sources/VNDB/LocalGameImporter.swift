// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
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

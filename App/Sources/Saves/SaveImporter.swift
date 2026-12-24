// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import Foundation

enum SaveImportMode: String, CaseIterable, Sendable {
    case merge
    case replace
}

struct SaveImportResult: Sendable {
    let fileCount: Int
    let bytesCopied: UInt64
    let backedUpCount: Int
}

/// Copies a local or remote save folder into `<gameFolder>/saves/`, preserving
/// `saves/sync/` and backing up replaced files under `saves/conflicts/`.
enum SaveImporter {
    private static let ignoredNames: Set<String> = [".ds_store", "thumbs.db", "desktop.ini"]
    private static let preservedSubdirs: Set<String> = ["sync", SaveSync.conflictsFolder]

    enum Failure: LocalizedError {
        case emptyFolder

        var errorDescription: String? {
            switch self {
            case .emptyFolder: "The selected save folder contains no save files."
            }
        }
    }

    static func importLocalFolder(
        _ sourceFolder: URL,
        into savesFolder: URL,
        mode: SaveImportMode
    ) async throws -> SaveImportResult {
        try await Task.detached(priority: .userInitiated) {
            let scoped = sourceFolder.startAccessingSecurityScopedResource()
            defer { if scoped { sourceFolder.stopAccessingSecurityScopedResource() } }
            return try copyDirectory(from: sourceFolder, into: savesFolder, mode: mode)
        }.value
    }

    static func importRemoteFolder(
        folderURL: URL,
        server: RemoteWebDAVServer,
        password: String,
        into savesFolder: URL,
        mode: SaveImportMode,
        onProgress: @escaping @Sendable (_ done: Int, _ total: Int, _ file: String) -> Void
    ) async throws -> SaveImportResult {
        let staging = URL.shioriSupport
            .appendingPathComponent("SaveImportTemp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staging) }

        let entries = try await WebDAVBrowserClient.listRecursiveFiles(
            folderURL: folderURL,
            server: server,
            password: password
        )
        let filtered = entries.filter { !shouldIgnore($0.relativePath) }
        guard !filtered.isEmpty else { throw Failure.emptyFolder }

        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for (idx, entry) in filtered.enumerated() {
            try Task.checkCancellation()
            onProgress(idx, filtered.count, entry.relativePath)
            let dst = staging.appendingPathComponent(entry.relativePath)
            try await WebDAVBrowserClient.downloadFileResumable(
                url: entry.item.url,
                to: dst,
                expectedSize: entry.item.sizeBytes,
                server: server,
                password: password
            ) { _, _ in }
        }
        onProgress(filtered.count, filtered.count, "Copying into saves...")
        return try await Task.detached(priority: .userInitiated) {
            try copyDirectory(from: staging, into: savesFolder, mode: mode)
        }.value
    }

    private static func copyDirectory(
        from sourceRoot: URL,
        into savesFolder: URL,
        mode: SaveImportMode
    ) throws -> SaveImportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: savesFolder, withIntermediateDirectories: true)

        let sourceFiles = enumerateRelativeFiles(in: sourceRoot)
        guard !sourceFiles.isEmpty else { throw Failure.emptyFolder }

        let stamp = backupTimestamp()
        let backupRoot = savesFolder
            .appendingPathComponent(SaveSync.conflictsFolder, isDirectory: true)
            .appendingPathComponent("import-backup-\(stamp)", isDirectory: true)
        var backedUp = 0

        if mode == .replace {
            let existingFiles = enumerateRelativeFiles(in: savesFolder, skipPreserved: true)
            for rel in existingFiles {
                let existingURL = savesFolder.appendingPathComponent(rel)
                let backupURL = backupRoot.appendingPathComponent(rel)
                try fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.moveItem(at: existingURL, to: backupURL)
                backedUp += 1
            }
        }

        var copiedCount = 0
        var copiedBytes: UInt64 = 0
        for rel in sourceFiles {
            let srcURL = sourceRoot.appendingPathComponent(rel)
            let dstURL = savesFolder.appendingPathComponent(rel)
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            if fm.fileExists(atPath: dstURL.path) {
                if mode == .merge {
                    let backupURL = backupRoot.appendingPathComponent(rel)
                    try fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.moveItem(at: dstURL, to: backupURL)
                    backedUp += 1
                } else {
                    try fm.removeItem(at: dstURL)
                }
            }

            try fm.copyItem(at: srcURL, to: dstURL)
            if let attrs = try? fm.attributesOfItem(atPath: srcURL.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value {
                copiedBytes += size
            }
            copiedCount += 1
        }

        return SaveImportResult(fileCount: copiedCount, bytesCopied: copiedBytes, backedUpCount: backedUp)
    }

    private static func enumerateRelativeFiles(in root: URL, skipPreserved: Bool = false) -> [String] {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: []
        ) else { return [] }

        let rootPath = root.standardizedFileURL.path
        var out: [String] = []
        for case let url as URL in en {
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if vals?.isDirectory == true {
                if skipPreserved && preservedSubdirs.contains(url.lastPathComponent.lowercased()) {
                    en.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true else { continue }
            let fullPath = url.standardizedFileURL.path
            guard fullPath.hasPrefix(rootPath) else { continue }
            var rel = String(fullPath.dropFirst(rootPath.count))
            while rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty || shouldIgnore(rel) { continue }
            if skipPreserved {
                let firstComp = rel.split(separator: "/").first.map { String($0).lowercased() } ?? ""
                if preservedSubdirs.contains(firstComp) { continue }
            }
            out.append(rel)
        }
        return out.sorted()
    }

    private static func shouldIgnore(_ relPath: String) -> Bool {
        let leaf = (relPath as NSString).lastPathComponent.lowercased()
        if ignoredNames.contains(leaf) || leaf.hasPrefix("._") { return true }
        return false
    }

    private static func backupTimestamp() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df.string(from: Date())
    }
}
// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import Foundation
import Observation

enum WineRunnerKind: String, Codable, Equatable, Sendable {
    case madeira
    case playport
    case bcdLegacy
    case genericWine

    var displayName: String {
        switch self {
        case .madeira: "Madeira"
        case .playport: "PlayPort"
        case .bcdLegacy: "BCD (Legacy)"
        case .genericWine: "Wine Runner"
        }
    }

    var driveCHint: String {
        switch self {
        case .madeira: "Madeira/wine/drive_c"
        case .playport: "PlayPort/Documents/prefix/drive_c"
        case .bcdLegacy: "BCD/wine/drive_c"
        case .genericWine: "wine/drive_c or prefix/drive_c"
        }
    }
}

struct BCDInstallerInfo: Codable, Equatable, Sendable {
    let executableRelPath: String
    let displayTitle: String?
    let signals: [String]
}

struct BCDPendingInstall: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var gameName: String
    var folderName: String
    var stagedPath: String
    var windowsPath: String
    var isInsideDriveC: Bool
    var installerExe: String?
    var discCount: Int
    var stagedBytes: Int64
    var createdAt: Date
    var baselineFolders: [String]
}

struct BCDDetectedGame: Identifiable, Hashable, Sendable {
    var id: String { folderURL.path }
    let folderURL: URL
    let displayName: String
    let relativePath: String
    let engineID: String
    let engineName: String
    let isPlayableInShiori: Bool
    let isNewSinceStaging: Bool
    let modified: Date?
}

/// Manages optional external Wine runner (Madeira, PlayPort, or compatible Wine prefix)
/// folder linking, installer staging, and install-back detection.
@MainActor @Observable
final class BCDHandoffStore {
    // Keep original keys so existing links/staged records persist across updates.
    private static let bookmarkKey = "bcd.driveC.bookmark.v1"
    private static let pendingKey = "bcd.pendingInstalls.v1"
    private static let lastPathKey = "bcd.driveC.lastPath.v1"
    private static let runnerKindKey = "wine.runnerKind.v1"

    nonisolated static let playableEngineIDs: Set<String> = ["renpy", "artemis", "kirikiri", "siglus", "luca", "catsystem2"]

    private(set) var hasLinkedDriveC: Bool = false
    private(set) var linkedDisplayPath: String?
    private(set) var detectedRunner: WineRunnerKind = .madeira
    private(set) var pendingInstalls: [BCDPendingInstall] = []
    private(set) var detectedGames: [BCDDetectedGame] = []
    private(set) var isScanning: Bool = false
    var lastError: String?

    init() {
        loadPending()
        if let rawKind = UserDefaults.standard.string(forKey: Self.runnerKindKey),
           let kind = WineRunnerKind(rawValue: rawKind) {
            detectedRunner = kind
        }
        if let resolved = resolveLinkedDriveCAndRunner() {
            hasLinkedDriveC = true
            linkedDisplayPath = resolved.driveC.path
            detectedRunner = resolved.runner
        } else {
            linkedDisplayPath = UserDefaults.standard.string(forKey: Self.lastPathKey)
            hasLinkedDriveC = false
        }
    }

    static var fallbackStagingRoot: URL {
        URL.shioriDocuments.appendingPathComponent("Wine-Installers", isDirectory: true)
    }

    func linkBCDFolder(_ pickedURL: URL) throws {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }

        let resolved = Self.resolveDriveCRoot(from: pickedURL)
        guard FileManager.default.isReadableFile(atPath: resolved.path) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let kind = Self.detectRunnerKind(pickedURL: pickedURL, driveC: resolved)

        let data = try pickedURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        UserDefaults.standard.set(resolved.path, forKey: Self.lastPathKey)
        UserDefaults.standard.set(kind.rawValue, forKey: Self.runnerKindKey)
        hasLinkedDriveC = true
        linkedDisplayPath = resolved.path
        detectedRunner = kind
        lastError = nil
        Task { await scanForInstalledGames() }
    }

    func unlinkBCDFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.lastPathKey)
        UserDefaults.standard.removeObject(forKey: Self.runnerKindKey)
        hasLinkedDriveC = false
        linkedDisplayPath = nil
        detectedRunner = .madeira
        detectedGames = []
    }

    func resolveLinkedDriveC() -> URL? {
        resolveLinkedDriveCAndRunner()?.driveC
    }

    private func resolveLinkedDriveCAndRunner() -> (driveC: URL, runner: WineRunnerKind)? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var stale = false
        guard let baseURL = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        let scoped = baseURL.startAccessingSecurityScopedResource()
        defer { if scoped { baseURL.stopAccessingSecurityScopedResource() } }
        let driveC = Self.resolveDriveCRoot(from: baseURL)
        guard FileManager.default.isReadableFile(atPath: driveC.path) else { return nil }
        let runner = Self.detectRunnerKind(pickedURL: baseURL, driveC: driveC)
        return (driveC, runner)
    }

    func withDriveCAccess<T>(_ body: (URL) throws -> T) throws -> T? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var stale = false
        guard let baseURL = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        let scoped = baseURL.startAccessingSecurityScopedResource()
        defer { if scoped { baseURL.stopAccessingSecurityScopedResource() } }
        let driveC = Self.resolveDriveCRoot(from: baseURL)
        guard FileManager.default.isReadableFile(atPath: driveC.path) else { return nil }
        if stale, let refreshed = try? baseURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(refreshed, forKey: Self.bookmarkKey)
        }
        return try body(driveC)
    }

    /// Supports Madeira (`wine/drive_c`), PlayPort (`Documents/prefix/drive_c` / `prefix/drive_c`),
    /// legacy BCD (`wine/drive_c`), or a direct `drive_c` selection.
    nonisolated static func resolveDriveCRoot(from url: URL) -> URL {
        let fm = FileManager.default
        let candidates = [
            "",
            "wine/drive_c",
            "Documents/wine/drive_c",
            "prefix/drive_c",
            "Documents/prefix/drive_c",
            "drive_c",
            "Documents/drive_c"
        ]
        for rel in candidates {
            let dir = rel.isEmpty ? url : url.appendingPathComponent(rel, isDirectory: true)
            let contents = (try? fm.contentsOfDirectory(atPath: dir.path))?.map { $0.lowercased() } ?? []
            if contents.contains("windows") || contents.contains("program files") || contents.contains("program files (x86)") {
                return dir
            }
        }
        return url
    }

    nonisolated static func detectRunnerKind(pickedURL: URL, driveC: URL) -> WineRunnerKind {
        let fm = FileManager.default
        let combined = (pickedURL.path + "/" + driveC.path).lowercased()

        // Check sibling metadata files near the prefix root.
        let prefixParent = driveC.deletingLastPathComponent() // wine/ or prefix/
        let containerGuess = prefixParent.deletingLastPathComponent()
        let probeDirs = [pickedURL, containerGuess, containerGuess.appendingPathComponent("Documents", isDirectory: true)]
        for dir in probeDirs {
            let items = Set(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).map { $0.lowercased() })
            if items.contains("madeira-library.json") || items.contains("madeira.cfg") || items.contains("madeira-art") {
                return .madeira
            }
            if items.contains("bcd.cfg") {
                return .bcdLegacy
            }
        }

        if combined.contains("/prefix/drive_c") || combined.contains("playport") {
            return .playport
        }
        if combined.contains("madeira") {
            return .madeira
        }
        if combined.contains("/bcd") || combined.contains("bcd-games") {
            return .bcdLegacy
        }
        if combined.contains("/wine/drive_c") {
            return .madeira
        }
        return .genericWine
    }

    nonisolated static func detectInstaller(in folder: URL) -> BCDInstallerInfo? {
        let fm = FileManager.default
        var signals: [String] = []
        var autorunExe: String?
        var autorunTitle: String?

        guard let topItems = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }

        var searchRoots: [(dir: URL, prefix: String)] = [(folder, "")]
        let topDirs = topItems
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let topFiles = topItems.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        if topFiles.isEmpty, topDirs.count == 1 {
            searchRoots.append((topDirs[0], topDirs[0].lastPathComponent + "/"))
        } else {
            for d in topDirs where d.lastPathComponent.lowercased().hasPrefix("disc") || d.lastPathComponent.lowercased().hasPrefix("disk") || d.lastPathComponent.lowercased().hasPrefix("cd") {
                searchRoots.append((d, d.lastPathComponent + "/"))
            }
        }

        let installerKeywords = ["setup.exe", "install.exe", "installer.exe", "inst.exe", "setup_jp.exe", "autorun.exe", "launcher.exe"]
        var foundExe: String?

        for (root, prefix) in searchRoots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                let lower = item.lastPathComponent.lowercased()
                let rel = prefix + item.lastPathComponent

                if lower == "autorun.inf", let data = try? Data(contentsOf: item) {
                    let text = WebDAVBrowserClient.decodeTextBestEffort(data)
                    for rawLine in text.components(separatedBy: .newlines) {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let eq = line.firstIndex(of: "=") {
                            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                            let val = line[line.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                            if key == "open" && !val.isEmpty {
                                autorunExe = prefix + val.replacingOccurrences(of: "\\", with: "/")
                                signals.append("autorun.inf")
                            } else if key == "label" && !val.isEmpty {
                                autorunTitle = String(val)
                            }
                        }
                    }
                } else if installerKeywords.contains(lower) {
                    if foundExe == nil { foundExe = rel }
                    signals.append(item.lastPathComponent)
                } else if lower.hasSuffix(".msi") {
                    if foundExe == nil { foundExe = rel }
                    signals.append(item.lastPathComponent)
                } else if lower == "data1.cab" || lower == "data1.hdr" || lower == "data2.cab" {
                    signals.append(item.lastPathComponent)
                } else if lower.hasSuffix(".bin"), lower.hasPrefix("setup-") {
                    signals.append(item.lastPathComponent)
                } else if lower == "setup" || lower == "install" {
                    let sub = (try? fm.contentsOfDirectory(atPath: item.path))?.map { $0.lowercased() } ?? []
                    if sub.contains("setup.exe") || sub.contains("install.exe") {
                        foundExe = rel + (sub.contains("setup.exe") ? "/setup.exe" : "/install.exe")
                        signals.append(item.lastPathComponent + "/")
                    }
                }
            }
        }

        if let exe = autorunExe ?? foundExe {
            return BCDInstallerInfo(executableRelPath: exe, displayTitle: autorunTitle, signals: Array(Set(signals)).sorted())
        }
        if signals.contains(where: { $0.hasSuffix(".cab") || $0.hasSuffix(".hdr") }) {
            return BCDInstallerInfo(executableRelPath: "", displayTitle: autorunTitle, signals: Array(Set(signals)).sorted())
        }
        return nil
    }

    func stageExtractedFolder(
        _ extractedURL: URL,
        gameName: String,
        installerInfo: BCDInstallerInfo?,
        appendTo existingID: UUID? = nil,
        discCountOverride: Int? = nil
    ) throws -> BCDPendingInstall {
        let fm = FileManager.default
        let safeFolder = Self.sanitizeFolderName(gameName)
        let bytes = Self.directorySize(at: extractedURL)

        var stagedURL: URL?
        var insideDriveC = false
        var winPath = ""
        var baseline: [String] = []
        var targetFolderName = safeFolder

        if let existingID, let idx = pendingInstalls.firstIndex(where: { $0.id == existingID }) {
            var existing = pendingInstalls[idx]
            let discNumber = existing.discCount + 1
            let moveInside: Bool = (try? withDriveCAccess { driveC -> Bool in
                let dest = driveC
                    .appendingPathComponent("ShioriInstallers", isDirectory: true)
                    .appendingPathComponent(existing.folderName, isDirectory: true)
                    .appendingPathComponent("Disc\(discNumber)", isDirectory: true)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.moveOrCopyDirectory(from: extractedURL, to: dest)
                stagedURL = dest.deletingLastPathComponent()
                return true
            }) ?? false

            if !moveInside {
                let dest = Self.fallbackStagingRoot
                    .appendingPathComponent(existing.folderName, isDirectory: true)
                    .appendingPathComponent("Disc\(discNumber)", isDirectory: true)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.moveOrCopyDirectory(from: extractedURL, to: dest)
                stagedURL = dest.deletingLastPathComponent()
            }

            existing.discCount = discNumber
            existing.stagedBytes += bytes
            if let stagedURL { existing.stagedPath = stagedURL.path }
            pendingInstalls[idx] = existing
            savePending()
            return existing
        }

        let placedInRunner = try? withDriveCAccess { driveC -> Bool in
            baseline = Self.snapshotInstallRoots(driveC: driveC)
            let root = driveC.appendingPathComponent("ShioriInstallers", isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var candidate = root.appendingPathComponent(targetFolderName, isDirectory: true)
            var n = 2
            while fm.fileExists(atPath: candidate.path) {
                targetFolderName = "\(safeFolder) (\(n))"
                candidate = root.appendingPathComponent(targetFolderName, isDirectory: true)
                n += 1
            }
            try Self.moveOrCopyDirectory(from: extractedURL, to: candidate)
            stagedURL = candidate
            insideDriveC = true
            let exePart = installerInfo?.executableRelPath.replacingOccurrences(of: "/", with: "\\") ?? ""
            winPath = exePart.isEmpty
                ? "C:\\ShioriInstallers\\\(targetFolderName)\\"
                : "C:\\ShioriInstallers\\\(targetFolderName)\\\(exePart)"
            return true
        }

        if placedInRunner != true || stagedURL == nil {
            let root = Self.fallbackStagingRoot
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var candidate = root.appendingPathComponent(targetFolderName, isDirectory: true)
            var n = 2
            while fm.fileExists(atPath: candidate.path) {
                targetFolderName = "\(safeFolder) (\(n))"
                candidate = root.appendingPathComponent(targetFolderName, isDirectory: true)
                n += 1
            }
            try Self.moveOrCopyDirectory(from: extractedURL, to: candidate)
            stagedURL = candidate
            insideDriveC = false
            winPath = "Documents\\Wine-Installers\\\(targetFolderName)\\"
        }

        let record = BCDPendingInstall(
            id: UUID(),
            gameName: gameName,
            folderName: targetFolderName,
            stagedPath: stagedURL!.path,
            windowsPath: winPath,
            isInsideDriveC: insideDriveC,
            installerExe: installerInfo?.executableRelPath,
            discCount: max(1, discCountOverride ?? 1),
            stagedBytes: bytes,
            createdAt: Date(),
            baselineFolders: baseline
        )
        pendingInstalls.insert(record, at: 0)
        savePending()
        return record
    }

    func removePendingInstaller(_ record: BCDPendingInstall, deleteFiles: Bool) {
        if deleteFiles {
            if record.isInsideDriveC {
                _ = try? withDriveCAccess { driveC in
                    let target = driveC
                        .appendingPathComponent("ShioriInstallers", isDirectory: true)
                        .appendingPathComponent(record.folderName, isDirectory: true)
                    if FileManager.default.fileExists(atPath: target.path) {
                        try? FileManager.default.removeItem(at: target)
                    }
                }
            } else if FileManager.default.fileExists(atPath: record.stagedPath) {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: record.stagedPath))
            }
        }
        pendingInstalls.removeAll { $0.id == record.id }
        savePending()
    }

    func scanForInstalledGames() async {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            detectedGames = []
            return
        }
        isScanning = true
        lastError = nil
        let baselineUnion = Set(pendingInstalls.flatMap { $0.baselineFolders.map { $0.lowercased() } })
        let hasPendingBaseline = pendingInstalls.contains { !$0.baselineFolders.isEmpty }

        let found: [BCDDetectedGame] = await Task.detached(priority: .userInitiated) {
            var stale = false
            guard let base = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return []
            }
            let scoped = base.startAccessingSecurityScopedResource()
            defer { if scoped { base.stopAccessingSecurityScopedResource() } }
            let driveC = Self.resolveDriveCRoot(from: base)
            let fm = FileManager.default
            guard fm.isReadableFile(atPath: driveC.path) else { return [] }

            var results: [BCDDetectedGame] = []
            var seen: Set<String> = []
            Self.walkDriveCForGames(
                dir: driveC,
                relPrefix: "",
                depth: 0,
                maxDepth: 6,
                fm: fm,
                baselineUnion: baselineUnion,
                hasPendingBaseline: hasPendingBaseline,
                seen: &seen,
                results: &results
            )

            return results.sorted { a, b in
                if a.isNewSinceStaging != b.isNewSinceStaging { return a.isNewSinceStaging }
                if a.isPlayableInShiori != b.isPlayableInShiori { return a.isPlayableInShiori }
                return (a.modified ?? .distantPast) > (b.modified ?? .distantPast)
            }
        }.value

        detectedGames = found
        isScanning = false
    }

    func importDetectedGame(
        _ detected: BCDDetectedGame,
        moveInsteadOfCopy: Bool,
        deleteMatchingPending: BCDPendingInstall?,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration
    ) async throws -> LibraryGame {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let appID = vndb.allocateLocalAppID()
        let name = detected.displayName
        let folderName = "\(appID)-\(GameLibrary.slug(name))"
        let gameFolder = GameLibrary.gamesDirectory.appendingPathComponent(folderName, isDirectory: true)
        let baseDest = gameFolder.appendingPathComponent("base", isDirectory: true)

        let (record, entry) = try await Task.detached(priority: .userInitiated) { () throws -> (GameRecord, LocalGameEntry) in
            var stale = false
            let base = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = base.startAccessingSecurityScopedResource()
            defer { if scoped { base.stopAccessingSecurityScopedResource() } }

            let fm = FileManager.default
            if fm.fileExists(atPath: gameFolder.path) { try fm.removeItem(at: gameFolder) }
            try LocalGameImporter.prepareLayout(at: gameFolder, fm: fm)

            if moveInsteadOfCopy {
                try Self.moveOrCopyDirectory(from: detected.folderURL, to: baseDest)
            } else {
                try? fm.removeItem(at: baseDest)
                try fm.copyItem(at: detected.folderURL, to: baseDest)
            }
            LocalGameImporter.excludeFromBackup(baseDest)

            guard let engine = EngineDetection.detect(gameRoot: baseDest) else {
                try? fm.removeItem(at: gameFolder)
                throw LocalGameImporter.ImportError.noEngineFound
            }

            let record = try LocalGameImporter.writeRecord(
                appID: appID,
                name: name,
                engine: engine,
                gameFolder: gameFolder,
                baseFolder: baseDest
            )
            let entry = LocalGameEntry(
                appID: appID,
                name: name,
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

        if let deleteMatchingPending {
            removePendingInstaller(deleteMatchingPending, deleteFiles: true)
        }
        await scanForInstalledGames()
        return game
    }

    nonisolated private static let skipTopLevelDirs: Set<String> = [
        "windows", "shioriinstallers", "$recycle.bin", "system volume information", "recovery", "dosdevices", "perflogs"
    ]

    nonisolated private static let skipSystemSubdirs: Set<String> = [
        "common files", "internet explorer", "windows nt", "windows media player", "windows defender",
        "windows mail", "windows photo viewer", "windows portable devices", "windowsapps",
        "wine", "mono", "gecko", "microsoft.net", "package cache", "microsoft", "cookies",
        "nethood", "printhood", "recent", "sendto", "templates", "inetcache", "history",
        "temp", "tmp", "cache", "logs", "redist", "_commonredist", "directx", "vcredist"
    ]

    nonisolated private static let skipGameAssetDirs: Set<String> = [
        "savedata", "saves", "save", "backup", "backups", "movies", "movie", "video",
        "audio", "bgm", "voice", "voices", "sound", "se", "cg", "bg", "script", "scripts",
        "image", "images", ".git", "node_modules"
    ]

    nonisolated private static let skipContainerOnlyNames: Set<String> = [
        "games", "vns", "visual novels", "program files", "program files (x86)", "programdata", "users"
    ]

    nonisolated private static func shouldSkipDir(name: String, depth: Int, relPrefix: String) -> Bool {
        let lower = name.lowercased()
        if depth == 0 && skipTopLevelDirs.contains(lower) { return true }
        if skipSystemSubdirs.contains(lower) || skipGameAssetDirs.contains(lower) { return true }
        if lower.hasPrefix("$") { return true }
        if relPrefix.lowercased().contains("programdata/microsoft") { return true }
        return false
    }

    nonisolated private static func walkDriveCForGames(
        dir: URL,
        relPrefix: String,
        depth: Int,
        maxDepth: Int,
        fm: FileManager,
        baselineUnion: Set<String>,
        hasPendingBaseline: Bool,
        seen: inout Set<String>,
        results: inout [BCDDetectedGame]
    ) {
        guard depth <= maxDepth else { return }
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for child in children {
            guard let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isDirectory == true,
                  vals.isSymbolicLink != true else { continue }

            let name = child.lastPathComponent
            if shouldSkipDir(name: name, depth: depth, relPrefix: relPrefix) { continue }

            let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
            let lowerRel = rel.lowercased()
            let lowerName = name.lowercased()

            let isKnownContainer = (depth == 0 && skipContainerOnlyNames.contains(lowerName))
                || (depth == 1 && relPrefix.lowercased() == "users")
                || (lowerRel.hasSuffix("/appdata"))
                || (lowerRel.hasSuffix("/appdata/local"))
                || (lowerRel.hasSuffix("/appdata/roaming"))
                || (lowerRel.hasSuffix("/appdata/locallow"))

            if !isKnownContainer, let match = EngineDetection.detect(gameRoot: child) {
                if seen.insert(lowerRel).inserted {
                    let isNew = hasPendingBaseline && !baselineUnion.contains(lowerRel)
                    results.append(BCDDetectedGame(
                        folderURL: child,
                        displayName: name,
                        relativePath: rel,
                        engineID: match.engine,
                        engineName: EngineDetection.displayName(for: match.engine),
                        isPlayableInShiori: playableEngineIDs.contains(match.engine),
                        isNewSinceStaging: isNew,
                        modified: vals.contentModificationDate
                    ))
                }
                // Do not descend into an already-matched game's asset subfolders.
                continue
            }

            if depth < maxDepth {
                walkDriveCForGames(
                    dir: child,
                    relPrefix: rel,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    fm: fm,
                    baselineUnion: baselineUnion,
                    hasPendingBaseline: hasPendingBaseline,
                    seen: &seen,
                    results: &results
                )
            }
        }
    }

    nonisolated static func snapshotInstallRoots(driveC: URL) -> [String] {
        let fm = FileManager.default
        var names: [String] = []
        func snap(_ dir: URL, relPrefix: String, depth: Int) {
            guard depth <= 5 else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                guard let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      vals.isDirectory == true,
                      vals.isSymbolicLink != true else { continue }
                let name = item.lastPathComponent
                if shouldSkipDir(name: name, depth: depth, relPrefix: relPrefix) { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                names.append(rel)
                if depth < 5 {
                    snap(item, relPrefix: rel, depth: depth + 1)
                }
            }
        }
        snap(driveC, relPrefix: "", depth: 0)
        return names
    }

    nonisolated static func moveOrCopyDirectory(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        do {
            try fm.moveItem(at: src, to: dst)
        } catch {
            try fm.copyItem(at: src, to: dst)
            try? fm.removeItem(at: src)
        }
    }

    nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in en {
            guard let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    nonisolated static func sanitizeFolderName(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t")
        let cleaned = name.unicodeScalars.map { illegal.contains($0) ? "_" : String($0) }.joined()
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return trimmed.isEmpty ? "VisualNovel" : String(trimmed.prefix(80))
    }

    private func loadPending() {
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey),
           let decoded = try? JSONDecoder().decode([BCDPendingInstall].self, from: data) {
            pendingInstalls = decoded
        }
    }

    private func savePending() {
        if let data = try? JSONEncoder().encode(pendingInstalls) {
            UserDefaults.standard.set(data, forKey: Self.pendingKey)
        }
    }
}
#endif
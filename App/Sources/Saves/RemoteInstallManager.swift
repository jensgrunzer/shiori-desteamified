// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import Foundation
import Observation
import UIKit

/// Coordinates resumable WebDAV / HTTP LAN downloads (with speed/ETA & retry backoff),
/// recursive disc/archive unpacking, cross-launch resume persistence, and routing
/// either into Shiori or into Wine runner (Madeira / PlayPort) staging.
@MainActor @Observable
final class RemoteInstallManager {
    enum Phase: Equatable {
        case downloading(file: String, index: Int, count: Int)
        case unpacking(label: String)
        case inspecting
        case needsChoice
        case finishedPlayable(game: LibraryGame)
        case finishedStagedBCD(pending: BCDPendingInstall)
        case failed(String)
        case cancelled
    }

    struct ActiveJob: Identifiable, Equatable {
        let id: UUID
        var title: String
        var phase: Phase
        var bytesDone: Int64
        var bytesTotal: Int64
        var speedBytesPerSec: Double
        var detail: String
        var stagedTempPath: String?
        var detectedEngineName: String?
        var isPlayableEngine: Bool
        var installerInfo: BCDInstallerInfo?
        var discoveredDiscCount: Int = 1
        var appendToPendingID: UUID?

        var isRunning: Bool {
            switch phase {
            case .downloading, .unpacking, .inspecting: true
            default: false
            }
        }

        var isPaused: Bool {
            if case .cancelled = phase { true } else { false }
        }

        var isFailed: Bool {
            if case .failed = phase { true } else { false }
        }

        var isFinished: Bool {
            switch phase {
            case .finishedPlayable, .finishedStagedBCD: true
            default: false
            }
        }

        var fraction: Double {
            guard bytesTotal > 0 else { return 0 }
            return min(1, max(0, Double(bytesDone) / Double(bytesTotal)))
        }

        var etaText: String? {
            guard speedBytesPerSec > 10_000, bytesTotal > bytesDone else { return nil }
            let seconds = Int(Double(bytesTotal - bytesDone) / speedBytesPerSec)
            if seconds < 60 { return "\(seconds)s left" }
            let mins = seconds / 60
            let rem = seconds % 60
            return mins < 60 ? "\(mins)m \(rem)s left" : "\(mins / 60)h \(mins % 60)m left"
        }
    }

    private enum ResumeSpec {
        case remoteFiles(title: String, files: [RemoteItem], server: RemoteWebDAVServer, appendToPendingID: UUID?)
        case remoteFolder(title: String, folder: RemoteItem, server: RemoteWebDAVServer, appendToPendingID: UUID?)
        case localFiles(urls: [URL], appendToPendingID: UUID?)
    }

    private struct SavedJobRecord: Codable {
        enum Kind: String, Codable {
            case remoteFiles
            case remoteFolder
        }
        struct SavedItem: Codable {
            let name: String
            let urlString: String
            let isDirectory: Bool
            let sizeBytes: Int64
        }
        let kind: Kind
        let title: String
        let server: RemoteWebDAVServer
        let items: [SavedItem]
        let appendToPendingID: UUID?
        let bytesTotal: Int64
    }

    private static let savedJobKey = "remotelib.savedJob.v1"

    private(set) var job: ActiveJob?
    private(set) var cachedDownloadBytes: Int64 = 0
    private var lastSpec: ResumeSpec?
    private var currentTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var speedAnchorTime: CFAbsoluteTime = 0
    private var speedAnchorBytes: Int64 = 0

    var canResume: Bool {
        guard let job else { return false }
        return !job.isRunning && !job.isFinished && (job.isPaused || job.isFailed) && lastSpec != nil
    }

    var needsBadge: Bool {
        guard let job else { return false }
        return !job.isFinished
    }

    init() {
        restoreSavedJob()
        refreshCacheSize()
    }

    static var remoteCacheRoot: URL {
        let dir = URL.shioriSupport.appendingPathComponent("RemoteDownloads", isDirectory: true)
        ensureExcludedFromBackup(dir)
        return dir
    }

    static var extractTempRoot: URL {
        let dir = URL.shioriSupport.appendingPathComponent("UnpackTemp", isDirectory: true)
        ensureExcludedFromBackup(dir)
        return dir
    }

    func refreshCacheSize() {
        let root = Self.remoteCacheRoot
        Task.detached { [weak self] in
            let size = BCDHandoffStore.directorySize(at: root)
            await MainActor.run { self?.cachedDownloadBytes = size }
        }
    }

    func clearDownloadCache() {
        if job?.isRunning == true { cancel() }
        try? FileManager.default.removeItem(at: Self.remoteCacheRoot)
        try? FileManager.default.removeItem(at: Self.extractTempRoot)
        clearSavedJob()
        if job?.isRunning == false && job?.isFinished == false {
            job = nil
        }
        lastSpec = nil
        cachedDownloadBytes = 0
    }

    /// Pauses the active transfer while preserving partial `.part` files and resume metadata.
    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        if var j = job, j.isRunning {
            j.phase = .cancelled
            j.speedBytesPerSec = 0
            j.detail = lastSpec == nil
                ? "Cancelled."
                : "Paused. Tap Resume to continue from where it stopped."
            job = j
        }
        endPowerGuards()
        refreshCacheSize()
    }

    /// Cancels the transfer and removes cached partial downloads for this job.
    func discard() {
        currentTask?.cancel()
        currentTask = nil
        if let spec = lastSpec {
            switch spec {
            case let .remoteFiles(title, _, _, _):
                let cacheDir = Self.remoteCacheRoot.appendingPathComponent(BCDHandoffStore.sanitizeFolderName(title), isDirectory: true)
                try? FileManager.default.removeItem(at: cacheDir)
            case let .remoteFolder(title, _, _, _):
                let folderDir = Self.remoteCacheRoot.appendingPathComponent("folder-\(BCDHandoffStore.sanitizeFolderName(title))", isDirectory: true)
                try? FileManager.default.removeItem(at: folderDir)
            case .localFiles:
                break
            }
        }
        if let current = job {
            try? FileManager.default.removeItem(at: Self.extractTempRoot.appendingPathComponent(current.id.uuidString, isDirectory: true))
            if let temp = current.stagedTempPath {
                try? FileManager.default.removeItem(atPath: temp)
            }
        }
        lastSpec = nil
        clearSavedJob()
        job = nil
        endPowerGuards()
        refreshCacheSize()
    }

    func resume(
        store: RemoteLibraryStore,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration,
        bcd: BCDHandoffStore
    ) {
        guard let spec = lastSpec else { return }
        switch spec {
        case let .remoteFiles(title, files, server, appendID):
            let pw = store.password(for: server.id)
            startRemoteFileInstall(
                title: title,
                files: files,
                server: server,
                password: pw,
                appendToPendingID: appendID,
                vndb: vndb,
                games: games,
                curation: curation,
                bcd: bcd
            )
        case let .remoteFolder(title, folder, server, appendID):
            let pw = store.password(for: server.id)
            startRemoteFolderInstall(
                title: title,
                folder: folder,
                server: server,
                password: pw,
                appendToPendingID: appendID,
                vndb: vndb,
                games: games,
                curation: curation,
                bcd: bcd
            )
        case let .localFiles(urls, appendID):
            startLocalDiscOrArchiveInstall(
                urls: urls,
                appendToPendingID: appendID,
                vndb: vndb,
                games: games,
                curation: curation,
                bcd: bcd
            )
        }
    }

    func dismissJob(cleanupTemp: Bool = false) {
        if cleanupTemp, let temp = job?.stagedTempPath {
            try? FileManager.default.removeItem(atPath: temp)
        }
        if job?.isFinished == true {
            lastSpec = nil
            clearSavedJob()
        }
        job = nil
    }

    func startRemoteFileInstall(
        title: String,
        files: [RemoteItem],
        server: RemoteWebDAVServer,
        password: String,
        appendToPendingID: UUID? = nil,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration,
        bcd: BCDHandoffStore
    ) {
        guard !files.isEmpty else { return }
        currentTask?.cancel()

        lastSpec = .remoteFiles(title: title, files: files, server: server, appendToPendingID: appendToPendingID)
        let totalExpected = files.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        persistSavedJob(SavedJobRecord(
            kind: .remoteFiles,
            title: title,
            server: server,
            items: files.map { .init(name: $0.name, urlString: $0.url.absoluteString, isDirectory: false, sizeBytes: $0.sizeBytes) },
            appendToPendingID: appendToPendingID,
            bytesTotal: totalExpected
        ))

        let jobID = UUID()
        speedAnchorTime = CFAbsoluteTimeGetCurrent()
        speedAnchorBytes = 0

        job = ActiveJob(
            id: jobID,
            title: title,
            phase: .downloading(file: files[0].name, index: 1, count: files.count),
            bytesDone: 0,
            bytesTotal: totalExpected,
            speedBytesPerSec: 0,
            detail: "Checking storage space...",
            stagedTempPath: nil,
            detectedEngineName: nil,
            isPlayableEngine: false,
            installerInfo: nil,
            appendToPendingID: appendToPendingID
        )
        beginPowerGuards()

        currentTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor in
                    self.endPowerGuards()
                    self.refreshCacheSize()
                }
            }

            let cacheDir = Self.remoteCacheRoot.appendingPathComponent(BCDHandoffStore.sanitizeFolderName(title), isDirectory: true)
            let extractDir = Self.extractTempRoot.appendingPathComponent(jobID.uuidString, isDirectory: true)
            let fm = FileManager.default

            do {
                try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                Self.ensureExcludedFromBackup(cacheDir)

                let alreadyCached = BCDHandoffStore.directorySize(at: cacheDir)
                let remainingDownload = max(Int64(0), totalExpected - alreadyCached)
                if totalExpected > 0, let free = Self.freeBytes(at: URL.shioriDocuments) {
                    let needed = remainingDownload + totalExpected + 256 * 1024 * 1024
                    if free < needed {
                        let freeStr = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                        let needStr = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                        throw NSError(
                            domain: "ShioriRemote",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Low storage: \(freeStr) free, ~\(needStr) recommended for download + unpack."]
                        )
                    }
                }

                var downloadedURLs: [URL] = []
                var completedBeforeFile: Int64 = 0

                for (idx, item) in files.enumerated() {
                    try Task.checkCancellation()
                    let localURL = cacheDir.appendingPathComponent(item.name)
                    self.updateJob(id: jobID) { j in
                        j.phase = .downloading(file: item.name, index: idx + 1, count: files.count)
                        j.detail = item.name
                    }

                    let baseDone = completedBeforeFile
                    try await WebDAVBrowserClient.downloadFileResumable(
                        url: item.url,
                        to: localURL,
                        expectedSize: item.sizeBytes,
                        server: server,
                        password: password,
                        onStatus: { [weak self] msg in
                            Task { @MainActor in
                                self?.updateJob(id: jobID) { j in j.detail = msg }
                            }
                        }
                    ) { [weak self] written, fileTotal in
                        let aggregateDone = baseDone + written
                        let aggregateTotal = max(totalExpected, baseDone + fileTotal)
                        Task { @MainActor in
                            self?.recordProgress(jobID: jobID, done: aggregateDone, total: aggregateTotal)
                        }
                    }

                    let actualSize = ((try? fm.attributesOfItem(atPath: localURL.path)[.size]) as? NSNumber)?.int64Value ?? item.sizeBytes
                    completedBeforeFile += actualSize
                    downloadedURLs.append(localURL)
                }

                try Task.checkCancellation()
                self.updateJob(id: jobID) { j in
                    j.phase = .unpacking(label: "Unpacking \(title)...")
                    j.bytesDone = 0
                    j.bytesTotal = 0
                    j.speedBytesPerSec = 0
                    j.detail = "Extracting disc/archive contents..."
                }

                let primary = Self.choosePrimaryInput(from: downloadedURLs)
                let companions = downloadedURLs.filter { $0 != primary }
                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.unpackWithNesting(
                        primary: primary,
                        companions: companions,
                        destination: extractDir,
                        onPhase: { label in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.phase = .unpacking(label: label)
                                    j.bytesDone = 0
                                    j.bytesTotal = 0
                                    j.detail = ""
                                }
                            }
                        },
                        progress: { done, total, rel in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.bytesDone = Int64(min(done, UInt64(Int64.max)))
                                    j.bytesTotal = Int64(min(total, UInt64(Int64.max)))
                                    j.detail = rel
                                }
                            }
                        }
                    )
                }.value

                try? fm.removeItem(at: cacheDir)

                try await self.inspectAndRoute(
                    jobID: jobID,
                    title: title,
                    extractedDir: extractDir,
                    summaryText: result.summary,
                    discCount: result.discCount,
                    appendToPendingID: appendToPendingID,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            } catch is CancellationError {
                self.updateJob(id: jobID) { j in
                    j.phase = .cancelled
                    j.speedBytesPerSec = 0
                    j.detail = "Paused. Tap Resume to continue from saved .part files."
                }
            } catch {
                try? fm.removeItem(at: extractDir)
                self.updateJob(id: jobID) { j in
                    j.phase = .failed(error.localizedDescription)
                    j.speedBytesPerSec = 0
                    j.detail = error.localizedDescription
                }
            }
        }
    }

    func startRemoteFolderInstall(
        title: String,
        folder: RemoteItem,
        server: RemoteWebDAVServer,
        password: String,
        appendToPendingID: UUID? = nil,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration,
        bcd: BCDHandoffStore
    ) {
        currentTask?.cancel()
        lastSpec = .remoteFolder(title: title, folder: folder, server: server, appendToPendingID: appendToPendingID)
        persistSavedJob(SavedJobRecord(
            kind: .remoteFolder,
            title: title,
            server: server,
            items: [.init(name: folder.name, urlString: folder.url.absoluteString, isDirectory: true, sizeBytes: folder.sizeBytes)],
            appendToPendingID: appendToPendingID,
            bytesTotal: 0
        ))

        let jobID = UUID()
        speedAnchorTime = CFAbsoluteTimeGetCurrent()
        speedAnchorBytes = 0

        job = ActiveJob(
            id: jobID,
            title: title,
            phase: .downloading(file: folder.name, index: 1, count: 1),
            bytesDone: 0,
            bytesTotal: 0,
            speedBytesPerSec: 0,
            detail: "Listing remote folder...",
            stagedTempPath: nil,
            detectedEngineName: nil,
            isPlayableEngine: false,
            installerInfo: nil,
            appendToPendingID: appendToPendingID
        )
        beginPowerGuards()

        currentTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor in
                    self.endPowerGuards()
                    self.refreshCacheSize()
                }
            }

            let folderDir = Self.remoteCacheRoot
                .appendingPathComponent("folder-\(BCDHandoffStore.sanitizeFolderName(title))", isDirectory: true)
            do {
                let remoteFiles = try await WebDAVBrowserClient.listRecursiveFiles(
                    folderURL: folder.url,
                    server: server,
                    password: password
                )
                guard !remoteFiles.isEmpty else {
                    throw NSError(domain: "ShioriRemote", code: 2, userInfo: [NSLocalizedDescriptionKey: "Remote folder is empty."])
                }
                let total = remoteFiles.reduce(Int64(0)) { $0 + max(0, $1.item.sizeBytes) }
                try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
                Self.ensureExcludedFromBackup(folderDir)

                var doneBefore: Int64 = 0
                for (idx, entry) in remoteFiles.enumerated() {
                    try Task.checkCancellation()
                    let dst = folderDir.appendingPathComponent(entry.relativePath)
                    self.updateJob(id: jobID) { j in
                        j.phase = .downloading(file: entry.relativePath, index: idx + 1, count: remoteFiles.count)
                        j.bytesTotal = total
                        j.detail = entry.relativePath
                    }
                    let baseDone = doneBefore
                    try await WebDAVBrowserClient.downloadFileResumable(
                        url: entry.item.url,
                        to: dst,
                        expectedSize: entry.item.sizeBytes,
                        server: server,
                        password: password,
                        onStatus: { [weak self] msg in
                            Task { @MainActor in
                                self?.updateJob(id: jobID) { j in j.detail = msg }
                            }
                        }
                    ) { [weak self] w, _ in
                        let agg = baseDone + w
                        Task { @MainActor in
                            self?.recordProgress(jobID: jobID, done: agg, total: max(total, agg))
                        }
                    }
                    let actualSize = ((try? FileManager.default.attributesOfItem(atPath: dst.path)[.size]) as? NSNumber)?.int64Value ?? max(0, entry.item.sizeBytes)
                    doneBefore += actualSize
                }

                let nestedRes = try await Task.detached(priority: .userInitiated) {
                    try Self.expandNestedContents(
                        in: folderDir,
                        maxDepth: 3,
                        initialSummary: "\(remoteFiles.count) files downloaded",
                        onPhase: { label in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.phase = .unpacking(label: label)
                                    j.bytesDone = 0
                                    j.bytesTotal = 0
                                    j.detail = ""
                                }
                            }
                        },
                        progress: { done, total, rel in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.bytesDone = Int64(min(done, UInt64(Int64.max)))
                                    j.bytesTotal = Int64(min(total, UInt64(Int64.max)))
                                    j.detail = rel
                                }
                            }
                        }
                    )
                }.value

                try await self.inspectAndRoute(
                    jobID: jobID,
                    title: title,
                    extractedDir: folderDir,
                    summaryText: nestedRes.summary,
                    discCount: nestedRes.discCount,
                    appendToPendingID: appendToPendingID,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            } catch is CancellationError {
                self.updateJob(id: jobID) { j in
                    j.phase = .cancelled
                    j.speedBytesPerSec = 0
                    j.detail = "Paused. Tap Resume to continue downloaded files."
                }
            } catch {
                self.updateJob(id: jobID) { j in
                    j.phase = .failed(error.localizedDescription)
                    j.speedBytesPerSec = 0
                    j.detail = error.localizedDescription
                }
            }
        }
    }

    func startLocalDiscOrArchiveInstall(
        urls: [URL],
        appendToPendingID: UUID? = nil,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration,
        bcd: BCDHandoffStore
    ) {
        guard !urls.isEmpty else { return }
        currentTask?.cancel()
        clearSavedJob()
        lastSpec = .localFiles(urls: urls, appendToPendingID: appendToPendingID)

        let primaryHint = Self.choosePrimaryInput(from: urls)
        let title = LocalGameImporter.cleanDisplayName(from: primaryHint.lastPathComponent)
        let jobID = UUID()
        job = ActiveJob(
            id: jobID,
            title: title,
            phase: .unpacking(label: "Unpacking \(primaryHint.lastPathComponent)..."),
            bytesDone: 0,
            bytesTotal: 0,
            speedBytesPerSec: 0,
            detail: "Opening local file(s)...",
            stagedTempPath: nil,
            detectedEngineName: nil,
            isPlayableEngine: false,
            installerInfo: nil,
            appendToPendingID: appendToPendingID
        )
        beginPowerGuards()

        currentTask = Task { [weak self] in
            guard let self else { return }
            defer { Task { @MainActor in self.endPowerGuards() } }
            let extractDir = Self.extractTempRoot.appendingPathComponent(jobID.uuidString, isDirectory: true)
            do {
                let scoped = urls.map { $0.startAccessingSecurityScopedResource() }
                defer {
                    for (url, s) in zip(urls, scoped) where s {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let primary = Self.choosePrimaryInput(from: urls)
                let companions = urls.filter { $0 != primary }
                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.unpackWithNesting(
                        primary: primary,
                        companions: companions,
                        destination: extractDir,
                        onPhase: { label in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.phase = .unpacking(label: label)
                                    j.bytesDone = 0
                                    j.bytesTotal = 0
                                    j.detail = ""
                                }
                            }
                        },
                        progress: { done, total, rel in
                            Task { @MainActor in
                                self.updateJob(id: jobID) { j in
                                    j.bytesDone = Int64(min(done, UInt64(Int64.max)))
                                    j.bytesTotal = Int64(min(total, UInt64(Int64.max)))
                                    j.detail = rel
                                }
                            }
                        }
                    )
                }.value

                try await self.inspectAndRoute(
                    jobID: jobID,
                    title: title,
                    extractedDir: extractDir,
                    summaryText: result.summary,
                    discCount: result.discCount,
                    appendToPendingID: appendToPendingID,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: extractDir)
                self.updateJob(id: jobID) { j in
                    j.phase = .cancelled
                    j.detail = "Paused. Tap Resume to unpack again."
                }
            } catch {
                try? FileManager.default.removeItem(at: extractDir)
                self.updateJob(id: jobID) { j in
                    j.phase = .failed(error.localizedDescription)
                    j.detail = error.localizedDescription
                }
            }
        }
    }

    func choosePlayableImport(vndb: VNDBAccountStore, games: GameLibrary, curation: LibraryCuration) {
        guard let current = job, let tempPath = current.stagedTempPath else { return }
        let tempURL = URL(fileURLWithPath: tempPath)
        Task {
            do {
                let game = try await LocalGameImporter.importPreparedFolder(
                    tempURL,
                    title: current.title,
                    vndb: vndb,
                    games: games,
                    curation: curation
                )
                self.lastSpec = nil
                self.clearSavedJob()
                self.updateJob(id: current.id) { j in
                    j.phase = .finishedPlayable(game: game)
                    j.stagedTempPath = nil
                    j.detail = "Imported into Shiori library."
                }
            } catch {
                self.updateJob(id: current.id) { j in
                    j.phase = .failed(error.localizedDescription)
                    j.detail = error.localizedDescription
                }
            }
        }
    }

    func chooseStageForBCD(bcd: BCDHandoffStore) {
        guard let current = job, let tempPath = current.stagedTempPath else { return }
        let tempURL = URL(fileURLWithPath: tempPath)
        do {
            let pending = try bcd.stageExtractedFolder(
                tempURL,
                gameName: current.title,
                installerInfo: current.installerInfo,
                appendTo: current.appendToPendingID,
                discCountOverride: current.discoveredDiscCount
            )
            lastSpec = nil
            clearSavedJob()
            updateJob(id: current.id) { j in
                j.phase = .finishedStagedBCD(pending: pending)
                j.stagedTempPath = nil
                j.detail = pending.isInsideDriveC
                    ? "Staged inside \(bcd.detectedRunner.displayName) drive_c at \(pending.windowsPath)"
                    : "Staged in Documents/Wine-Installers (link Madeira or PlayPort for direct staging)."
            }
        } catch {
            updateJob(id: current.id) { j in
                j.phase = .failed(error.localizedDescription)
                j.detail = error.localizedDescription
            }
        }
    }

    // MARK: - Persistence

    private func persistSavedJob(_ record: SavedJobRecord) {
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: Self.savedJobKey)
        }
    }

    private func clearSavedJob() {
        UserDefaults.standard.removeObject(forKey: Self.savedJobKey)
    }

    private func restoreSavedJob() {
        guard let data = UserDefaults.standard.data(forKey: Self.savedJobKey),
              let rec = try? JSONDecoder().decode(SavedJobRecord.self, from: data) else {
            return
        }
        let items = rec.items.compactMap { s -> RemoteItem? in
            guard let url = URL(string: s.urlString) else { return nil }
            return RemoteItem(name: s.name, url: url, isDirectory: s.isDirectory, sizeBytes: s.sizeBytes, modified: nil)
        }
        guard !items.isEmpty else {
            clearSavedJob()
            return
        }

        let cacheDirName: String
        switch rec.kind {
        case .remoteFiles:
            lastSpec = .remoteFiles(title: rec.title, files: items, server: rec.server, appendToPendingID: rec.appendToPendingID)
            cacheDirName = BCDHandoffStore.sanitizeFolderName(rec.title)
        case .remoteFolder:
            lastSpec = .remoteFolder(title: rec.title, folder: items[0], server: rec.server, appendToPendingID: rec.appendToPendingID)
            cacheDirName = "folder-\(BCDHandoffStore.sanitizeFolderName(rec.title))"
        }
        let cachedBytes = BCDHandoffStore.directorySize(at: Self.remoteCacheRoot.appendingPathComponent(cacheDirName, isDirectory: true))
        job = ActiveJob(
            id: UUID(),
            title: rec.title,
            phase: .cancelled,
            bytesDone: cachedBytes,
            bytesTotal: max(rec.bytesTotal, cachedBytes),
            speedBytesPerSec: 0,
            detail: "Paused. Tap Resume to continue from saved files.",
            stagedTempPath: nil,
            detectedEngineName: nil,
            isPlayableEngine: false,
            installerInfo: nil,
            appendToPendingID: rec.appendToPendingID
        )
    }

    // MARK: - Internal pipeline

    private func recordProgress(jobID: UUID, done: Int64, total: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - speedAnchorTime
        var speed = job?.speedBytesPerSec ?? 0
        if dt >= 0.4 {
            let instant = Double(max(0, done - speedAnchorBytes)) / dt
            speed = speed <= 0 ? instant : (speed * 0.65 + instant * 0.35)
            speedAnchorTime = now
            speedAnchorBytes = done
        }
        updateJob(id: jobID) { j in
            j.bytesDone = done
            j.bytesTotal = total
            j.speedBytesPerSec = speed
        }
    }

    private func inspectAndRoute(
        jobID: UUID,
        title: String,
        extractedDir: URL,
        summaryText: String,
        discCount: Int = 1,
        appendToPendingID: UUID?,
        vndb: VNDBAccountStore,
        games: GameLibrary,
        curation: LibraryCuration,
        bcd: BCDHandoffStore
    ) async throws {
        updateJob(id: jobID) { j in
            j.phase = .inspecting
            j.speedBytesPerSec = 0
            j.detail = "Inspecting contents (\(summaryText))..."
        }

        let contentRoot = Self.unwrapSingleRoot(extractedDir)

        if appendToPendingID != nil {
            let pending = try bcd.stageExtractedFolder(contentRoot, gameName: title, installerInfo: nil, appendTo: appendToPendingID)
            try? FileManager.default.removeItem(at: extractedDir)
            lastSpec = nil
            clearSavedJob()
            updateJob(id: jobID) { j in
                j.phase = .finishedStagedBCD(pending: pending)
                j.detail = "Added Disc \(pending.discCount) to \(pending.gameName)."
            }
            return
        }

        let engineMatch = await Task.detached { EngineDetection.detect(gameRoot: contentRoot) }.value
        let installerInfo = await Task.detached { BCDHandoffStore.detectInstaller(in: contentRoot) }.value
        let bestTitle = (installerInfo?.displayTitle?.isEmpty == false) ? installerInfo!.displayTitle! : title
        let engineLabel = engineMatch.map { EngineDetection.displayName(for: $0.engine) }
        let isPlayable = engineMatch.map { BCDHandoffStore.playableEngineIDs.contains($0.engine) } ?? false

        if let engineLabel, isPlayable, let installerInfo {
            updateJob(id: jobID) { j in
                j.title = bestTitle
                j.stagedTempPath = contentRoot.path
                j.detectedEngineName = engineLabel
                j.isPlayableEngine = true
                j.installerInfo = installerInfo
                j.discoveredDiscCount = discCount
                j.phase = .needsChoice
                j.detail = "Found \(engineLabel) files AND a Windows installer (\(installerInfo.signals.joined(separator: ", ")))."
            }
            return
        }

        if let engineLabel, isPlayable {
            let game = try await LocalGameImporter.importPreparedFolder(
                contentRoot,
                title: bestTitle,
                vndb: vndb,
                games: games,
                curation: curation
            )
            try? FileManager.default.removeItem(at: extractedDir)
            lastSpec = nil
            clearSavedJob()
            updateJob(id: jobID) { j in
                j.title = bestTitle
                j.detectedEngineName = engineLabel
                j.isPlayableEngine = true
                j.phase = .finishedPlayable(game: game)
                j.detail = "\(engineLabel) game imported (\(summaryText))."
            }
            return
        }

        if let installerInfo {
            let pending = try bcd.stageExtractedFolder(contentRoot, gameName: bestTitle, installerInfo: installerInfo, discCountOverride: discCount)
            try? FileManager.default.removeItem(at: extractedDir)
            lastSpec = nil
            clearSavedJob()
            updateJob(id: jobID) { j in
                j.title = bestTitle
                j.detectedEngineName = engineLabel
                j.installerInfo = installerInfo
                j.discoveredDiscCount = discCount
                j.phase = .finishedStagedBCD(pending: pending)
                j.detail = pending.isInsideDriveC
                    ? "Windows installer staged in \(bcd.detectedRunner.displayName) drive_c."
                    : "Windows installer staged in Documents/Wine-Installers."
            }
            return
        }

        let note = engineLabel.map { "Detected \($0) (not playable in Shiori yet)" } ?? "No direct Shiori engine found"
        let fallbackInfo = BCDInstallerInfo(executableRelPath: "", displayTitle: bestTitle, signals: ["manual"])
        let pending = try bcd.stageExtractedFolder(contentRoot, gameName: bestTitle, installerInfo: fallbackInfo, discCountOverride: discCount)
        try? FileManager.default.removeItem(at: extractedDir)
        lastSpec = nil
        clearSavedJob()
        updateJob(id: jobID) { j in
            j.title = bestTitle
            j.detectedEngineName = engineLabel
            j.phase = .finishedStagedBCD(pending: pending)
            j.detail = "\(note) - staged for Wine runner / Files inspection (\(summaryText))."
        }
    }

    private func beginPowerGuards() {
        UIApplication.shared.isIdleTimerDisabled = true
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "ShioriRemoteInstall") { [weak self] in
                Task { @MainActor in self?.endBackgroundTaskOnly() }
            }
        }
    }

    private func endBackgroundTaskOnly() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    private func endPowerGuards() {
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTaskOnly()
    }

    private func updateJob(id: UUID, _ mutate: (inout ActiveJob) -> Void) {
        guard var current = job, current.id == id else { return }
        mutate(&current)
        job = current
    }

    private static func ensureExcludedFromBackup(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    private static func freeBytes(at url: URL) -> Int64? {
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            return v
        }
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            return Int64(v)
        }
        return nil
    }

    nonisolated static func choosePrimaryInput(from urls: [URL]) -> URL {
        let priority = ["mds", "cue", "iso", "mdf", "bin", "zip", "7z", "rar"]
        for ext in priority {
            if let hit = urls.first(where: { $0.pathExtension.lowercased() == ext }) { return hit }
        }
        return urls[0]
    }

    struct NestedUnpackResult: Sendable {
        let summary: String
        let discCount: Int
    }

    private struct LocalInputGroup {
        let primary: URL
        let companions: [URL]
        var allFiles: [URL] { [primary] + companions }
    }

    nonisolated private static let benignSidecarExts: Set<String> = [
        "txt", "nfo", "diz", "md5", "sha1", "sha256", "sfv", "url", "log",
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "pdf", "doc", "docx", "rtf", "m3u", "ccd", "sub"
    ]

    private final class ProgressGate: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CFAbsoluteTime = 0
        func allow(force: Bool = false) -> Bool {
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            let ok = force || (now - last >= 0.15)
            if ok { last = now }
            lock.unlock()
            return ok
        }
    }

    nonisolated static func unpackWithNesting(
        primary: URL,
        companions: [URL],
        destination: URL,
        onPhase: @escaping @Sendable (String) -> Void,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ file: String) -> Void
    ) throws -> NestedUnpackResult {
        let gate = ProgressGate()
        let throttled: (_ done: UInt64, _ total: UInt64, _ file: String) -> Void = { done, total, file in
            if gate.allow(force: total > 0 && done >= total) {
                progress(done, total, file)
            }
        }
        onPhase("Unpacking \(primary.lastPathComponent)...")
        let initial = try unpackToFolder(primary: primary, companions: companions, destination: destination, progress: throttled)
        return try expandNestedContents(
            in: destination,
            maxDepth: 3,
            initialSummary: initial,
            onPhase: onPhase,
            progress: throttled
        )
    }

    nonisolated static func expandNestedContents(
        in root: URL,
        maxDepth: Int,
        initialSummary: String,
        onPhase: @escaping @Sendable (String) -> Void,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ file: String) -> Void
    ) throws -> NestedUnpackResult {
        let fm = FileManager.default
        var currentSummary = initialSummary
        var discCount = 1

        for depth in 0 ..< maxDepth {
            try Task.checkCancellation()
            let inspectRoot = unwrapSingleRoot(root)

            if let match = EngineDetection.detect(gameRoot: inspectRoot),
               BCDHandoffStore.playableEngineIDs.contains(match.engine) {
                break
            }
            if BCDHandoffStore.detectInstaller(in: inspectRoot) != nil {
                break
            }

            let discGroups = findNestedDiscGroups(in: inspectRoot)
            if !discGroups.isEmpty {
                if discGroups.count == 1 {
                    let group = discGroups[0]
                    onPhase("Unpacking nested disc \(group.primary.lastPathComponent)...")
                    let tempOut = root.appendingPathComponent("__nested_disc_\(depth)_\(UUID().uuidString)", isDirectory: true)
                    let inner = try unpackToFolder(primary: group.primary, companions: group.companions, destination: tempOut, progress: progress)
                    for u in group.allFiles { try? fm.removeItem(at: u) }
                    let innerRoot = unwrapSingleRoot(tempOut)
                    try mergeDirectoryContents(from: innerRoot, into: inspectRoot, fm: fm)
                    try? fm.removeItem(at: tempOut)
                    currentSummary = "\(currentSummary) -> \(inner)"
                    continue
                } else {
                    discCount = max(discCount, discGroups.count)
                    var extractedParts: [String] = []
                    for (idx, group) in discGroups.enumerated() {
                        try Task.checkCancellation()
                        let discNum = idx + 1
                        onPhase("Unpacking disc \(discNum)/\(discGroups.count): \(group.primary.lastPathComponent)...")
                        let parentDir = group.primary.deletingLastPathComponent()
                        let discDir = (parentDir.standardizedFileURL.path != inspectRoot.standardizedFileURL.path)
                            ? parentDir
                            : inspectRoot.appendingPathComponent("Disc\(discNum)", isDirectory: true)
                        let tempOut = root.appendingPathComponent("__nested_disc_\(discNum)_\(UUID().uuidString)", isDirectory: true)
                        let inner = try unpackToFolder(primary: group.primary, companions: group.companions, destination: tempOut, progress: progress)
                        for u in group.allFiles { try? fm.removeItem(at: u) }
                        try fm.createDirectory(at: discDir, withIntermediateDirectories: true)
                        let innerRoot = unwrapSingleRoot(tempOut)
                        try mergeDirectoryContents(from: innerRoot, into: discDir, fm: fm)
                        try? fm.removeItem(at: tempOut)
                        extractedParts.append("Disc\(discNum): \(inner)")
                    }
                    currentSummary = "\(currentSummary) -> \(extractedParts.joined(separator: ", "))"
                    break
                }
            }

            let archiveGroups = findWrapperArchiveGroups(in: inspectRoot)
            if !archiveGroups.isEmpty {
                var innerSummaries: [String] = []
                for (idx, group) in archiveGroups.enumerated() {
                    try Task.checkCancellation()
                    onPhase("Unpacking nested archive (\(idx + 1)/\(archiveGroups.count)): \(group.primary.lastPathComponent)...")
                    let tempOut = root.appendingPathComponent("__nested_arch_\(depth)_\(idx)_\(UUID().uuidString)", isDirectory: true)
                    let inner = try unpackToFolder(primary: group.primary, companions: group.companions, destination: tempOut, progress: progress)
                    for u in group.allFiles { try? fm.removeItem(at: u) }
                    let targetDir = archiveGroups.count == 1 ? inspectRoot : group.primary.deletingPathExtension()
                    try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    let innerRoot = unwrapSingleRoot(tempOut)
                    try mergeDirectoryContents(from: innerRoot, into: targetDir, fm: fm)
                    try? fm.removeItem(at: tempOut)
                    innerSummaries.append(inner)
                }
                currentSummary = "\(currentSummary) -> \(innerSummaries.joined(separator: ", "))"
                continue
            }

            break
        }

        return NestedUnpackResult(summary: currentSummary, discCount: discCount)
    }

    nonisolated private static func findNestedDiscGroups(in root: URL) -> [LocalInputGroup] {
        let fm = FileManager.default
        var candidateFiles: [URL] = []

        func scan(_ dir: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                let name = item.lastPathComponent
                if name == "__MACOSX" || name.hasPrefix("__nested_") { continue }
                if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    if depth < 2 { scan(item, depth: depth + 1) }
                } else {
                    candidateFiles.append(item)
                }
            }
        }
        scan(root, depth: 0)

        var usedPaths: Set<String> = []
        var groups: [LocalInputGroup] = []
        func markUsed(_ urls: [URL]) { for u in urls { usedPaths.insert(u.standardizedFileURL.path.lowercased()) } }
        func isUsed(_ u: URL) -> Bool { usedPaths.contains(u.standardizedFileURL.path.lowercased()) }

        let sortedFiles = candidateFiles.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        for mds in sortedFiles where mds.pathExtension.lowercased() == "mds" && !isUsed(mds) {
            let dir = mds.deletingLastPathComponent().standardizedFileURL.path.lowercased()
            let stem = mds.deletingPathExtension().lastPathComponent.lowercased()
            let comps = sortedFiles.filter { f in
                !isUsed(f) && f != mds &&
                f.deletingLastPathComponent().standardizedFileURL.path.lowercased() == dir &&
                f.deletingPathExtension().lastPathComponent.lowercased() == stem &&
                isMDFOrSplit(f.pathExtension.lowercased())
            }
            if !comps.isEmpty {
                let g = LocalInputGroup(primary: mds, companions: comps)
                markUsed(g.allFiles)
                groups.append(g)
            }
        }

        for cue in sortedFiles where cue.pathExtension.lowercased() == "cue" && !isUsed(cue) {
            let dir = cue.deletingLastPathComponent().standardizedFileURL.path.lowercased()
            let stem = cue.deletingPathExtension().lastPathComponent.lowercased()
            var comps: [URL] = []
            if let data = try? Data(contentsOf: cue) {
                let refs = WebDAVBrowserClient.parseCueReferencedFiles(WebDAVBrowserClient.decodeTextBestEffort(data))
                for r in refs {
                    let leaf = (r.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
                    if let hit = sortedFiles.first(where: {
                        !isUsed($0) &&
                        $0.deletingLastPathComponent().standardizedFileURL.path.lowercased() == dir &&
                        $0.lastPathComponent.lowercased() == leaf
                    }) { comps.append(hit) }
                }
            }
            if comps.isEmpty {
                comps = sortedFiles.filter {
                    !isUsed($0) &&
                    $0.deletingLastPathComponent().standardizedFileURL.path.lowercased() == dir &&
                    $0.deletingPathExtension().lastPathComponent.lowercased() == stem &&
                    $0.pathExtension.lowercased() == "bin"
                }
            }
            if !comps.isEmpty {
                let g = LocalInputGroup(primary: cue, companions: comps)
                markUsed(g.allFiles)
                groups.append(g)
            }
        }

        for f in sortedFiles where !isUsed(f) {
            let ext = f.pathExtension.lowercased()
            guard ext == "iso" || ext == "mdf" else { continue }
            let dir = f.deletingLastPathComponent().standardizedFileURL.path.lowercased()
            let stem = f.deletingPathExtension().lastPathComponent.lowercased()
            let comps = sortedFiles.filter { c in
                !isUsed(c) && c != f &&
                c.deletingLastPathComponent().standardizedFileURL.path.lowercased() == dir &&
                c.deletingPathExtension().lastPathComponent.lowercased() == stem &&
                (ext == "mdf" ? isMDFOrSplit(c.pathExtension.lowercased()) : isNumberedSplitExt(c.pathExtension.lowercased(), prefix: "i"))
            }
            let g = LocalInputGroup(primary: f, companions: comps)
            markUsed(g.allFiles)
            groups.append(g)
        }

        return groups
    }

    nonisolated private static func findWrapperArchiveGroups(in root: URL) -> [LocalInputGroup] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [URL] = []
        for item in items {
            let name = item.lastPathComponent
            if name == "__MACOSX" || name.hasPrefix("__nested_") { continue }
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return [] }
            files.append(item)
        }

        var archiveCandidates: [URL] = []
        for f in files {
            let lower = f.lastPathComponent.lowercased()
            let ext = f.pathExtension.lowercased()
            if benignSidecarExts.contains(ext) { continue }
            if ext == "zip" || ext == "7z" || ext == "rar" ||
               lower.hasSuffix(".001") || isSplitArchiveTail(lower) {
                archiveCandidates.append(f)
            } else {
                return []
            }
        }
        guard !archiveCandidates.isEmpty else { return [] }

        let sorted = archiveCandidates.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var used: Set<String> = []
        var groups: [LocalInputGroup] = []
        for f in sorted {
            let key = f.standardizedFileURL.path.lowercased()
            if used.contains(key) { continue }
            let lower = f.lastPathComponent.lowercased()
            if lower.hasSuffix(".001") {
                let prefix = String(lower.dropLast(3))
                let comps = sorted.filter { $0 != f && $0.lastPathComponent.lowercased().hasPrefix(prefix) }
                let g = LocalInputGroup(primary: f, companions: comps)
                for u in g.allFiles { used.insert(u.standardizedFileURL.path.lowercased()) }
                groups.append(g)
            } else if let range = lower.range(of: #"\.part0*1\.rar$"#, options: .regularExpression) {
                let prefix = String(lower[..<range.lowerBound]) + ".part"
                let comps = sorted.filter { $0 != f && $0.lastPathComponent.lowercased().hasPrefix(prefix) }
                let g = LocalInputGroup(primary: f, companions: comps)
                for u in g.allFiles { used.insert(u.standardizedFileURL.path.lowercased()) }
                groups.append(g)
            } else if !isSplitArchiveTail(lower) {
                used.insert(key)
                groups.append(LocalInputGroup(primary: f, companions: []))
            }
        }
        return groups
    }

    nonisolated private static func isMDFOrSplit(_ ext: String) -> Bool {
        ext == "mdf" || isNumberedSplitExt(ext, prefix: "md") || isNumberedSplitExt(ext, prefix: "m")
    }

    nonisolated private static func isNumberedSplitExt(_ ext: String, prefix: String) -> Bool {
        guard ext.hasPrefix(prefix) else { return false }
        let tail = ext.dropFirst(prefix.count)
        return !tail.isEmpty && tail.allSatisfy(\.isNumber)
    }

    nonisolated private static func isSplitArchiveTail(_ lowerName: String) -> Bool {
        if lowerName.range(of: #"\.(7z|zip|rar)\.(?!001$)\d{3}$"#, options: .regularExpression) != nil { return true }
        if let range = lowerName.range(of: #"\.part\d+\.rar$"#, options: .regularExpression) {
            let match = String(lowerName[range])
            if match != ".part1.rar" && match != ".part01.rar" && match != ".part001.rar" { return true }
        }
        return false
    }

    nonisolated private static func mergeDirectoryContents(from src: URL, into dst: URL, fm: FileManager) throws {
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        for child in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) {
            let target = dst.appendingPathComponent(child.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
            try fm.moveItem(at: child, to: target)
        }
    }

    nonisolated static func unpackToFolder(
        primary: URL,
        companions: [URL],
        destination: URL,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ file: String) -> Void
    ) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let ext = primary.pathExtension.lowercased()
        let lower = primary.lastPathComponent.lowercased()

        if DiscImageExtractor.supportedExtensions.contains(ext) {
            let summary = try DiscImageExtractor.extract(primaryURL: primary, companions: companions, to: destination) { w, t, file in
                progress(w, t, file)
            }
            return "\(summary.filesystem), \(summary.fileCount) files"
        }

        if ext == "zip" {
            do {
                let count = try ZipExtractor.extract(primary, to: destination) { w, t, file in
                    progress(w, t, file)
                }
                return "ZIP, \(count) files"
            } catch {
                guard ArchiveExtractor.isAvailable else { throw error }
                try? fm.removeItem(at: destination)
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                let files = try ArchiveExtractor.extract(primary, to: destination) { done, total, name in
                    progress(UInt64(max(0, done)), UInt64(max(0, total)), name)
                }
                return "ZIP (libarchive), \(files.count) files"
            }
        }

        if ext == "7z" || ext == "rar" || lower.hasSuffix(".001") {
            guard ArchiveExtractor.isAvailable else {
                throw NSError(domain: "ShioriUnpack", code: 2, userInfo: [NSLocalizedDescriptionKey: "System libarchive is unavailable on this OS build."])
            }
            let files = try ArchiveExtractor.extract(primary, to: destination) { done, total, name in
                progress(UInt64(max(0, done)), UInt64(max(0, total)), name)
            }
            return "\(ext.uppercased()), \(files.count) files"
        }

        throw NSError(domain: "ShioriUnpack", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported file type: .\(ext)"])
    }

    nonisolated static func unwrapSingleRoot(_ folder: URL) -> URL {
        let fm = FileManager.default
        var current = folder
        for _ in 0 ..< 2 {
            guard let items = try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { break }
            let filtered = items.filter { $0.lastPathComponent != "__MACOSX" }
            if filtered.count == 1, (try? filtered[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                current = filtered[0]
            } else {
                break
            }
        }
        return current
    }
}
#endif
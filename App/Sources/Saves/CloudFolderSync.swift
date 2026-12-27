// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// Bidirectional cloud sync for saves, thumbnails, and `shiori_playtime.json`
/// supporting both Google Drive (API v3) and WebDAV, with optional `SHENC1` AES-256 encryption.
enum CloudFolderSync {
    struct Outcome: Sendable {
        var uploaded: Int = 0
        var downloaded: Int = 0
        var mergedPlaytime: Bool = false
        var skippedEncrypted: Int = 0
        var skippedPlaintext: Int = 0

        var summary: String {
            var parts: [String] = []
            if uploaded > 0 { parts.append("uploaded \(uploaded)") }
            if downloaded > 0 { parts.append("downloaded \(downloaded)") }
            if mergedPlaytime { parts.append("merged playtime") }
            if skippedEncrypted > 0 { parts.append("\(skippedEncrypted) encrypted skipped") }
            if skippedPlaintext > 0 { parts.append("\(skippedPlaintext) plaintext skipped") }
            return parts.isEmpty ? "Up to date" : parts.joined(separator: ", ")
        }
    }

    enum SyncError: LocalizedError {
        case invalidConfig
        case badURL(String)
        case httpError(Int, String)
        case missingPassphrase

        var errorDescription: String? {
            switch self {
            case .invalidConfig: "Cloud Sync isn't configured completely. Check Settings."
            case let .badURL(s): "Invalid WebDAV URL: \(s)"
            case let .httpError(code, msg):
                if code == 401 || code == 403 { "Authentication failed (HTTP \(code))." }
                else { "Cloud error HTTP \(code): \(msg)" }
            case .missingPassphrase: "Cloud files are encrypted. Enable encryption and enter your passphrase."
            }
        }
    }

    struct RemoteEntry {
        let id: String?
        let name: String
        let isCollection: Bool
        let size: Int64
        let modified: Date?
        let tag: String? // ETag (WebDAV) or md5Checksum (Google Drive)
    }

    private struct LedgerEntry: Codable {
        var localMtime: Double
        var localSize: Int64
        var remoteModified: Double?
        var remoteTag: String?
        var encrypted: Bool
    }

    private struct Ledger: Codable {
        var files: [String: LedgerEntry] = [:]
    }

    private static let ignoredNames: Set<String> = [
        "artemis_debug.log", ".ds_store", "thumbs.db", "webdav_ledger.json", "cloud_ledger.json"
    ]
    private static let ignoredDirs: Set<String> = [
        "conflicts", "sync", ".stversions", ".stfolder"
    ]

    nonisolated static func testConnection(config: CloudSyncSnapshot) async -> Result<String, Error> {
        guard config.isValid else { return .failure(SyncError.invalidConfig) }
        do {
            if config.provider.isGoogleDrive {
                let transport = GoogleDriveTransport(config: config)
                return .success(try await transport.testConnection())
            } else {
                let transport = WebDAVTransport(config: config)
                return .success(try await transport.testConnection())
            }
        } catch {
            return .failure(error)
        }
    }

    nonisolated static func hasPendingPush(savesFolder: URL, encrypt: Bool) -> Bool {
        let ledgerURL = savesFolder.appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("cloud_ledger.json")
        let ledger = loadLedger(from: ledgerURL)
        let local = listLocalFiles(in: savesFolder)
        for (name, info) in local {
            guard let prev = ledger.files[name], prev.encrypted == encrypt else { return true }
            if abs(info.mtime - prev.localMtime) > 1.5 || info.size != prev.localSize { return true }
        }
        return false
    }

    nonisolated static func sync(savesFolder: URL, gameKey: String, direction: SaveSync.Direction,
                                 config: CloudSyncSnapshot? = nil) async -> Result<Outcome, Error> {
        let cfg = config ?? CloudSyncConfig.snapshot()
        guard cfg.isValid else { return .failure(SyncError.invalidConfig) }
        if cfg.encrypt && cfg.passphrase.isEmpty { return .failure(SyncError.missingPassphrase) }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: savesFolder, withIntermediateDirectories: true)

            let transport: any RemoteTransport = cfg.provider.isGoogleDrive
                ? GoogleDriveTransport(config: cfg)
                : WebDAVTransport(config: cfg)

            let gameFolderID = try await transport.ensureGameFolder(gameKey: gameKey)
            let remoteList = try await transport.listFiles(in: gameFolderID, gameKey: gameKey)

            var remoteByLogical: [String: RemoteEntry] = [:]
            var outcome = Outcome()

            for entry in remoteList where !entry.isCollection {
                let lower = entry.name.lowercased()
                if ignoredNames.contains(lower) || lower.hasSuffix(".tmp") || lower.hasSuffix(".part") { continue }
                let isEnc = ShioriCrypto.isEncryptedFileName(entry.name)
                if cfg.encrypt && !isEnc { outcome.skippedPlaintext += 1; continue }
                if !cfg.encrypt && isEnc { outcome.skippedEncrypted += 1; continue }
                let logical = isEnc ? String(entry.name.dropLast(ShioriCrypto.encryptedExtension.count + 1)) : entry.name
                remoteByLogical[logical] = entry
            }

            let ledgerURL = savesFolder.appendingPathComponent("sync", isDirectory: true)
                .appendingPathComponent("cloud_ledger.json")
            var ledger = loadLedger(from: ledgerURL)
            let localFiles = listLocalFiles(in: savesFolder)
            let allLogical = Set(localFiles.keys).union(remoteByLogical.keys).sorted()
            var ledgerDirty = false

            for logical in allLogical {
                let localInfo = localFiles[logical]
                let remoteInfo = remoteByLogical[logical]
                let prev = ledger.files[logical]
                let remoteName = cfg.encrypt ? (logical + "." + ShioriCrypto.encryptedExtension) : logical
                let localURL = savesFolder.appendingPathComponent(logical)

                let localChanged: Bool = {
                    guard let l = localInfo else { return false }
                    guard let p = prev, p.encrypted == cfg.encrypt else { return true }
                    return abs(l.mtime - p.localMtime) > 1.5 || l.size != p.localSize
                }()

                let remoteChanged: Bool = {
                    guard let r = remoteInfo else { return false }
                    guard let p = prev, p.encrypted == cfg.encrypt else { return true }
                    if let tag = r.tag, let prevTag = p.remoteTag, !tag.isEmpty, !prevTag.isEmpty {
                        return tag != prevTag
                    }
                    if let rm = r.modified?.timeIntervalSince1970, let pm = p.remoteModified {
                        return abs(rm - pm) > 2.0
                    }
                    return r.size != (p.localSize + (cfg.encrypt ? 76 : 0))
                }()

                let isPlaytime = logical.lowercased() == PlaytimeTracker.fileName

                if localInfo != nil && remoteInfo == nil {
                    guard direction != .pull else { continue }
                    let plain = try Data(contentsOf: localURL)
                    let payload = cfg.encrypt ? try ShioriCrypto.encrypt(plain, passphrase: cfg.passphrase) : plain
                    let upEntry = try await transport.upload(data: payload, name: remoteName, existingID: nil, folderID: gameFolderID, gameKey: gameKey)
                    ledger.files[logical] = LedgerEntry(
                        localMtime: localInfo!.mtime,
                        localSize: Int64(plain.count),
                        remoteModified: upEntry.modified?.timeIntervalSince1970,
                        remoteTag: upEntry.tag,
                        encrypted: cfg.encrypt
                    )
                    ledgerDirty = true
                    outcome.uploaded += 1
                } else if localInfo == nil && remoteInfo != nil {
                    guard direction != .push else { continue }
                    let raw = try await transport.download(entry: remoteInfo!, folderID: gameFolderID, gameKey: gameKey)
                    let plain = cfg.encrypt ? try ShioriCrypto.decrypt(raw, passphrase: cfg.passphrase) : raw
                    try plain.write(to: localURL, options: .atomic)
                    ledger.files[logical] = LedgerEntry(
                        localMtime: fileMtime(localURL),
                        localSize: Int64(plain.count),
                        remoteModified: remoteInfo?.modified?.timeIntervalSince1970,
                        remoteTag: remoteInfo?.tag,
                        encrypted: cfg.encrypt
                    )
                    ledgerDirty = true
                    outcome.downloaded += 1
                } else if let l = localInfo, let r = remoteInfo {
                    if !localChanged && !remoteChanged { continue }

                    if isPlaytime {
                        let localData = try Data(contentsOf: localURL)
                        let remoteRaw = try await transport.download(entry: r, folderID: gameFolderID, gameKey: gameKey)
                        let remotePlain = cfg.encrypt ? try ShioriCrypto.decrypt(remoteRaw, passphrase: cfg.passphrase) : remoteRaw
                        let merged = mergePlaytime(local: localData, remote: remotePlain)
                        let writeLocal = (merged != localData) && (direction != .push)
                        let writeRemote = (merged != remotePlain) && (direction != .pull)
                        if writeLocal { try merged.write(to: localURL, options: .atomic) }
                        var updatedEntry = r
                        if writeRemote {
                            let payload = cfg.encrypt ? try ShioriCrypto.encrypt(merged, passphrase: cfg.passphrase) : merged
                            updatedEntry = try await transport.upload(data: payload, name: remoteName, existingID: r.id, folderID: gameFolderID, gameKey: gameKey)
                            outcome.uploaded += 1
                        } else if writeLocal {
                            outcome.downloaded += 1
                        }
                        if writeLocal || writeRemote { outcome.mergedPlaytime = true }
                        ledger.files[logical] = LedgerEntry(
                            localMtime: fileMtime(localURL),
                            localSize: Int64(merged.count),
                            remoteModified: updatedEntry.modified?.timeIntervalSince1970,
                            remoteTag: updatedEntry.tag,
                            encrypted: cfg.encrypt
                        )
                        ledgerDirty = true
                        continue
                    }

                    let remoteTime = r.modified?.timeIntervalSince1970 ?? 0
                    let pushWins = (localChanged && !remoteChanged) || (localChanged && remoteChanged && l.mtime >= remoteTime)

                    if pushWins {
                        guard direction != .pull else { continue }
                        let plain = try Data(contentsOf: localURL)
                        let payload = cfg.encrypt ? try ShioriCrypto.encrypt(plain, passphrase: cfg.passphrase) : plain
                        let upEntry = try await transport.upload(data: payload, name: remoteName, existingID: r.id, folderID: gameFolderID, gameKey: gameKey)
                        ledger.files[logical] = LedgerEntry(
                            localMtime: l.mtime,
                            localSize: Int64(plain.count),
                            remoteModified: upEntry.modified?.timeIntervalSince1970,
                            remoteTag: upEntry.tag,
                            encrypted: cfg.encrypt
                        )
                        ledgerDirty = true
                        outcome.uploaded += 1
                    } else {
                        guard direction != .push else { continue }
                        let raw = try await transport.download(entry: r, folderID: gameFolderID, gameKey: gameKey)
                        let plain = cfg.encrypt ? try ShioriCrypto.decrypt(raw, passphrase: cfg.passphrase) : raw
                        if localChanged && remoteChanged && keepsConflicts(logical) {
                            backupConflict(fileURL: localURL, in: savesFolder)
                        }
                        try plain.write(to: localURL, options: .atomic)
                        ledger.files[logical] = LedgerEntry(
                            localMtime: fileMtime(localURL),
                            localSize: Int64(plain.count),
                            remoteModified: r.modified?.timeIntervalSince1970,
                            remoteTag: r.tag,
                            encrypted: cfg.encrypt
                        )
                        ledgerDirty = true
                        outcome.downloaded += 1
                    }
                }
            }

            if ledgerDirty { saveLedger(ledger, to: ledgerURL) }
            if let gTransport = transport as? GoogleDriveTransport, let newTok = gTransport.refreshedToken {
                await MainActor.run {
                    CloudSyncConfig.googleAccessToken = newTok.accessToken
                    CloudSyncConfig.googleTokenExpiry = newTok.expiry
                }
            }
            return .success(outcome)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Playtime JSON merge

    nonisolated private static func mergePlaytime(local: Data, remote: Data) -> Data {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let lr = try? dec.decode(PlaytimeTracker.Record.self, from: local),
              let rr = try? dec.decode(PlaytimeTracker.Record.self, from: remote) else {
            return local.count >= remote.count ? local : remote
        }
        var devices = lr.devices
        if devices.isEmpty && lr.ipadSeconds > 0 {
            devices["legacy-local"] = PlaytimeTracker.DeviceRecord(seconds: lr.ipadSeconds, lastPlayed: lr.lastPlayed, model: "unknown")
        }
        var rDevices = rr.devices
        if rDevices.isEmpty && rr.ipadSeconds > 0 {
            rDevices["legacy-remote"] = PlaytimeTracker.DeviceRecord(seconds: rr.ipadSeconds, lastPlayed: rr.lastPlayed, model: "unknown")
        }
        var changed = false
        for (id, rd) in rDevices {
            if let ld = devices[id] {
                let sec = max(ld.seconds, rd.seconds)
                let last = max(ld.lastPlayed, rd.lastPlayed)
                if sec != ld.seconds || last != ld.lastPlayed {
                    devices[id] = PlaytimeTracker.DeviceRecord(seconds: sec, lastPlayed: last, model: ld.model.isEmpty ? rd.model : ld.model)
                    changed = true
                }
            } else {
                devices[id] = rd
                changed = true
            }
        }
        let ipadTotal = devices.filter { !$0.key.lowercased().hasPrefix("playnite-") }
            .values.reduce(Int64(0)) { $0 + max(0, $1.seconds) }
        let latest = devices.values.map(\.lastPlayed).max() ?? max(lr.lastPlayed, rr.lastPlayed)
        if !changed && ipadTotal == lr.ipadSeconds && ipadTotal == rr.ipadSeconds { return local }
        let merged = PlaytimeTracker.Record(
            appID: lr.appID,
            steamAppID: lr.steamAppID ?? rr.steamAppID,
            vndbID: lr.vndbID ?? rr.vndbID,
            name: lr.name.isEmpty ? rr.name : lr.name,
            engine: lr.engine ?? rr.engine,
            ipadSeconds: ipadTotal,
            lastPlayed: latest,
            updatedAt: max(lr.updatedAt, rr.updatedAt),
            devices: devices
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? enc.encode(merged)) ?? local
    }

    // MARK: - Local helpers

    nonisolated private static func listLocalFiles(in savesFolder: URL) -> [String: (mtime: Double, size: Int64)] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: savesFolder,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [String: (Double, Int64)] = [:]
        for url in items {
            let name = url.lastPathComponent
            let lower = name.lowercased()
            if ignoredDirs.contains(lower) || ignoredNames.contains(lower) { continue }
            if lower.hasSuffix(".tmp") || lower.hasSuffix(".part") || name.hasPrefix(".shiori_tmp_") || ShioriCrypto.isEncryptedFileName(name) { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let mtime = vals.contentModificationDate?.timeIntervalSince1970,
                  let size = vals.fileSize else { continue }
            map[name] = (mtime, Int64(size))
        }
        return map
    }

    nonisolated private static func fileMtime(_ url: URL) -> Double {
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return vals?.contentModificationDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
    }

    private static let alwaysOverwriteNames: Set<String> = [
        "persistent", "saveg.dat", "system.dat", "global.json", "read.json"
    ]

    nonisolated private static func keepsConflicts(_ name: String) -> Bool {
        let file = (name as NSString).lastPathComponent.lowercased()
        if alwaysOverwriteNames.contains(file) { return false }
        let stem = file.replacingOccurrences(of: "~", with: "")
        return !(stem.hasSuffix("sc.ksd") || stem.hasSuffix("su.ksd") || stem.hasSuffix("_anchor.ksd"))
    }

    nonisolated private static func backupConflict(fileURL: URL, in savesFolder: URL) {
        let fm = FileManager.default
        let dir = savesFolder.appendingPathComponent("conflicts", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = dir.appendingPathComponent("\(fileURL.lastPathComponent).\(stamp).bak")
        try? fm.copyItem(at: fileURL, to: dest)
    }

    nonisolated private static func loadLedger(from url: URL) -> Ledger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder().decode(Ledger.self, from: data) else { return Ledger() }
        return ledger
    }

    nonisolated private static func saveLedger(_ ledger: Ledger, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(ledger) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

private protocol RemoteTransport: Sendable {
    func testConnection() async throws -> String
    func ensureGameFolder(gameKey: String) async throws -> String
    func listFiles(in folderID: String, gameKey: String) async throws -> [CloudFolderSync.RemoteEntry]
    func download(entry: CloudFolderSync.RemoteEntry, folderID: String, gameKey: String) async throws -> Data
    func upload(data: Data, name: String, existingID: String?, folderID: String, gameKey: String) async throws -> CloudFolderSync.RemoteEntry
}

// MARK: - Google Drive Transport (API v3)

private final class GoogleDriveTransport: RemoteTransport, @unchecked Sendable {
    private let config: CloudSyncSnapshot
    private var accessToken: String
    private var tokenExpiry: Date
    private(set) var refreshedToken: (accessToken: String, expiry: Date)?

    init(config: CloudSyncSnapshot) {
        self.config = config
        self.accessToken = config.googleAccessToken
        self.tokenExpiry = config.googleTokenExpiry
    }

    private func validToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, !accessToken.isEmpty, tokenExpiry > Date().addingTimeInterval(30) {
            return accessToken
        }
        let refreshed = try await GoogleDriveClient.refreshAccessToken(
            clientID: config.googleClientID,
            refreshToken: config.googleRefreshToken
        )
        accessToken = refreshed.accessToken
        tokenExpiry = refreshed.expiry
        refreshedToken = refreshed
        return accessToken
    }

    private func authedData(for buildRequest: (String) -> URLRequest) async throws -> (Int, Data) {
        let token = try await validToken(forceRefresh: false)
        var req = buildRequest(token)
        let (data, resp) = try await URLSession.shared.data(for: req)
        var status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            let fresh = try await validToken(forceRefresh: true)
            req = buildRequest(fresh)
            let (data2, resp2) = try await URLSession.shared.data(for: req)
            status = (resp2 as? HTTPURLResponse)?.statusCode ?? 0
            return (status, data2)
        }
        return (status, data)
    }

    func testConnection() async throws -> String {
        let tok = try await validToken(forceRefresh: false)
        let email = try? await GoogleDriveClient.fetchEmail(accessToken: tok)
        if let rootID = try await findFolder(name: config.remoteRoot, parentID: "root") {
            let who = email.map { " (\($0))" } ?? ""
            return "Connected to Google Drive\(who). Folder '/\(config.remoteRoot)' exists (id \(rootID.prefix(8))...)."
        }
        let who = email.map { " (\($0))" } ?? ""
        return "Connected to Google Drive\(who). Folder '/\(config.remoteRoot)' will be created on first sync."
    }

    func ensureGameFolder(gameKey: String) async throws -> String {
        let rootID = try await findOrCreateFolder(name: config.remoteRoot, parentID: "root")
        return try await findOrCreateFolder(name: gameKey, parentID: rootID)
    }

    func listFiles(in folderID: String, gameKey: String) async throws -> [CloudFolderSync.RemoteEntry] {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: "'\(escapeQuery(folderID))' in parents and trashed = false"),
            URLQueryItem(name: "fields", value: "files(id,name,size,modifiedTime,md5Checksum,mimeType)"),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "pageSize", value: "1000")
        ]
        let (status, data) = try await authedData { token in
            var r = URLRequest(url: comps.url!, timeoutInterval: 25)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }
        guard (200 ... 299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = json["files"] as? [[String: Any]] else {
            throw GoogleDriveClient.DriveError.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }
        return files.compactMap { f -> CloudFolderSync.RemoteEntry? in
            guard let id = f["id"] as? String, let name = f["name"] as? String else { return nil }
            let mime = (f["mimeType"] as? String) ?? ""
            let isDir = mime == "application/vnd.google-apps.folder"
            let size = Int64((f["size"] as? String) ?? "") ?? (f["size"] as? Int64) ?? 0
            let mod = (f["modifiedTime"] as? String).flatMap(Self.parseRFC3339)
            let md5 = f["md5Checksum"] as? String
            return .init(id: id, name: name, isCollection: isDir, size: size, modified: mod, tag: md5)
        }
    }

    func download(entry: CloudFolderSync.RemoteEntry, folderID: String, gameKey: String) async throws -> Data {
        guard let fileID = entry.id else { throw CloudFolderSync.SyncError.httpError(404, "Missing Drive file ID") }
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)?alt=media")!
        let (status, data) = try await authedData { token in
            var r = URLRequest(url: url, timeoutInterval: 30)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }
        guard (200 ... 299).contains(status) else {
            throw GoogleDriveClient.DriveError.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    func upload(data: Data, name: String, existingID: String?, folderID: String, gameKey: String) async throws -> CloudFolderSync.RemoteEntry {
        let resultData: Data
        let status: Int
        if let existingID {
            let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(existingID)?uploadType=media&fields=id,name,size,modifiedTime,md5Checksum")!
            (status, resultData) = try await authedData { token in
                var r = URLRequest(url: url, timeoutInterval: 30)
                r.httpMethod = "PATCH"
                r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                r.httpBody = data
                return r
            }
        } else {
            let boundary = "ShioriDrive-\(UUID().uuidString)"
            let metaDict: [String: Any] = ["name": name, "parents": [folderID]]
            let metaData = try JSONSerialization.data(withJSONObject: metaDict)
            var body = Data()
            body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
            body.append(metaData)
            body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,size,modifiedTime,md5Checksum")!
            (status, resultData) = try await authedData { token in
                var r = URLRequest(url: url, timeoutInterval: 30)
                r.httpMethod = "POST"
                r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                r.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                r.httpBody = body
                return r
            }
        }
        guard (200 ... 299).contains(status),
              let f = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any],
              let id = f["id"] as? String else {
            throw GoogleDriveClient.DriveError.httpError(status, String(data: resultData, encoding: .utf8) ?? "")
        }
        let size = Int64((f["size"] as? String) ?? "") ?? Int64(data.count)
        let mod = (f["modifiedTime"] as? String).flatMap(Self.parseRFC3339)
        let md5 = f["md5Checksum"] as? String
        return .init(id: id, name: name, isCollection: false, size: size, modified: mod, tag: md5)
    }

    private func findOrCreateFolder(name: String, parentID: String) async throws -> String {
        if let existing = try await findFolder(name: name, parentID: parentID) { return existing }
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "mimeType": "application/vnd.google-apps.folder",
            "parents": [parentID]
        ] as [String: Any])
        let url = URL(string: "https://www.googleapis.com/drive/v3/files?fields=id,name")!
        let (status, data) = try await authedData { token in
            var r = URLRequest(url: url, timeoutInterval: 20)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            r.httpBody = body
            return r
        }
        guard (200 ... 299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? String else {
            throw GoogleDriveClient.DriveError.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }
        return id
    }

    private func findFolder(name: String, parentID: String) async throws -> String? {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        let q = "name = '\(escapeQuery(name))' and '\(escapeQuery(parentID))' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        comps.queryItems = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "fields", value: "files(id,name)"),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "pageSize", value: "10")
        ]
        let (status, data) = try await authedData { token in
            var r = URLRequest(url: comps.url!, timeoutInterval: 20)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }
        guard (200 ... 299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = json["files"] as? [[String: Any]] else {
            throw GoogleDriveClient.DriveError.httpError(status, String(data: data, encoding: .utf8) ?? "")
        }
        return files.first?["id"] as? String
    }

    private func escapeQuery(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private static func parseRFC3339(_ str: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: str)
    }
}

// MARK: - WebDAV Transport

private struct WebDAVTransport: RemoteTransport {
    let config: CloudSyncSnapshot

    func testConnection() async throws -> String {
        let rootURL = try joinURL(segments: [config.remoteRoot])
        let (status, _, _) = try await request(method: "PROPFIND", url: rootURL, headers: ["Depth": "0"])
        if status == 207 || status == 200 {
            return "Connected. Remote folder '/\(config.remoteRoot)' exists."
        } else if status == 404 {
            return "Connected (HTTP 404: '/\(config.remoteRoot)' will be created on first sync)."
        }
        throw CloudFolderSync.SyncError.httpError(status, HTTPURLResponse.localizedString(forStatusCode: status))
    }

    func ensureGameFolder(gameKey: String) async throws -> String {
        let rootURL = try joinURL(segments: [config.remoteRoot])
        let gameURL = try joinURL(segments: [config.remoteRoot, gameKey])
        try await ensureCollection(url: rootURL)
        try await ensureCollection(url: gameURL)
        return gameKey
    }

    func listFiles(in folderID: String, gameKey: String) async throws -> [CloudFolderSync.RemoteEntry] {
        let gameURL = try joinURL(segments: [config.remoteRoot, gameKey])
        return try await propfindList(url: gameURL)
    }

    func download(entry: CloudFolderSync.RemoteEntry, folderID: String, gameKey: String) async throws -> Data {
        let fileURL = try joinURL(segments: [config.remoteRoot, gameKey, entry.name])
        let (status, _, data) = try await request(method: "GET", url: fileURL)
        guard (200 ... 299).contains(status) else {
            throw CloudFolderSync.SyncError.httpError(status, "GET failed for \(entry.name)")
        }
        return data
    }

    func upload(data: Data, name: String, existingID: String?, folderID: String, gameKey: String) async throws -> CloudFolderSync.RemoteEntry {
        let fileURL = try joinURL(segments: [config.remoteRoot, gameKey, name])
        let (status, http, _) = try await request(method: "PUT", url: fileURL, headers: ["Content-Type": "application/octet-stream"], body: data)
        guard (200 ... 299).contains(status) else {
            throw CloudFolderSync.SyncError.httpError(status, "PUT failed for \(name)")
        }
        let ref = try? await propfindSingle(url: fileURL)
        return .init(
            id: nil,
            name: name,
            isCollection: false,
            size: Int64(data.count),
            modified: ref?.modified,
            tag: ref?.tag ?? http.value(forHTTPHeaderField: "ETag")
        )
    }

    private func joinURL(segments: [String]) throws -> URL {
        let cleanBase = config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URL(string: cleanBase.hasSuffix("/") ? cleanBase : cleanBase + "/") else {
            throw CloudFolderSync.SyncError.badURL(config.serverURL)
        }
        for seg in segments where !seg.isEmpty { url.appendPathComponent(seg) }
        return url
    }

    private func request(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) async throws -> (Int, HTTPURLResponse, Data) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = method
        let auth = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        req.setValue("Shiori/1.0", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        var attempt = 0
        while true {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse else { throw CloudFolderSync.SyncError.httpError(0, "Non-HTTP response") }
                return (http.statusCode, http, data)
            } catch let err as URLError where attempt < 2 && (err.code == .timedOut || err.code == .networkConnectionLost || err.code == .cannotConnectToHost) {
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
            }
        }
    }

    private func ensureCollection(url: URL) async throws {
        var dirURL = url
        if !dirURL.absoluteString.hasSuffix("/") { dirURL = URL(string: dirURL.absoluteString + "/") ?? url }
        let (status, _, _) = try await request(method: "MKCOL", url: dirURL)
        if (200 ... 299).contains(status) || status == 405 || status == 301 || status == 302 { return }
        if status == 409 {
            let (check, _, _) = try await request(method: "PROPFIND", url: dirURL, headers: ["Depth": "0"])
            if check == 207 || check == 200 { return }
        }
        throw CloudFolderSync.SyncError.httpError(status, "MKCOL failed")
    }

    private func propfindList(url: URL) async throws -> [CloudFolderSync.RemoteEntry] {
        var dirURL = url
        if !dirURL.absoluteString.hasSuffix("/") { dirURL = URL(string: dirURL.absoluteString + "/") ?? url }
        let body = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:getetag/></D:prop></D:propfind>".utf8)
        let (status, _, data) = try await request(method: "PROPFIND", url: dirURL, headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"], body: body)
        if status == 404 { return [] }
        guard status == 207 || status == 200 else { throw CloudFolderSync.SyncError.httpError(status, "PROPFIND failed") }
        return parsePropfind(data: data, containerURL: dirURL)
    }

    private func propfindSingle(url: URL) async throws -> CloudFolderSync.RemoteEntry? {
        let body = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:getetag/></D:prop></D:propfind>".utf8)
        let (status, _, data) = try await request(method: "PROPFIND", url: url, headers: ["Depth": "0", "Content-Type": "application/xml; charset=utf-8"], body: body)
        guard status == 207 || status == 200 else { return nil }
        return parsePropfind(data: data, containerURL: nil).first
    }

    private func parsePropfind(data: Data, containerURL: URL?) -> [CloudFolderSync.RemoteEntry] {
        let handler = PropfindXMLParser(containerPath: containerURL?.path)
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.entries
    }
}

private final class PropfindXMLParser: NSObject, XMLParserDelegate {
    let containerPath: String?
    var entries: [CloudFolderSync.RemoteEntry] = []

    private var currentHref = ""
    private var currentIsCollection = false
    private var currentSize: Int64 = 0
    private var currentModified: Date?
    private var currentTag: String?
    private var currentText = ""
    private var inResponse = false

    private static let httpDate: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df
    }()

    init(containerPath: String?) {
        self.containerPath = containerPath.map { Self.normalizePath($0) }
    }

    private static func normalizePath(_ p: String) -> String {
        (p.removingPercentEncoding ?? p).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }

    private static func localName(_ element: String) -> String {
        if let idx = element.lastIndex(of: ":") { return String(element[element.index(after: idx)...]).lowercased() }
        return element.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = Self.localName(elementName)
        if name == "response" {
            inResponse = true
            currentHref = ""; currentIsCollection = false; currentSize = 0; currentModified = nil; currentTag = nil
        } else if inResponse {
            if name == "collection" { currentIsCollection = true }
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inResponse { currentText.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = Self.localName(elementName)
        if name == "response", inResponse {
            inResponse = false
            let hrefPath = URL(string: currentHref)?.path ?? currentHref
            if let containerPath, Self.normalizePath(hrefPath) == containerPath { return }
            let decoded = (hrefPath.removingPercentEncoding ?? hrefPath).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let leaf = (decoded as NSString).lastPathComponent
            if !leaf.isEmpty && !leaf.hasPrefix(".shiori_tmp_") {
                entries.append(.init(id: nil, name: leaf, isCollection: currentIsCollection, size: currentSize,
                                     modified: currentModified, tag: currentTag))
            }
        } else if inResponse {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "href": currentHref = trimmed
            case "getcontentlength": currentSize = Int64(trimmed) ?? 0
            case "getlastmodified": currentModified = Self.httpDate.date(from: trimmed) ?? ISO8601DateFormatter().date(from: trimmed)
            case "getetag": currentTag = trimmed.isEmpty ? nil : trimmed
            default: break
            }
            currentText = ""
        }
    }
}
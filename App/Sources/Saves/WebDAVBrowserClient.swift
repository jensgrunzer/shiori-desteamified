// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import Foundation
import Network

/// A file or directory entry returned from a WebDAV or HTTP directory listing.
struct RemoteItem: Identifiable, Hashable, Sendable {
    var id: String { url.absoluteString }
    let name: String
    let searchKey: String
    let url: URL
    let isDirectory: Bool
    let sizeBytes: Int64
    let modified: Date?

    init(name: String, url: URL, isDirectory: Bool, sizeBytes: Int64, modified: Date?) {
        self.name = name
        self.searchKey = name.lowercased()
        self.url = url
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.modified = modified
    }

    var ext: String {
        (name as NSString).pathExtension.lowercased()
    }

    var isDiscImage: Bool {
        WebDAVBrowserClient.discExtensions.contains(ext)
    }

    var isArchive: Bool {
        WebDAVBrowserClient.archiveExtensions.contains(ext)
    }

    var isInstallableFile: Bool {
        !isDirectory && (isDiscImage || isArchive)
    }

    var isSplitVolumeFragment: Bool {
        guard !isDirectory else { return false }
        let e = ext
        if e.count == 3, e.hasPrefix("md"), Int(e.dropFirst(2)) != nil { return true }
        if e.count == 3, e.hasPrefix("m"), Int(e.dropFirst(1)) != nil { return true }
        if e.count == 3, e.hasPrefix("i"), Int(e.dropFirst(1)) != nil { return true }
        if e.count == 3, e.hasPrefix("z"), Int(e.dropFirst(1)) != nil { return true }
        return false
    }
}

enum WebDAVBrowserError: LocalizedError {
    case invalidURL(String)
    case insecureScheme
    case offline(String)
    case tlsError(String)
    case httpError(Int, String)
    case xmlError(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case let .invalidURL(s): "Invalid server URL: \(s)"
        case .insecureScheme: "WebDAV servers require HTTPS. Switch Server Type to HTTP LAN (npx serve) for local HTTP servers."
        case let .offline(msg): "Server unreachable or connection timed out. (\(msg))"
        case let .tlsError(msg): "TLS certificate validation failed: \(msg)"
        case let .httpError(code, msg):
            if code == 401 || code == 403 {
                "Authentication failed (HTTP \(code)). Check username and password."
            } else if code == 404 {
                "Folder not found (HTTP 404)."
            } else {
                "HTTP error \(code): \(msg)"
            }
        case let .xmlError(msg): "Could not parse directory listing: \(msg)"
        case .invalidResponse: "Unexpected response from server."
        }
    }
}

/// Monitors metered or constrained network paths so large downloads can warn first.
final class MeteredNetworkMonitor: @unchecked Sendable {
    static let shared = MeteredNetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.owencramer.vnhub.netpath")
    private let lock = NSLock()
    private var expensive = false
    private var constrained = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.expensive = path.isExpensive
            self.constrained = path.isConstrained
            self.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    var isMeteredOrConstrained: Bool {
        lock.lock()
        let v = expensive || constrained
        lock.unlock()
        return v
    }
}

/// Supports both strict-HTTPS WebDAV (`PROPFIND Depth: 1`) and local LAN HTTP file
/// servers such as `npx serve` (HTML/JSON directory listings + Range resume).
enum WebDAVBrowserClient {
    static let discExtensions: Set<String> = ["mds", "mdf", "iso", "bin", "cue"]
    static let archiveExtensions: Set<String> = ["zip", "7z", "rar"]

    // MARK: - Path helpers

    static func resolveDirectoryURL(
        pathInput: String,
        baseURL: URL,
        currentURL: URL,
        allowHTTP: Bool = false
    ) -> URL? {
        guard let baseScheme = baseURL.scheme?.lowercased(),
              baseScheme == "https" || (allowHTTP && baseScheme == "http") else { return nil }

        let trimmed = pathInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .replacingOccurrences(of: "\\", with: "/")

        if trimmed.isEmpty || trimmed == "/" {
            return ensureTrailingSlash(baseURL)
        }

        let lowerTrim = trimmed.lowercased()
        if lowerTrim.hasPrefix("https://") || (allowHTTP && lowerTrim.hasPrefix("http://")) {
            guard let full = URL(string: trimmed),
                  full.host?.lowercased() == baseURL.host?.lowercased(),
                  full.port == baseURL.port else { return nil }
            return ensureTrailingSlash(full)
        }

        let isAbsolute = trimmed.hasPrefix("/")
        let anchor = ensureTrailingSlash(isAbsolute ? baseURL : currentURL)
        let baseComponents = pathComponents(of: baseURL)
        var components = isAbsolute ? baseComponents : pathComponents(of: anchor)

        for rawSeg in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            let segStr = String(rawSeg)
            let decoded = segStr.removingPercentEncoding ?? segStr
            if decoded.isEmpty || decoded == "." { continue }
            if decoded == ".." {
                if components.count > baseComponents.count {
                    components.removeLast()
                }
                continue
            }
            components.append(decoded)
        }

        guard var urlComps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        urlComps.query = nil
        urlComps.fragment = nil
        urlComps.path = components.isEmpty ? "/" : "/" + components.joined(separator: "/") + "/"
        return urlComps.url.map(ensureTrailingSlash)
    }

    static func relativePath(of url: URL, from baseURL: URL) -> String {
        let baseComps = pathComponents(of: baseURL)
        let curComps = pathComponents(of: url)
        let rel: ArraySlice<String>
        if curComps.count >= baseComps.count,
           zip(baseComps, curComps).allSatisfy({ $0.lowercased() == $1.lowercased() }) {
            rel = curComps.dropFirst(baseComps.count)
        } else {
            rel = curComps[...]
        }
        return rel.isEmpty ? "/" : "/" + rel.joined(separator: "/")
    }

    static func pathSegments(of url: URL, relativeTo baseURL: URL) -> [String] {
        let rel = relativePath(of: url, from: baseURL)
        guard rel != "/" else { return [] }
        return rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    static func isLocalOrPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") || h == "::1" { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 127 || parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16 ... 31).contains(parts[1]) { return true }
        return false
    }

    fileprivate static func pathComponents(of url: URL) -> [String] {
        let decoded = (url.path.removingPercentEncoding ?? url.path)
            .precomposedStringWithCanonicalMapping
        return decoded.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func validateScheme(_ url: URL, server: RemoteWebDAVServer) throws {
        guard let scheme = url.scheme?.lowercased() else {
            throw WebDAVBrowserError.invalidURL(url.absoluteString)
        }
        if scheme == "https" { return }
        if scheme == "http" && server.kind.allowsHTTP { return }
        throw WebDAVBrowserError.insecureScheme
    }

    // MARK: - Requests

    static func testConnection(server: RemoteWebDAVServer, password: String) async throws -> String {
        guard let rootURL = server.normalizedRootURL else {
            throw WebDAVBrowserError.invalidURL(server.baseURL)
        }
        try validateScheme(rootURL, server: server)

        if server.kind == .httpServer {
            let (status, _, _) = try await performDataRequest(
                method: "HEAD",
                url: rootURL,
                headers: [:],
                body: nil,
                server: server,
                password: password,
                timeout: 10
            )
            if (200 ... 299).contains(status) {
                return "Connected to \(rootURL.host ?? server.name) (HTTP \(status))."
            }
            if status == 405 {
                let (getStatus, _, _) = try await performDataRequest(
                    method: "GET",
                    url: rootURL,
                    headers: ["Accept": "text/html,application/json;q=0.9"],
                    body: nil,
                    server: server,
                    password: password,
                    timeout: 10
                )
                guard (200 ... 299).contains(getStatus) else {
                    throw WebDAVBrowserError.httpError(getStatus, HTTPURLResponse.localizedString(forStatusCode: getStatus))
                }
                return "Connected to \(rootURL.host ?? server.name) (HTTP \(getStatus))."
            }
            throw WebDAVBrowserError.httpError(status, HTTPURLResponse.localizedString(forStatusCode: status))
        }

        let (status, _, _) = try await performDataRequest(
            method: "PROPFIND",
            url: rootURL,
            headers: ["Depth": "0", "Content-Type": "application/xml; charset=utf-8"],
            body: propfindBody,
            server: server,
            password: password,
            timeout: 12
        )
        guard status == 207 || status == 200 else {
            throw WebDAVBrowserError.httpError(status, HTTPURLResponse.localizedString(forStatusCode: status))
        }
        return "Connected securely to \(rootURL.host ?? server.name) (HTTP \(status))."
    }

    /// Streams a directory listing from either WebDAV (`PROPFIND`) or HTTP (`npx serve` HTML/JSON).
    static func listDirectory(
        url: URL,
        server: RemoteWebDAVServer,
        password: String
    ) async throws -> [RemoteItem] {
        try validateScheme(url, server: server)
        if server.kind == .httpServer {
            return try await listHTTPDirectory(url: url, server: server, password: password)
        }
        return try await listWebDAVDirectory(url: url, server: server, password: password)
    }

    private static func listWebDAVDirectory(
        url: URL,
        server: RemoteWebDAVServer,
        password: String
    ) async throws -> [RemoteItem] {
        let dirURL = ensureTrailingSlash(url)
        let tempXML = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiori-propfind-\(UUID().uuidString).xml")
        defer { try? FileManager.default.removeItem(at: tempXML) }

        let meta = try await streamRequestToFile(
            method: "PROPFIND",
            url: dirURL,
            destination: tempXML,
            headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"],
            body: propfindBody,
            server: server,
            password: password,
            timeout: 180
        )
        guard meta.statusCode == 207 || meta.statusCode == 200 else {
            throw WebDAVBrowserError.httpError(meta.statusCode, HTTPURLResponse.localizedString(forStatusCode: meta.statusCode))
        }

        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            guard let xml = XMLParser(contentsOf: tempXML) else {
                throw WebDAVBrowserError.xmlError("Could not open response stream.")
            }
            let parser = BrowserPropfindParser(containerURL: dirURL)
            xml.delegate = parser
            xml.shouldProcessNamespaces = false
            xml.shouldReportNamespacePrefixes = false
            xml.shouldResolveExternalEntities = false
            let ok = xml.parse()
            if !ok, parser.items.isEmpty, let err = xml.parserError {
                throw WebDAVBrowserError.xmlError(err.localizedDescription)
            }
            return parser.items.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }.value
    }

    private static func listHTTPDirectory(
        url: URL,
        server: RemoteWebDAVServer,
        password: String
    ) async throws -> [RemoteItem] {
        let tempBody = FileManager.default.temporaryDirectory
            .appendingPathComponent("shiori-httplist-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempBody) }

        let meta = try await streamRequestToFile(
            method: "GET",
            url: url,
            destination: tempBody,
            headers: ["Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8"],
            body: nil,
            server: server,
            password: password,
            timeout: 60
        )
        guard (200 ... 299).contains(meta.statusCode) else {
            throw WebDAVBrowserError.httpError(meta.statusCode, HTTPURLResponse.localizedString(forStatusCode: meta.statusCode))
        }

        let effectiveURL = meta.finalURL ?? url
        let contentType = meta.contentType.lowercased()
        try Task.checkCancellation()

        return try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: tempBody)
            let parsed: [RemoteItem]
            if contentType.contains("application/json") {
                parsed = parseJSONDirectory(data: data, directoryURL: effectiveURL)
            } else {
                let html = decodeTextBestEffort(data)
                parsed = HTMLDirectoryParser.parse(html: html, directoryURL: effectiveURL)
            }
            return parsed.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }.value
    }

    private static func parseJSONDirectory(data: Data, directoryURL: URL) -> [RemoteItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let entries: [[String: Any]]
        if let dict = root as? [String: Any], let arr = dict["files"] as? [[String: Any]] {
            entries = arr
        } else if let arr = root as? [[String: Any]] {
            entries = arr
        } else {
            return []
        }

        let baseDir = ensureTrailingSlash(directoryURL)
        var out: [RemoteItem] = []
        var seen: Set<String> = []
        for entry in entries {
            let rawName = (entry["base"] as? String)
                ?? (entry["name"] as? String)
                ?? ((entry["relative"] as? String).map { ($0 as NSString).lastPathComponent })
            guard let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name != ".", name != ".." else { continue }
            let typeStr = (entry["type"] as? String)?.lowercased() ?? ""
            let isDir = typeStr == "directory" || typeStr == "folder" || (entry["isDirectory"] as? Bool == true)
            let key = name.lowercased()
            guard seen.insert(key).inserted else { continue }
            let childURL = baseDir.appendingPathComponent(name, isDirectory: isDir)
            let size = (entry["size"] as? NSNumber)?.int64Value ?? 0
            out.append(RemoteItem(name: name, url: childURL, isDirectory: isDir, sizeBytes: isDir ? 0 : max(0, size), modified: nil))
        }
        return out
    }

    static func listRecursiveFiles(
        folderURL: URL,
        server: RemoteWebDAVServer,
        password: String,
        maxDepth: Int = 12
    ) async throws -> [(item: RemoteItem, relativePath: String)] {
        var results: [(RemoteItem, String)] = []
        var stack: [(url: URL, prefix: String, depth: Int)] = [(ensureTrailingSlash(folderURL), "", 0)]
        var visited: Set<String> = []

        while let current = stack.popLast() {
            try Task.checkCancellation()
            let key = normalizePathForCompare(current.url.path)
            if visited.contains(key) { continue }
            visited.insert(key)

            let children = try await listDirectory(url: current.url, server: server, password: password)
            for child in children {
                if child.name == "." || child.name == ".." { continue }
                let rel = current.prefix.isEmpty ? child.name : "\(current.prefix)/\(child.name)"
                if child.isDirectory {
                    if current.depth < maxDepth {
                        stack.append((child.url, rel, current.depth + 1))
                    }
                } else {
                    results.append((child, rel))
                }
            }
        }
        return results
    }

    static func downloadFileResumable(
        url: URL,
        to destination: URL,
        expectedSize: Int64,
        server: RemoteWebDAVServer,
        password: String,
        maxRetries: Int = 5,
        onStatus: (@Sendable (String) -> Void)? = nil,
        progress: @escaping @Sendable (_ written: Int64, _ total: Int64) -> Void
    ) async throws {
        try validateScheme(url, server: server)
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        if fm.fileExists(atPath: destination.path) {
            let localSize = ((try? fm.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let partExists = fm.fileExists(atPath: destination.appendingPathExtension("part").path)
            if (expectedSize > 0 && localSize == expectedSize) || (expectedSize == 0 && !partExists && localSize > 0) {
                progress(localSize, max(expectedSize, localSize))
                return
            }
        }

        let backoffSeconds: [UInt64] = [2, 4, 8, 15, 20]
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                try await downloadOnce(
                    url: url,
                    to: destination,
                    expectedSize: expectedSize,
                    server: server,
                    password: password,
                    progress: progress
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as WebDAVBrowserError {
                switch error {
                case .offline where attempt < maxRetries:
                    let wait = backoffSeconds[min(attempt, backoffSeconds.count - 1)]
                    attempt += 1
                    onStatus?("Connection dropped - retrying in \(wait)s (\(attempt)/\(maxRetries))...")
                    try await Task.sleep(nanoseconds: wait * 1_000_000_000)
                default:
                    throw error
                }
            }
        }
    }

    private static func downloadOnce(
        url: URL,
        to destination: URL,
        expectedSize: Int64,
        server: RemoteWebDAVServer,
        password: String,
        progress: @escaping @Sendable (_ written: Int64, _ total: Int64) -> Void
    ) async throws {
        let fm = FileManager.default
        let partURL = destination.appendingPathExtension("part")
        var existingBytes: Int64 = 0
        if fm.fileExists(atPath: partURL.path) {
            existingBytes = ((try? fm.attributesOfItem(atPath: partURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = "GET"
        req.setValue("Shiori/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        applyAuth(to: &req, server: server, password: password)
        if existingBytes > 0 {
            req.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 8
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = true

        let streamer = StreamingDownloadDelegate(
            originHost: url.host?.lowercased() ?? "",
            allowHTTP: server.kind.allowsHTTP,
            partURL: partURL,
            destinationURL: destination,
            resumeOffset: existingBytes,
            expectedSize: expectedSize,
            progress: progress
        )
        let session = URLSession(configuration: config, delegate: streamer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                streamer.start(session: session, request: req, continuation: continuation)
            }
        } onCancel: {
            streamer.cancel()
        }
    }

    static func downloadSmallData(
        url: URL,
        server: RemoteWebDAVServer,
        password: String,
        maxBytes: Int = 512 * 1024
    ) async throws -> Data {
        try validateScheme(url, server: server)
        let (status, data, _) = try await performDataRequest(
            method: "GET",
            url: url,
            headers: ["Accept-Encoding": "identity"],
            body: nil,
            server: server,
            password: password,
            timeout: 15
        )
        guard (200 ... 299).contains(status) else {
            throw WebDAVBrowserError.httpError(status, HTTPURLResponse.localizedString(forStatusCode: status))
        }
        return data.prefix(maxBytes)
    }

    static func findCompanions(
        for target: RemoteItem,
        in siblings: [RemoteItem],
        server: RemoteWebDAVServer,
        password: String
    ) async -> [RemoteItem] {
        let files = siblings.filter { !$0.isDirectory }
        let ext = target.ext
        let stem = ((target.name as NSString).deletingPathExtension).lowercased()

        func sameStem(_ item: RemoteItem) -> Bool {
            ((item.name as NSString).deletingPathExtension).lowercased() == stem
        }

        var selected: [RemoteItem] = [target]
        var seen: Set<String> = [target.id]
        func add(_ item: RemoteItem) {
            if seen.insert(item.id).inserted { selected.append(item) }
        }

        if ext == "mds" || ext == "mdf" {
            for item in files where sameStem(item) {
                let e = item.ext
                if e == "mds" || e == "mdf" || isNumberedSplit(e, prefixes: ["md", "m"]) {
                    add(item)
                }
            }
            return selected.sorted { a, b in
                let rank = { (x: RemoteItem) -> Int in
                    if x.ext == "mds" { return 0 }
                    if x.ext == "mdf" { return 1 }
                    return 2
                }
                if rank(a) != rank(b) { return rank(a) < rank(b) }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }

        if ext == "cue" {
            if let cueData = try? await downloadSmallData(url: target.url, server: server, password: password) {
                let text = decodeTextBestEffort(cueData)
                for ref in parseCueReferencedFiles(text) {
                    let refBase = (ref.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
                    if let match = files.first(where: { $0.name.lowercased() == refBase }) {
                        add(match)
                    }
                }
            }
            for item in files where sameStem(item) && item.ext == "bin" {
                add(item)
            }
            return selected
        }

        if ext == "bin" {
            if let cue = files.first(where: { sameStem($0) && $0.ext == "cue" }) {
                return await findCompanions(for: cue, in: siblings, server: server, password: password)
            }
            return selected
        }

        if ext == "iso" {
            for item in files where sameStem(item) && isNumberedSplit(item.ext, prefixes: ["i"]) {
                add(item)
            }
            return selected.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        let lowerName = target.name.lowercased()
        if lowerName.hasSuffix(".001") || lowerName.contains(".part1.") || lowerName.contains(".part01.") {
            let prefix: String
            if lowerName.hasSuffix(".001") {
                prefix = String(lowerName.dropLast(3))
            } else if let range = lowerName.range(of: #"\.part0*1\."#, options: .regularExpression) {
                prefix = String(lowerName[..<range.lowerBound]) + ".part"
            } else {
                return selected
            }
            for item in files where item.name.lowercased().hasPrefix(prefix) {
                add(item)
            }
            return selected.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        return selected
    }

    static func parseCueReferencedFiles(_ text: String) -> [String] {
        var out: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.uppercased().hasPrefix("FILE ") else { continue }
            let rest = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("\"") {
                let after = rest.dropFirst()
                if let endQuote = after.firstIndex(of: "\"") {
                    out.append(String(after[..<endQuote]))
                }
            } else if let space = rest.firstIndex(where: { $0.isWhitespace }) {
                out.append(String(rest[..<space]))
            }
        }
        return out
    }

    static func decodeTextBestEffort(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        if data.count >= 2, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xFE,
           let s = String(data: data, encoding: .utf16LittleEndian) { return s }
        if data.count >= 2, data[data.startIndex] == 0xFE, data[data.startIndex + 1] == 0xFF,
           let s = String(data: data, encoding: .utf16BigEndian) { return s }
        if let s = String(data: data, encoding: .shiftJIS) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Internal helpers

    fileprivate struct StreamResponseMeta: Sendable {
        let statusCode: Int
        let contentType: String
        let finalURL: URL?
    }

    private static let propfindBody = Data(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>".utf8
    )

    private static func isNumberedSplit(_ ext: String, prefixes: [String]) -> Bool {
        for p in prefixes where ext.hasPrefix(p) {
            let tail = ext.dropFirst(p.count)
            if !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) { return true }
        }
        return false
    }

    fileprivate static func ensureTrailingSlash(_ url: URL) -> URL {
        if url.absoluteString.hasSuffix("/") { return url }
        return URL(string: url.absoluteString + "/") ?? url
    }

    private static func applyAuth(to req: inout URLRequest, server: RemoteWebDAVServer, password: String) {
        let user = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty || !password.isEmpty else { return }
        let token = Data("\(user):\(password)".utf8).base64EncodedString()
        req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
    }

    private static func performDataRequest(
        method: String,
        url: URL,
        headers: [String: String],
        body: Data?,
        server: RemoteWebDAVServer,
        password: String,
        timeout: TimeInterval
    ) async throws -> (Int, Data, URL?) {
        try validateScheme(url, server: server)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Shiori/1.0", forHTTPHeaderField: "User-Agent")
        applyAuth(to: &req, server: server, password: password)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 30)
        let delegate = StrictRedirectDelegate(
            originHost: url.host?.lowercased() ?? "",
            originScheme: url.scheme?.lowercased() ?? "https",
            allowHTTP: server.kind.allowsHTTP
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw WebDAVBrowserError.invalidResponse
            }
            return (http.statusCode, data, http.url)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            if isTLSError(error.code) {
                throw WebDAVBrowserError.tlsError(error.localizedDescription)
            }
            throw WebDAVBrowserError.offline(error.localizedDescription)
        }
    }

    private static func streamRequestToFile(
        method: String,
        url: URL,
        destination: URL,
        headers: [String: String],
        body: Data?,
        server: RemoteWebDAVServer,
        password: String,
        timeout: TimeInterval
    ) async throws -> StreamResponseMeta {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Shiori/1.0", forHTTPHeaderField: "User-Agent")
        applyAuth(to: &req, server: server, password: password)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 60
        let delegate = StreamToFileDelegate(
            originHost: url.host?.lowercased() ?? "",
            originScheme: url.scheme?.lowercased() ?? "https",
            allowHTTP: server.kind.allowsHTTP,
            destinationURL: destination
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(session: session, request: req, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    fileprivate static func isTLSError(_ code: URLError.Code) -> Bool {
        switch code {
        case .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    static func normalizePathForCompare(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        return decoded.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }
}

private func redirectDecision(
    originHost: String,
    originScheme: String,
    allowHTTP: Bool,
    request: URLRequest
) -> URLRequest? {
    guard let url = request.url, let newScheme = url.scheme?.lowercased() else { return nil }
    if originScheme == "https" && newScheme != "https" { return nil }
    if newScheme != "https" && !(allowHTTP && newScheme == "http") { return nil }
    var adjusted = request
    if url.host?.lowercased() != originHost {
        adjusted.setValue(nil, forHTTPHeaderField: "Authorization")
    }
    return adjusted
}

private final class StrictRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let originHost: String
    let originScheme: String
    let allowHTTP: Bool

    init(originHost: String, originScheme: String, allowHTTP: Bool) {
        self.originHost = originHost
        self.originScheme = originScheme
        self.allowHTTP = allowHTTP
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(redirectDecision(
            originHost: originHost,
            originScheme: originScheme,
            allowHTTP: allowHTTP,
            request: request
        ))
    }
}

private final class StreamToFileDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let originHost: String
    private let originScheme: String
    private let allowHTTP: Bool
    private let destinationURL: URL
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WebDAVBrowserClient.StreamResponseMeta, Error>?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var statusCode: Int = 0
    private var contentType: String = ""
    private var finalURL: URL?
    private var finished = false
    private var writeError: Error?

    init(originHost: String, originScheme: String, allowHTTP: Bool, destinationURL: URL) {
        self.originHost = originHost
        self.originScheme = originScheme
        self.allowHTTP = allowHTTP
        self.destinationURL = destinationURL
    }

    func start(
        session: URLSession,
        request: URLRequest,
        continuation: CheckedContinuation<WebDAVBrowserClient.StreamResponseMeta, Error>
    ) {
        lock.lock()
        self.continuation = continuation
        let t = session.dataTask(with: request)
        self.task = t
        lock.unlock()
        t.resume()
    }

    func cancel() {
        lock.lock()
        let t = task
        lock.unlock()
        t?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(redirectDecision(
            originHost: originHost,
            originScheme: originScheme,
            allowHTTP: allowHTTP,
            request: request
        ))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finishThrowing(WebDAVBrowserError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        let fm = FileManager.default
        fm.createFile(atPath: destinationURL.path, contents: nil)
        do {
            let h = try FileHandle(forWritingTo: destinationURL)
            lock.lock()
            statusCode = http.statusCode
            contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            finalURL = http.url
            handle = h
            lock.unlock()
            completionHandler(.allow)
        } catch {
            finishThrowing(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let h = handle else { lock.unlock(); return }
        do {
            try h.write(contentsOf: data)
            lock.unlock()
        } catch {
            writeError = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        try? handle?.close()
        handle = nil
        let err = writeError
        let meta = WebDAVBrowserClient.StreamResponseMeta(
            statusCode: statusCode,
            contentType: contentType,
            finalURL: finalURL
        )
        lock.unlock()

        if let err { finishThrowing(err); return }
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain {
                let uErr = URLError.Code(rawValue: ns.code)
                if uErr == .cancelled {
                    finishThrowing(CancellationError())
                } else if WebDAVBrowserClient.isTLSError(uErr) {
                    finishThrowing(WebDAVBrowserError.tlsError(error.localizedDescription))
                } else {
                    finishThrowing(WebDAVBrowserError.offline(error.localizedDescription))
                }
            } else {
                finishThrowing(WebDAVBrowserError.offline(error.localizedDescription))
            }
            return
        }
        finishReturning(meta)
    }

    private func finishReturning(_ value: WebDAVBrowserClient.StreamResponseMeta) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    private func finishThrowing(_ error: Error) {
        lock.lock()
        try? handle?.close()
        handle = nil
        guard !finished else { lock.unlock(); return }
        finished = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(throwing: error)
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let originHost: String
    private let allowHTTP: Bool
    private let partURL: URL
    private let destinationURL: URL
    private let initialResumeOffset: Int64
    private let expectedSize: Int64
    private let progress: @Sendable (Int64, Int64) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDataTask?
    private var fileHandle: FileHandle?
    private var written: Int64 = 0
    private var total: Int64 = 0
    private var lastReport: CFAbsoluteTime = 0
    private var finished = false
    private var failedError: Error?
    private var originScheme: String = "https"

    init(
        originHost: String,
        allowHTTP: Bool,
        partURL: URL,
        destinationURL: URL,
        resumeOffset: Int64,
        expectedSize: Int64,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.originHost = originHost
        self.allowHTTP = allowHTTP
        self.partURL = partURL
        self.destinationURL = destinationURL
        self.initialResumeOffset = resumeOffset
        self.expectedSize = expectedSize
        self.progress = progress
        self.total = expectedSize
    }

    func start(session: URLSession, request: URLRequest, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.originScheme = request.url?.scheme?.lowercased() ?? "https"
        self.continuation = continuation
        let t = session.dataTask(with: request)
        self.task = t
        lock.unlock()
        t.resume()
    }

    func cancel() {
        lock.lock()
        let t = task
        lock.unlock()
        t?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(redirectDecision(
            originHost: originHost,
            originScheme: originScheme,
            allowHTTP: allowHTTP,
            request: request
        ))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            failLocked(WebDAVBrowserError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        let code = http.statusCode
        let fm = FileManager.default

        if code == 416 {
            if initialResumeOffset > 0 && expectedSize > 0 && initialResumeOffset == expectedSize {
                do {
                    if fm.fileExists(atPath: destinationURL.path) { try fm.removeItem(at: destinationURL) }
                    try fm.moveItem(at: partURL, to: destinationURL)
                    progress(expectedSize, expectedSize)
                    completeSuccessLocked()
                } catch {
                    failLocked(error)
                }
            } else {
                try? fm.removeItem(at: partURL)
                failLocked(WebDAVBrowserError.httpError(code, "Partial file mismatch; retry to start fresh."))
            }
            completionHandler(.cancel)
            return
        }

        guard (200 ... 299).contains(code) else {
            failLocked(WebDAVBrowserError.httpError(code, HTTPURLResponse.localizedString(forStatusCode: code)))
            completionHandler(.cancel)
            return
        }

        do {
            lock.lock()
            if code == 206, initialResumeOffset > 0, fm.fileExists(atPath: partURL.path) {
                if let rangeHdr = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = rangeHdr.lastIndex(of: "/"),
                   let parsedTotal = Int64(rangeHdr[rangeHdr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
                    total = parsedTotal
                } else if http.expectedContentLength > 0 {
                    total = initialResumeOffset + http.expectedContentLength
                }
                let handle = try FileHandle(forWritingTo: partURL)
                try handle.seekToEnd()
                fileHandle = handle
                written = initialResumeOffset
            } else {
                fm.createFile(atPath: partURL.path, contents: nil)
                fileHandle = try FileHandle(forWritingTo: partURL)
                written = 0
                if http.expectedContentLength > 0 {
                    total = http.expectedContentLength
                }
            }
            let curW = written
            let curT = total
            lock.unlock()
            progress(curW, curT)
            completionHandler(.allow)
        } catch {
            lock.unlock()
            failLocked(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let handle = fileHandle else { lock.unlock(); return }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
            let now = CFAbsoluteTimeGetCurrent()
            let shouldReport = (now - lastReport) >= 0.15
            let curW = written
            let curT = total
            if shouldReport { lastReport = now }
            lock.unlock()
            if shouldReport { progress(curW, curT) }
        } catch {
            failedError = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        try? fileHandle?.close()
        fileHandle = nil
        let writeErr = failedError
        let curW = written
        let curT = total
        lock.unlock()

        if let writeErr { failLocked(writeErr); return }
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain {
                let code = URLError.Code(rawValue: ns.code)
                if code == .cancelled {
                    failLocked(CancellationError())
                } else if WebDAVBrowserClient.isTLSError(code) {
                    failLocked(WebDAVBrowserError.tlsError(error.localizedDescription))
                } else {
                    failLocked(WebDAVBrowserError.offline(error.localizedDescription))
                }
            } else {
                failLocked(WebDAVBrowserError.offline(error.localizedDescription))
            }
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: partURL, to: destinationURL)
            progress(curW, max(curT, curW))
            completeSuccessLocked()
        } catch {
            failLocked(error)
        }
    }

    private func completeSuccessLocked() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    private func failLocked(_ error: Error) {
        lock.lock()
        try? fileHandle?.close()
        fileHandle = nil
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

/// Parses HTML directory listings from `npx serve` (`serve-handler`), Python
/// `http.server`, nginx, Apache, Caddy, and `rclone serve http`.
private enum HTMLDirectoryParser {
    private static let scriptStyleRegex = try! NSRegularExpression(
        pattern: #"<(script|style)\b[^>]*>[\s\S]*?</\1>"#,
        options: [.caseInsensitive]
    )
    private static let anchorRegex = try! NSRegularExpression(
        pattern: #"<a\b([^>]*)>([\s\S]*?)</a>"#,
        options: [.caseInsensitive]
    )
    private static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][a-zA-Z0-9_:\-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: []
    )
    private static let tagStripRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    private static let liOpenRegex = try! NSRegularExpression(pattern: #"<li\b([^>]*)>"#, options: [.caseInsensitive])
    private static let entityRegex = try! NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#, options: [])

    static func parse(html: String, directoryURL: URL) -> [RemoteItem] {
        let dirWithSlash = WebDAVBrowserClient.ensureTrailingSlash(directoryURL)
        let curComps = WebDAVBrowserClient.pathComponents(of: dirWithSlash)
        let hostLower = dirWithSlash.host?.lowercased()
        let port = dirWithSlash.port

        let nsFull = scriptStyleRegex.stringByReplacingMatches(
            in: html,
            range: NSRange(location: 0, length: (html as NSString).length),
            withTemplate: ""
        ) as NSString

        let matches = anchorRegex.matches(in: nsFull as String, range: NSRange(location: 0, length: nsFull.length))
        var out: [RemoteItem] = []
        var seen: Set<String> = []

        for m in matches {
            let attrStr = nsFull.substring(with: m.range(at: 1))
            let innerRaw = nsFull.substring(with: m.range(at: 2))
            let attrs = parseAttributes(attrStr)

            guard let rawHrefVal = attrs["href"] else { continue }
            let rawHref = decodeEntities(rawHrefVal).trimmingCharacters(in: .whitespacesAndNewlines)
            if rawHref.isEmpty || rawHref.hasPrefix("#") || rawHref.hasPrefix("?") { continue }
            let lowerHref = rawHref.lowercased()
            if lowerHref.hasPrefix("javascript:") || lowerHref.hasPrefix("mailto:") || lowerHref.hasPrefix("data:") {
                continue
            }

            let resolvedURL: URL?
            if let direct = URL(string: rawHref, relativeTo: dirWithSlash)?.absoluteURL {
                resolvedURL = direct
            } else if let encoded = rawHref.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
                      let fallback = URL(string: encoded, relativeTo: dirWithSlash)?.absoluteURL {
                resolvedURL = fallback
            } else {
                resolvedURL = nil
            }
            guard let absURL = resolvedURL else { continue }
            guard absURL.host?.lowercased() == hostLower, absURL.port == port else { continue }

            let linkComps = WebDAVBrowserClient.pathComponents(of: absURL)
            // Keep strictly direct children of the current directory (filters parent/breadcrumb/sidebar links).
            guard linkComps.count == curComps.count + 1,
                  zip(curComps, linkComps).allSatisfy({ $0.lowercased() == $1.lowercased() }) else {
                continue
            }

            let textNoTags = tagStripRegex.stringByReplacingMatches(
                in: innerRaw,
                range: NSRange(location: 0, length: (innerRaw as NSString).length),
                withTemplate: ""
            )
            let visibleText = decodeEntities(textNoTags).trimmingCharacters(in: .whitespacesAndNewlines)
            let titleText = attrs["title"].map { decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            let leafFromPath = linkComps.last!

            let displayName: String
            if !titleText.isEmpty && titleText != ".." && titleText != "." {
                displayName = titleText.hasSuffix("/") ? String(titleText.dropLast()) : titleText
            } else if !leafFromPath.isEmpty {
                displayName = leafFromPath
            } else {
                displayName = visibleText.hasSuffix("/") ? String(visibleText.dropLast()) : visibleText
            }
            guard !displayName.isEmpty, displayName != ".", displayName != ".." else { continue }

            let liClass = enclosingLIClass(in: nsFull, before: m.range.location)
            let allClasses = ((attrs["class"] ?? "") + " " + liClass).lowercased()
            let classTokens = Set(allClasses.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init))

            let pathOnly = rawHref.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawHref
            let isDir = pathOnly.hasSuffix("/")
                || visibleText.hasSuffix("/")
                || classTokens.contains("folder")
                || classTokens.contains("dir")
                || classTokens.contains("directory")
                || classTokens.contains("icon-dir")
                || classTokens.contains("icon-directory")

            let key = displayName.lowercased()
            guard seen.insert(key).inserted else { continue }

            var cleanURL = absURL
            if var comps = URLComponents(url: absURL, resolvingAgainstBaseURL: false) {
                comps.query = nil
                comps.fragment = nil
                if isDir && !comps.path.hasSuffix("/") { comps.path += "/" }
                cleanURL = comps.url ?? absURL
            }
            out.append(RemoteItem(name: displayName, url: cleanURL, isDirectory: isDir, sizeBytes: 0, modified: nil))
        }
        return out
    }

    private static func enclosingLIClass(in html: NSString, before anchorPos: Int) -> String {
        let start = max(0, anchorPos - 160)
        let slice = html.substring(with: NSRange(location: start, length: anchorPos - start))
        if let closeRange = slice.range(of: "</li>", options: [.caseInsensitive, .backwards]) {
            let after = String(slice[closeRange.upperBound...])
            return lastLIClass(in: after)
        }
        return lastLIClass(in: slice)
    }

    private static func lastLIClass(in text: String) -> String {
        let ns = text as NSString
        let matches = liOpenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return "" }
        let attrs = parseAttributes(ns.substring(with: last.range(at: 1)))
        return attrs["class"] ?? ""
    }

    private static func parseAttributes(_ raw: String) -> [String: String] {
        let ns = raw as NSString
        var dict: [String: String] = [:]
        for m in attrRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            let val: String
            if m.range(at: 2).location != NSNotFound {
                val = ns.substring(with: m.range(at: 2))
            } else if m.range(at: 3).location != NSNotFound {
                val = ns.substring(with: m.range(at: 3))
            } else if m.range(at: 4).location != NSNotFound {
                val = ns.substring(with: m.range(at: 4))
            } else {
                val = ""
            }
            dict[key] = val
        }
        return dict
    }

    private static func decodeEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let ns = input as NSString
        let matches = entityRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return input }
        let mutable = NSMutableString(string: input)
        for m in matches.reversed() {
            let token = ns.substring(with: m.range(at: 1))
            let repl: String?
            if token.hasPrefix("#x") || token.hasPrefix("#X"),
               let code = UInt32(token.dropFirst(2), radix: 16),
               let scalar = UnicodeScalar(code) {
                repl = String(scalar)
            } else if token.hasPrefix("#"),
                      let code = UInt32(token.dropFirst(1), radix: 10),
                      let scalar = UnicodeScalar(code) {
                repl = String(scalar)
            } else {
                switch token {
                case "amp": repl = "&"
                case "lt": repl = "<"
                case "gt": repl = ">"
                case "quot": repl = "\""
                case "apos": repl = "'"
                case "nbsp": repl = " "
                default: repl = nil
                }
            }
            if let repl { mutable.replaceCharacters(in: m.range, with: repl) }
        }
        return mutable as String
    }
}

/// Fast streaming PROPFIND parser with reusable date formatters and origin-prefix URL construction.
private final class BrowserPropfindParser: NSObject, XMLParserDelegate {
    let containerURL: URL
    let originString: String
    let normalizedContainer: String
    var items: [RemoteItem] = []

    private var seenKeys: Set<String> = []
    private var inResponse = false
    private var currentHref = ""
    private var currentIsCollection = false
    private var currentSize: Int64 = 0
    private var currentModified: Date?
    private var currentText = ""

    private let httpDate: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df
    }()
    private let isoDate = ISO8601DateFormatter()

    init(containerURL: URL) {
        self.containerURL = containerURL
        self.normalizedContainer = WebDAVBrowserClient.normalizePathForCompare(containerURL.path)
        var comps = URLComponents()
        comps.scheme = containerURL.scheme
        comps.host = containerURL.host
        comps.port = containerURL.port
        self.originString = comps.string ?? ""
    }

    private static func localName(_ element: String) -> String {
        if let idx = element.lastIndex(of: ":") {
            return String(element[element.index(after: idx)...]).lowercased()
        }
        return element.lowercased()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(elementName)
        if name == "response" {
            inResponse = true
            currentHref = ""
            currentIsCollection = false
            currentSize = 0
            currentModified = nil
            currentText = ""
        } else if inResponse {
            if name == "collection" { currentIsCollection = true }
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inResponse { currentText.append(string) }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(elementName)
        if name == "response", inResponse {
            inResponse = false
            guard !currentHref.isEmpty else { return }

            let hrefPath: String
            var resolvedURL: URL?
            if currentHref.hasPrefix("https://") || currentHref.hasPrefix("HTTPS://"),
               let full = URL(string: currentHref) {
                hrefPath = full.path
                resolvedURL = full
            } else {
                hrefPath = currentHref.split(separator: "?", maxSplits: 1).first.map(String.init) ?? currentHref
                if hrefPath.hasPrefix("/"), !originString.isEmpty {
                    let candidate = originString + (currentIsCollection && !hrefPath.hasSuffix("/") ? hrefPath + "/" : hrefPath)
                    if let fast = URL(string: candidate) {
                        resolvedURL = fast
                    } else {
                        var comps = URLComponents(url: containerURL, resolvingAgainstBaseURL: false)
                        comps?.query = nil
                        comps?.fragment = nil
                        comps?.path = hrefPath.removingPercentEncoding ?? hrefPath
                        resolvedURL = comps?.url
                    }
                }
            }

            let normEntry = WebDAVBrowserClient.normalizePathForCompare(hrefPath)
            if normEntry == normalizedContainer || normEntry.isEmpty { return }
            guard seenKeys.insert(normEntry).inserted else { return }

            let decodedTrimmed = (hrefPath.removingPercentEncoding ?? hrefPath)
                .precomposedStringWithCanonicalMapping
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let leaf = (decodedTrimmed as NSString).lastPathComponent
            guard !leaf.isEmpty else { return }

            let finalURL: URL
            if let r = resolvedURL {
                if currentIsCollection && !r.absoluteString.hasSuffix("/") {
                    finalURL = URL(string: r.absoluteString + "/") ?? r
                } else {
                    finalURL = r
                }
            } else {
                let appended = containerURL.appendingPathComponent(leaf, isDirectory: currentIsCollection)
                if currentIsCollection && !appended.absoluteString.hasSuffix("/") {
                    finalURL = URL(string: appended.absoluteString + "/") ?? appended
                } else {
                    finalURL = appended
                }
            }

            items.append(RemoteItem(
                name: leaf,
                url: finalURL,
                isDirectory: currentIsCollection,
                sizeBytes: currentIsCollection ? 0 : max(0, currentSize),
                modified: currentModified
            ))
        } else if inResponse {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "href": currentHref = trimmed
            case "getcontentlength": currentSize = Int64(trimmed) ?? 0
            case "getlastmodified":
                currentModified = httpDate.date(from: trimmed) ?? isoDate.date(from: trimmed)
            default: break
            }
            currentText = ""
        }
    }
}
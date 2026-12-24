// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import CoreFoundation
import Darwin
import Foundation

struct DiscoveredLANService: Identifiable, Hashable, Sendable {
    var id: String { "\(ip):\(port)" }
    let ip: String
    let port: Int
    let hostname: String?
    let serviceLabel: String
    let serverKind: RemoteServerKind
    let scheme: String
    let isLikelyFileServer: Bool
    let detail: String?
    let latencyMs: Int

    var urlString: String {
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) {
            return "\(scheme)://\(ip)/"
        }
        return "\(scheme)://\(ip):\(port)/"
    }

    var displayTitle: String {
        if let hostname, !hostname.isEmpty {
            return hostname
        }
        return ip
    }
}

enum LANScanEvent: Sendable {
    case started(subnetLabel: String, totalProbes: Int)
    case progress(done: Int, total: Int)
    case found(DiscoveredLANService)
    case failed(String)
    case finished
}

/// Lightweight local subnet scanner using non-blocking POSIX TCP `poll()` plus
/// HTTP/WebDAV header and HTML fingerprinting. Runs entirely off the main actor.
enum LANServerScanner {
    static let defaultPorts: [Int] = [3000, 8080, 8000, 8081, 5000, 8888, 80, 443]

    private struct LocalInterface: Sendable {
        let ip: UInt32
        let mask: UInt32
        let name: String
    }

    static func scan(customPort: Int? = nil, maxConcurrency: Int = 48) -> AsyncStream<LANScanEvent> {
        AsyncStream { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                let interfaces = activeIPv4Interfaces()
                guard let primary = interfaces.first else {
                    continuation.yield(.failed("Connect to Wi-Fi to scan your local network."))
                    continuation.yield(.finished)
                    continuation.finish()
                    return
                }

                let hosts = buildSubnetHosts(for: primary)
                guard !hosts.isEmpty else {
                    continuation.yield(.failed("Could not determine local subnet hosts."))
                    continuation.yield(.finished)
                    continuation.finish()
                    return
                }

                var ports = defaultPorts
                if let customPort, (1 ... 65535).contains(customPort) {
                    ports.removeAll { $0 == customPort }
                    ports.insert(customPort, at: 0)
                }

                let subnetLabel = "\(formatIPv4(primary.ip & effectiveMask(primary.mask)))/\(prefixLength(effectiveMask(primary.mask))) (\(primary.name))"
                // Build port-major order so port 3000 (npx serve) / custom port answers first.
                var targets: [(UInt32, Int)] = []
                targets.reserveCapacity(hosts.count * ports.count)
                for p in ports {
                    for h in hosts {
                        targets.append((h, p))
                    }
                }

                let total = targets.count
                continuation.yield(.started(subnetLabel: subnetLabel, totalProbes: total))

                var done = 0
                var lastReport: CFAbsoluteTime = 0
                var nextIdx = 0

                await withTaskGroup(of: DiscoveredLANService?.self) { group in
                    let initial = min(maxConcurrency, targets.count)
                    for _ in 0 ..< initial {
                        let (hostIP, port) = targets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            await probeTarget(hostIP: hostIP, port: port)
                        }
                    }

                    while let result = await group.next() {
                        if Task.isCancelled {
                            group.cancelAll()
                            break
                        }
                        done += 1
                        if let svc = result {
                            continuation.yield(.found(svc))
                        }
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastReport >= 0.08 || done == total {
                            lastReport = now
                            continuation.yield(.progress(done: done, total: total))
                        }
                        if nextIdx < targets.count {
                            let (hostIP, port) = targets[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                await probeTarget(hostIP: hostIP, port: port)
                            }
                        }
                    }
                }

                continuation.yield(.finished)
                continuation.finish()
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    // MARK: - Interface & subnet discovery

    private static func activeIPv4Interfaces() -> [LocalInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var preferred: [LocalInterface] = []
        var fallback: [LocalInterface] = []

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addrPtr = current.pointee.ifa_addr,
                  let maskPtr = current.pointee.ifa_netmask,
                  addrPtr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let name = String(cString: current.pointee.ifa_name)
            let lower = name.lowercased()
            // Skip cellular, VPN tunnels, and Apple Wireless Direct Link interfaces.
            if lower.hasPrefix("pdp_ip") || lower.hasPrefix("utun") || lower.hasPrefix("awdl") || lower.hasPrefix("llw") {
                continue
            }

            let ipNet = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let maskNet = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ip = UInt32(bigEndian: ipNet)
            let mask = UInt32(bigEndian: maskNet)
            if ip == 0 || mask == 0 { continue }

            let iface = LocalInterface(ip: ip, mask: mask, name: name)
            if lower.hasPrefix("en") || lower.hasPrefix("bridge") {
                preferred.append(iface)
            } else {
                fallback.append(iface)
            }
        }
        return preferred.isEmpty ? fallback : preferred
    }

    /// Clamps masks wider than /24 so scans stay quick (~254 hosts max).
    private static func effectiveMask(_ rawMask: UInt32) -> UInt32 {
        let minMask: UInt32 = 0xFFFF_FF00
        return (rawMask < minMask) ? minMask : rawMask
    }

    private static func prefixLength(_ mask: UInt32) -> Int {
        mask.nonzeroBitCount
    }

    private static func buildSubnetHosts(for iface: LocalInterface) -> [UInt32] {
        let mask = effectiveMask(iface.mask)
        let network = iface.ip & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }

        var hosts: [UInt32] = []
        hosts.reserveCapacity(Int(min(broadcast - network - 1, 254)))
        var cur = network + 1
        while cur < broadcast {
            if cur != iface.ip {
                hosts.append(cur)
            }
            cur += 1
        }
        return hosts
    }

    private static func formatIPv4(_ hostOrder: UInt32) -> String {
        "\((hostOrder >> 24) & 0xFF).\((hostOrder >> 16) & 0xFF).\((hostOrder >> 8) & 0xFF).\(hostOrder & 0xFF)"
    }

    // MARK: - Probe & fingerprinting

    private static func probeTarget(hostIP: UInt32, port: Int) async -> DiscoveredLANService? {
        guard !Task.isCancelled else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        guard tcpConnect(hostIP: hostIP, port: port, timeoutMs: 420) else {
            return nil
        }
        let latency = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        let ipStr = formatIPv4(hostIP)
        guard !Task.isCancelled else { return nil }

        let hostname = reverseDNS(hostIP: hostIP)
        let fp = await fingerprintHTTPOrDAV(ip: ipStr, port: port)
        return DiscoveredLANService(
            ip: ipStr,
            port: port,
            hostname: hostname,
            serviceLabel: fp.label,
            serverKind: fp.kind,
            scheme: fp.scheme,
            isLikelyFileServer: fp.isLikelyFileServer,
            detail: fp.detail,
            latencyMs: max(1, latency)
        )
    }

    private static func tcpConnect(hostIP: UInt32, port: Int, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = UInt16(port).bigEndian
        sin.sin_addr = in_addr(s_addr: hostIP.bigEndian)

        let rc = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = Darwin.poll(&pfd, 1, timeoutMs)
        guard pr > 0 else { return false }

        var soErr: Int32 = 0
        var soErrLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soErrLen) == 0 else {
            return false
        }
        return soErr == 0
    }

    private static func reverseDNS(hostIP: UInt32) -> String? {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_addr = in_addr(s_addr: hostIP.bigEndian)

        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getnameinfo(
                    saPtr,
                    socklen_t(MemoryLayout<sockaddr_in>.size),
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NAMEREQD
                )
            }
        }
        guard status == 0 else { return nil }
        let name = String(decoding: hostBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return name.isEmpty ? nil : name
    }

    private struct Fingerprint {
        let label: String
        let kind: RemoteServerKind
        let scheme: String
        let isLikelyFileServer: Bool
        let detail: String?
    }

    private static func fingerprintHTTPOrDAV(ip: String, port: Int) async -> Fingerprint {
        let scheme = (port == 443) ? "https" : "http"
        guard let url = URL(string: "\(scheme)://\(ip):\(port)/") else {
            return Fingerprint(label: "Open Port", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: nil)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.4
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.4)
        req.httpMethod = "GET"
        req.setValue("Shiori-LANScan/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/json;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return Fingerprint(label: "Open Port", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: nil)
            }

            let serverHeader = (http.value(forHTTPHeaderField: "Server") ?? "").lowercased()
            let davHeader = http.value(forHTTPHeaderField: "DAV") ?? ""
            let snippet = String(decoding: data.prefix(8192), as: UTF8.self)
            let lowerBody = snippet.lowercased()
            let title = extractHTMLTitle(from: snippet)

            if !davHeader.isEmpty {
                return Fingerprint(label: "WebDAV", kind: scheme == "https" ? .webdav : .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }
            if lowerBody.contains("files within") || lowerBody.contains("id=\"files\"") || lowerBody.contains("view-tiles") {
                return Fingerprint(label: "npx serve", kind: .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }
            if serverHeader.contains("simplehttp") || serverHeader.contains("python") {
                return Fingerprint(label: "Python HTTP", kind: .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }
            if serverHeader.contains("rclone") || lowerBody.contains("rclone") {
                return Fingerprint(label: "rclone", kind: .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }
            if lowerBody.contains("index of /") {
                let lbl = serverHeader.contains("nginx") ? "nginx Index"
                    : serverHeader.contains("apache") ? "Apache Index"
                    : "HTTP Index"
                return Fingerprint(label: lbl, kind: .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }

            // Probe OPTIONS quickly to detect WebDAV servers that don't send DAV on GET.
            var optReq = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.0)
            optReq.httpMethod = "OPTIONS"
            if let (_, optResp) = try? await session.data(for: optReq),
               let optHTTP = optResp as? HTTPURLResponse,
               let optDAV = optHTTP.value(forHTTPHeaderField: "DAV"),
               !optDAV.isEmpty {
                return Fingerprint(label: "WebDAV", kind: scheme == "https" ? .webdav : .httpServer, scheme: scheme, isLikelyFileServer: true, detail: title)
            }

            if serverHeader.contains("caddy") {
                return Fingerprint(label: "Caddy", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: title)
            }
            if serverHeader.contains("nginx") {
                return Fingerprint(label: "nginx", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: title)
            }
            if serverHeader.contains("apache") {
                return Fingerprint(label: "Apache", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: title)
            }
            let baseLabel = (scheme == "https") ? "HTTPS" : "HTTP"
            return Fingerprint(label: "\(baseLabel) (\(http.statusCode))", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: title)
        } catch {
            if scheme == "https" {
                return Fingerprint(label: "HTTPS (443)", kind: .webdav, scheme: "https", isLikelyFileServer: false, detail: "TLS certificate mismatch or non-HTTP")
            }
            return Fingerprint(label: "Open Port", kind: .httpServer, scheme: scheme, isLikelyFileServer: false, detail: nil)
        }
    }

    private static let titleRegex = try! NSRegularExpression(
        pattern: #"<title[^>]*>([\s\S]*?)</title>"#,
        options: [.caseInsensitive]
    )

    private static func extractHTMLTitle(from html: String) -> String? {
        let ns = html as NSString
        guard let m = titleRegex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var raw = ns.substring(with: m.range(at: 1))
        raw = raw.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(60))
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = NoRedirectDelegate()
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
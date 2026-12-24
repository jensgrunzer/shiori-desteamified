// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import Foundation
import Observation
import Security

enum RemoteServerKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case webdav
    case httpServer

    var displayName: String {
        switch self {
        case .webdav: "WebDAV (HTTPS)"
        case .httpServer: "HTTP LAN (npx serve)"
        }
    }

    var shortBadge: String {
        switch self {
        case .webdav: "WebDAV"
        case .httpServer: "HTTP"
        }
    }

    var allowsHTTP: Bool {
        self == .httpServer
    }
}

/// A saved remote game source: either a strict-HTTPS WebDAV server or a local LAN
/// HTTP file server such as `npx serve`.
struct RemoteWebDAVServer: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var kind: RemoteServerKind
    var baseURL: String
    var username: String
    var startPath: String

    init(
        id: UUID = UUID(),
        name: String = "VN WebDAV",
        kind: RemoteServerKind = .webdav,
        baseURL: String = "https://",
        username: String = "",
        startPath: String = "/"
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.username = username
        self.startPath = startPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(RemoteServerKind.self, forKey: .kind) ?? .webdav
        baseURL = try c.decode(String.self, forKey: .baseURL)
        username = try c.decode(String.self, forKey: .username)
        startPath = try c.decodeIfPresent(String.self, forKey: .startPath) ?? "/"
    }

    /// Validated URL for `baseURL` (without `startPath`), normalized with a trailing slash.
    var normalizedBaseURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withSlash = trimmed.hasSuffix("/") ? trimmed : trimmed + "/"
        guard let base = URL(string: withSlash),
              let scheme = base.scheme?.lowercased(),
              base.host?.isEmpty == false else { return nil }
        if kind.allowsHTTP {
            guard scheme == "http" || scheme == "https" else { return nil }
        } else {
            guard scheme == "https" else { return nil }
        }
        return base
    }

    /// Validated URL combining `baseURL` and `startPath`, normalized with a trailing slash.
    var normalizedRootURL: URL? {
        guard let base = normalizedBaseURL else { return nil }
        return WebDAVBrowserClient.resolveDirectoryURL(
            pathInput: startPath,
            baseURL: base,
            currentURL: base,
            allowHTTP: kind.allowsHTTP
        ) ?? base
    }
}

/// Manages saved remote servers and credentials.
/// Passwords live in Keychain with a UserDefaults fallback for LiveContainer.
@MainActor @Observable
final class RemoteLibraryStore {
    private static let serversKey = "remotelib.servers.v1"
    private static let selectedKey = "remotelib.selected.v1"
    private static let service = "com.owencramer.vnhub.remotelib"

    private(set) var servers: [RemoteWebDAVServer] = []
    var selectedServerID: UUID? {
        didSet {
            if let selectedServerID {
                UserDefaults.standard.set(selectedServerID.uuidString, forKey: Self.selectedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.selectedKey)
            }
        }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.serversKey),
           let decoded = try? JSONDecoder().decode([RemoteWebDAVServer].self, from: data) {
            servers = decoded
        }
        if let raw = UserDefaults.standard.string(forKey: Self.selectedKey),
           let uuid = UUID(uuidString: raw),
           servers.contains(where: { $0.id == uuid }) {
            selectedServerID = uuid
        } else {
            selectedServerID = servers.first?.id
        }
    }

    func saveServer(_ server: RemoteWebDAVServer, password: String) {
        var cleaned = server
        cleaned.name = cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.name.isEmpty {
            cleaned.name = cleaned.kind == .httpServer ? "PC HTTP Server" : "WebDAV Server"
        }
        cleaned.baseURL = cleaned.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.username = cleaned.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.startPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleaned.startPath = "/"
        }

        if let idx = servers.firstIndex(where: { $0.id == cleaned.id }) {
            servers[idx] = cleaned
        } else {
            servers.append(cleaned)
        }
        setPassword(password, for: cleaned.id)
        if selectedServerID == nil { selectedServerID = cleaned.id }
        persist()
    }

    func deleteServer(id: UUID) {
        servers.removeAll { $0.id == id }
        setPassword("", for: id)
        if selectedServerID == id {
            selectedServerID = servers.first?.id
        }
        persist()
    }

    func password(for id: UUID) -> String {
        let account = "server.\(id.uuidString)"
        let fallback = "remotelib.fallback.\(id.uuidString)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return UserDefaults.standard.string(forKey: fallback) ?? ""
    }

    func setPassword(_ value: String, for id: UUID) {
        let account = "server.\(id.uuidString)"
        let fallback = "remotelib.fallback.\(id.uuidString)"
        let del: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(del as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else {
            UserDefaults.standard.removeObject(forKey: fallback)
            return
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
            UserDefaults.standard.removeObject(forKey: fallback)
        } else {
            UserDefaults.standard.set(value, forKey: fallback)
        }
    }

    static func prefillFromCloudSync() -> (server: RemoteWebDAVServer, password: String)? {
        guard !CloudSyncConfig.provider.isGoogleDrive else { return nil }
        let url = CloudSyncConfig.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.lowercased().hasPrefix("https://"), url.count > 8 else { return nil }
        let server = RemoteWebDAVServer(
            name: CloudSyncConfig.provider.shortName,
            kind: .webdav,
            baseURL: url,
            username: CloudSyncConfig.username,
            startPath: "/"
        )
        return (server, CloudSyncConfig.password)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: Self.serversKey)
        }
    }
}
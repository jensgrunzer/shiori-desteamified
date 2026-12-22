// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Security

enum CloudSyncProvider: String, CaseIterable, Identifiable, Sendable {
    case googleDrive
    case koofr
    case koofrGoogleDrive
    case koofrOneDrive
    case koofrDropbox
    case infiniCloud
    case customWebDAV

    var id: String { rawValue }

    var isGoogleDrive: Bool { self == .googleDrive }

    var title: String {
        switch self {
        case .googleDrive: "Google Drive (Direct Sign-In)"
        case .koofr: "Koofr (WebDAV, EU/DE 10 GB)"
        case .koofrGoogleDrive: "Koofr -> Google Drive (WebDAV)"
        case .koofrOneDrive: "Koofr -> OneDrive (WebDAV)"
        case .koofrDropbox: "Koofr -> Dropbox (WebDAV)"
        case .infiniCloud: "InfiniCLOUD (WebDAV, JP 20 GB)"
        case .customWebDAV: "Custom WebDAV"
        }
    }

    var shortName: String {
        switch self {
        case .googleDrive: "Google Drive"
        case .koofr: "Koofr"
        case .koofrGoogleDrive: "Koofr / Google Drive"
        case .koofrOneDrive: "Koofr / OneDrive"
        case .koofrDropbox: "Koofr / Dropbox"
        case .infiniCloud: "InfiniCLOUD"
        case .customWebDAV: "WebDAV"
        }
    }

    var defaultServerURL: String {
        switch self {
        case .googleDrive: ""
        case .koofr: "https://app.koofr.net/dav/Koofr/"
        case .koofrGoogleDrive: "https://app.koofr.net/dav/Google%20Drive/"
        case .koofrOneDrive: "https://app.koofr.net/dav/OneDrive/"
        case .koofrDropbox: "https://app.koofr.net/dav/Dropbox/"
        case .infiniCloud: "https://<node>.teracloud.jp/dav/"
        case .customWebDAV: "https://"
        }
    }
}

struct CloudSyncSnapshot: Sendable {
    let provider: CloudSyncProvider
    let remoteRoot: String
    let encrypt: Bool
    let passphrase: String
    // WebDAV
    let serverURL: String
    let username: String
    let password: String
    // Google Drive
    let googleClientID: String
    let googleRefreshToken: String
    let googleAccessToken: String
    let googleTokenExpiry: Date

    var isValid: Bool {
        if encrypt && passphrase.isEmpty { return false }
        if provider.isGoogleDrive {
            return !googleClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !googleRefreshToken.isEmpty
        }
        guard let url = URL(string: serverURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host?.isEmpty == false,
              !username.trimmingCharacters(in: .whitespaces).isEmpty,
              !password.isEmpty
        else { return false }
        return true
    }
}

enum CloudSyncConfig {
    private static let enabledKey = "cloudsync.enabled"
    private static let providerKey = "cloudsync.provider"
    private static let urlKey = "cloudsync.webdav.url"
    private static let rootKey = "cloudsync.remoteRoot"
    private static let userKey = "cloudsync.webdav.user"
    private static let encryptKey = "cloudsync.encrypt"
    private static let googleClientIDKey = "cloudsync.google.clientID"
    private static let googleEmailKey = "cloudsync.google.email"
    private static let googleExpiryKey = "cloudsync.google.expiry"

    private static let service = "com.owencramer.vnhub.cloudsync"
    private static let passAccount = "webdav.password"
    private static let encAccount = "enc.passphrase"
    private static let googleRefreshAccount = "google.refresh"
    private static let googleAccessAccount = "google.access"

    private static let fallbackPassKey = "cloudsync.fallback.pass"
    private static let fallbackEncKey = "cloudsync.fallback.enc"
    private static let fallbackGoogleRefreshKey = "cloudsync.fallback.grefresh"
    private static let fallbackGoogleAccessKey = "cloudsync.fallback.gaccess"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var provider: CloudSyncProvider {
        get { UserDefaults.standard.string(forKey: providerKey).flatMap(CloudSyncProvider.init(rawValue:)) ?? .googleDrive }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: providerKey) }
    }

    static var remoteRoot: String {
        get {
            let v = (UserDefaults.standard.string(forKey: rootKey) ?? "ShioriSaves").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            return v.isEmpty ? "ShioriSaves" : v
        }
        set {
            let v = newValue.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            UserDefaults.standard.set(v.isEmpty ? "ShioriSaves" : v, forKey: rootKey)
        }
    }

    static var serverURL: String {
        get { UserDefaults.standard.string(forKey: urlKey) ?? CloudSyncProvider.koofr.defaultServerURL }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlKey) }
    }

    static var username: String {
        get { UserDefaults.standard.string(forKey: userKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: userKey) }
    }

    static var password: String {
        get { loadSecret(account: passAccount, fallbackKey: fallbackPassKey) }
        set { saveSecret(newValue, account: passAccount, fallbackKey: fallbackPassKey) }
    }

    static var encrypt: Bool {
        get { UserDefaults.standard.bool(forKey: encryptKey) }
        set { UserDefaults.standard.set(newValue, forKey: encryptKey) }
    }

    static var passphrase: String {
        get { loadSecret(account: encAccount, fallbackKey: fallbackEncKey) }
        set { saveSecret(newValue, account: encAccount, fallbackKey: fallbackEncKey) }
    }

    static var googleClientID: String {
        get { UserDefaults.standard.string(forKey: googleClientIDKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: googleClientIDKey) }
    }

    static var googleEmail: String {
        get { UserDefaults.standard.string(forKey: googleEmailKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: googleEmailKey) }
    }

    static var googleRefreshToken: String {
        get { loadSecret(account: googleRefreshAccount, fallbackKey: fallbackGoogleRefreshKey) }
        set { saveSecret(newValue, account: googleRefreshAccount, fallbackKey: fallbackGoogleRefreshKey) }
    }

    static var googleAccessToken: String {
        get { loadSecret(account: googleAccessAccount, fallbackKey: fallbackGoogleAccessKey) }
        set { saveSecret(newValue, account: googleAccessAccount, fallbackKey: fallbackGoogleAccessKey) }
    }

    static var googleTokenExpiry: Date {
        get {
            let t = UserDefaults.standard.double(forKey: googleExpiryKey)
            return t > 0 ? Date(timeIntervalSince1970: t) : .distantPast
        }
        set {
            UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: googleExpiryKey)
        }
    }

    static var isConfigured: Bool { snapshot().isValid }

    static func snapshot() -> CloudSyncSnapshot {
        CloudSyncSnapshot(
            provider: provider,
            remoteRoot: remoteRoot,
            encrypt: encrypt,
            passphrase: passphrase,
            serverURL: serverURL,
            username: username,
            password: password,
            googleClientID: googleClientID,
            googleRefreshToken: googleRefreshToken,
            googleAccessToken: googleAccessToken,
            googleTokenExpiry: googleTokenExpiry
        )
    }

    static func clearGoogleSession() {
        googleRefreshToken = ""
        googleAccessToken = ""
        googleTokenExpiry = .distantPast
        googleEmail = ""
    }

    static func isGameEnabled(_ appID: UInt32) -> Bool {
        UserDefaults.standard.object(forKey: "cloudsync.game.\(appID)") as? Bool ?? true
    }

    static func setGameEnabled(_ appID: UInt32, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "cloudsync.game.\(appID)")
    }

    static func gameKey(for gameFolder: URL) -> String {
        let raw = gameFolder.lastPathComponent
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        var out = ""
        for scalar in raw.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.hasSuffix("-") {
                out.append("-")
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "game" : trimmed
    }

    private static func loadSecret(account: String, fallbackKey: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let value = String(data: data, encoding: .utf8) {
            return value
        }
        return UserDefaults.standard.string(forKey: fallbackKey) ?? ""
    }

    private static func saveSecret(_ value: String, account: String, fallbackKey: String) {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else {
            UserDefaults.standard.removeObject(forKey: fallbackKey)
            return
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        if SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess {
            UserDefaults.standard.removeObject(forKey: fallbackKey)
        } else {
            UserDefaults.standard.set(value, forKey: fallbackKey)
        }
    }
}
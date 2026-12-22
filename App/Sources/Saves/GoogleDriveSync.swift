// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import AuthenticationServices
#endif
import CryptoKit
import Foundation
import Security
#if os(iOS)
import UIKit
#endif

enum GoogleDriveClient {
    static let scope = "https://www.googleapis.com/auth/drive.file openid email"

    enum DriveError: LocalizedError {
        case invalidClientID
        case cancelled
        case oauthFailed(String)
        case missingRefreshToken
        case httpError(Int, String)

        var errorDescription: String? {
            switch self {
            case .invalidClientID:
                "Enter a valid Google iOS OAuth Client ID (ending in .apps.googleusercontent.com)."
            case .cancelled:
                "Google sign-in was cancelled."
            case let .oauthFailed(msg):
                "Google sign-in failed: \(msg)"
            case .missingRefreshToken:
                "Google sign-in is required. Sign in from Settings -> Saves -> Cloud Sync."
            case let .httpError(code, msg):
                if code == 401 { "Google authorization expired or revoked. Sign in again." }
                else { "Google Drive error HTTP \(code): \(msg)" }
            }
        }
    }

    nonisolated static func iosRedirect(clientID: String) -> (scheme: String, redirectURI: String)? {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: ".apps.googleusercontent.com", options: .caseInsensitive) else { return nil }
        let prefix = trimmed[..<range.lowerBound]
        guard !prefix.isEmpty else { return nil }
        let scheme = "com.googleusercontent.apps.\(prefix)"
        return (scheme, "\(scheme):/oauth2redirect")
    }

    #if os(iOS)
    @MainActor
    static func signIn(clientID: String) async throws -> (email: String?, refreshToken: String, accessToken: String, expiry: Date) {
        guard let redirect = iosRedirect(clientID: clientID) else { throw DriveError.invalidClientID }
        let verifier = randomBase64URL(byteCount: 32)
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomBase64URL(byteCount: 16)

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "redirect_uri", value: redirect.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state)
        ]
        guard let authURL = comps.url else { throw DriveError.oauthFailed("Bad auth URL") }

        let anchor = WebAuthPresentationAnchor()
        let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: redirect.scheme) { url, err in
                if let err = err as? ASWebAuthenticationSessionError, err.code == .canceledLogin {
                    cont.resume(throwing: DriveError.cancelled)
                } else if let err {
                    cont.resume(throwing: DriveError.oauthFailed(err.localizedDescription))
                } else if let url {
                    cont.resume(returning: url)
                } else {
                    cont.resume(throwing: DriveError.oauthFailed("No callback URL"))
                }
            }
            session.presentationContextProvider = anchor
            session.prefersEphemeralWebBrowserSession = false
            if !session.start() {
                cont.resume(throwing: DriveError.oauthFailed("Couldn't open Google sign-in sheet"))
            }
        }

        let q = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let err = q.first(where: { $0.name == "error" })?.value {
            throw DriveError.oauthFailed(err)
        }
        guard q.first(where: { $0.name == "state" })?.value == state,
              let code = q.first(where: { $0.name == "code" })?.value else {
            throw DriveError.oauthFailed("Invalid OAuth callback state or missing code")
        }

        let tokens = try await exchangeCode(
            code: code,
            clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            redirectURI: redirect.redirectURI,
            codeVerifier: verifier
        )
        let email = try? await fetchEmail(accessToken: tokens.accessToken)
        return (email, tokens.refreshToken, tokens.accessToken, tokens.expiry)
    }
    #endif

    nonisolated private static func exchangeCode(code: String, clientID: String, redirectURI: String,
                                                 codeVerifier: String) async throws -> (refreshToken: String, accessToken: String, expiry: Date) {
        let params: [(String, String)] = [
            ("client_id", clientID),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code")
        ]
        let (status, data) = try await formPost(url: "https://oauth2.googleapis.com/token", params: params)
        guard (200 ... 299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DriveError.oauthFailed("Token exchange HTTP \(status): \(body)")
        }
        guard let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            throw DriveError.oauthFailed("Google didn't return a refresh token. Revoke app access in your Google Account and sign in again.")
        }
        let expiresIn = (json["expires_in"] as? Double) ?? 3600
        return (refresh, access, Date().addingTimeInterval(max(60, expiresIn - 60)))
    }

    nonisolated static func refreshAccessToken(clientID: String, refreshToken: String) async throws -> (accessToken: String, expiry: Date) {
        guard !refreshToken.isEmpty else { throw DriveError.missingRefreshToken }
        let params: [(String, String)] = [
            ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token")
        ]
        let (status, data) = try await formPost(url: "https://oauth2.googleapis.com/token", params: params)
        guard (200 ... 299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DriveError.oauthFailed("Refresh HTTP \(status): \(body)")
        }
        let expiresIn = (json["expires_in"] as? Double) ?? 3600
        return (access, Date().addingTimeInterval(max(60, expiresIn - 60)))
    }

    nonisolated static func fetchEmail(accessToken: String) async throws -> String? {
        var req = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!, timeoutInterval: 15)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200 ... 299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["email"] as? String
    }

    nonisolated private static func formPost(url: String, params: [(String, String)]) async throws -> (Int, Data) {
        var req = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        req.httpBody = Data(encoded.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }

    nonisolated private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

#if os(iOS)
@MainActor
private final class WebAuthPresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? ASPresentationAnchor()
    }
}
#endif
// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

enum VNDBError: LocalizedError, Sendable {
    case httpStatus(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case let .httpStatus(code, body):
            if code == 401 { return "VNDB token was rejected (401). Check your token in Settings." }
            if code == 429 { return "VNDB rate limit reached (429). Try again in a moment." }
            return body.isEmpty ? "VNDB returned HTTP \(code)." : "VNDB error (\(code)): \(body)"
        case .invalidResponse:
            return "Invalid response from VNDB."
        }
    }
}

private struct VNDBPage<T: Decodable & Sendable>: Decodable, Sendable {
    let results: [T]
    let more: Bool
}

private struct VNDBLabelsResponse: Decodable, Sendable {
    let labels: [VNDBLabel]
}

/// Zero-dependency client for VNDB Kana API v2 (https://api.vndb.org/kana).
/// Metadata endpoints work without auth; list endpoints use a personal access token.
actor VNDBClient {
    static let endpoint = URL(string: "https://api.vndb.org/kana")!
    static let vnFields =
        "id,title,alttitle,titles{lang,title},released,length,length_minutes,rating,votecount,description,developers{name},image{url,thumbnail,dims,sexual,violence},screenshots{url,thumbnail,sexual,violence}"

    private let session: URLSession
    private var token: String?

    init(session: URLSession = .shared, token: String? = nil) {
        self.session = session
        self.token = token
    }

    func setToken(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmed?.isEmpty == true) ? nil : trimmed
    }

    private func sendData(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        jsonBody: Any? = nil
    ) async throws -> Data {
        var components = URLComponents(url: Self.endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else { throw VNDBError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        if let token, !token.isEmpty {
            request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw VNDBError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw VNDBError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    // MARK: - Metadata (no auth required)

    func searchVN(query: String, limit: Int = 20) async throws -> [VNDBVN] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let body: [String: Any] = [
            "filters": ["search", "=", trimmed],
            "fields": Self.vnFields,
            "sort": "searchrank",
            "results": min(max(limit, 1), 100),
        ]
        let data = try await sendData(path: "vn", method: "POST", jsonBody: body)
        return try JSONDecoder().decode(VNDBPage<VNDBVN>.self, from: data).results
    }

    func fetchVN(id: String) async throws -> VNDBVN? {
        let body: [String: Any] = [
            "filters": ["id", "=", id],
            "fields": Self.vnFields,
            "results": 1,
        ]
        let data = try await sendData(path: "vn", method: "POST", jsonBody: body)
        return try JSONDecoder().decode(VNDBPage<VNDBVN>.self, from: data).results.first
    }

    func findSteamAppID(forVN vnID: String) async throws -> UInt32? {
        struct ReleasePage: Decodable {
            struct Release: Decodable {
                struct Link: Decodable { var name: String; var id: String }
                var extlinks: [Link]?
            }
            var results: [Release]
        }
        let body: [String: Any] = [
            "filters": ["vn", "=", ["id", "=", vnID]],
            "fields": "extlinks{name,id}",
            "results": 50,
        ]
        let data = try await sendData(path: "release", method: "POST", jsonBody: body)
        let page = try JSONDecoder().decode(ReleasePage.self, from: data)
        for release in page.results {
            if let steam = release.extlinks?.first(where: { $0.name == "steam" }),
               let appID = UInt32(steam.id) {
                return appID
            }
        }
        return nil
    }

    // MARK: - Account & list sync (personal access token)

    func authInfo() async throws -> VNDBAuthInfo {
        let data = try await sendData(path: "authinfo", method: "GET")
        return try JSONDecoder().decode(VNDBAuthInfo.self, from: data)
    }

    func fetchLabels(userID: String) async throws -> [VNDBLabel] {
        let data = try await sendData(
            path: "ulist_labels",
            method: "GET",
            queryItems: [URLQueryItem(name: "user", value: userID)]
        )
        return try JSONDecoder().decode(VNDBLabelsResponse.self, from: data).labels
    }

    func fetchListEntries(userID: String, maxPages: Int = 10) async throws -> [VNDBListEntry] {
        var all: [VNDBListEntry] = []
        var page = 1
        while page <= maxPages {
            let body: [String: Any] = [
                "user": userID,
                "fields": "id,vote,notes,started,finished,labels{id,label}",
                "results": 100,
                "page": page,
            ]
            let data = try await sendData(path: "ulist", method: "POST", jsonBody: body)
            let decoded = try JSONDecoder().decode(VNDBPage<VNDBListEntry>.self, from: data)
            all.append(contentsOf: decoded.results)
            if !decoded.more { break }
            page += 1
            try? await Task.sleep(for: .milliseconds(350))
        }
        return all
    }

    func updateListEntry(
        vnID: String,
        labelsSet: [Int] = [],
        labelsUnset: [Int] = [],
        vote: Int? = nil,
        clearVote: Bool = false,
        started: String? = nil,
        finished: String? = nil,
        notes: String? = nil
    ) async throws {
        var body: [String: Any] = [:]
        if !labelsSet.isEmpty { body["labels_set"] = labelsSet }
        if !labelsUnset.isEmpty { body["labels_unset"] = labelsUnset }
        if clearVote {
            body["vote"] = NSNull()
        } else if let vote {
            body["vote"] = max(10, min(100, vote))
        }
        if let started { body["started"] = started.isEmpty ? NSNull() : started }
        if let finished { body["finished"] = finished.isEmpty ? NSNull() : finished }
        if let notes { body["notes"] = notes.isEmpty ? NSNull() : notes }
        _ = try await sendData(path: "ulist/\(vnID)", method: "PATCH", jsonBody: body)
    }

    func deleteListEntry(vnID: String) async throws {
        _ = try await sendData(path: "ulist/\(vnID)", method: "DELETE")
    }
}

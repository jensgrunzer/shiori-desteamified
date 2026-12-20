// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

struct VNDBImage: Codable, Equatable, Sendable {
    var url: String
    var thumbnail: String?
    var dims: [Int]?
    var sexual: Double?
    var violence: Double?
}

struct VNDBDeveloper: Codable, Equatable, Sendable {
    var name: String
}

struct VNDBTitle: Codable, Equatable, Sendable {
    var lang: String
    var title: String
}

struct VNDBVN: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var alttitle: String?
    var titles: [VNDBTitle]?
    var released: String?
    var length: Int?
    var length_minutes: Int?
    var rating: Double?
    var votecount: Int?
    var description: String?
    var developers: [VNDBDeveloper]?
    var image: VNDBImage?
    var screenshots: [VNDBImage]?

    var developerName: String? { developers?.first?.name }

    var englishTitle: String {
        if let en = titles?.first(where: { $0.lang == "en" })?.title, !en.isEmpty {
            return en
        }
        return title
    }

    func coverURL(blurNSFW: Bool) -> URL? {
        guard let image else { return nil }
        if blurNSFW, (image.sexual ?? 0) > 0.5 || (image.violence ?? 0) > 1.0 {
            return nil
        }
        return URL(string: image.url)
    }

    func heroURL(blurNSFW: Bool) -> URL? {
        if let shots = screenshots {
            let safe = shots.first { shot in
                !blurNSFW || ((shot.sexual ?? 0) <= 0.5 && (shot.violence ?? 0) <= 1.0)
            }
            if let safe, let url = URL(string: safe.url) { return url }
        }
        return coverURL(blurNSFW: blurNSFW)
    }
}

struct VNDBAuthInfo: Codable, Equatable, Sendable {
    var id: String
    var username: String
    var permissions: [String]

    var canReadList: Bool { permissions.contains("listread") }
    var canWriteList: Bool { permissions.contains("listwrite") }
}

struct VNDBLabel: Codable, Equatable, Identifiable, Hashable, Sendable {
    var id: Int
    var label: String
    var `private`: Bool?
    var count: Int?

    /// Standard VNDB mutually-exclusive labels (1 Playing, 2 Finished, 3 Stalled, 4 Dropped, 5 Wishlist).
    static let standardStatusIDs: Set<Int> = [1, 2, 3, 4, 5]
}

struct VNDBListLabelRef: Codable, Equatable, Sendable {
    var id: Int
    var label: String?
}

struct VNDBListEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var vote: Int?       // 10..100
    var notes: String?
    var started: String?
    var finished: String?
    var labels: [VNDBListLabelRef]

    var statusLabelID: Int? {
        labels.first { VNDBLabel.standardStatusIDs.contains($0.id) }?.id
    }
}

struct LocalGameEntry: Codable, Equatable, Identifiable, Sendable {
    var appID: UInt32
    var name: String
    var vndbID: String?
    var steamAppID: UInt32?
    var sizeBytes: UInt64?
    var addedAt: Date

    var id: UInt32 { appID }
}

struct VNDBStoreState: Codable, Equatable, Sendable {
    var nextLocalID: UInt32 = LocalGameID.firstUnlinkedID
    var localGames: [LocalGameEntry] = []
    /// Links any game (local or Steam) to a VNDB ID ("v17").
    var vndbIDByAppID: [String: String] = [:]
    /// Cached VNDB metadata by VNDB ID ("v17").
    var cachedVNs: [String: VNDBVN] = [:]
    /// Cached user list entries by VNDB ID ("v17").
    var listEntries: [String: VNDBListEntry] = [:]
    var labels: [VNDBLabel] = []
    var blurNSFW: Bool = true
}

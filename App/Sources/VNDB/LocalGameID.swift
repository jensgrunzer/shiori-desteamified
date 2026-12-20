// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// Reserves high UInt32 IDs for local/disk-imported games so they work seamlessly
/// with GameLibrary, PlayHistory, Collections, SaveSync, PatchInstaller and all UI
/// screens without rewriting UInt32 appID across the codebase.
/// Real Steam App IDs stay well below 0x8000_0000.
enum LocalGameID {
    static let firstLocalID: UInt32 = 0x8000_0000
    static let firstUnlinkedID: UInt32 = 0xC000_0000

    static func isLocal(_ appID: UInt32) -> Bool {
        appID >= firstLocalID
    }
}

extension LibraryGame {
    /// Builds a LibraryGame from local disk + optional VNDB metadata (no Steam required).
    init(
        appID: UInt32,
        name: String,
        isVisualNovel: Bool = true,
        capsule: URL? = nil,
        capsuleLarge: URL? = nil,
        hero: URL? = nil,
        logo: URL? = nil,
        header: URL? = nil,
        estimatedSize: UInt64? = nil,
        developer: String? = nil,
        publisher: String? = nil,
        franchise: String? = nil,
        releaseDate: Date? = nil
    ) {
        self.appID = appID
        self.name = name
        self.isVisualNovel = isVisualNovel
        self.capsule = capsule
        self.capsuleLarge = capsuleLarge
        self.hero = hero
        self.logo = logo
        self.header = header
        self.estimatedSize = estimatedSize
        self.branches = nil
        self.developer = developer
        self.publisher = publisher
        self.franchise = franchise
        self.releaseDate = releaseDate
    }
}

enum VNDBText {
    /// Converts basic VNDB BBCode to readable plain text, hiding [spoiler] blocks.
    static func plainDescription(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(
            of: #"\[spoiler\][\s\S]*?\[/spoiler\]"#,
            with: "[Spoiler hidden]",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: #"\[url=[^\]]*\]([\s\S]*?)\[/url\]"#,
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: #"\[/?(b|i|u|s|code|raw|quote)\]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseDate(_ raw: String?) -> Date? {
        guard let raw, raw != "TBA" else { return nil }
        let parts = raw.split(separator: "-").compactMap { Int($0) }
        guard let year = parts.first else { return nil }
        return DateComponents(
            calendar: Calendar(identifier: .gregorian),
            timeZone: .gmt,
            year: year,
            month: parts.count > 1 ? parts[1] : 1,
            day: parts.count > 2 ? parts[2] : 1
        ).date
    }

    static func lengthEstimate(minutes: Int?, bucket: Int?) -> String? {
        if let minutes, minutes > 0 {
            let hours = Double(minutes) / 60.0
            return hours >= 10 ? "\(Int(hours.rounded()))h" : String(format: "%.1fh", hours)
        }
        switch bucket {
        case 1: return "Very short (<2h)"
        case 2: return "Short (2–10h)"
        case 3: return "Medium (10–30h)"
        case 4: return "Long (30–50h)"
        case 5: return "Very long (50h+)"
        default: return nil
        }
    }
}

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// Finds the newest playable Artemis save or quick-save slot in `<gameFolder>/saves/`.
struct ArtemisLatestSave: Equatable, Sendable {
    /// Sentinel passed to `GameLibrary.play(appID:autoLoadSave:)` to resolve the newest save after sync.
    static let latestToken = "__latest__"

    let fileName: String
    let modified: Date
    let slotNumber: Int?
    let isQuick: Bool

    var shortLabel: String {
        if isQuick { return slotNumber.map { "Quick Save \($0)" } ?? "Quick Save" }
        if fileName.lowercased().hasPrefix("auto") { return "Auto Save" }
        if let slotNumber { return "Save \(slotNumber)" }
        return "Latest Save"
    }

    static func find(in gameFolder: URL) -> ArtemisLatestSave? {
        let savesURL = gameFolder.appendingPathComponent("saves", isDirectory: true)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: savesURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let excluded: Set<String> = ["saveg.dat", "system.dat", "global.json", "read.json", "shiori_playtime.json"]
        var candidates: [ArtemisLatestSave] = []
        for url in items {
            let name = url.lastPathComponent
            let lower = name.lowercased()
            guard !excluded.contains(lower),
                  lower.hasSuffix(".dat"),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 16,
                  let modified = values.contentModificationDate
            else { continue }
            guard isPlayableSave(url) else { continue }
            let stem = (name as NSString).deletingPathExtension
            let isQuick = lower.hasPrefix("qsave") || lower.hasPrefix("quick")
            let digits = String(stem.reversed().prefix(while: { $0.isNumber }).reversed())
            let slot = digits.isEmpty ? nil : Int(digits)
            candidates.append(ArtemisLatestSave(
                fileName: name,
                modified: modified,
                slotNumber: slot,
                isQuick: isQuick
            ))
        }
        return candidates.max { a, b in
            if a.modified != b.modified { return a.modified < b.modified }
            return a.fileName < b.fileName
        }
    }

    private static func isPlayableSave(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count >= 4 else { return false }
        return head.prefix(4) == Data("BOWS".utf8) || head.first == UInt8(ascii: "{")
    }
}
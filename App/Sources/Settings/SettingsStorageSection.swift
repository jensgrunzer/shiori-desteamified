// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI
import UIKit

/// What downloaded games take: the total, what's free, a bar with a segment per game, and
/// each game's size, largest first.
struct SettingsStorageSection: View {
    @Environment(GameLibrary.self) private var games
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(LibraryCuration.self) private var curation
    @Environment(LibraryCollections.self) private var collections
    @State private var pendingDelete: GameRecord?

    /// How many games get a colour of their own in the bar; the rest share one.
    static let coloured = 6

    private var installed: [GameRecord] {
        games.installedRecords.values
            .sorted { $0.sizeBytes > $1.sizeBytes }
    }

    private var freeSpace: Int64? {
        (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    var body: some View {
        let installed = installed
        let total = installed.reduce(0) { $0 + $1.sizeBytes }
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(total.formatted(.byteCount(style: .file)))
                        .font(.title)
                        .bold()
                    Text("in \(installed.count) game\(installed.count == 1 ? "" : "s")")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let freeSpace {
                        Text("\(freeSpace.formatted(.byteCount(style: .file))) free")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if total > 0 {
                    StorageBar(sizes: installed.map(\.sizeBytes), free: freeSpace.map { UInt64(max(0, $0)) })
                }
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            ForEach(Array(installed.prefix(Self.coloured).enumerated()), id: \.element.appID) { index, record in
                StorageGameRow(record: record, colour: StorageBar.colour(index))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { pendingDelete = record } label: {
                            Label(LocalGameID.isLocal(record.appID) ? "Delete Game" : "Delete Download", systemImage: "trash")
                        }
                        .disabled(games.runningGameAppID == record.appID)
                    }
            }
            let rest = Array(installed.dropFirst(Self.coloured))
            if !rest.isEmpty {
                DisclosureGroup {
                    ForEach(rest, id: \.appID) { record in
                        StorageGameRow(record: record, colour: .gray)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { pendingDelete = record } label: {
                                    Label(LocalGameID.isLocal(record.appID) ? "Delete Game" : "Delete Download", systemImage: "trash")
                                }
                                .disabled(games.runningGameAppID == record.appID)
                            }
                    }
                } label: {
                    LabeledContent("\(rest.count) More Game\(rest.count == 1 ? "" : "s")",
                                   value: rest.reduce(0) { $0 + $1.sizeBytes }.formatted(.byteCount(style: .file)))
                }
            }
        } header: {
            Text("Storage on This \(UIDevice.current.localizedModel)")
        } footer: {
            Text("Swipe left on a game to delete local files. Steam games stay in your Steam library.")
        }
        .confirmationDialog(
            pendingDelete.map { LocalGameID.isLocal($0.appID) ? "Delete \($0.name)?" : "Delete download for \($0.name)?" } ?? "",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let rec = pendingDelete {
                let isLocal = LocalGameID.isLocal(rec.appID)
                Button(isLocal ? "Delete Game & Files" : "Delete Local Files", role: .destructive) {
                    deleteRecord(rec)
                }
            }
        } message: {
            if let rec = pendingDelete {
                Text(LocalGameID.isLocal(rec.appID)
                     ? "Removes this game from your local library and deletes its game files, patches, and saves from this device."
                     : "Deletes downloaded files, patches, and local saves from this device. Your Steam library and account are not changed.")
            }
        }
    }

    private func deleteRecord(_ rec: GameRecord) {
        pendingDelete = nil
        let appID = rec.appID
        let folder = games.folder(appID: appID, name: rec.name)
        games.delete(appID: appID, name: rec.name)
        if LocalGameID.isLocal(appID) {
            if games.runningGameAppID != appID, FileManager.default.fileExists(atPath: folder.path) {
                try? FileManager.default.removeItem(at: folder)
            }
            vndb.removeLocalGame(appID: appID)
            curation.forget(appID)
            PlayHistory.shared.forget(appID)
            if let col = collections.collection(of: appID) {
                collections.remove([appID], from: col.id)
            }
        }
    }
}
#endif

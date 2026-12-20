// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

/// Adds games from local disk (folder or .zip archive), adopts folders dropped into
/// Files › Shiori › Games, or optionally adds Steam games when signed in.
struct AddVisualNovelView: View {
    @Environment(SteamModel.self) private var steam
    @Environment(GameLibrary.self) private var games
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(LibraryCuration.self) private var curation
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    #if os(iOS)
    @State private var showingImporter = false
    @State private var isImporting = false
    @State private var importProgress = 0.0
    @State private var importDetail = ""
    @State private var importError: String?
    @State private var droppedFolders: [URL] = []
    @State private var linkAfterImport: LibraryGame?
    #endif

    private var steamCandidates: [LibraryGame] {
        steam.library
            .filter { !LocalGameID.isLocal($0.appID) && !curation.isVisualNovel($0) }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                #if os(iOS)
                Section {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("Add Game Folder or .zip…", systemImage: "folder.badge.plus")
                    }
                    .disabled(isImporting)

                    if isImporting {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: importProgress)
                            Text(importDetail.isEmpty ? "Importing…" : importDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if let importError {
                        Text(importError).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("From Disk")
                } footer: {
                    Text("You can also copy game folders directly into Files › On My \(UIDevice.current.localizedModel) › Shiori › Games and adopt them below.")
                }

                if !droppedFolders.isEmpty {
                    Section("Found in Documents/Games") {
                        ForEach(droppedFolders, id: \.self) { folder in
                            Button {
                                adopt(folder)
                            } label: {
                                HStack {
                                    Label(folder.lastPathComponent, systemImage: "folder")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("Import").foregroundStyle(.tint)
                                }
                            }
                            .disabled(isImporting)
                        }
                    }
                }
                #endif

                if !steamCandidates.isEmpty {
                    Section("From Steam (Optional)") {
                        ForEach(steamCandidates) { game in
                            Button {
                                withAnimation { curation.add(game) }
                            } label: {
                                HStack(spacing: 12) {
                                    CapsuleArt(game: game)
                                        .frame(width: 36)
                                        .clipShape(.rect(cornerRadius: 4))
                                    Text(game.name).foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "plus.circle.fill").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.folder, .zip]) { result in
                handlePicked(result)
            }
            .sheet(item: $linkAfterImport, onDismiss: { dismiss() }) { game in
                VNDBSearchSheet(game: game)
                    .environment(vndb)
                    .environment(games)
            }
            .onAppear { droppedFolders = LocalGameImporter.unregisteredFolders() }
            #endif
            .alwaysSearchable(text: $query, prompt: steamCandidates.isEmpty ? "Search" : "Filter Steam games")
            .navigationTitle("Add Game")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(isImportingFlag)
                }
            }
        }
    }

    private var isImportingFlag: Bool {
        #if os(iOS)
        isImporting
        #else
        false
        #endif
    }

    #if os(iOS)
    private func handlePicked(_ result: Result<URL, Error>) {
        switch result {
        case let .failure(error):
            importError = error.localizedDescription
        case let .success(url):
            isImporting = true
            importError = nil
            importProgress = 0
            importDetail = "Starting…"
            let appID = vndb.allocateLocalAppID()
            Task {
                do {
                    let (record, entry) = try await LocalGameImporter.importPickedItem(from: url, appID: appID) { fraction, detail in
                        Task { @MainActor in
                            importProgress = fraction
                            importDetail = detail
                        }
                    }
                    finalizeImport(record: record, entry: entry)
                } catch {
                    importError = error.localizedDescription
                }
                isImporting = false
                droppedFolders = LocalGameImporter.unregisteredFolders()
            }
        }
    }

    private func adopt(_ folder: URL) {
        isImporting = true
        importError = nil
        importProgress = 0.2
        importDetail = "Registering \(folder.lastPathComponent)…"
        let appID = vndb.allocateLocalAppID()
        Task {
            do {
                let (record, entry) = try await LocalGameImporter.adoptDroppedFolder(folder, appID: appID)
                finalizeImport(record: record, entry: entry)
            } catch {
                importError = error.localizedDescription
            }
            isImporting = false
            droppedFolders = LocalGameImporter.unregisteredFolders()
        }
    }

    private func finalizeImport(record: GameRecord, entry: LocalGameEntry) {
        games.registerLocalInstall(record)
        vndb.registerLocalGame(entry)
        let game = LibraryGame(appID: entry.appID, name: entry.name, isVisualNovel: true, estimatedSize: entry.sizeBytes)
        curation.add(game)
        linkAfterImport = game
    }
    #endif
}

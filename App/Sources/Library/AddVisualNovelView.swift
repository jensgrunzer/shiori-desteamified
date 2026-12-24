// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

/// Adds games from remote HTTPS WebDAV, BCD-Games staging, local disk (folder,
/// disc image, or archive), adopts folders dropped into Files > Shiori > Games,
/// or optionally adds Steam games when signed in.
struct AddVisualNovelView: View {
    @Environment(SteamModel.self) private var steam
    @Environment(GameLibrary.self) private var games
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(LibraryCuration.self) private var curation
    #if os(iOS)
    @Environment(RemoteLibraryStore.self) private var remoteStore
    @Environment(RemoteInstallManager.self) private var remoteInstaller
    @Environment(BCDHandoffStore.self) private var bcd
    #endif
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    #if os(iOS)
    @State private var showingImporter = false
    @State private var showWebDAVSheet = false
    @State private var showBCDSheet = false
    @State private var isImporting = false
    @State private var importDetail = ""
    @State private var importError: String?
    @State private var droppedFolders: [URL] = []
    @State private var linkAfterImport: LibraryGame?

    private static let supportedImportTypes: [UTType] = {
        var list: [UTType] = [.folder, .zip, .diskImage]
        for ext in ["iso", "mds", "mdf", "md0", "md1", "m00", "m01", "bin", "cue", "7z", "rar"] {
            if let t = UTType(filenameExtension: ext) { list.append(t) }
        }
        list.append(.data)
        return list
    }()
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
                if let job = remoteInstaller.job {
                    Section("Active Transfer") {
                        RemoteInstallJobRow(
                            job: job,
                            onOpenBCD: { showBCDSheet = true },
                            onImportedGame: { game in linkAfterImport = game }
                        )
                    }
                }

                Section {
                    Button {
                        showWebDAVSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "lock.icloud.fill")
                                .foregroundStyle(.tint)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Browse Remote Servers (WebDAV / npx serve)...")
                                    .foregroundStyle(.primary)
                                Text(remoteStore.servers.isEmpty ? "Browse WebDAV or local PC HTTP folders" : "\(remoteStore.servers.count) server(s) saved")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        showBCDSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "shippingbox.fill")
                                .foregroundStyle(.orange)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Wine Runner Bridge (Madeira / PlayPort)...")
                                    .foregroundStyle(.primary)
                                Text(bcdSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !bcd.pendingInstalls.isEmpty {
                                Text("\(bcd.pendingInstalls.count)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.2), in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                } header: {
                    Text("Remote & Disc Installers")
                } footer: {
                    Text("Streams .mds/.mdf, .iso, .bin/.cue, .zip, .7z, .rar, or folders over HTTPS with auto-resume, routing Windows installers into Madeira or PlayPort.")
                }

                Section {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("Add Folder, Disc Image, or Archive...", systemImage: "folder.badge.plus")
                    }
                    .disabled(isImporting)

                    if isImporting {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(importDetail.isEmpty ? "Importing..." : importDetail)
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
                    Text("Select a game folder, .zip/.7z/.rar, .iso, or select .mds + .mdf (or .cue + .bin) together. You can also drop folders into Files > On My \(UIDevice.current.localizedModel) > Shiori > Games.")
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
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: Self.supportedImportTypes,
                allowsMultipleSelection: true
            ) { result in
                handlePicked(result)
            }
            .sheet(isPresented: $showWebDAVSheet) {
                NavigationStack {
                    RemoteWebDAVBrowserView(onImportedGame: { game in
                        showWebDAVSheet = false
                        linkAfterImport = game
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showWebDAVSheet = false }
                        }
                    }
                }
            }
            .sheet(isPresented: $showBCDSheet) {
                NavigationStack {
                    BCDHandoffView(onImportedGame: { game in
                        showBCDSheet = false
                        linkAfterImport = game
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showBCDSheet = false }
                        }
                    }
                }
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
    private var bcdSubtitle: String {
        if bcd.hasLinkedDriveC {
            let newCount = bcd.detectedGames.filter(\.isNewSinceStaging).count
            if newCount > 0 { return "\(newCount) newly installed game(s) ready to import" }
            return "\(bcd.detectedRunner.displayName) drive_c linked - stage installers or import games"
        }
        return "Link Madeira (JP CP932) or PlayPort drive_c"
    }

    private func handlePicked(_ result: Result<[URL], Error>) {
        switch result {
        case let .failure(error):
            importError = error.localizedDescription
        case let .success(urls):
            guard !urls.isEmpty else { return }
            let exts = Set(urls.map { $0.pathExtension.lowercased() })
            let useAsyncPipeline = !exts.isDisjoint(with: ["zip", "mds", "mdf", "iso", "bin", "cue", "7z", "rar"]) || urls.count > 1
            if useAsyncPipeline {
                importError = nil
                remoteInstaller.startLocalDiscOrArchiveInstall(
                    urls: urls,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
                return
            }

            let url = urls[0]
            isImporting = true
            importError = nil
            importDetail = "Starting..."
            Task {
                do {
                    let game = try await LocalGameImporter.importFromPicker(
                        url,
                        games: games,
                        vndb: vndb,
                        curation: curation
                    ) { detail in
                        Task { @MainActor in importDetail = detail }
                    }
                    linkAfterImport = game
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
        importDetail = "Registering \(folder.lastPathComponent)..."
        Task {
            do {
                let game = try await LocalGameImporter.adoptExistingFolder(
                    folder,
                    games: games,
                    vndb: vndb,
                    curation: curation
                )
                linkAfterImport = game
            } catch {
                importError = error.localizedDescription
            }
            isImporting = false
            droppedFolders = LocalGameImporter.unregisteredFolders()
        }
    }
    #endif
}
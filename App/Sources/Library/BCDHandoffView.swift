// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BCDHandoffView: View {
    @Environment(BCDHandoffStore.self) private var bcd
    @Environment(RemoteInstallManager.self) private var installer
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(GameLibrary.self) private var games
    @Environment(LibraryCuration.self) private var curation

    var onImportedGame: ((LibraryGame) -> Void)? = nil

    @State private var showFolderPicker = false
    @State private var showDiscPicker = false
    @State private var appendTarget: BCDPendingInstall?
    @State private var importingID: String?
    @State private var moveInstalledGames = true
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var copiedID: UUID?

    private static let supportedDiscTypes: [UTType] = {
        var list: [UTType] = [.zip, .diskImage]
        for ext in ["iso", "mds", "mdf", "md0", "md1", "m00", "m01", "bin", "cue", "7z", "rar"] {
            if let t = UTType(filenameExtension: ext) { list.append(t) }
        }
        list.append(.data)
        return list
    }()

    var body: some View {
        List {
            if let job = installer.job {
                Section("Transfer") {
                    RemoteInstallJobRow(job: job, onImportedGame: onImportedGame)
                }
            }

            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if bcd.hasLinkedDriveC {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(bcd.detectedRunner.displayName) drive_c Linked")
                                .font(.body.weight(.medium))
                            Text(bcd.linkedDisplayPath ?? "")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("Relink Runner Folder...", systemImage: "folder.badge.gearshape")
                    }
                    Button(role: .destructive) {
                        bcd.unlinkBCDFolder()
                    } label: {
                        Label("Unlink Runner Folder", systemImage: "link.badge.plus")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Link Madeira (recommended) or PlayPort once for direct staging and import.")
                            .font(.subheadline.weight(.medium))
                        Text("Pick the runner's container folder, `wine/drive_c` (Madeira), or `Documents/prefix/drive_c` (PlayPort). In LiveContainer, enable \"Fix File Picker\" in container settings if the folder is hidden. Without linking, installers stage in Documents/Wine-Installers.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("Link Madeira / PlayPort Folder...", systemImage: "folder.badge.plus")
                    }
                }
            } header: {
                Text("Wine Runner Connection")
            }

            Section {
                ForEach(bcd.pendingInstalls) { pending in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(pending.gameName).font(.headline)
                            Spacer()
                            Text("\(pending.discCount) disc\(pending.discCount == 1 ? "" : "s")")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                        Text(pending.windowsPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text(ByteCountFormatter.string(fromByteCount: pending.stagedBytes, countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            Button {
                                UIPasteboard.general.string = pending.windowsPath
                                copiedID = pending.id
                            } label: {
                                Label(copiedID == pending.id ? "Copied" : "Copy Path", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                openInFiles(URL(fileURLWithPath: pending.stagedPath))
                            } label: {
                                Label("Files", systemImage: "folder")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Menu {
                                NavigationLink {
                                    RemoteWebDAVBrowserView(appendToPending: pending, onImportedGame: onImportedGame)
                                } label: {
                                    Label("Add Disc from WebDAV...", systemImage: "lock.icloud")
                                }
                                Button {
                                    appendTarget = pending
                                    showDiscPicker = true
                                } label: {
                                    Label("Add Disc from Files...", systemImage: "opticaldisc")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    bcd.removePendingInstaller(pending, deleteFiles: true)
                                } label: {
                                    Label("Delete Staged Installer", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                if bcd.pendingInstalls.isEmpty {
                    Text("No staged installers yet. Unpack a disc image containing setup.exe or autorun.inf and it will appear here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Staged Installers")
            } footer: {
                if bcd.detectedRunner == .playport {
                    Text("Installers are staged under C:\\ShioriInstallers\\<Title> inside PlayPort's prefix/drive_c.")
                } else {
                    Text("Installers are staged under C:\\ShioriInstallers\\<Title> inside Madeira's wine/drive_c.")
                }
            }

            if bcd.hasLinkedDriveC {
                Section {
                    Toggle("Move instead of copy (saves storage)", isOn: $moveInstalledGames)

                    if bcd.isScanning {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Scanning \(bcd.detectedRunner.displayName) drive_c...").foregroundStyle(.secondary)
                        }
                    } else if bcd.detectedGames.isEmpty {
                        Text("No VN folders detected in drive_c yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bcd.detectedGames) { game in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(game.displayName).font(.body.weight(.medium))
                                        if game.isNewSinceStaging {
                                            Text("NEW")
                                                .font(.caption2.weight(.bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.2), in: Capsule())
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    Text("\(game.engineName)\(game.isPlayableInShiori ? "" : " (not playable yet)") - \(game.relativePath)")
                                        .font(.caption)
                                        .foregroundStyle(game.isPlayableInShiori ? Color.secondary : Color.orange)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if importingID == game.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Import") {
                                        Task { await importDetected(game) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    Button {
                        Task { await bcd.scanForInstalledGames() }
                    } label: {
                        Label("Rescan drive_c", systemImage: "arrow.clockwise")
                    }
                    .disabled(bcd.isScanning)
                } header: {
                    Text("Installed Games in \(bcd.detectedRunner.displayName)")
                } footer: {
                    Text("Moving uses an instant APFS rename so you do not need 2x storage. Matching staged installers are deleted automatically.")
                }
            }

            Section("Runner Checklist") {
                if bcd.detectedRunner == .playport {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("PlayPort (v0.5.0+):")
                            .font(.caption.weight(.semibold))
                        Text("1. Open PlayPort (`prefix/drive_c` layout).")
                        Text("2. Import or launch `C:\\ShioriInstallers\\<Game>\\setup.exe` (32-bit WoW64 is built in).")
                        Text("3. Install into `C:\\Games\\<Game>`.")
                        Text("4. Return to Shiori and tap Import above.")
                        Text("Note: Tagged Madeira v0.2.0 does not ship Shift-JIS (CP932) yet; use a Madeira Nightly/Actions build (commit 025c0ca / PR #567 or newer) or another CP932-capable build.")
                            .foregroundStyle(.orange)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Madeira Nightly / Actions build (post-0.2.0, commit 025c0ca+):")
                            .font(.caption.weight(.semibold))
                        Text("1. Tagged v0.2.0 lacks Shift-JIS (PR #567 merged after release). Use a Nightly/Actions build or another CP932-capable Wine build.")
                        Text("2. Open Madeira (`wine/drive_c` layout), enable JIT, and add `ShioriInstallers\\<Game>\\setup.exe` in Library (+).")
                        Text("3. Enable Japanese locale (CP932 + Noto Sans JP) on that entry (or set `env.MADEIRA_JAPANESE = 1` in `Documents/madeira.cfg`).")
                        Text("4. Leave the default install path (or pick any folder) - Shiori scans all of drive_c automatically.")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Wine Runner Bridge")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if bcd.hasLinkedDriveC && bcd.detectedGames.isEmpty {
                await bcd.scanForInstalledGames()
            }
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                do {
                    try bcd.linkBCDFolder(url)
                    statusMessage = "Linked \(bcd.detectedRunner.displayName): \(bcd.linkedDisplayPath ?? url.lastPathComponent)"
                    errorMessage = nil
                } catch {
                    errorMessage = "Could not link folder: \(error.localizedDescription)"
                }
            case let .failure(error):
                errorMessage = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $showDiscPicker,
            allowedContentTypes: Self.supportedDiscTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                guard !urls.isEmpty else { return }
                installer.startLocalDiscOrArchiveInstall(
                    urls: urls,
                    appendToPendingID: appendTarget?.id,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            case let .failure(error):
                errorMessage = error.localizedDescription
            }
        }
    }

    private func importDetected(_ game: BCDDetectedGame) async {
        importingID = game.id
        errorMessage = nil
        statusMessage = nil
        let matchingPending = bcd.pendingInstalls.first {
            game.displayName.localizedCaseInsensitiveContains($0.gameName) ||
            $0.gameName.localizedCaseInsensitiveContains(game.displayName)
        }
        do {
            let imported = try await bcd.importDetectedGame(
                game,
                moveInsteadOfCopy: moveInstalledGames,
                deleteMatchingPending: matchingPending,
                vndb: vndb,
                games: games,
                curation: curation
            )
            statusMessage = "Imported \(imported.name) into Shiori."
            onImportedGame?(imported)
        } catch {
            errorMessage = error.localizedDescription
        }
        importingID = nil
    }
}
#endif
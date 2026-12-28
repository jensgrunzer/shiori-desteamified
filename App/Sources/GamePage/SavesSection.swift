// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

private struct PendingRemoteSave {
    let server: RemoteWebDAVServer
    let url: URL
    let name: String
}

/// Your progress: when you last played or saved, how many saves there are, and where they
/// sync (iCloud between your devices, Steam Cloud with the PC), with Sync Now and folder import.
struct SavesSection: View {
    let game: LibraryGame
    let record: GameRecord
    @Environment(GameLibrary.self) private var games
    @Environment(RemoteLibraryStore.self) private var remoteStore
    @Environment(VNDBAccountStore.self) private var vndb
    @State private var iCloud = false
    @State private var editingPlaytime = false
    @State private var cloudGame = true
    @State private var steamCloud = false
    @State private var syncRequested = false
    @State private var confirmingErase = false
    @State private var erasing = false
    @State private var eraseError: String?

    @State private var showingImportSource = false
    @State private var showingSaveFolderPicker = false
    @State private var showingRemoteSavePicker = false
    @State private var pendingLocalSaveFolder: URL?
    @State private var pendingRemoteSave: PendingRemoteSave?
    @State private var showingImportMode = false
    @State private var importingSaves = false
    @State private var importProgressText = ""
    @State private var importSummary: String?
    @State private var importError: String?

    private var appID: UInt32 { game.appID }
    private var history: PlayHistory { .shared }
    private var syncing: Bool {
        games.saveSync[appID] == .syncing
            || games.iCloudSync[appID] == .syncing
            || games.cloudSync[appID] == .syncing
            || games.steamCloud[appID] == .syncing
    }

    private var engineUsesSteamCloud: Bool { games.usesSteamCloud(appID) }

    var body: some View {
        GamePageSection(title: "Saves", footer: footer) {
            lastPlayedRow
            playtimeRow
            saveCountRow
            iCloudRow
            if CloudSyncConfig.isEnabled && CloudSyncConfig.isConfigured {
                cloudSyncRow
            }
            if !LocalGameID.isLocal(appID) {
                steamCloudRow
            }
            syncNowRow
            importSavesRow
            if importingSaves && !importProgressText.isEmpty {
                GamePageRow {
                    Text(importProgressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            eraseSavesRow
        }
        .modifier(SaveImportPresenter(
            folderLabel: games.folder(appID: appID, name: game.name).lastPathComponent,
            showingImportSource: $showingImportSource,
            showingSaveFolderPicker: $showingSaveFolderPicker,
            showingRemoteSavePicker: $showingRemoteSavePicker,
            showingImportMode: $showingImportMode,
            pendingLocalSaveFolder: $pendingLocalSaveFolder,
            pendingRemoteSave: $pendingRemoteSave,
            importSummary: $importSummary,
            importError: $importError,
            onConfirmMode: runPendingSaveImport
        ))
        .confirmationDialog("Erase saves for \(game.name)?", isPresented: $confirmingErase, titleVisibility: .visible) {
            Button("Erase Saves", role: .destructive, action: erase)
        } message: {
            Text(eraseMessage)
        }
        .alert("Couldn't Erase Saves", isPresented: Binding(get: { eraseError != nil }, set: { if !$0 { eraseError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(eraseError ?? "")
        }
        .onAppear(perform: loadToggles)
        .onChange(of: iCloud) { _, on in setICloud(on) }
        .onChange(of: cloudGame) { _, on in setCloudGame(on) }
        .onChange(of: steamCloud) { _, on in setSteamCloud(on) }
        .onChange(of: syncing) { _, now in if !now { syncRequested = false; refreshSaves() } }
        .task(id: appID) { refreshSaves() }
        .sheet(isPresented: $editingPlaytime) {
            PlaytimeEditorSheet(
                game: game,
                engine: record.engine?.engine,
                steamAppID: LocalGameID.isLocal(appID)
                    ? vndb.state.localGames.first(where: { $0.appID == appID })?.steamAppID
                    : appID,
                vndbID: vndb.vndbID(for: appID),
                gameFolder: games.folder(appID: appID, name: game.name),
                onSaved: { refreshSaves() }
            )
        }
    }

    private var iCloudRow: some View {
        GamePageRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(isOn: $iCloud) { Label("iCloud", systemImage: "icloud") }
                if iCloud {
                    let st = games.iCloudSync[appID] ?? games.saveSync[appID]
                    Text(GameText.sync(st))
                        .font(.footnote)
                        .foregroundStyle(syncColour(st))
                }
            }
        }
    }

    private var cloudSyncRow: some View {
        GamePageRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(isOn: $cloudGame) {
                    HStack(spacing: 6) {
                        Label(CloudSyncConfig.provider.shortName, systemImage: CloudSyncConfig.encrypt ? "lock.shield" : "externaldrive.connected.to.line.below")
                        if CloudSyncConfig.encrypt {
                            Text("AES-256")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if cloudGame {
                    Text(GameText.sync(games.cloudSync[appID]))
                        .font(.footnote)
                        .foregroundStyle(syncColour(games.cloudSync[appID]))
                }
            }
        }
    }

    private var syncNowRow: some View {
        GamePageRow {
            Button(action: syncNow) {
                HStack {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if syncRequested && syncing { ProgressView() }
                }
                .contentShape(.rect)
            }
            .disabled(syncing)
        }
    }

    private var importSavesRow: some View {
        GamePageRow {
            Button { showingImportSource = true } label: {
                HStack {
                    Label("Import Save Folder...", systemImage: "tray.and.arrow.down")
                    Spacer()
                    if importingSaves { ProgressView().controlSize(.small) }
                }
                .contentShape(.rect)
            }
            .disabled(syncing || erasing || importingSaves || games.runningGameAppID == appID)
        }
    }

    private var eraseSavesRow: some View {
        GamePageRow {
            Button(role: .destructive) { confirmingErase = true } label: {
                HStack {
                    Label("Erase Saves", systemImage: "trash")
                    Spacer()
                    if erasing { ProgressView() }
                }
                .contentShape(.rect)
            }
            .disabled(syncing || erasing || importingSaves || games.runningGameAppID == appID)
        }
    }

    @ViewBuilder private var lastPlayedRow: some View {
        if let activity = history.lastActivity(appID) {
            GamePageValueRow(title: activity.kind == .saved ? "Last saved" : "Last played",
                             value: activity.date.formatted(.relative(presentation: .named)))
        }
    }

    private var playtimeRow: some View {
        let secs = PlaytimeTracker.shared.seconds(for: appID)
        return GamePageRow {
            Button { editingPlaytime = true } label: {
                HStack {
                    Text("Playtime")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(secs > 0 ? PlaytimeTracker.format(seconds: secs) : "0m")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Image(systemName: "pencil")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(games.runningGameAppID == appID)
        }
    }

    private var saveCountRow: some View {
        let slots = history.saves[appID]?.slots ?? 0
        return GamePageValueRow(title: "Saves", value: slots == 0 ? "None yet" : slots.formatted())
    }

    @ViewBuilder private var steamCloudRow: some View {
        if games.steamCloudSupport[appID] == false {
            GamePageValueRow(title: "Steam Cloud", value: "Not used by this game")
        } else if !engineUsesSteamCloud {
            GamePageValueRow(title: "Steam Cloud", value: "Not available",
                             detail: "PC saves for this engine don't sync.")
        } else {
            GamePageRow {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(isOn: $steamCloud) { Label("Steam Cloud", systemImage: "cloud") }
                    if steamCloud {
                        Text(GameText.sync(games.steamCloud[appID]))
                            .font(.footnote)
                            .foregroundStyle(syncColour(games.steamCloud[appID]))
                        Text(steamCloudNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var steamCloudNote: String {
        if !SteamCloudSync.uploadsEnabled {
            return "Saves download before you play. Uploads are off in Settings."
        }
        if games.canUploadSteamCloud(appID) {
            return "Syncs when you start and stop; cloud copies are backed up first."
        }
        return "Saves download before you play. Saves made here don't upload: the PC's older Ren'Py might not load them."
    }

    private var footer: String {
        "If two devices change the same save, the older copy goes to saves/conflicts."
    }

    private func syncColour(_ state: GameLibrary.SaveSyncState?) -> Color {
        switch state {
        case .failed: .red
        case .unavailable: .orange
        default: .secondary
        }
    }

    private func loadToggles() {
        iCloud = games.isCloudSaveEnabled(appID)
        cloudGame = CloudSyncConfig.isGameEnabled(appID)
        steamCloud = games.isSteamCloudEnabled(appID)
    }

    private func setICloud(_ on: Bool) {
        if on != games.isCloudSaveEnabled(appID) { games.setCloudSave(appID, enabled: on) }
    }

    private func setCloudGame(_ on: Bool) {
        if on != CloudSyncConfig.isGameEnabled(appID) {
            CloudSyncConfig.setGameEnabled(appID, on)
            if on { Task { await games.syncSaves(appID: appID, direction: .both) } }
        }
    }

    private func setSteamCloud(_ on: Bool) {
        if on != games.isSteamCloudEnabled(appID) { games.setSteamCloud(appID, enabled: on) }
    }

    private var eraseMessage: String {
        let base = "Saves, settings and read text are erased here, in iCloud and on your other devices."
        return engineUsesSteamCloud && steamCloud ? base + " Steam Cloud saves download again when you play." : base
    }

    private func runPendingSaveImport(mode: SaveImportMode) {
        let savesURL = games.folder(appID: appID, name: game.name).appendingPathComponent("saves", isDirectory: true)
        let localURL = pendingLocalSaveFolder
        let remote = pendingRemoteSave
        pendingLocalSaveFolder = nil
        pendingRemoteSave = nil

        importingSaves = true
        importProgressText = "Preparing save import..."
        Task {
            do {
                let result: SaveImportResult
                if let localURL {
                    result = try await SaveImporter.importLocalFolder(localURL, into: savesURL, mode: mode)
                } else if let remote {
                    let pw = remoteStore.password(for: remote.server.id)
                    result = try await SaveImporter.importRemoteFolder(
                        folderURL: remote.url,
                        server: remote.server,
                        password: pw,
                        into: savesURL,
                        mode: mode
                    ) { done, total, name in
                        Task { @MainActor in
                            importProgressText = "Downloading (\(done)/\(total)): \(name)"
                        }
                    }
                } else {
                    importingSaves = false
                    return
                }
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(min(result.bytesCopied, UInt64(Int64.max))), countStyle: .file)
                let backupNote = result.backedUpCount > 0
                    ? " Backed up \(result.backedUpCount) existing file(s) to saves/conflicts/."
                    : ""
                importSummary = "Copied \(result.fileCount) file(s) (\(sizeStr)) into saves/.\(backupNote)"
                refreshSaves()
            } catch {
                importError = error.localizedDescription
            }
            importingSaves = false
            importProgressText = ""
        }
    }

    private func erase() {
        erasing = true
        Task {
            do { try await games.eraseSaves(appID: appID) } catch { eraseError = error.localizedDescription }
            erasing = false
            refreshSaves()
        }
    }

    private func syncNow() {
        syncRequested = true
        Task { await games.syncAllSaveLocations(appID: appID) }
    }

    private func refreshSaves() {
        let folder = games.folder(appID: appID, name: game.name)
        let engine = record.engine?.engine
        Task {
            await history.refreshSaves(appID: appID, folder: folder, engine: engine)
            await PlaytimeTracker.shared.refresh(appID: appID, gameFolder: folder)
        }
    }
}

private struct SaveImportPresenter: ViewModifier {
    let folderLabel: String
    @Binding var showingImportSource: Bool
    @Binding var showingSaveFolderPicker: Bool
    @Binding var showingRemoteSavePicker: Bool
    @Binding var showingImportMode: Bool
    @Binding var pendingLocalSaveFolder: URL?
    @Binding var pendingRemoteSave: PendingRemoteSave?
    @Binding var importSummary: String?
    @Binding var importError: String?
    let onConfirmMode: (SaveImportMode) -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Import Save Folder", isPresented: $showingImportSource, titleVisibility: .visible) {
                Button("From Files Folder...") {
                    showingSaveFolderPicker = true
                }
                Button("From Server (npx serve / WebDAV)...") {
                    showingRemoteSavePicker = true
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Copies save files into \(folderLabel)/saves.")
            }
            .confirmationDialog("How should existing saves be handled?", isPresented: $showingImportMode, titleVisibility: .visible) {
                Button("Merge (Backup Overwritten)") {
                    onConfirmMode(.merge)
                }
                Button("Replace Saves (Backup Existing)", role: .destructive) {
                    onConfirmMode(.replace)
                }
                Button("Cancel", role: .cancel) {
                    pendingLocalSaveFolder = nil
                    pendingRemoteSave = nil
                }
            } message: {
                Text("Any existing save files that get replaced are backed up under saves/conflicts/.")
            }
            .fileImporter(
                isPresented: $showingSaveFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case let .success(urls):
                    guard let url = urls.first else { return }
                    pendingLocalSaveFolder = url
                    pendingRemoteSave = nil
                    showingImportMode = true
                case let .failure(error):
                    importError = error.localizedDescription
                }
            }
            .sheet(isPresented: $showingRemoteSavePicker) {
                NavigationStack {
                    RemoteWebDAVBrowserView(onPickRemoteSaveFolder: { server, url, name in
                        showingRemoteSavePicker = false
                        pendingRemoteSave = PendingRemoteSave(server: server, url: url, name: name)
                        pendingLocalSaveFolder = nil
                        showingImportMode = true
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showingRemoteSavePicker = false }
                        }
                    }
                }
            }
            .alert("Saves Imported", isPresented: Binding(get: { importSummary != nil }, set: { if !$0 { importSummary = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importSummary ?? "")
            }
            .alert("Couldn't Import Saves", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
    }
}

private struct PlaytimeEditorSheet: View {
    let game: LibraryGame
    let engine: String?
    let steamAppID: UInt32?
    let vndbID: String?
    let gameFolder: URL
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var entries: [PlaytimeTracker.DeviceEntry] = []
    @State private var removedIDs: Set<String> = []
    @State private var hoursText = "0"
    @State private var minutesText = "0"
    @State private var errorMessage: String?

    private var editedDeviceSeconds: Int64 {
        let h = max(0, Int64(hoursText.trimmingCharacters(in: .whitespaces)) ?? 0)
        let m = max(0, min(59, Int64(minutesText.trimmingCharacters(in: .whitespaces)) ?? 0))
        return h * 3600 + m * 60
    }

    private var otherEntries: [PlaytimeTracker.DeviceEntry] {
        entries.filter { !$0.isCurrentDevice && !removedIDs.contains($0.id) }
    }

    private var projectedTotalSeconds: Int64 {
        otherEntries.reduce(editedDeviceSeconds) { $0 + $1.seconds }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Hours")
                        Spacer()
                        TextField("0", text: $hoursText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    HStack {
                        Text("Minutes")
                        Spacer()
                        TextField("0", text: $minutesText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                } header: {
                    Text("This Device")
                } footer: {
                    Text("Updates local UserDefaults and saves/shiori_playtime.json. If lowering playtime below an older cloud copy, remove the remote copy before syncing so max() merging does not restore it.")
                }

                if !otherEntries.isEmpty {
                    Section("Other Devices") {
                        ForEach(otherEntries) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.isPlaynite ? "Playnite PC" : entry.model)
                                    Text(entry.id)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(PlaytimeTracker.format(seconds: entry.seconds))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                if !entry.isPlaynite {
                                    Button(role: .destructive) {
                                        removedIDs.insert(entry.id)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }

                Section {
                    LabeledContent("New Total") {
                        Text(PlaytimeTracker.format(seconds: projectedTotalSeconds))
                            .monospacedDigit()
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Playtime")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                }
            }
            .onAppear(perform: load)
        }
    }

    private func load() {
        let loaded = PlaytimeTracker.shared.deviceEntries(appID: game.appID, gameFolder: gameFolder)
        entries = loaded
        let current = loaded.first(where: { $0.isCurrentDevice })?.seconds ?? 0
        hoursText = String(current / 3600)
        minutesText = String((current % 3600) / 60)
    }

    private func save() {
        do {
            try PlaytimeTracker.shared.setDeviceSeconds(
                appID: game.appID,
                name: game.name,
                engine: engine,
                steamAppID: steamAppID,
                vndbID: vndbID,
                gameFolder: gameFolder,
                seconds: editedDeviceSeconds,
                removeDeviceIDs: removedIDs
            )
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
#endif
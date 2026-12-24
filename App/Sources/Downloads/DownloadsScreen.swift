// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI

/// The Downloads tab: active and queued Steam downloads, patches, and remote/local
/// game installs (WebDAV, HTTP LAN, disc images, and archives) with Pause/Resume.
struct DownloadsScreen: View {
    @Environment(GameLibrary.self) private var games
    @Environment(SteamModel.self) private var steam
    @Environment(PatchInstaller.self) private var patches
    @Environment(RemoteLibraryStore.self) private var remoteStore
    @Environment(RemoteInstallManager.self) private var remoteInstaller
    @Environment(BCDHandoffStore.self) private var bcd
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(LibraryCuration.self) private var curation
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path: [LibraryRoute] = []
    @State private var linkAfterImport: LibraryGame?
    @State private var showRunnerBridge = false

    private func game(_ appID: UInt32) -> LibraryGame? { steam.library.first { $0.appID == appID } }

    private var active: LibraryGame? {
        #if DEBUG
        let preview = UInt32(exactly: UserDefaults.standard.integer(forKey: "ShioriPreviewDownloadCard")) ?? 0
        if preview != 0, let game = game(preview) { return game }
        #endif
        guard let appID = games.downloadItems.first else { return nil }
        switch games.stage(for: appID) {
        case .downloading, .preparing: return game(appID)
        default: return nil
        }
    }

    private var hasRemoteJob: Bool {
        remoteInstaller.job != nil
    }

    private var canPauseAll: Bool {
        let steamRunning = games.downloadItems.contains { appID in
            switch games.stage(for: appID) {
            case .downloading, .preparing, .queued: true
            default: false
            }
        }
        return steamRunning || (remoteInstaller.job?.isRunning == true)
    }

    private var steamHasResumable: Bool {
        games.downloadItems.contains { appID in
            switch games.stage(for: appID) {
            case .paused, .failed: true
            default: false
            }
        }
    }

    private var canResumeAll: Bool {
        steamHasResumable || remoteInstaller.canResume
    }

    private var resumeDisabled: Bool {
        let canResumeSteamNow = steamHasResumable && steam.isLoggedOn
        return !canResumeSteamNow && !remoteInstaller.canResume
    }

    var body: some View {
        let _ = RenderProbe.hit("DownloadsScreen")
        let active = active
        let upNext = games.downloadItems.filter { $0 != active?.appID }.compactMap(game)
        let patchJobs = patches.jobs.keys.sorted().compactMap { appID in patches.jobs[appID].flatMap { job in game(appID).map { (game: $0, job: job) } } }
        LibraryStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: GamePageMetrics.sectionSpacing) {
                    if let active { ActiveDownloadCard(game: active) }
                    if let remoteJob = remoteInstaller.job {
                        GamePageSection(title: "Remote & Local Installs") {
                            GamePageRow {
                                RemoteInstallJobRow(
                                    job: remoteJob,
                                    onOpenBCD: { showRunnerBridge = true },
                                    onImportedGame: { linkAfterImport = $0 }
                                )
                            }
                        }
                    }
                    if !upNext.isEmpty {
                        GamePageSection(title: active == nil ? "Queue" : "Up Next") {
                            ForEach(upNext) { DownloadQueueRow(game: $0) }
                        }
                    }
                    if !patchJobs.isEmpty {
                        GamePageSection(title: "Patches") {
                            ForEach(patchJobs, id: \.game.appID) { PatchJobRow(game: $0.game, job: $0.job) }
                        }
                    }
                    if !games.downloadItems.isEmpty || (remoteInstaller.job?.isRunning == true) {
                        Label("If iOS stops a download in the background, resume it when you return.",
                              systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: GamePageMetrics.readableWidth)
                .padding(.horizontal, ShowcaseMetrics.margin)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .overlay {
                if games.downloadItems.isEmpty && patches.jobs.isEmpty && !hasRemoteJob {
                    ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
                }
            }
            .navigationTitle("Downloads")
            .navigationSubtitle(subtitle)
            .libraryDestinations()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { ConnectionStatus() }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if canResumeAll {
                        Button("Resume All", systemImage: "arrow.clockwise.circle", action: resumeAll)
                            .disabled(resumeDisabled)
                    }
                    if canPauseAll {
                        Button("Pause All", systemImage: "pause.circle", action: pauseAll)
                    }
                    SettingsButton()
                }
            }
            .sheet(isPresented: $showRunnerBridge) {
                NavigationStack {
                    BCDHandoffView(onImportedGame: { game in
                        showRunnerBridge = false
                        linkAfterImport = game
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showRunnerBridge = false }
                        }
                    }
                }
            }
            .sheet(item: $linkAfterImport) { game in
                VNDBSearchSheet(game: game)
                    .environment(vndb)
                    .environment(games)
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        let count = games.downloadItems.count + (remoteInstaller.needsBadge ? 1 : 0)
        if count > 0 { parts.append("\(count) in the queue") }
        let patchCount = patches.jobs.count
        if patchCount > 0 { parts.append("\(patchCount) patch\(patchCount == 1 ? "" : "es")") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func pauseAll() {
        if remoteInstaller.job?.isRunning == true {
            remoteInstaller.cancel()
        }
        for appID in games.downloadItems.reversed() {
            switch games.stage(for: appID) {
            case .downloading, .preparing, .queued: games.pause(appID: appID)
            default: break
            }
        }
    }

    private func resumeAll() {
        if remoteInstaller.canResume {
            remoteInstaller.resume(
                store: remoteStore,
                vndb: vndb,
                games: games,
                curation: curation,
                bcd: bcd
            )
        }
        guard steam.isLoggedOn else { return }
        for appID in games.downloadItems {
            switch games.stage(for: appID) {
            case .paused, .failed:
                if let game = game(appID) { games.resume(appID: appID, name: game.name) }
            default: break
            }
        }
    }
}
#endif
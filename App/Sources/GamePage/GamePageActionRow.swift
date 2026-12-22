// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// Under the hero: the state's main action across the width, Sync Now once downloaded,
/// and More, on Liquid Glass (controls floating over the art, as on Home), all one size.
struct GamePageActionRow: View {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games
    @Environment(SteamModel.self) private var steam
    @State private var latestSave: ArtemisLatestSave?

    private var isInstalled: Bool {
        games.stage(for: game.appID) == .installed
    }

    private var canContinueArtemis: Bool {
        isInstalled
            && games.record(for: game.appID)?.engine?.engine == "artemis"
            && games.playBlocker(appID: game.appID) == nil
            && games.launchPhase(for: game.appID) == nil
            && latestSave != nil
    }

    private var syncing: Bool {
        games.saveSync[game.appID] == .syncing
    }

    /// Whether the main action needs Steam (download, resume) while it can't be reached.
    private var showsOfflineNote: Bool {
        guard !LocalGameID.isLocal(game.appID) else { return false }
        switch games.stage(for: game.appID) {
        case .notInstalled, .paused, .failed: return steam.offlineReason != nil
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    if canContinueArtemis {
                        Button {
                            games.play(appID: game.appID, autoLoadSave: ArtemisLatestSave.latestToken)
                        } label: {
                            GameActionLabel(title: "Continue", systemImage: "play.fill", iconOnly: false)
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.green)

                        Button {
                            games.play(appID: game.appID, autoLoadSave: "")
                        } label: {
                            Image(systemName: "house")
                                .frame(width: 24, height: 24)
                        }
                        .accessibilityLabel("Start at Title Screen")
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                    } else {
                        PrimaryGameButton(game: game, fillsWidth: true)
                    }
                    if isInstalled { SyncSavesButton(appID: game.appID) }
                    GamePageMoreMenu(game: game, model: model)
                }
            }
            .controlSize(.large)
            if canContinueArtemis, let latestSave {
                Text("Continue loads \(latestSave.shortLabel) \u{00B7} \(latestSave.modified.formatted(.relative(presentation: .named)))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if showsOfflineNote, let reason = steam.offlineReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .task(id: "\(game.appID)-\(isInstalled)-\(games.runningGameAppID ?? 0)-\(syncing)") {
            guard isInstalled, games.record(for: game.appID)?.engine?.engine == "artemis" else {
                latestSave = nil
                return
            }
            let folder = games.folder(appID: game.appID, name: game.name)
            latestSave = await Task.detached(priority: .userInitiated) {
                ArtemisLatestSave.find(in: folder)
            }.value
        }
    }
}
#endif

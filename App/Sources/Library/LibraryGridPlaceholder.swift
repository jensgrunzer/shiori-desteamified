// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// What the grid shows before it has games: loading, Steam error, or Add Game CTA.
struct LibraryGridPlaceholder: View {
    let section: LibrarySection
    @Environment(SteamModel.self) private var steam
    @Environment(ShellModel.self) private var shell

    var body: some View {
        Group {
            switch section {
            case .visualNovels:
                if steam.isLoadingLibrary {
                    ProgressView("Loading Library")
                } else if let error = steam.libraryError {
                    ContentUnavailableView {
                        Label("Couldn't Load Library", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await steam.refreshLibrary() } }
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Games Yet", systemImage: "books.vertical")
                    } description: {
                        Text("Add a game folder or .zip from Files.")
                    } actions: {
                        Button("Add Game from Files", systemImage: "folder.badge.plus", action: shell.addGame)
                            .buttonStyle(.borderedProminent)
                    }
                }
            case .installed:
                ContentUnavailableView("Nothing Installed", systemImage: "arrow.down.circle",
                                       description: Text("Add a game from Files or install an owned Steam game."))
            case .recentlyPlayed:
                ContentUnavailableView("Nothing Played Yet", systemImage: "clock",
                                       description: Text("Games you play or save in appear here."))
            case .engine:
                ContentUnavailableView("No Games", systemImage: "cpu")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// What Home shows before there's anything to put on it.
struct HomePlaceholder: View {
    @Environment(SteamModel.self) private var steam
    @Environment(ShellModel.self) private var shell

    var body: some View {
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
                Text("Add a game folder or .zip from Files, or optionally sign in to Steam in Settings.")
            } actions: {
                Button("Add Game from Files", systemImage: "folder.badge.plus", action: shell.addGame)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
#endif

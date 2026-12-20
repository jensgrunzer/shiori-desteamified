// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// Settings' first section: who's signed in to Steam, the library's size, and Sign Out.
struct SettingsAccountSection: View {
    @Environment(SteamModel.self) private var steam
    @Environment(LibraryCuration.self) private var curation
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingSignOut = false
    @State private var showingSignIn = false

    var body: some View {
        let steamGames = steam.library.filter { !LocalGameID.isLocal($0.appID) }
        let visualNovels = steamGames.filter { curation.isVisualNovel($0) }.count
        Section {
            if steam.isLoggedOn || steam.hasStoredSession {
                HStack(spacing: 14) {
                    let profile = steam.profile.info
                    let name = profile?.personaName ?? steam.accountName ?? "Steam"
                    SteamAvatar(url: profile?.avatar, name: name)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.headline)
                        if let account = steam.accountName {
                            Text(profile != nil && account != name ? "Steam · \(account)" : "Steam")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(steamGames.count) games · \(visualNovels) visual novels")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                Button("Sign Out of Steam", role: .destructive, action: askToSignOut)
            } else {
                Button("Sign In to Steam…", systemImage: "person.crop.circle.badge.plus") {
                    showingSignIn = true
                }
            }
        } header: {
            Text("Steam (Optional)")
        } footer: {
            Text("Optional. Sign in only if you want to download owned Steam games or use Steam Cloud.")
        }
        .sheet(isPresented: $showingSignIn) {
            SignInScreen(onDismiss: { showingSignIn = false })
                .environment(steam)
        }
        .confirmationDialog("Sign out of Steam?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive, action: signOut)
        } message: {
            Text("Also signs out your other devices. Downloaded games stay.")
        }
    }

    private func askToSignOut() { confirmingSignOut = true }

    private func signOut() {
        Task { await steam.signOut() }
        dismiss()
    }
}
#endif

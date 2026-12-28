// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import Kingfisher
import SwiftUI
import UIKit

/// Settings › VNDB: personal access token, list sync, and explicit art filter.
struct SettingsVNDBSection: View {
    @Environment(VNDBAccountStore.self) private var vndb
    @State private var tokenInput = ""
    @State private var confirmingSignOut = false

    var body: some View {
        @Bindable var vndb = vndb
        Section {
            if let auth = vndb.auth {
                VStack(alignment: .leading, spacing: 2) {
                    Text(auth.username).font(.headline)
                    Text("VNDB · \(auth.id) · \(vndb.state.listEntries.count) list entries")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let synced = vndb.lastSyncedAt {
                        Text("Synced \(synced.formatted(.relative(presentation: .named)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                if auth.canReadList {
                    Button {
                        Task { await vndb.syncList() }
                    } label: {
                        HStack {
                            Label("Sync VNDB List", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if vndb.isSyncingList { ProgressView() }
                        }
                    }
                    .disabled(vndb.isSyncingList)
                }
                Button("Sign Out of VNDB", role: .destructive) { confirmingSignOut = true }
            } else {
                SecureField("Personal Access Token", text: $tokenInput)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button {
                    let token = tokenInput
                    Task {
                        await vndb.signIn(token: token)
                        if vndb.auth != nil { tokenInput = "" }
                    }
                } label: {
                    HStack {
                        Text("Connect VNDB Account")
                        Spacer()
                        if vndb.isAuthenticating { ProgressView() }
                    }
                }
                .disabled(vndb.isAuthenticating || tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Toggle(isOn: $vndb.blurNSFW) {
                Label("Hide Explicit VNDB Art", systemImage: "eye.slash")
            }
            if let error = vndb.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("VNDB")
        } footer: {
            Text("Metadata search works without an account. To sync your list and votes, create a token at vndb.org/u/tokens with listread and listwrite permissions.")
        }
        .confirmationDialog("Disconnect VNDB account?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { vndb.signOut() }
        } message: {
            Text("Your games and cached VNDB metadata stay on this device.")
        }
    }
}

/// Sheet to search VNDB (no auth required) and link metadata to any game.
struct VNDBSearchSheet: View {
    let game: LibraryGame
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(GameLibrary.self) private var games
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [VNDBVN] = []
    @State private var isSearching = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let current = vndb.vndbEntry(for: game.appID) {
                    Section("Currently Linked") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(current.englishTitle).font(.headline)
                            Text(current.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Button("Unlink VNDB Entry", role: .destructive) {
                            vndb.unlink(appID: game.appID)
                            dismiss()
                        }
                    }
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
                }
                if !results.isEmpty {
                    Section("Matches") {
                        ForEach(results) { vn in
                            Button {
                                Task {
                                    await vndb.link(appID: game.appID, to: vn, games: games)
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    if let url = vn.coverURL(blurNSFW: vndb.blurNSFW) {
                                        KFImage(url)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 44, height: 60)
                                            .clipShape(.rect(cornerRadius: 6))
                                    } else {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(.secondary.opacity(0.2))
                                            .frame(width: 44, height: 60)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(vn.englishTitle).foregroundStyle(.primary).lineLimit(2)
                                        let meta = [vn.id, vn.released, vn.developerName].compactMap { $0 }.joined(separator: " · ")
                                        Text(meta).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if let rating = vn.rating {
                                        Text(String(format: "%.1f", rating / 10))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if isSearching {
                    ProgressView("Searching VNDB…")
                } else if results.isEmpty, errorMessage == nil {
                    ContentUnavailableView("Search VNDB", systemImage: "magnifyingglass",
                                           description: Text("Enter a title to link artwork, synopsis, rating and list tracking."))
                }
            }
            .alwaysSearchable(text: $query, prompt: "Visual novel title")
            .onSubmit(of: .search) { Task { await search() } }
            .navigationTitle("Link VNDB Entry")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Search") { Task { await search() } }
                        .disabled(isSearching || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                query = game.name
                Task { await search() }
            }
        }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            results = try await vndb.searchVN(query: q)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Game page section showing VNDB metadata and optional list status / vote controls.
struct VNDBSection: View {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(\.openURL) private var openURL
    @State private var expandedSynopsis = false
    @State private var savingList = false
    @State private var listError: String?
    @State private var playtimePrompt: (vnID: String, seconds: Int64)?

    var body: some View {
        let vn = vndb.vndbEntry(for: game.appID)
        let entry = vn.flatMap { vndb.listEntry(for: $0.id) }
        GamePageSection(title: "VNDB") {
            if let vn {
                GamePageValueRow(
                    title: "Entry",
                    value: vn.id,
                    detail: [vn.released, vn.developerName].compactMap { $0 }.joined(separator: " · ")
                )
                if let rating = vn.rating {
                    let votes = vn.votecount.map { " (\($0) votes)" } ?? ""
                    GamePageValueRow(title: "Rating", value: String(format: "%.2f / 10%@", rating / 10.0, votes))
                }
                if let length = VNDBText.lengthEstimate(minutes: vn.length_minutes, bucket: vn.length) {
                    GamePageValueRow(title: "Length", value: length)
                }
                if let desc = vn.description, !desc.isEmpty {
                    let plain = VNDBText.plainDescription(desc)
                    GamePageRow {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(plain)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(expandedSynopsis ? nil : 4)
                            if plain.count > 180 {
                                Button(expandedSynopsis ? "Show Less" : "Read More") {
                                    expandedSynopsis.toggle()
                                }
                                .font(.footnote)
                            }
                        }
                    }
                }
                if vndb.auth?.canWriteList == true {
                    listControls(vnID: vn.id, entry: entry)
                }
                if let listError {
                    GamePageRow { Text(listError).font(.footnote).foregroundStyle(.red) }
                }
                GamePageRow {
                    HStack {
                        Button("Change VNDB Entry…", systemImage: "link") { model.linkingVNDB = true }
                        Spacer()
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await vndb.refreshMetadata(for: game.appID) }
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            } else {
                GamePageRow {
                    Button("Link VNDB Entry…", systemImage: "link") { model.linkingVNDB = true }
                }
            }
        }
        .alert(
            "Submit Playtime to VNDB?",
            isPresented: Binding(get: { playtimePrompt != nil }, set: { if !$0 { playtimePrompt = nil } }),
            presenting: playtimePrompt
        ) { prompt in
            Button("Copy & Open vndb.org") {
                let totalMin = max(1, prompt.seconds / 60)
                let h = totalMin / 60
                let m = totalMin % 60
                UIPasteboard.general.string = h > 0 ? "\(h)h \(m)m" : "\(m)m"
                if let url = URL(string: "https://vndb.org/\(prompt.vnID)") {
                    openURL(url)
                }
                playtimePrompt = nil
            }
            Button("Not Now", role: .cancel) { playtimePrompt = nil }
        } message: { prompt in
            let totalMin = max(1, prompt.seconds / 60)
            let formatted = PlaytimeTracker.format(seconds: prompt.seconds)
            Text("Marked as Finished with \(formatted) (\(totalMin) min) tracked. VNDB's API does not accept length votes directly, so Shiori can copy your playtime and open \(prompt.vnID) in your browser.")
        }
    }

    @ViewBuilder private func listControls(vnID: String, entry: VNDBListEntry?) -> some View {
        let labels = vndb.state.labels.filter { VNDBLabel.standardStatusIDs.contains($0.id) }
        let choices = labels.isEmpty
            ? [VNDBLabel(id: 1, label: "Playing"), VNDBLabel(id: 2, label: "Finished"),
               VNDBLabel(id: 3, label: "Stalled"), VNDBLabel(id: 4, label: "Dropped"),
               VNDBLabel(id: 5, label: "Wishlist")]
            : labels.sorted { $0.id < $1.id }
        GamePageRow {
            LabeledContent("List Status") {
                Picker("List Status", selection: Binding(
                    get: { entry?.statusLabelID ?? 0 },
                    set: { newID in
                        guard newID != 0 else { return }
                        Task { await updateStatus(vnID: vnID, labelID: newID) }
                    }
                )) {
                    Text("Not Listed").tag(0)
                    ForEach(choices) { label in Text(label.label).tag(label.id) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(savingList)
            }
        }
        GamePageRow {
            LabeledContent("Your Vote") {
                Picker("Your Vote", selection: Binding(
                    get: { (entry?.vote ?? 0) / 10 },
                    set: { newScore in Task { await updateVote(vnID: vnID, scoreOutOfTen: newScore) } }
                )) {
                    Text("None").tag(0)
                    ForEach((1...10).reversed(), id: \.self) { score in Text("\(score) / 10").tag(score) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(savingList)
            }
        }
    }

    private func updateStatus(vnID: String, labelID: Int) async {
        savingList = true
        listError = nil
        defer { savingList = false }
        do {
            let isFinishing = (labelID == 2)
            let existingFinished = vndb.listEntry(for: vnID)?.finished
            let finishedDate: String? = (isFinishing && (existingFinished == nil || existingFinished?.isEmpty == true))
                ? Self.todayISODate()
                : nil
            try await vndb.updateListEntry(
                vnID: vnID,
                statusLabelID: labelID,
                vote: nil,
                finished: finishedDate
            )
            if isFinishing {
                let secs = PlaytimeTracker.shared.seconds(for: game.appID)
                if secs >= 60 {
                    playtimePrompt = (vnID, secs)
                }
            }
        } catch {
            listError = error.localizedDescription
        }
    }

    private static func todayISODate() -> String {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: .now)
    }

    private func updateVote(vnID: String, scoreOutOfTen: Int) async {
        savingList = true
        listError = nil
        defer { savingList = false }
        do {
            if scoreOutOfTen == 0 {
                try await vndb.updateListEntry(vnID: vnID, statusLabelID: nil, vote: nil, clearVote: true)
            } else {
                try await vndb.updateListEntry(vnID: vnID, statusLabelID: nil, vote: scoreOutOfTen * 10)
            }
        } catch {
            listError = error.localizedDescription
        }
    }
}
#endif

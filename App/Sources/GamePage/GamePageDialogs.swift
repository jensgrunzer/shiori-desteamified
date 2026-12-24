// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

/// The game page's confirmations: removing every patch, switching Steam version on a
/// downloaded game, and deleting it.
struct GamePageDialogs: ViewModifier {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(LibraryCuration.self) private var curation
    @Environment(LibraryCollections.self) private var collections
    @Environment(PatchInstaller.self) private var patchInstaller
    @Environment(\.dismiss) private var dismiss

    private var folder: URL { games.folder(appID: game.appID, name: game.name) }
    private var isLocal: Bool { LocalGameID.isLocal(game.appID) }

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .confirmationDialog("Remove all patches?", isPresented: $model.confirmingRemovePatches, titleVisibility: .visible) {
                Button("Remove \(model.patchFiles.count) Patch Files", role: .destructive, action: removePatches)
            } message: {
                Text("Saves are kept.")
            }
            .confirmationDialog("Download the \(GameText.branch(model.pendingBranch ?? "public", of: game)) version?",
                                isPresented: Binding(get: { model.pendingBranch != nil }, set: { if !$0 { model.pendingBranch = nil } }),
                                titleVisibility: .visible) {
                Button("Download Again", action: switchBranch)
            } message: {
                Text("Saves and patches stay.")
            }
            .confirmationDialog(
                isLocal ? "Delete \(game.name)?" : "Delete download for \(game.name)?",
                isPresented: $model.confirmingDelete,
                titleVisibility: .visible
            ) {
                Button(isLocal ? "Delete Game & Files" : "Delete Local Files", role: .destructive, action: delete)
            } message: {
                Text(isLocal
                     ? "Removes this game from your local library and deletes its game files, patches, and saves from this device."
                     : "Deletes downloaded files, patches, and local saves from this device. Your Steam library and account are not changed.")
            }
    }

    private func removePatches() { model.removeAllPatches(folder: folder, installer: patchInstaller) }

    private func switchBranch() {
        if let branch = model.pendingBranch { games.setBranch(branch, for: game.appID, name: game.name) }
        model.pendingBranch = nil
    }

    private func delete() {
        let appID = game.appID
        let targetFolder = folder
        games.delete(appID: appID, name: game.name)
        if LocalGameID.isLocal(appID) {
            if games.runningGameAppID != appID, FileManager.default.fileExists(atPath: targetFolder.path) {
                try? FileManager.default.removeItem(at: targetFolder)
            }
            vndb.removeLocalGame(appID: appID)
            curation.forget(appID)
            PlayHistory.shared.forget(appID)
            if let col = collections.collection(of: appID) {
                collections.remove([appID], from: col.id)
            }
            dismiss()
        }
    }
}
#endif

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI
import UIKit

private struct RemoteJumpTarget: Identifiable, Hashable {
    let id = UUID()
    let server: RemoteWebDAVServer
    let initialURL: URL
}

/// Root view for browsing WebDAV (HTTPS) and local LAN HTTP (`npx serve`) servers.
struct RemoteWebDAVBrowserView: View {
    @Environment(RemoteLibraryStore.self) private var store
    @Environment(RemoteInstallManager.self) private var installer

    var appendToPending: BCDPendingInstall? = nil
    var onImportedGame: ((LibraryGame) -> Void)? = nil
    var onPickRemoteSaveFolder: ((RemoteWebDAVServer, URL, String) -> Void)? = nil

    @State private var editingServer: RemoteWebDAVServer?
    @State private var showAddSheet = false
    @State private var showLANScanner = false
    @State private var pendingJumpAfterScan: RemoteJumpTarget?
    @State private var pathPromptServer: RemoteWebDAVServer?
    @State private var pathPromptText = "/"
    @State private var jumpTarget: RemoteJumpTarget?
    @State private var jumpError: String?

    private var isSavePickerMode: Bool { onPickRemoteSaveFolder != nil }

    var body: some View {
        List {
            if !isSavePickerMode {
                ActiveTransferSection(onOpenBCD: nil, onImportedGame: onImportedGame)
            }

            if store.servers.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No Servers",
                        systemImage: "server.rack",
                        description: Text("Add an HTTPS WebDAV server or a local LAN HTTP server (such as npx serve) to browse game and save folders.")
                    )
                }
            } else {
                Section("Servers") {
                    ForEach(store.servers) { server in
                        HStack(spacing: 12) {
                            NavigationLink {
                                if let base = server.normalizedBaseURL, let root = server.normalizedRootURL {
                                    RemoteDirectoryView(
                                        server: server,
                                        baseURL: base,
                                        initialURL: root,
                                        appendToPending: appendToPending,
                                        onImportedGame: onImportedGame,
                                        onPickRemoteSaveFolder: onPickRemoteSaveFolder
                                    )
                                } else {
                                    ContentUnavailableView("Invalid URL", systemImage: "exclamationmark.triangle")
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: server.kind == .httpServer ? "desktopcomputer" : "lock.shield.fill")
                                        .font(.title3)
                                        .foregroundStyle(server.kind == .httpServer ? Color.green : Color.accentColor)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(server.name).font(.body.weight(.medium))
                                            Text(server.kind.shortBadge)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background((server.kind == .httpServer ? Color.green : Color.accentColor).opacity(0.16), in: Capsule())
                                                .foregroundStyle(server.kind == .httpServer ? Color.green : Color.accentColor)
                                        }
                                        Text(server.baseURL)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }

                            Button {
                                pathPromptText = server.startPath.isEmpty ? "/" : server.startPath
                                pathPromptServer = server
                            } label: {
                                Image(systemName: "arrow.right.doc.on.clipboard")
                                    .foregroundStyle(.tint)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Go to Path")
                        }
                        .contextMenu {
                            Button {
                                pathPromptText = server.startPath.isEmpty ? "/" : server.startPath
                                pathPromptServer = server
                            } label: {
                                Label("Go to Path...", systemImage: "folder.badge.questionmark")
                            }
                            Button {
                                editingServer = server
                            } label: {
                                Label("Edit Server", systemImage: "pencil")
                            }
                            Divider()
                            Button(role: .destructive) {
                                store.deleteServer(id: server.id)
                            } label: {
                                Label("Delete Server", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteServer(id: server.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                editingServer = server
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            Button {
                                pathPromptText = server.startPath.isEmpty ? "/" : server.startPath
                                pathPromptServer = server
                            } label: {
                                Label("Go to Path", systemImage: "folder.badge.questionmark")
                            }
                            .tint(.indigo)
                        }
                    }
                }
            }

            if let jumpError {
                Section {
                    Label(jumpError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    showLANScanner = true
                } label: {
                    Label("Scan Local Network (Find PC / Server)...", systemImage: "dot.radiowaves.left.and.right")
                }

                Button {
                    showAddSheet = true
                } label: {
                    Label("Add Server (WebDAV / npx serve)...", systemImage: "plus.circle.fill")
                }

                if let cloud = RemoteLibraryStore.prefillFromCloudSync() {
                    Button {
                        store.saveServer(cloud.server, password: cloud.password)
                        editingServer = cloud.server
                    } label: {
                        Label("Import Endpoint from Cloud Sync (\(cloud.server.name))", systemImage: "icloud.and.arrow.down")
                    }
                }
            } footer: {
                Text("WebDAV requires HTTPS. For PC folders on your LAN, choose HTTP LAN (npx serve) and run `npx serve -l 3000`.")
            }

            if !isSavePickerMode && installer.cachedDownloadBytes > 0 {
                Section("Storage") {
                    Button(role: .destructive) {
                        installer.clearDownloadCache()
                    } label: {
                        HStack {
                            Label("Clear Partial Download Cache", systemImage: "trash")
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: installer.cachedDownloadBytes, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(navigationTitle)
        .navigationDestination(item: $jumpTarget) { target in
            if let base = target.server.normalizedBaseURL {
                RemoteDirectoryView(
                    server: target.server,
                    baseURL: base,
                    initialURL: target.initialURL,
                    appendToPending: appendToPending,
                    onImportedGame: onImportedGame,
                    onPickRemoteSaveFolder: onPickRemoteSaveFolder
                )
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .onAppear { installer.refreshCacheSize() }
        .alert(
            "Go to Path",
            isPresented: Binding(
                get: { pathPromptServer != nil },
                set: { if !$0 { pathPromptServer = nil } }
            )
        ) {
            TextField("/path/to/folder", text: $pathPromptText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Open") {
                if let srv = pathPromptServer, let base = srv.normalizedBaseURL {
                    if let target = WebDAVBrowserClient.resolveDirectoryURL(
                        pathInput: pathPromptText,
                        baseURL: base,
                        currentURL: base,
                        allowHTTP: srv.kind.allowsHTTP
                    ) {
                        jumpError = nil
                        jumpTarget = RemoteJumpTarget(server: srv, initialURL: target)
                    } else {
                        jumpError = "Invalid path for \(srv.name)."
                    }
                }
                pathPromptServer = nil
            }
            Button("Cancel", role: .cancel) { pathPromptServer = nil }
        } message: {
            Text("Enter a folder path directly (for example /folder/subfolder).")
        }
        .sheet(isPresented: $showLANScanner, onDismiss: {
            if let next = pendingJumpAfterScan {
                pendingJumpAfterScan = nil
                jumpTarget = next
            }
        }) {
            LANScannerSheet { svc in
                let server = upsertScannedServer(svc)
                if let root = server.normalizedRootURL {
                    pendingJumpAfterScan = RemoteJumpTarget(server: server, initialURL: root)
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                RemoteServerEditorView(
                    initial: RemoteWebDAVServer(name: "PC LAN", kind: .httpServer, baseURL: "http://"),
                    initialPassword: "",
                    isNew: true
                )
            }
        }
        .sheet(item: $editingServer) { server in
            NavigationStack {
                RemoteServerEditorView(
                    initial: server,
                    initialPassword: store.password(for: server.id),
                    isNew: false
                )
            }
        }
    }

    private func upsertScannedServer(_ svc: DiscoveredLANService) -> RemoteWebDAVServer {
        if let existing = store.servers.first(where: {
            guard let u = $0.normalizedBaseURL, let h = u.host?.lowercased() else { return false }
            let existingPort = u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80)
            return h == svc.ip.lowercased() && existingPort == svc.port
        }) {
            return existing
        }
        let created = RemoteWebDAVServer(
            name: svc.displayTitle,
            kind: svc.serverKind,
            baseURL: svc.urlString,
            username: "",
            startPath: "/"
        )
        store.saveServer(created, password: "")
        return created
    }

    private var navigationTitle: String {
        if isSavePickerMode { return "Select Save Folder" }
        if let appendToPending { return "Add Disc to \(appendToPending.gameName)" }
        return "Remote Servers"
    }
}

struct RemoteServerEditorView: View {
    @Environment(RemoteLibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var server: RemoteWebDAVServer
    @State private var password: String
    let isNew: Bool

    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false
    @State private var showEditorScanner = false

    init(initial: RemoteWebDAVServer, initialPassword: String, isNew: Bool) {
        _server = State(initialValue: initial)
        _password = State(initialValue: initialPassword)
        self.isNew = isNew
    }

    private var showNonLANHTTPWarning: Bool {
        guard server.kind == .httpServer,
              let url = server.normalizedBaseURL,
              url.scheme?.lowercased() == "http",
              let host = url.host else { return false }
        return !WebDAVBrowserClient.isLocalOrPrivateHost(host)
    }

    var body: some View {
        Form {
            Section {
                Picker("Server Type", selection: $server.kind) {
                    ForEach(RemoteServerKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: server.kind) { _, newKind in
                    if newKind == .webdav && server.baseURL == "http://" {
                        server.baseURL = "https://"
                    } else if newKind == .httpServer && server.baseURL == "https://" {
                        server.baseURL = "http://"
                    }
                }

                TextField("Display Name", text: $server.name)
                TextField(
                    server.kind == .httpServer ? "URL (http://192.168.1.x:3000/)" : "HTTPS URL (https://dav.example.com/)",
                    text: $server.baseURL
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                TextField("Start Path (optional, e.g. /Games)", text: $server.startPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    showEditorScanner = true
                } label: {
                    Label("Scan Local Network...", systemImage: "dot.radiowaves.left.and.right")
                }
            } header: {
                Text("Server")
            } footer: {
                if !server.baseURL.trimmingCharacters(in: .whitespaces).isEmpty &&
                    server.baseURL != "http://" &&
                    server.baseURL != "https://" &&
                    server.normalizedRootURL == nil {
                    Text(server.kind == .httpServer
                         ? "Enter a valid http:// or https:// URL."
                         : "WebDAV URLs must start with https://.")
                        .foregroundStyle(.red)
                } else if showNonLANHTTPWarning {
                    Text("iOS allows plain HTTP only on local LAN addresses (192.168.x.x, 10.x.x.x, 172.16-31.x.x, .local). Use HTTPS for remote or Tailscale hosts.")
                        .foregroundStyle(.orange)
                } else if server.kind == .httpServer {
                    Text("On your PC run `npx serve -l 3000` inside your VN folder and allow port 3000 in Windows Firewall.")
                }
            }

            Section(server.kind == .httpServer ? "Authentication (Optional)" : "Authentication") {
                TextField("Username", text: $server.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
            }

            Section {
                Button {
                    Task { await runTest() }
                } label: {
                    HStack {
                        if testing {
                            ProgressView().controlSize(.small)
                            Text("Testing...")
                        } else {
                            Label("Test Connection", systemImage: "network")
                        }
                    }
                }
                .disabled(testing || server.normalizedRootURL == nil)

                if let testResult {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(testOK ? .green : .red)
                }
            }
        }
        .navigationTitle(isNew ? "Add Server" : "Edit Server")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showEditorScanner) {
            LANScannerSheet { svc in
                server.kind = svc.serverKind
                server.baseURL = svc.urlString
                if server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    server.name == "PC LAN" || server.name == "VN WebDAV" {
                    server.name = svc.displayTitle
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    store.saveServer(server, password: password)
                    dismiss()
                }
                .disabled(server.normalizedRootURL == nil)
            }
        }
    }

    private func runTest() async {
        testing = true
        testResult = nil
        do {
            let msg = try await WebDAVBrowserClient.testConnection(server: server, password: password)
            testOK = true
            testResult = msg
        } catch {
            testOK = false
            testResult = error.localizedDescription
        }
        testing = false
    }
}

struct ActiveTransferSection: View {
    @Environment(RemoteInstallManager.self) private var installer
    var onOpenBCD: (() -> Void)?
    var onImportedGame: ((LibraryGame) -> Void)?

    var body: some View {
        if let job = installer.job {
            Section("Active Transfer") {
                RemoteInstallJobRow(job: job, onOpenBCD: onOpenBCD, onImportedGame: onImportedGame)
            }
        }
    }
}

struct RemoteDirectoryView: View {
    @Environment(RemoteLibraryStore.self) private var store
    @Environment(RemoteInstallManager.self) private var installer
    @Environment(BCDHandoffStore.self) private var bcd
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(GameLibrary.self) private var games
    @Environment(LibraryCuration.self) private var curation

    let server: RemoteWebDAVServer
    let baseURL: URL
    var appendToPending: BCDPendingInstall? = nil
    var onImportedGame: ((LibraryGame) -> Void)? = nil
    var onPickRemoteSaveFolder: ((RemoteWebDAVServer, URL, String) -> Void)? = nil

    @State private var currentURL: URL
    @State private var pathInput: String
    @State private var items: [RemoteItem] = []
    @State private var filteredItems: [RemoteItem] = []
    @State private var hasSplitFragments = false
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var query = ""
    @State private var hideSplitParts = true

    @State private var loadTask: Task<Void, Never>?
    @State private var filterTask: Task<Void, Never>?

    @State private var pendingInstallItems: [RemoteItem] = []
    @State private var pendingInstallTitle = ""
    @State private var pendingFolder: RemoteItem?
    @State private var showConfirmFile = false
    @State private var showConfirmFolder = false

    private var isSavePickerMode: Bool { onPickRemoteSaveFolder != nil }

    init(
        server: RemoteWebDAVServer,
        baseURL: URL,
        initialURL: URL,
        appendToPending: BCDPendingInstall? = nil,
        onImportedGame: ((LibraryGame) -> Void)? = nil,
        onPickRemoteSaveFolder: ((RemoteWebDAVServer, URL, String) -> Void)? = nil
    ) {
        self.server = server
        self.baseURL = baseURL
        self.appendToPending = appendToPending
        self.onImportedGame = onImportedGame
        self.onPickRemoteSaveFolder = onPickRemoteSaveFolder
        _currentURL = State(initialValue: initialURL)
        _pathInput = State(initialValue: WebDAVBrowserClient.relativePath(of: initialURL, from: baseURL))
    }

    private var breadcrumbs: [String] {
        WebDAVBrowserClient.pathSegments(of: currentURL, relativeTo: baseURL)
    }

    private var currentTitle: String {
        breadcrumbs.last ?? server.name
    }

    private var isAtRoot: Bool {
        breadcrumbs.isEmpty
    }

    var body: some View {
        List {
            if !isSavePickerMode {
                ActiveTransferSection(onOpenBCD: nil, onImportedGame: onImportedGame)
            }

            if let onPickRemoteSaveFolder {
                Section {
                    Button {
                        onPickRemoteSaveFolder(server, currentURL, currentTitle)
                    } label: {
                        Label("Use This Folder as Saves (\"\(currentTitle)\")", systemImage: "tray.and.arrow.down.fill")
                            .font(.body.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section {
                HStack(spacing: 8) {
                    Button {
                        goUp()
                    } label: {
                        Image(systemName: "arrow.turn.left.up")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isAtRoot)

                    TextField("/path/to/folder", text: $pathInput)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { submitPath() }

                    if !pathInput.isEmpty && pathInput != "/" {
                        Button { pathInput = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }

                    Button("Go") { submitPath() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            Button { navigate(to: baseURL) } label: {
                                Text("/")
                                    .font(.caption.monospaced().weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(isAtRoot ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .id("crumb-root")

                            let segs = breadcrumbs
                            ForEach(Array(segs.enumerated()), id: \.offset) { idx, seg in
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Button {
                                    let prefix = "/" + segs.prefix(idx + 1).joined(separator: "/")
                                    if let url = WebDAVBrowserClient.resolveDirectoryURL(
                                        pathInput: prefix,
                                        baseURL: baseURL,
                                        currentURL: currentURL,
                                        allowHTTP: server.kind.allowsHTTP
                                    ) {
                                        navigate(to: url)
                                    }
                                } label: {
                                    Text(seg)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(idx == segs.count - 1 ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .id("crumb-\(idx)")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onChange(of: currentURL) { _, _ in
                        let lastID = breadcrumbs.isEmpty ? "crumb-root" : "crumb-\(breadcrumbs.count - 1)"
                        withAnimation { proxy.scrollTo(lastID, anchor: .trailing) }
                    }
                }

                if !isSavePickerMode && !isAtRoot {
                    Button {
                        pendingFolder = RemoteItem(name: currentTitle, url: currentURL, isDirectory: true, sizeBytes: 0, modified: nil)
                        pendingInstallTitle = LocalGameImporter.cleanDisplayName(from: currentTitle)
                        showConfirmFolder = true
                    } label: {
                        Label("Install This Folder (\"\(currentTitle)\")", systemImage: "arrow.down.circle.fill")
                    }
                }
            } header: {
                Text("Path")
            }

            if loading && items.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Loading \(currentTitle)...").foregroundStyle(.secondary)
                }
            } else if let errorMessage {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Could Not Open Folder", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                            .foregroundStyle(.orange)
                        Text(errorMessage).font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("Retry") { startLoad() }.buttonStyle(.bordered)
                            if !isAtRoot {
                                Button("Go to /") { navigate(to: baseURL) }.buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else if filteredItems.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "Folder Empty" : "No Matches",
                    systemImage: "folder",
                    description: Text(query.isEmpty ? "No files or folders here." : "Try a different search term.")
                )
            } else {
                Section {
                    ForEach(filteredItems) { item in
                        if item.isDirectory {
                            Button {
                                navigate(to: item.url)
                            } label: {
                                RemoteItemRow(item: item, showChevron: true)
                            }
                            .foregroundStyle(.primary)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if let onPickRemoteSaveFolder {
                                    Button {
                                        onPickRemoteSaveFolder(server, item.url, item.name)
                                    } label: {
                                        Label("Use as Saves", systemImage: "tray.and.arrow.down")
                                    }
                                    .tint(.green)
                                } else {
                                    Button {
                                        pendingFolder = item
                                        pendingInstallTitle = LocalGameImporter.cleanDisplayName(from: item.name)
                                        showConfirmFolder = true
                                    } label: {
                                        Label("Download Folder", systemImage: "arrow.down.circle")
                                    }
                                    .tint(.accentColor)
                                }
                            }
                            .contextMenu {
                                if let onPickRemoteSaveFolder {
                                    Button {
                                        onPickRemoteSaveFolder(server, item.url, item.name)
                                    } label: {
                                        Label("Use This Folder as Saves", systemImage: "tray.and.arrow.down")
                                    }
                                } else {
                                    Button {
                                        pendingFolder = item
                                        pendingInstallTitle = LocalGameImporter.cleanDisplayName(from: item.name)
                                        showConfirmFolder = true
                                    } label: {
                                        Label("Install Entire Folder", systemImage: "arrow.down.circle")
                                    }
                                }
                                Button {
                                    UIPasteboard.general.string = WebDAVBrowserClient.relativePath(of: item.url, from: baseURL)
                                } label: {
                                    Label("Copy Path", systemImage: "doc.on.doc")
                                }
                            }
                        } else if !isSavePickerMode && item.isInstallableFile {
                            Button {
                                Task { await prepareFileInstall(item) }
                            } label: {
                                RemoteItemRow(item: item, showChevron: false)
                            }
                            .foregroundStyle(.primary)
                        } else {
                            RemoteItemRow(item: item, showChevron: false)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        if loading { ProgressView().controlSize(.mini) }
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("\(filteredItems.count) items")
                        } else {
                            Text("\(filteredItems.count) of \(items.count) items")
                        }
                        Spacer()
                        if hasSplitFragments {
                            Toggle("Hide splits", isOn: $hideSplitParts)
                                .font(.caption)
                                .toggleStyle(.button)
                                .controlSize(.mini)
                        }
                    }
                }
            }
        }
        .navigationTitle(currentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Filter games or folders")
        .refreshable { await loadOnce(for: currentURL) }
        .onAppear {
            if items.isEmpty && !loading { startLoad() }
        }
        .onDisappear {
            loadTask?.cancel()
            filterTask?.cancel()
        }
        .onChange(of: query) { _, _ in scheduleFilter(debounce: true) }
        .onChange(of: hideSplitParts) { _, _ in scheduleFilter(debounce: false) }
        .confirmationDialog(
            "Download & Unpack \(pendingInstallTitle)?",
            isPresented: $showConfirmFile,
            titleVisibility: .visible
        ) {
            Button(confirmButtonLabel) {
                let pw = store.password(for: server.id)
                installer.startRemoteFileInstall(
                    title: pendingInstallTitle,
                    files: pendingInstallItems,
                    server: server,
                    password: pw,
                    appendToPendingID: appendToPending?.id,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
        .confirmationDialog(
            "Download Folder \"\(pendingInstallTitle)\"?",
            isPresented: $showConfirmFolder,
            titleVisibility: .visible
        ) {
            Button("Download & Install") {
                guard let folder = pendingFolder else { return }
                let pw = store.password(for: server.id)
                installer.startRemoteFolderInstall(
                    title: pendingInstallTitle,
                    folder: folder,
                    server: server,
                    password: pw,
                    appendToPendingID: appendToPending?.id,
                    vndb: vndb,
                    games: games,
                    curation: curation,
                    bcd: bcd
                )
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let meteredNote = MeteredNetworkMonitor.shared.isMeteredOrConstrained
                ? " Metered or Low Data Mode connection detected."
                : ""
            Text("Downloads all files in this folder and imports into Shiori or stages for Madeira / PlayPort.\(meteredNote)")
        }
    }

    private var confirmButtonLabel: String {
        if let appendToPending {
            return "Add as Disc \(appendToPending.discCount + 1)"
        }
        let total = pendingInstallItems.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        if total > 0 {
            return "Download & Unpack (\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)))"
        }
        return "Download & Unpack"
    }

    private var confirmMessage: String {
        let names = pendingInstallItems.map(\.name).joined(separator: ", ")
        let bytes = pendingInstallItems.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        let sizeStr = bytes > 0 ? " (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))" : ""
        let warn = (bytes > 200 * 1024 * 1024 && MeteredNetworkMonitor.shared.isMeteredOrConstrained)
            ? "\nWarning: metered or Low Data Mode connection detected."
            : ""
        return "Files: \(names)\(sizeStr). Resumes automatically if interrupted.\(warn)"
    }

    private func navigate(to url: URL) {
        currentURL = url
        pathInput = WebDAVBrowserClient.relativePath(of: url, from: baseURL)
        query = ""
        items = []
        filteredItems = []
        hasSplitFragments = false
        errorMessage = nil
        startLoad()
    }

    private func goUp() {
        guard !isAtRoot,
              let parent = WebDAVBrowserClient.resolveDirectoryURL(
                pathInput: "..",
                baseURL: baseURL,
                currentURL: currentURL,
                allowHTTP: server.kind.allowsHTTP
              ) else { return }
        navigate(to: parent)
    }

    private func submitPath() {
        guard let target = WebDAVBrowserClient.resolveDirectoryURL(
            pathInput: pathInput,
            baseURL: baseURL,
            currentURL: currentURL,
            allowHTTP: server.kind.allowsHTTP
        ) else {
            errorMessage = "Invalid path for \(server.name)."
            return
        }
        navigate(to: target)
    }

    private func startLoad() {
        loadTask?.cancel()
        let url = currentURL
        loadTask = Task { await loadOnce(for: url) }
    }

    private func loadOnce(for url: URL) async {
        loading = true
        errorMessage = nil
        do {
            let pw = store.password(for: server.id)
            let fetched = try await WebDAVBrowserClient.listDirectory(url: url, server: server, password: pw)
            guard !Task.isCancelled, url == currentURL else { return }
            items = fetched
            hasSplitFragments = fetched.contains { $0.isSplitVolumeFragment }
            applyFilterNow(items: fetched, query: query, hideSplits: hideSplitParts)
        } catch is CancellationError {
            return
        } catch {
            guard url == currentURL else { return }
            errorMessage = error.localizedDescription
        }
        if url == currentURL { loading = false }
    }

    private func scheduleFilter(debounce: Bool) {
        filterTask?.cancel()
        let snapshotItems = items
        let snapshotQuery = query
        let snapshotHide = hideSplitParts
        filterTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            let result = await Task.detached(priority: .userInitiated) {
                Self.filter(items: snapshotItems, query: snapshotQuery, hideSplits: snapshotHide)
            }.value
            guard !Task.isCancelled else { return }
            filteredItems = result
        }
    }

    private func applyFilterNow(items: [RemoteItem], query: String, hideSplits: Bool) {
        filteredItems = Self.filter(items: items, query: query, hideSplits: hideSplits)
    }

    nonisolated private static func filter(items: [RemoteItem], query: String, hideSplits: Bool) -> [RemoteItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty && !hideSplits { return items }
        return items.filter { item in
            if hideSplits && item.isSplitVolumeFragment { return false }
            if !q.isEmpty && !item.searchKey.contains(q) { return false }
            return true
        }
    }

    private func prepareFileInstall(_ item: RemoteItem) async {
        let pw = store.password(for: server.id)
        let companions = await WebDAVBrowserClient.findCompanions(
            for: item,
            in: items,
            server: server,
            password: pw
        )
        pendingInstallItems = companions
        pendingInstallTitle = LocalGameImporter.cleanDisplayName(from: item.name)
        showConfirmFile = true
    }
}

private struct RemoteItemRow: View {
    let item: RemoteItem
    let showChevron: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(iconColor)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.body).lineLimit(2)
                if let badgeText = badge {
                    HStack(spacing: 6) {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(.tint)
                        if item.sizeBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if !item.isDirectory && item.sizeBytes > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var icon: String {
        if item.isDirectory { return "folder.fill" }
        switch item.ext {
        case "mds", "mdf": return "opticaldiscdrive"
        case "iso", "cue", "bin": return "opticaldisc"
        case "zip", "7z", "rar": return "doc.zipper"
        default: return "doc"
        }
    }

    private var iconColor: Color {
        if item.isDirectory { return .blue }
        if item.isDiscImage { return .purple }
        if item.isArchive { return .orange }
        return .secondary
    }

    private var badge: String? {
        if item.isDirectory { return nil }
        switch item.ext {
        case "mds": return "MDS+MDF"
        case "mdf": return "MDF"
        case "iso": return "ISO"
        case "cue": return "CUE+BIN"
        case "bin": return "BIN"
        case "zip": return "ZIP"
        case "7z": return "7Z"
        case "rar": return "RAR"
        default: return nil
        }
    }
}

struct RemoteInstallJobRow: View {
    @Environment(RemoteLibraryStore.self) private var remoteStore
    @Environment(RemoteInstallManager.self) private var installer
    @Environment(BCDHandoffStore.self) private var bcd
    @Environment(VNDBAccountStore.self) private var vndb
    @Environment(GameLibrary.self) private var games
    @Environment(LibraryCuration.self) private var curation

    let job: RemoteInstallManager.ActiveJob
    var onOpenBCD: (() -> Void)? = nil
    var onImportedGame: ((LibraryGame) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(job.title).font(.headline).lineLimit(1)
                Spacer()
                if job.isRunning {
                    Button("Pause", role: .destructive) { installer.cancel() }
                        .font(.caption)
                } else {
                    Button {
                        installer.dismissJob(cleanupTemp: false)
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            switch job.phase {
            case let .downloading(file, index, count):
                Text("Downloading (\(index)/\(count)): \(file)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if job.bytesTotal > 0 {
                    ProgressView(value: job.fraction)
                    HStack {
                        Text("\(fmt(job.bytesDone)) / \(fmt(job.bytesTotal))")
                        Spacer()
                        if job.speedBytesPerSec > 1_000 {
                            Text("\(fmt(Int64(job.speedBytesPerSec)))/s")
                        }
                        if let eta = job.etaText { Text(eta) }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
                if job.detail.hasPrefix("Connection dropped") {
                    Text(job.detail).font(.caption2).foregroundStyle(.orange)
                }

            case let .unpacking(label):
                Text(label).font(.caption).foregroundStyle(.secondary)
                if job.bytesTotal > 0 {
                    ProgressView(value: job.fraction)
                    Text("\(fmt(job.bytesDone)) / \(fmt(job.bytesTotal)) - \(job.detail)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    ProgressView()
                }

            case .inspecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(job.detail).font(.caption).foregroundStyle(.secondary)
                }

            case .needsChoice:
                Text(job.detail).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("Import to Shiori") {
                        installer.choosePlayableImport(vndb: vndb, games: games, curation: curation)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Stage for Wine") {
                        installer.chooseStageForBCD(bcd: bcd)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

            case let .finishedPlayable(game):
                Label(job.detail, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                if let onImportedGame {
                    Button("Link VNDB Metadata...") {
                        onImportedGame(game)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

            case let .finishedStagedBCD(pending):
                Label(job.detail, systemImage: "shippingbox.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(pending.windowsPath)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                HStack(spacing: 10) {
                    Button("Copy C:\\ Path") {
                        UIPasteboard.general.string = pending.windowsPath
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let onOpenBCD {
                        Button("Open Runner Bridge") {
                            onOpenBCD()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

            case let .failed(msg):
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                if installer.canResume {
                    HStack(spacing: 10) {
                        Button {
                            installer.resume(store: remoteStore, vndb: vndb, games: games, curation: curation, bcd: bcd)
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            installer.discard()
                        } label: {
                            Label("Discard", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

            case .cancelled:
                if job.bytesTotal > 0 {
                    ProgressView(value: job.fraction)
                    Text("\(fmt(job.bytesDone)) / \(fmt(job.bytesTotal))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Label(job.detail, systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if installer.canResume {
                    HStack(spacing: 10) {
                        Button {
                            installer.resume(store: remoteStore, vndb: vndb, games: games, curation: curation, bcd: bcd)
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            installer.discard()
                        } label: {
                            Label("Discard", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func fmt(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
#endif
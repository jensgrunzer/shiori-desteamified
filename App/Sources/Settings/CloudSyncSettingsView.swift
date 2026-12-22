// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI

struct CloudSyncSettingsView: View {
    @State private var enabled = CloudSyncConfig.isEnabled
    @State private var provider = CloudSyncConfig.provider
    @State private var remoteRoot = CloudSyncConfig.remoteRoot
    @State private var serverURL = CloudSyncConfig.serverURL
    @State private var username = CloudSyncConfig.username
    @State private var password = CloudSyncConfig.password
    @State private var googleClientID = CloudSyncConfig.googleClientID
    @State private var googleEmail = CloudSyncConfig.googleEmail
    @State private var googleSignedIn = !CloudSyncConfig.googleRefreshToken.isEmpty
    @State private var encrypt = CloudSyncConfig.encrypt
    @State private var passphrase = CloudSyncConfig.passphrase
    @State private var showSecrets = false
    @State private var signingIn = false
    @State private var testing = false
    @State private var statusMessage: String?
    @State private var statusOK = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enabled) {
                    Label("Enable Cloud Sync", systemImage: "externaldrive.connected.to.line.below")
                }
            } footer: {
                Text("Syncs saves, thumbnails, and shiori_playtime.json directly over HTTPS alongside iCloud (without replacing iCloud).")
            }

            Section {
                Picker(selection: $provider) {
                    ForEach(CloudSyncProvider.allCases) { item in
                        Text(item.title).tag(item)
                    }
                } label: {
                    Label("Provider", systemImage: "cloud")
                }
                TextField("Remote Folder", text: $remoteRoot)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Provider")
            }

            if provider.isGoogleDrive {
                Section {
                    TextField("iOS OAuth Client ID", text: $googleClientID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if googleSignedIn {
                        LabeledContent("Account", value: googleEmail.isEmpty ? "Signed in" : googleEmail)
                        Button("Sign Out of Google", role: .destructive) {
                            CloudSyncConfig.clearGoogleSession()
                            googleSignedIn = false
                            googleEmail = ""
                            statusMessage = nil
                        }
                    } else {
                        Button(action: signInGoogle) {
                            HStack {
                                Label("Sign In with Google", systemImage: "person.badge.key")
                                Spacer()
                                if signingIn { ProgressView() }
                            }
                        }
                        .disabled(signingIn || GoogleDriveClient.iosRedirect(clientID: googleClientID) == nil)
                    }
                } header: {
                    Text("Google Account")
                } footer: {
                    Text("Create one Google Cloud project -> enable Google Drive API -> OAuth consent screen (Publish App so refresh tokens don't expire after 7 days) -> create an iOS OAuth Client ID for iPad and a Desktop OAuth Client ID for Playnite on PC.")
                }
            } else {
                Section {
                    TextField("Server URL", text: $serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Username / Email", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)
                    if showSecrets {
                        TextField("App Password", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("App Password", text: $password)
                    }
                    Toggle("Show Passwords", isOn: $showSecrets)
                } header: {
                    Text("WebDAV Connection")
                } footer: {
                    Text(webdavHelp)
                }
            }

            Section {
                Toggle(isOn: $encrypt) {
                    Label("Encrypt Uploads (AES-256)", systemImage: "lock.shield")
                }
                if encrypt {
                    if showSecrets {
                        TextField("Encryption Passphrase", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("Encryption Passphrase", text: $passphrase)
                    }
                    if provider.isGoogleDrive {
                        Toggle("Show Passphrase", isOn: $showSecrets)
                    }
                }
            } header: {
                Text("Client-Side Encryption")
            } footer: {
                Text("Encrypts save files, thumbnails, and shiori_playtime.json locally using AES-256-CBC + HMAC-SHA256 (Encrypt-then-MAC) with PBKDF2-HMAC-SHA256 (200,000 iterations) and a unique random salt & IV per upload (SHENC1 format, compatible with Playnite companion). File contents are unreadable to Google or the server. Note: file names (.senc), folder names, approximate sizes, and timestamps remain visible. If you forget the passphrase, encrypted backups cannot be recovered.")
            }

            Section {
                Button(action: testConnection) {
                    HStack {
                        Label("Test Connection", systemImage: "checkmark.circle")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing)
                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(statusOK ? .green : .red)
                }
            }
        }
        .navigationTitle("Cloud Sync")
        .onChange(of: enabled) { _, v in CloudSyncConfig.isEnabled = v }
        .onChange(of: provider) { _, p in
            CloudSyncConfig.provider = p
            if !p.isGoogleDrive && p != .customWebDAV {
                serverURL = p.defaultServerURL
                CloudSyncConfig.serverURL = serverURL
            }
            statusMessage = nil
        }
        .onChange(of: remoteRoot) { _, v in CloudSyncConfig.remoteRoot = v }
        .onChange(of: serverURL) { _, v in CloudSyncConfig.serverURL = v }
        .onChange(of: username) { _, v in CloudSyncConfig.username = v }
        .onChange(of: password) { _, v in CloudSyncConfig.password = v }
        .onChange(of: googleClientID) { _, v in CloudSyncConfig.googleClientID = v }
        .onChange(of: encrypt) { _, v in CloudSyncConfig.encrypt = v }
        .onChange(of: passphrase) { _, v in CloudSyncConfig.passphrase = v }
    }

    private var webdavHelp: String {
        switch provider {
        case .koofr:
            "Koofr: EU company (Slovenia), German servers, 10 GB free. Create an app password at app.koofr.net -> Preferences -> Password."
        case .koofrGoogleDrive, .koofrOneDrive, .koofrDropbox:
            "Link Google Drive, OneDrive, or Dropbox inside app.koofr.net -> Connect, then use your Koofr email and a Koofr app password."
        case .infiniCloud:
            "InfiniCLOUD: Japan, 20 GB free. Enable WebDAV in My Page -> Apps Connection to get your node URL and app password."
        default:
            "Works with Nextcloud, Disroot, ownCloud, Hetzner Storage Box, Synology, or any HTTPS WebDAV server."
        }
    }

    private func signInGoogle() {
        signingIn = true
        statusMessage = nil
        Task {
            do {
                let res = try await GoogleDriveClient.signIn(clientID: googleClientID)
                CloudSyncConfig.googleRefreshToken = res.refreshToken
                CloudSyncConfig.googleAccessToken = res.accessToken
                CloudSyncConfig.googleTokenExpiry = res.expiry
                CloudSyncConfig.googleEmail = res.email ?? ""
                googleEmail = res.email ?? ""
                googleSignedIn = true
                statusOK = true
                statusMessage = "Signed in as \(googleEmail.isEmpty ? "Google Account" : googleEmail)."
            } catch {
                statusOK = false
                statusMessage = error.localizedDescription
            }
            signingIn = false
        }
    }

    private func testConnection() {
        let snap = CloudSyncConfig.snapshot()
        testing = true
        statusMessage = nil
        Task {
            let result = await CloudFolderSync.testConnection(config: snap)
            testing = false
            switch result {
            case let .success(msg):
                statusOK = true
                statusMessage = msg
            case let .failure(err):
                statusOK = false
                statusMessage = err.localizedDescription
            }
        }
    }
}
#endif
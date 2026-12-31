// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import ArtemisKit
import SwiftUI

/// Settings on iPhone and iPad (design A): the Steam account, storage with a bar of what
/// each game takes, saves, engines, Denpasoft, SteamGridDB, and about.
struct SettingsScreen: View {
    /// In the iPad's sidebar rather than a sheet: no Done button.
    var isTab = false
    @Environment(SteamModel.self) private var steam
    @Environment(\.dismiss) private var dismiss
    @State private var signingInToDenpasoft = false
    @State private var uploads = SteamCloudSync.uploadsEnabled
    @State private var metalFX = ShioriKrkrGameViewController.upscalingEnabled
    @State private var displayScaling = DisplayScaling.current
    @State private var menuBGMode = DisplayScaling.menuBackgroundMode
    @State private var mwPreset = DisplayScaling.messageWindowPreset
    @State private var mwCustomOffset = DisplayScaling.messageWindowCustomOffset
    @State private var mwExtendToBottom = DisplayScaling.messageWindowExtendToBottom
    @State private var mwTextSizePreset = DisplayScaling.messageTextSizePreset
    @State private var mwTextSizeCustom = DisplayScaling.messageTextSizeCustom
    @State private var mwSpriteScaleMode = DisplayScaling.spriteScaleMode
    @State private var mwSpriteCustomScale = DisplayScaling.spriteCustomScale
    @State private var artemisUpscaler = ArtemisUpscaler.current
    @State private var artemisSharpness = Double(ArtemisUpscaler.currentSharpness)
    @State private var autoContinue = DisplayScaling.autoContinueLatestSave
    @State private var advanceThroughVoice = DisplayScaling.advanceThroughVoice
    @State private var autoWaitForVoice = DisplayScaling.autoWaitForVoice
    @State private var autoNoVoiceDelay = DisplayScaling.autoNoVoiceDelay

    var body: some View {
        NavigationStack {
            Form {
                SettingsVNDBSection()
                SettingsAccountSection()
                SettingsStorageSection()
                Section {
                    NavigationLink {
                        CollectionsScreen()
                    } label: {
                        Label("Collections", systemImage: "square.stack")
                    }
                }
                Section {
                    NavigationLink {
                        CloudSyncSettingsView()
                    } label: {
                        HStack {
                            Label("Cloud Sync (Google Drive / WebDAV)", systemImage: CloudSyncConfig.encrypt ? "lock.icloud" : "cloud")
                            Spacer()
                            Text(CloudSyncConfig.isEnabled && CloudSyncConfig.isConfigured
                                 ? CloudSyncConfig.provider.shortName + (CloudSyncConfig.encrypt ? " (AES)" : "")
                                 : "Off")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $uploads) {
                        Label("Upload Saves to Steam Cloud", systemImage: "icloud.and.arrow.up")
                    }
                } header: {
                    Text("Saves")
                } footer: {
                    Text("Cloud Sync mirrors saves and shiori_playtime.json with Google Drive or WebDAV (Koofr, InfiniCLOUD, Nextcloud) with optional AES-256 encryption, working alongside iCloud.")
                }
                #if os(iOS)
                Section {
                    NavigationLink {
                        RemoteWebDAVBrowserView()
                    } label: {
                        Label("Remote Servers (WebDAV / npx serve)", systemImage: "server.rack")
                    }
                    NavigationLink {
                        BCDHandoffView()
                    } label: {
                        Label("Wine Runner Bridge (Madeira / PlayPort)", systemImage: "shippingbox")
                    }
                } header: {
                    Text("Remote Library & Discs")
                } footer: {
                    Text("Browse an HTTPS WebDAV server, unpack .mds/.mdf/.iso/.bin/.cue/.zip/.7z/.rar, and hand Windows installers off to Madeira or PlayPort.")
                }
                #endif
                Section {
                    let activePreset = DisplayScaling.matchingLayoutPreset(
                        scaling: displayScaling,
                        menuMode: menuBGMode,
                        spriteMode: mwSpriteScaleMode,
                        windowPreset: mwPreset,
                        extendToBottom: mwExtendToBottom,
                        textSizePreset: mwTextSizePreset
                    )
                    ForEach(DisplayScaling.LayoutPreset.allCases) { preset in
                        Button {
                            DisplayScaling.applyLayoutPreset(preset)
                            displayScaling = preset.displayMode
                            menuBGMode = preset.menuMode
                            mwSpriteScaleMode = preset.spriteMode
                            mwPreset = preset.windowPreset
                            mwExtendToBottom = preset.extendToBottom
                            mwTextSizePreset = preset.textSizePreset
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.title).foregroundStyle(.primary)
                                    Text(preset.summary).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if activePreset == preset {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                        .fontWeight(.semibold)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Display Presets")
                } footer: {
                    let footerPreset = DisplayScaling.matchingLayoutPreset(
                        scaling: displayScaling,
                        menuMode: menuBGMode,
                        spriteMode: mwSpriteScaleMode,
                        windowPreset: mwPreset,
                        extendToBottom: mwExtendToBottom,
                        textSizePreset: mwTextSizePreset
                    )
                    Text(footerPreset == nil
                         ? "Active: Custom. Tap a preset above to reset layout and text size in one step (upscaler and auto-continue stay as set)."
                         : "Applies scaling, menu reflow, textbox height, elongation, and text size together. Upscaler and auto-continue stay as set.")
                }
                Section {
                    Picker(selection: $displayScaling) {
                        ForEach(DisplayScaling.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        Label("Screen Scaling", systemImage: "aspectratio")
                    }
                    if displayScaling == .fillFitUI {
                        Picker(selection: $menuBGMode) {
                            ForEach(DisplayScaling.MenuBackgroundMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        } label: {
                            Label("Menu Backgrounds", systemImage: "photo.on.rectangle.angled")
                        }
                        if menuBGMode != .fit {
                            Text(menuBGMode == .crop
                                 ? "Experimental: great on illustrated Title screens, but may misalign controls against baked-in panel frames on Save/Load/Config."
                                 : "Experimental: stretches menu backgrounds vertically (~24% on iPad) while keeping buttons, thumbnails, and text undistorted at their row positions. Closely stacked widgets may shift slightly.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        NavigationLink {
                            MessageWindowPositionView(
                                preset: $mwPreset,
                                customOffset: $mwCustomOffset,
                                extendToBottom: $mwExtendToBottom,
                                textSizePreset: $mwTextSizePreset,
                                textSizeCustom: $mwTextSizeCustom,
                                spriteScaleMode: $mwSpriteScaleMode,
                                spriteCustomScale: $mwSpriteCustomScale
                            )
                        } label: {
                            HStack {
                                Label("Layout & Sizing", systemImage: "rectangle.bottomthird.inset.filled")
                                Spacer()
                                let posText = mwPreset == .custom
                                    ? String(format: "%+.1f%%", mwCustomOffset * 100)
                                    : mwPreset.title
                                let fillText = (mwExtendToBottom && mwPreset != .bottom) ? " + Fill" : ""
                                let sizeText: String = {
                                    switch mwTextSizePreset {
                                    case .gameDefault: ""
                                    case .matchOriginal: " \u{00B7} Room"
                                    case .large: " \u{00B7} 115%"
                                    case .extraLarge: " \u{00B7} 130%"
                                    case .custom: String(format: " \u{00B7} %.0f%%", mwTextSizeCustom * 100)
                                    }
                                }()
                                Text(posText + fillText + sizeText)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                    }
                    Picker(selection: $artemisUpscaler) {
                        ForEach(ArtemisUpscaler.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        Label("Artemis Upscaler", systemImage: "wand.and.stars")
                    }
                    if artemisUpscaler.supportsSharpness {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Sharpness")
                                Spacer()
                                Text("\(Int((artemisSharpness * 100).rounded()))%")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(value: $artemisSharpness, in: 0 ... 1, step: 0.05)
                        }
                    }
                    Toggle(isOn: $autoContinue) {
                        Label("Skip Menu (Auto-Continue)", systemImage: "arrow.uturn.right.circle")
                    }
                    Toggle(isOn: $advanceThroughVoice) {
                        Label("Skip Voice on Advance Tap", systemImage: "forward.end")
                    }
                    Toggle(isOn: $autoWaitForVoice) {
                        Label("Auto Mode Waits for Voice", systemImage: "waveform")
                    }
                    if !autoWaitForVoice {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Auto Delay After Text")
                                Spacer()
                                Text(autoNoVoiceDelay < 0.05 ? "Instant" : String(format: "%.1f s", autoNoVoiceDelay))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(value: $autoNoVoiceDelay, in: 0.0 ... 5.0, step: 0.1)
                        }
                    }
                    Toggle(isOn: $metalFX) {
                        Label("MetalFX Upscaling", systemImage: "sparkles.tv")
                    }
                    LabeledContent("Ren'Py Versions", value: RenPyEngine.runtimeVersion)
                } header: {
                    Text("Engines")
                } footer: {
                    Text("Fill Screen crops overhanging edges on Artemis, KiriKiri, CatSystem, and Luca games. Fill + Fit UI keeps Artemis dialogue boxes, toolbars, choices, and menus fully visible inside the cropped display while keeping dialog dimmer vignettes full-screen. Full-Bleed Menu Backgrounds extends this to Title, Save/Load, Config, and Extra backdrops (may misalign buttons against baked-in panel art in some games). Artemis Upscaler filters stage images while keeping Retina text untouched; FSR 1.0 (EASU + RCAS) is recommended for sharp line art. Applies the next time a game starts.")
                }
                Section {
                    Toggle(isOn: Binding(get: { PlayerReports.shared.isSharing }, set: { PlayerReports.shared.isSharing = $0 })) {
                        Label("Share Compatibility Data", systemImage: "chart.bar")
                    }
                } footer: {
                    Text("Sends each game's play time, unexpected exits and your rating to the compatibility list, with your device model and iOS version. Nothing about your Steam account or saves.")
                }
                // Denpasoft sells and gives away 18+ patches: shown only when the account allows adult content.
                if steam.allowsAdultContent { DenpasoftSection(signingIn: $signingInToDenpasoft) }
                SteamGridDBKeySection()
                SettingsAboutSection()
            }
            .navigationTitle("Settings")
            .toolbar {
                if !isTab {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close)
                    }
                }
            }
            // On the Form, not its row: a sheet attached to a Form row is dismissed as it appears.
            // Checked again when it closes, as well as live while it's open.
            .sheet(isPresented: $signingInToDenpasoft, onDismiss: checkDenpasoft) {
                DenpasoftWebSheet(url: DenpasoftAccount.account, title: "Sign In to Denpasoft")
            }
            .onChange(of: uploads) { _, on in SteamCloudSync.uploadsEnabled = on }
            .onChange(of: metalFX) { _, on in ShioriKrkrGameViewController.upscalingEnabled = on }
            .onChange(of: displayScaling) { _, mode in DisplayScaling.current = mode }
            .onChange(of: menuBGMode) { _, mode in DisplayScaling.menuBackgroundMode = mode }
            .onChange(of: artemisUpscaler) { _, mode in ArtemisUpscaler.current = mode }
            .onChange(of: artemisSharpness) { _, value in ArtemisUpscaler.currentSharpness = Float(value) }
            .onChange(of: autoContinue) { _, on in DisplayScaling.autoContinueLatestSave = on }
            .onChange(of: advanceThroughVoice) { _, on in DisplayScaling.advanceThroughVoice = on }
            .onChange(of: autoWaitForVoice) { _, on in DisplayScaling.autoWaitForVoice = on }
            .onChange(of: autoNoVoiceDelay) { _, val in DisplayScaling.autoNoVoiceDelay = val }
        }
    }

    private func close() { dismiss() }

    private func checkDenpasoft() {
        Task { await DenpasoftAccount.shared.checkSession() }
    }
}
#endif

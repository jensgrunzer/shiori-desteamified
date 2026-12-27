// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI
import UIKit

/// Configures sprite sizing, textbox vertical placement, bottom elongation, and
/// dialogue text scale for `Fill + Fit UI` mode with a live draggable preview.
struct MessageWindowPositionView: View {
    private enum SampleAspect: String, CaseIterable, Identifiable {
        case wide16x9 = "16:9"
        case wide16x10 = "16:10"
        case classic4x3 = "4:3"

        var id: String { rawValue }

        var stageSize: CGSize {
            switch self {
            case .wide16x9: CGSize(width: 1280, height: 720)
            case .wide16x10: CGSize(width: 1280, height: 800)
            case .classic4x3: CGSize(width: 1024, height: 768)
            }
        }
    }

    @Binding var preset: DisplayScaling.MessageWindowPreset
    @Binding var customOffset: Double
    @Binding var extendToBottom: Bool
    @Binding var textSizePreset: DisplayScaling.MessageTextSizePreset
    @Binding var textSizeCustom: Double
    @Binding var spriteScaleMode: DisplayScaling.SpriteScaleMode
    @Binding var spriteCustomScale: Double

    @State private var sampleAspect: SampleAspect = .wide16x9
    @State private var dragStartOffset: Double?

    private var deviceAspect: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            let sz = scene.screen.bounds.size
            let hi = max(sz.width, sz.height)
            let lo = max(1, min(sz.width, sz.height))
            return hi / lo
        }
        return 2360.0 / 1640.0
    }

    private func currentVisibleRect(stage: CGSize) -> CGRect {
        let dispW = deviceAspect * stage.height
        let dispH = stage.height
        let fillScale = max(dispW / stage.width, dispH / stage.height)
        let visW = dispW / fillScale
        let visH = dispH / fillScale
        return CGRect(
            x: (stage.width - visW) * 0.5,
            y: (stage.height - visH) * 0.5,
            width: visW,
            height: visH
        )
    }

    private var activeOffset: Double {
        let stage = sampleAspect.stageSize
        return DisplayScaling.resolvedMessageWindowOffset(
            stageSize: stage,
            visibleRect: currentVisibleRect(stage: stage),
            preset: preset,
            customOffset: customOffset
        )
    }

    private var activeTextScale: Double {
        let stage = sampleAspect.stageSize
        return DisplayScaling.resolvedMessageTextScale(
            stageSize: stage,
            visibleRect: currentVisibleRect(stage: stage),
            preset: textSizePreset,
            customScale: textSizeCustom
        )
    }

    private var previewSpriteScale: Double {
        let stage = sampleAspect.stageSize
        let vis = currentVisibleRect(stage: stage)
        let uiScale = min(min(1.0, vis.width / stage.width), min(1.0, vis.height / stage.height))
        switch spriteScaleMode {
        case .balanced: return sqrt(Double(uiScale))
        case .smart: return 1.0
        case .matchFrame: return Double(uiScale)
        case .custom: return spriteCustomScale
        }
    }

    private var stageShiftPx: Int {
        let vis = currentVisibleRect(stage: sampleAspect.stageSize)
        return Int((Double(vis.height) * activeOffset).rounded())
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    previewCanvas
                    HStack {
                        Text(String(format: "Lift %.1f%% \u{00B7} Text %.0f%% \u{00B7} Sprites %.0f%%",
                                    activeOffset * 100, activeTextScale * 100, previewSpriteScale * 100))
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Spacer()
                        Text("\(stageShiftPx) px (at \(Int(sampleAspect.stageSize.width))\u{00D7}\(Int(sampleAspect.stageSize.height)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Picker("Sample Game Aspect", selection: $sampleAspect) {
                        ForEach(SampleAspect.allCases) { aspect in
                            Text(aspect.rawValue).tag(aspect)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.vertical, 4)

                Toggle("Elongate Box to Bottom", isOn: $extendToBottom)
            } header: {
                Text("Preview (Drag Text Box)")
            } footer: {
                Text("Elongate stretches only the textbox background down to the bottom edge while keeping text and buttons crisp. Dashed lines: original frame (cyan), Rule of Thirds (yellow), 5% safe margin (white).")
            }

            Section {
                ForEach(DisplayScaling.SpriteScaleMode.allCases) { option in
                    Button {
                        spriteScaleMode = option
                        DisplayScaling.spriteScaleMode = option
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                Text(option.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if spriteScaleMode == option {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Custom Sprite Scale")
                        Spacer()
                        Text(String(format: "%.0f%% (%.2f\u{00D7})", previewSpriteScale * 100, previewSpriteScale))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { previewSpriteScale },
                            set: { newVal in
                                spriteScaleMode = .custom
                                spriteCustomScale = max(0.70, min(1.25, newVal))
                                DisplayScaling.spriteScaleMode = .custom
                                DisplayScaling.spriteCustomScale = spriteCustomScale
                            }
                        ),
                        in: 0.70 ... 1.25,
                        step: 0.02
                    )
                }
            } header: {
                Text("Sprite Size")
            } footer: {
                Text("Keeps all characters at one constant scale across every scene so heights never shift when characters enter or leave.")
            }

            Section {
                ForEach(DisplayScaling.MessageTextSizePreset.allCases) { option in
                    Button {
                        applyTextSizePreset(option)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                Text(option.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if option != .custom {
                                Text(String(format: "%.0f%%", textSizePercent(option)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if textSizePreset == option {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Text Scale")
                        Spacer()
                        Text(String(format: "%.0f%% (%.2f\u{00D7})", activeTextScale * 100, activeTextScale))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { activeTextScale },
                            set: { newVal in
                                textSizePreset = .custom
                                textSizeCustom = max(0.75, min(1.60, newVal))
                                DisplayScaling.messageTextSizePreset = .custom
                                DisplayScaling.messageTextSizeCustom = textSizeCustom
                            }
                        ),
                        in: 0.75 ... 1.60,
                        step: 0.02
                    )
                }
            } header: {
                Text("Dialogue Text Size")
            } footer: {
                if activeTextScale > 1.08 && !extendToBottom {
                    Text("Tip: Turn on Elongate Box to Bottom (with a lifted preset) so wrapped lines stay inside the textbox frame.")
                        .foregroundStyle(.orange)
                } else {
                    Text("Applies only to dialogue and speaker layers (menus, dialogs, and backlog stay unchanged). Speaker names cap at 125%.")
                }
            }

            Section("Text Window Position") {
                ForEach(DisplayScaling.MessageWindowPreset.allCases) { option in
                    Button {
                        applyPreset(option)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                Text(option.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if option != .custom {
                                Text(String(format: "%.1f%%", presetPercent(option)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if preset == option {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Vertical Offset")
                        Spacer()
                        Text(String(format: "%+.1f%%", activeOffset * 100))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { activeOffset },
                            set: { newVal in
                                preset = .custom
                                customOffset = max(-0.05, min(0.40, newVal))
                                DisplayScaling.messageWindowPreset = .custom
                                DisplayScaling.messageWindowCustomOffset = customOffset
                            }
                        ),
                        in: -0.05 ... 0.40,
                        step: 0.005
                    )
                }
            }

            Section {
                Button("Reset Layout & Sizing") {
                    applyPreset(.bottom)
                    applyTextSizePreset(.gameDefault)
                    spriteScaleMode = .balanced
                    spriteCustomScale = 1.0
                    DisplayScaling.spriteScaleMode = .balanced
                    DisplayScaling.spriteCustomScale = 1.0
                    extendToBottom = false
                }
                .disabled(preset == .bottom && customOffset == 0 && textSizePreset == .gameDefault && spriteScaleMode == .balanced && !extendToBottom)
            }
        }
        .navigationTitle("Layout & Sizing")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: extendToBottom) { _, on in
            DisplayScaling.messageWindowExtendToBottom = on
        }
    }

    private func presetPercent(_ option: DisplayScaling.MessageWindowPreset) -> Double {
        let stage = sampleAspect.stageSize
        return DisplayScaling.resolvedMessageWindowOffset(
            stageSize: stage,
            visibleRect: currentVisibleRect(stage: stage),
            preset: option,
            customOffset: customOffset
        ) * 100
    }

    private func textSizePercent(_ option: DisplayScaling.MessageTextSizePreset) -> Double {
        let stage = sampleAspect.stageSize
        return DisplayScaling.resolvedMessageTextScale(
            stageSize: stage,
            visibleRect: currentVisibleRect(stage: stage),
            preset: option,
            customScale: textSizeCustom
        ) * 100
    }

    private func applyPreset(_ option: DisplayScaling.MessageWindowPreset) {
        if option == .custom {
            customOffset = activeOffset
            DisplayScaling.messageWindowCustomOffset = customOffset
        }
        preset = option
        DisplayScaling.messageWindowPreset = option
    }

    private func applyTextSizePreset(_ option: DisplayScaling.MessageTextSizePreset) {
        if option == .custom {
            textSizeCustom = activeTextScale
            DisplayScaling.messageTextSizeCustom = textSizeCustom
        }
        textSizePreset = option
        DisplayScaling.messageTextSizePreset = option
    }

    private var previewCanvas: some View {
        let aspect = deviceAspect
        let stage = sampleAspect.stageSize
        let vis = currentVisibleRect(stage: stage)
        let uiScale = min(min(1.0, vis.width / stage.width), min(1.0, vis.height / stage.height))
        let sprScale = CGFloat(previewSpriteScale)

        return Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    let w = geo.size.width
                    let h = geo.size.height
                    let boxW = min(w * 0.96, w * 0.92 * CGFloat(uiScale / max(0.01, vis.width / stage.width)))
                    let baseBoxH = h * CGFloat((stage.height * DisplayScaling.standardTextboxHeightFraction * uiScale) / vis.height)
                    let bottomShift = h * CGFloat(activeOffset)
                    let baseBottomY = h - bottomShift
                    let boxTopY = baseBottomY - baseBoxH
                    let bgBottomY = (extendToBottom && bottomShift > 0) ? h : baseBottomY
                    let bgHeight = max(baseBoxH, bgBottomY - boxTopY)

                    let origTravelFrac = max(0, (vis.height - stage.height * uiScale) * 0.5) / vis.height
                    let origBottomY = h - h * CGFloat(origTravelFrac)
                    let origTopY = h * CGFloat(origTravelFrac)
                    let safeY = h * 0.95

                    let speakerScale = CGFloat(min(activeTextScale, 1.25))
                    let bodyScale = CGFloat(activeTextScale)

                    ZStack(alignment: .topLeading) {
                        LinearGradient(
                            colors: [
                                Color(red: 0.16, green: 0.22, blue: 0.36),
                                Color(red: 0.35, green: 0.28, blue: 0.42),
                                Color(red: 0.20, green: 0.17, blue: 0.26)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        HStack(spacing: w * 0.18 * sprScale) {
                            spriteSilhouette(width: w * 0.21 * sprScale, height: h * 0.78 * sprScale)
                            spriteSilhouette(width: w * 0.21 * sprScale, height: h * 0.74 * sprScale)
                        }
                        .frame(width: w, height: h, alignment: .bottom)

                        if origTravelFrac > 0.002 {
                            dashedLine(y: origTopY, width: w, color: .cyan.opacity(0.65))
                            dashedLine(y: origBottomY, width: w, color: .cyan.opacity(0.85))
                        }
                        dashedLine(y: h / 3.0, width: w, color: .yellow.opacity(0.45))
                        dashedLine(y: (h * 2.0) / 3.0, width: w, color: .yellow.opacity(0.65))
                        dashedLine(y: safeY, width: w, color: .white.opacity(0.45))

                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.black.opacity(0.72))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                            )
                            .frame(width: boxW, height: bgHeight)
                            .position(x: w * 0.5, y: boxTopY + bgHeight * 0.5)

                        VStack(alignment: .leading, spacing: max(2, baseBoxH * 0.08)) {
                            Text("Speaker")
                                .font(.system(size: max(7, baseBoxH * 0.17 * speakerScale), weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))

                            Text("Sample dialogue line showing wrapping and spacing inside the text box.")
                                .font(.system(size: max(7, baseBoxH * 0.15 * bodyScale)))
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(extendToBottom ? 5 : 3)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, max(8, boxW * 0.03))
                        .padding(.vertical, max(5, baseBoxH * 0.12))
                        .frame(width: boxW, height: bgHeight, alignment: .topLeading)
                        .position(x: w * 0.5, y: boxTopY + bgHeight * 0.5)

                        Capsule()
                            .fill(Color.white.opacity(0.55))
                            .frame(width: w * 0.24, height: max(2.5, h * 0.012))
                            .position(x: w * 0.5, y: h - max(5, h * 0.02))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let start = dragStartOffset ?? activeOffset
                                if dragStartOffset == nil { dragStartOffset = start }
                                let deltaFrac = -Double(value.translation.height / max(1, h))
                                let updated = max(-0.05, min(0.40, start + deltaFrac))
                                preset = .custom
                                customOffset = updated
                                DisplayScaling.messageWindowPreset = .custom
                                DisplayScaling.messageWindowCustomOffset = updated
                            }
                            .onEnded { _ in dragStartOffset = nil }
                    )
                }
            }
    }

    private func spriteSilhouette(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Circle()
                .fill(Color.white.opacity(0.24))
                .frame(width: width * 0.52, height: width * 0.52)
            RoundedRectangle(cornerRadius: width * 0.3)
                .fill(Color.white.opacity(0.20))
                .frame(width: width, height: max(8, height - width * 0.52))
        }
        .frame(width: width, height: height, alignment: .bottom)
    }

    private func dashedLine(y: CGFloat, width: CGFloat, color: Color) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: width, y: y))
        }
        .stroke(color, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
    }
}
#endif
// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import ArtemisKit
import CoreGraphics
import Foundation

extension ArtemisUpscaler {
    static let defaultsKey = "artemisUpscaler"
    static let sharpnessDefaultsKey = "artemisUpscalerSharpness"

    static var current: ArtemisUpscaler {
        get {
            UserDefaults.standard.string(forKey: defaultsKey)
                .flatMap(ArtemisUpscaler.init(rawValue:)) ?? .bilinear
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    static var currentSharpness: Float {
        get {
            guard UserDefaults.standard.object(forKey: sharpnessDefaultsKey) != nil else { return 0.5 }
            return min(1, max(0, UserDefaults.standard.float(forKey: sharpnessDefaultsKey)))
        }
        set {
            UserDefaults.standard.set(min(1, max(0, newValue)), forKey: sharpnessDefaultsKey)
        }
    }
}

/// How in-process game stages map onto displays with a different aspect ratio (e.g. 16:9 on iPad).
enum DisplayScaling: String, CaseIterable, Identifiable, Sendable {
    /// Keep the entire game frame visible with letterboxing/pillarboxing.
    case fit
    /// Scale up to fill the screen, cropping overhanging edges evenly.
    case fill
    /// Crop background/CG art to fill the screen while shrinking UI & menus to stay visible.
    case fillFitUI

    static let defaultsKey = "gameDisplayScaling"
    static let menuBGModeKey = "artemisMenuBackgroundMode"
    static let autoContinueKey = "artemisAutoContinueLatestSave"

    static var autoContinueLatestSave: Bool {
        get { UserDefaults.standard.bool(forKey: autoContinueKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoContinueKey) }
    }
    static let legacyFullBleedKey = "fullBleedMenuBackgrounds"
    static let messageWindowPresetKey = "artemisMessageWindowPreset"
    static let messageWindowCustomOffsetKey = "artemisMessageWindowCustomOffset"
    static let messageWindowExtendToBottomKey = "artemisMessageWindowExtendToBottom"
    static let messageTextSizePresetKey = "artemisMessageTextSizePreset"
    static let messageTextSizeCustomKey = "artemisMessageTextSizeCustom"

    enum MessageTextSizePreset: String, CaseIterable, Identifiable, Sendable {
        case gameDefault
        case matchOriginal
        case large
        case extraLarge
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .gameDefault: "Game Default"
            case .matchOriginal: "Match Original Size"
            case .large: "Large (+15%)"
            case .extraLarge: "Extra Large (+30%)"
            case .custom: "Custom"
            }
        }

        var subtitle: String {
            switch self {
            case .gameDefault: "Scales down proportionally with the text window."
            case .matchOriginal: "Compensates for Fill + Fit UI downscaling (1 / uiScale)."
            case .large: "15% larger dialogue text inside the box."
            case .extraLarge: "30% larger dialogue text (pairs best with Elongate)."
            case .custom: "Adjust freely with the slider."
            }
        }
    }

    static var messageTextSizePreset: MessageTextSizePreset {
        get {
            UserDefaults.standard.string(forKey: messageTextSizePresetKey)
                .flatMap(MessageTextSizePreset.init(rawValue:)) ?? .gameDefault
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: messageTextSizePresetKey) }
    }

    static var messageTextSizeCustom: Double {
        get {
            guard UserDefaults.standard.object(forKey: messageTextSizeCustomKey) != nil else { return 1.0 }
            return max(0.75, min(1.60, UserDefaults.standard.double(forKey: messageTextSizeCustomKey)))
        }
        set { UserDefaults.standard.set(max(0.75, min(1.60, newValue)), forKey: messageTextSizeCustomKey) }
    }

    enum LayoutPreset: String, CaseIterable, Identifiable, Sendable {
        case original
        case fullBleedMatched
        case highBoxBigText

        var id: String { rawValue }

        var title: String {
            switch self {
            case .original: "Original (Letterboxed)"
            case .fullBleedMatched: "Full-Bleed (Matched)"
            case .highBoxBigText: "High Box (Big Text)"
            }
        }

        var summary: String {
            switch self {
            case .original:
                "Fit \u{00B7} Bottom \u{00B7} 100% text"
            case .fullBleedMatched:
                "Fill+Fit UI \u{00B7} Smart menus \u{00B7} Orig height & text \u{00B7} Fill"
            case .highBoxBigText:
                "Fill+Fit UI \u{00B7} Smart menus \u{00B7} 2/3 lift \u{00B7} 130% text \u{00B7} Fill"
            }
        }

        var displayMode: DisplayScaling {
            switch self {
            case .original: .fit
            case .fullBleedMatched, .highBoxBigText: .fillFitUI
            }
        }

        var menuMode: MenuBackgroundMode {
            switch self {
            case .original: .fit
            case .fullBleedMatched, .highBoxBigText: .smart
            }
        }

        var windowPreset: MessageWindowPreset {
            switch self {
            case .original: .bottom
            case .fullBleedMatched: .originalAspect
            case .highBoxBigText: .ruleOfThirds
            }
        }

        var extendToBottom: Bool {
            switch self {
            case .original: false
            case .fullBleedMatched, .highBoxBigText: true
            }
        }

        var textSizePreset: MessageTextSizePreset {
            switch self {
            case .original: .gameDefault
            case .fullBleedMatched: .matchOriginal
            case .highBoxBigText: .extraLarge
            }
        }
    }

    static func matchingLayoutPreset(
        scaling: DisplayScaling = current,
        menuMode: MenuBackgroundMode = menuBackgroundMode,
        windowPreset: MessageWindowPreset = messageWindowPreset,
        extendToBottom: Bool = messageWindowExtendToBottom,
        textSizePreset: MessageTextSizePreset = messageTextSizePreset
    ) -> LayoutPreset? {
        if scaling == .fit && textSizePreset == .gameDefault {
            return .original
        }
        return LayoutPreset.allCases.first { preset in
            preset != .original
                && preset.displayMode == scaling
                && preset.menuMode == menuMode
                && preset.windowPreset == windowPreset
                && preset.extendToBottom == extendToBottom
                && preset.textSizePreset == textSizePreset
        }
    }

    static func applyLayoutPreset(_ preset: LayoutPreset) {
        current = preset.displayMode
        menuBackgroundMode = preset.menuMode
        messageWindowPreset = preset.windowPreset
        messageWindowExtendToBottom = preset.extendToBottom
        messageTextSizePreset = preset.textSizePreset
    }

    static func resolvedMessageTextScale(
        stageSize: CGSize,
        visibleRect: CGRect,
        preset: MessageTextSizePreset = messageTextSizePreset,
        customScale: Double = messageTextSizeCustom
    ) -> Double {
        switch preset {
        case .gameDefault:
            return 1.0
        case .matchOriginal:
            guard stageSize.width > 0, stageSize.height > 0,
                  visibleRect.width > 0, visibleRect.height > 0 else { return 1.0 }
            let uiScale = min(min(1.0, visibleRect.width / stageSize.width),
                              min(1.0, visibleRect.height / stageSize.height))
            guard uiScale > 0.01 else { return 1.0 }
            return max(1.0, min(1.60, 1.0 / uiScale))
        case .large:
            return 1.15
        case .extraLarge:
            return 1.30
        case .custom:
            return max(0.75, min(1.60, customScale))
        }
    }
    /// Approximate height fraction of a typical VN dialogue box relative to stage height.
    static let standardTextboxHeightFraction: Double = 0.24

    enum MessageWindowPreset: String, CaseIterable, Identifiable, Sendable {
        case bottom
        case safeMargin
        case originalAspect
        case ruleOfThirds
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .bottom: "Bottom (Flush)"
            case .safeMargin: "Safe Margin (5%)"
            case .originalAspect: "Original Aspect Ratio"
            case .ruleOfThirds: "Rule of Thirds"
            case .custom: "Custom"
            }
        }

        var subtitle: String {
            switch self {
            case .bottom: "Tucked against the bottom edge of the display."
            case .safeMargin: "SMPTE title-safe lower-third margin; clears Home bar and corners."
            case .originalAspect: "Exact vertical height the box sits at in Fit mode."
            case .ruleOfThirds: "Aligns the box top near the lower-third (2/3) line."
            case .custom: "Drag the preview or adjust the slider."
            }
        }
    }

    static var messageWindowPreset: MessageWindowPreset {
        get {
            UserDefaults.standard.string(forKey: messageWindowPresetKey)
                .flatMap(MessageWindowPreset.init(rawValue:)) ?? .bottom
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: messageWindowPresetKey)
        }
    }

    static var messageWindowCustomOffset: Double {
        get {
            guard UserDefaults.standard.object(forKey: messageWindowCustomOffsetKey) != nil else { return 0 }
            return max(-0.05, min(0.40, UserDefaults.standard.double(forKey: messageWindowCustomOffsetKey)))
        }
        set {
            UserDefaults.standard.set(max(-0.05, min(0.40, newValue)), forKey: messageWindowCustomOffsetKey)
        }
    }

    static var messageWindowExtendToBottom: Bool {
        get { UserDefaults.standard.bool(forKey: messageWindowExtendToBottomKey) }
        set { UserDefaults.standard.set(newValue, forKey: messageWindowExtendToBottomKey) }
    }

    /// Returns the upward shift as a fraction of `visibleRect.height` (negative nudges down).
    static func resolvedMessageWindowOffset(
        stageSize: CGSize,
        visibleRect: CGRect,
        preset: MessageWindowPreset = messageWindowPreset,
        customOffset: Double = messageWindowCustomOffset
    ) -> Double {
        guard stageSize.width > 0, stageSize.height > 0,
              visibleRect.width > 0, visibleRect.height > 0 else { return 0 }
        let uiScale = min(min(1.0, visibleRect.width / stageSize.width),
                          min(1.0, visibleRect.height / stageSize.height))
        switch preset {
        case .bottom:
            return 0
        case .safeMargin:
            return 0.05
        case .originalAspect:
            let travelY = max(0, visibleRect.height - stageSize.height * uiScale)
            return Double((travelY * 0.5) / visibleRect.height)
        case .ruleOfThirds:
            let boxHFrac = (stageSize.height * standardTextboxHeightFraction * uiScale) / visibleRect.height
            return max(0, (1.0 / 3.0) - boxHFrac)
        case .custom:
            return max(-0.05, min(0.40, customOffset))
        }
    }

    enum MenuBackgroundMode: String, CaseIterable, Identifiable, Sendable {
        case fit
        case crop
        case stretchReflow
        case smart

        var id: String { rawValue }

        var title: String {
            switch self {
            case .fit: "Fit (Letterboxed)"
            case .crop: "Crop to Fill"
            case .stretchReflow: "Stretch Y + Reflow UI"
            case .smart: "Smart (Crop Title, Reflow Menus)"
            }
        }

        var intValue: Int {
            switch self {
            case .fit: 0
            case .crop: 1
            case .stretchReflow: 2
            case .smart: 3
            }
        }
    }

    static var menuBackgroundMode: MenuBackgroundMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: menuBGModeKey),
               let mode = MenuBackgroundMode(rawValue: raw) {
                return mode
            }
            return UserDefaults.standard.bool(forKey: legacyFullBleedKey) ? .crop : .fit
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: menuBGModeKey)
        }
    }

    var id: String { rawValue }

    var isFill: Bool { self == .fill || self == .fillFitUI }

    var title: String {
        switch self {
        case .fit: "Fit (Game Aspect Ratio)"
        case .fill: "Fill Screen (Crop)"
        case .fillFitUI: "Fill + Fit UI (Artemis)"
        }
    }

    static var current: DisplayScaling {
        get {
            UserDefaults.standard.string(forKey: defaultsKey)
                .flatMap(DisplayScaling.init(rawValue:)) ?? .fit
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    static func scale(contentSize: CGSize, in bounds: CGSize, mode: DisplayScaling = .current) -> CGFloat {
        guard contentSize.width > 0, contentSize.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        let sx = bounds.width / contentSize.width
        let sy = bounds.height / contentSize.height
        return mode.isFill ? max(sx, sy) : min(sx, sy)
    }

    static func rect(contentSize: CGSize, in bounds: CGRect, mode: DisplayScaling = .current) -> CGRect {
        let s = scale(contentSize: contentSize, in: bounds.size, mode: mode)
        let w = contentSize.width * s
        let h = contentSize.height * s
        return CGRect(
            x: bounds.midX - w / 2,
            y: bounds.midY - h / 2,
            width: w,
            height: h
        )
    }
}
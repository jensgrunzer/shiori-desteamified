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
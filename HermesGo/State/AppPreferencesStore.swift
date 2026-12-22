import AgentAppCore
import Foundation
import SwiftUI
import UIKit

/// Isolated local preferences & typography state domain.
/// Changes rarely; observing this store never redraws during typing or streaming.
@MainActor
final class AppPreferencesStore: ObservableObject {
    private enum Keys {
        static let colorScheme = "hermesgo.colorScheme.v1"
        static let keepScreenAwake = "hermesgo.keepScreenAwake.v1"
        static let enterToSend = "hermesgo.enterToSend.v1"
        static let fontScaleLevel = "hermesgo.fontScaleLevel.v1"
        static let fontStyle = "hermesgo.fontStyle.v1"
        static let oledWeightStepDown = "hermesgo.oledWeightStepDown.v1"
        static let backgroundNotificationsEnabled = "hermesgo.bgNotifications.v1"
    }

    @Published var colorSchemePreference: AppColorSchemePreference = .dark {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(colorSchemePreference.rawValue, forKey: Keys.colorScheme)
        }
    }

    @Published var keepScreenAwake: Bool = false {
        didSet {
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
            guard !isHydrating else { return }
            UserDefaults.standard.set(keepScreenAwake, forKey: Keys.keepScreenAwake)
        }
    }

    @Published var enterToSend: Bool = false {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(enterToSend, forKey: Keys.enterToSend)
        }
    }

    @Published var fontScaleLevel: FontScaleLevel = .standard {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(fontScaleLevel.rawValue, forKey: Keys.fontScaleLevel)
        }
    }

    @Published var fontStyle: AppFontStyle = .system {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(fontStyle.rawValue, forKey: Keys.fontStyle)
        }
    }

    @Published var oledWeightStepDown: Bool = true {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(oledWeightStepDown, forKey: Keys.oledWeightStepDown)
        }
    }

    @Published var backgroundNotificationsEnabled: Bool = false {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(backgroundNotificationsEnabled, forKey: Keys.backgroundNotificationsEnabled)
        }
    }

    private var isHydrating = false

    var typography: TypographySettings {
        TypographySettings(
            scaleLevel: fontScaleLevel,
            fontStyle: fontStyle,
            oledDarkWeightStepDown: oledWeightStepDown
        )
    }

    init() {
        load()
    }

    private func load() {
        isHydrating = true
        defer { isHydrating = false }
        let defaults = UserDefaults.standard
        if let rawScheme = defaults.string(forKey: Keys.colorScheme),
           let pref = AppColorSchemePreference(rawValue: rawScheme) {
            colorSchemePreference = pref
        }
        if let rawScale = defaults.string(forKey: Keys.fontScaleLevel),
           let scale = FontScaleLevel(rawValue: rawScale) {
            fontScaleLevel = scale
        }
        if let rawFont = defaults.string(forKey: Keys.fontStyle),
           let style = AppFontStyle(rawValue: rawFont) {
            fontStyle = style
        }
        if defaults.object(forKey: Keys.oledWeightStepDown) != nil {
            oledWeightStepDown = defaults.bool(forKey: Keys.oledWeightStepDown)
        }
        backgroundNotificationsEnabled = defaults.bool(forKey: Keys.backgroundNotificationsEnabled)
        keepScreenAwake = defaults.bool(forKey: Keys.keepScreenAwake)
        enterToSend = defaults.bool(forKey: Keys.enterToSend)
    }

    func toggleThemeQuick() {
        colorSchemePreference = (colorSchemePreference == .dark) ? .light : .dark
    }
}

import SwiftUI
import UIKit

/// Shared subtle haptic feedback helper (light taps & crisp selection ticks).
@MainActor
public enum Haptic {
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let softGen = UIImpactFeedbackGenerator(style: .soft)
    private static let selectionGen = UISelectionFeedbackGenerator()
    private static let notifyGen = UINotificationFeedbackGenerator()

    public static func light() {
        lightGen.impactOccurred(intensity: 0.65)
    }

    public static func soft() {
        softGen.impactOccurred(intensity: 0.6)
    }

    public static func selection() {
        selectionGen.selectionChanged()
    }

    public static func success() {
        notifyGen.notificationOccurred(.success)
    }
}

public enum AppColorSchemePreference: String, CaseIterable, Identifiable, Codable {
    case dark
    case light
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dark: return "深色"
        case .light: return "浅色"
        case .system: return "跟随系统"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }
}

/// Depth-calibrated dark/light palette & typography facade.
public struct AppTheme: Equatable {
    public let isDark: Bool
    public var typography: TypographySettings

    public init(isDark: Bool, typography: TypographySettings = .default) {
        self.isDark = isDark
        self.typography = typography
    }

    // MARK: - Depth Hierarchy

    public var background: Color {
        isDark ? Color(hex: 0x151517) : Color(hex: 0xF7F7F8)
    }

    public var groupedBackground: Color {
        isDark ? Color(hex: 0x151517) : Color(hex: 0xF2F2F5)
    }

    public var sidebarBackground: Color {
        isDark ? Color(hex: 0x1D1D1F) : Color(hex: 0xFFFFFF)
    }

    public var sunken: Color {
        isDark ? Color(hex: 0x1D1D1F) : Color(hex: 0xF0F0F3)
    }

    public var under: Color {
        isDark ? Color(hex: 0x252528) : Color(hex: 0xE2E2E6)
    }

    public var surface: Color {
        isDark ? Color(hex: 0x222226) : Color(hex: 0xFFFFFF)
    }

    public var surfaceElevated: Color {
        isDark ? Color(hex: 0x2D2D31) : Color(hex: 0xF0F0F3)
    }

    public var floatSurface: Color {
        isDark ? Color(hex: 0x2A2B30) : Color(hex: 0xFFFFFF)
    }

    public var composerBackground: Color {
        isDark ? Color(hex: 0x1F1F23) : Color(hex: 0xFFFFFF)
    }

    public var userBubble: Color {
        isDark ? Color(hex: 0x252528) : Color(hex: 0xEAECEF)
    }

    public var codeBlockBackground: Color {
        isDark ? Color(hex: 0x1B1B1E) : Color(hex: 0xF3F4F7)
    }

    public var inlineCodeBackground: Color {
        isDark ? Color(hex: 0x282930) : Color(hex: 0xEAECEF)
    }

    // MARK: - Hairlines & Borders

    public var border: Color {
        isDark ? Color.white.opacity(0.08) : Color(hex: 0x111111, alpha: 0.10)
    }

    public var menuBorder: Color {
        isDark ? Color.white.opacity(0.12) : Color(hex: 0x111111, alpha: 0.11)
    }

    public var divider: Color {
        isDark ? Color.white.opacity(0.075) : Color(hex: 0x111111, alpha: 0.08)
    }

    // MARK: - Ink / Text Hierarchy

    public var textPrimary: Color {
        isDark ? Color(hex: 0xF9FAFB) : Color(hex: 0x111111)
    }

    public var textSecondary: Color {
        isDark ? Color(hex: 0xADB2B8) : Color(hex: 0x555555)
    }

    public var textTertiary: Color {
        isDark ? Color(hex: 0x81858C) : Color(hex: 0x6B7078)
    }

    // MARK: - Semantic Accents

    public var accent: Color {
        isDark ? Color(hex: 0x679EFE) : Color(hex: 0x4D6BFE)
    }

    public var accentSoft: Color {
        accent.opacity(isDark ? 0.15 : 0.11)
    }

    public var onlineGreen: Color {
        isDark ? Color(hex: 0x22C55E) : Color(hex: 0x1A7F37)
    }

    public var warningAmber: Color {
        isDark ? Color(hex: 0xF59E0B) : Color(hex: 0xB45309)
    }

    public var dangerRed: Color {
        isDark ? Color(hex: 0xF25A5A) : Color(hex: 0xC62828)
    }

    public var selectedRow: Color {
        isDark ? Color(hex: 0x2D2D31) : Color(hex: 0xE6ECFA)
    }

    // MARK: - Diff Highlight Palette

    public var diffAddedBg: Color {
        isDark ? Color(hex: 0x1F3327) : Color(hex: 0xE6F6EC)
    }

    public var diffAddedText: Color {
        isDark ? Color(hex: 0x6FDD92) : Color(hex: 0x1A7F37)
    }

    public var diffRemovedBg: Color {
        isDark ? Color(hex: 0x3A1E21) : Color(hex: 0xFDEBEB)
    }

    public var diffRemovedText: Color {
        isDark ? Color(hex: 0xFF8F88) : Color(hex: 0xC62828)
    }

    public var diffHunkBg: Color {
        isDark ? Color(hex: 0x1F3A52).opacity(0.65) : Color(hex: 0xE4EDFD)
    }

    public var diffHunkText: Color {
        isDark ? Color(hex: 0x8ABCFE) : Color(hex: 0x2563C7)
    }

    // MARK: - Typography Shorthands

    public func font(_ baseSize: CGFloat, weight: Font.Weight = .regular, monospaced: Bool = false, scalable: Bool = true) -> Font {
        typography.font(baseSize, weight: weight, isDark: isDark, monospaced: monospaced, scalable: scalable)
    }

    public func uiFont(_ baseSize: CGFloat, weight: UIFont.Weight = .regular, monospaced: Bool = false, scalable: Bool = true) -> UIFont {
        typography.uiFont(baseSize, weight: weight, isDark: isDark, monospaced: monospaced, scalable: scalable)
    }

    public func scaled(_ baseSize: CGFloat) -> CGFloat {
        typography.scaled(baseSize)
    }

    public func lineSpacing(_ base: CGFloat) -> CGFloat {
        typography.lineSpacing(base)
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

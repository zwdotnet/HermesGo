import SwiftUI
import UIKit

/// Shared subtle haptic feedback helper (light taps & crisp selection ticks).
@MainActor
enum Haptic {
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let softGen = UIImpactFeedbackGenerator(style: .soft)
    private static let selectionGen = UISelectionFeedbackGenerator()
    private static let notifyGen = UINotificationFeedbackGenerator()

    static func light() {
        lightGen.impactOccurred(intensity: 0.65)
    }

    static func soft() {
        softGen.impactOccurred(intensity: 0.6)
    }

    static func selection() {
        selectionGen.selectionChanged()
    }

    static func success() {
        notifyGen.notificationOccurred(.success)
    }
}

enum AppColorSchemePreference: String, CaseIterable, Identifiable, Codable {
    case dark
    case light
    case system

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dark: return "深色"
        case .light: return "浅色"
        case .system: return "跟随系统"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }
}

/// Depth-calibrated dark/light palette & typography facade aligned with AI-HUB `0.5.159`
/// (`depth.dark`: `#151517 / #1d1d1f / #252528 / #2d2d31 / #353638`,
///  `depth.light`: `#f7f7f8 / #f0f0f3 / #e2e2e6 / #ffffff`).
struct AppTheme: Equatable {
    let isDark: Bool
    var typography: TypographySettings = .default

    // MARK: - Depth Hierarchy (AI-HUB `depth` roles)

    /// Primary canvas (`base`: #151517 / #f7f7f8)
    var background: Color {
        isDark ? Color(hex: 0x151517) : Color(hex: 0xF7F7F8)
    }

    /// Settings / grouped list canvas
    var groupedBackground: Color {
        isDark ? Color(hex: 0x151517) : Color(hex: 0xF2F2F5)
    }

    /// Sidebar drawer surface (`sunken` in dark, crisp `card` in light)
    var sidebarBackground: Color {
        isDark ? Color(hex: 0x1D1D1F) : Color(hex: 0xFFFFFF)
    }

    /// Sunken inner surface (`sunken`: #1d1d1f / #f0f0f3)
    var sunken: Color {
        isDark ? Color(hex: 0x1D1D1F) : Color(hex: 0xF0F0F3)
    }

    /// Under-card recessed block (`under`: #252528 / #e2e2e6)
    var under: Color {
        isDark ? Color(hex: 0x252528) : Color(hex: 0xE2E2E6)
    }

    /// Primary card surface (`card`: #222226 / #ffffff — slightly calmer than #2d2d31 for full-bleed chat cards)
    var surface: Color {
        isDark ? Color(hex: 0x222226) : Color(hex: 0xFFFFFF)
    }

    /// Elevated control / popover / chip surface (`card`/`float`: #2d2d31 / #f0f0f3)
    var surfaceElevated: Color {
        isDark ? Color(hex: 0x2D2D31) : Color(hex: 0xF0F0F3)
    }

    /// Floating popover / context menu card (`float`: #2a2a2f / #ffffff)
    var floatSurface: Color {
        isDark ? Color(hex: 0x2A2B30) : Color(hex: 0xFFFFFF)
    }

    /// Composer pill surface
    var composerBackground: Color {
        isDark ? Color(hex: 0x1F1F23) : Color(hex: 0xFFFFFF)
    }

    /// User message bubble (`under` dark / subtle tinted white-gray light)
    var userBubble: Color {
        isDark ? Color(hex: 0x252528) : Color(hex: 0xEAECEF)
    }

    /// Code block body (`sunken` dark / soft light)
    var codeBlockBackground: Color {
        isDark ? Color(hex: 0x1B1B1E) : Color(hex: 0xF3F4F7)
    }

    /// Inline code pill background
    var inlineCodeBackground: Color {
        isDark ? Color(hex: 0x282930) : Color(hex: 0xEAECEF)
    }

    // MARK: - Hairlines & Borders

    var border: Color {
        isDark ? Color.white.opacity(0.08) : Color(hex: 0x111111, alpha: 0.10)
    }

    var menuBorder: Color {
        isDark ? Color.white.opacity(0.12) : Color(hex: 0x111111, alpha: 0.11)
    }

    var divider: Color {
        isDark ? Color.white.opacity(0.075) : Color(hex: 0x111111, alpha: 0.08)
    }

    // MARK: - Ink / Text Hierarchy (AI-HUB `colors.text` / `textSecondary` / `textMuted`)

    var textPrimary: Color {
        isDark ? Color(hex: 0xF9FAFB) : Color(hex: 0x111111)
    }

    var textSecondary: Color {
        isDark ? Color(hex: 0xADB2B8) : Color(hex: 0x555555)
    }

    var textTertiary: Color {
        isDark ? Color(hex: 0x81858C) : Color(hex: 0x6B7078)
    }

    // MARK: - Semantic Accents (AI-HUB `accent` / `success` / `warn` / `danger`)

    var accent: Color {
        isDark ? Color(hex: 0x679EFE) : Color(hex: 0x4D6BFE)
    }

    var accentSoft: Color {
        accent.opacity(isDark ? 0.15 : 0.11)
    }

    var onlineGreen: Color {
        isDark ? Color(hex: 0x22C55E) : Color(hex: 0x1A7F37)
    }

    var warningAmber: Color {
        isDark ? Color(hex: 0xF59E0B) : Color(hex: 0xB45309)
    }

    var dangerRed: Color {
        isDark ? Color(hex: 0xF25A5A) : Color(hex: 0xC62828)
    }

    var selectedRow: Color {
        isDark ? Color(hex: 0x2D2D31) : Color(hex: 0xE6ECFA)
    }

    // MARK: - Diff Highlight Palette

    var diffAddedBg: Color {
        isDark ? Color(hex: 0x1F3327) : Color(hex: 0xE6F6EC)
    }

    var diffAddedText: Color {
        isDark ? Color(hex: 0x6FDD92) : Color(hex: 0x1A7F37)
    }

    var diffRemovedBg: Color {
        isDark ? Color(hex: 0x3A1E21) : Color(hex: 0xFDEBEB)
    }

    var diffRemovedText: Color {
        isDark ? Color(hex: 0xFF8F88) : Color(hex: 0xC62828)
    }

    var diffHunkBg: Color {
        isDark ? Color(hex: 0x1F3A52).opacity(0.65) : Color(hex: 0xE4EDFD)
    }

    var diffHunkText: Color {
        isDark ? Color(hex: 0x8ABCFE) : Color(hex: 0x2563C7)
    }

    // MARK: - Typography Shorthands (OLED Weight Compensation + Scale)

    func font(_ baseSize: CGFloat, weight: Font.Weight = .regular, monospaced: Bool = false, scalable: Bool = true) -> Font {
        typography.font(baseSize, weight: weight, isDark: isDark, monospaced: monospaced, scalable: scalable)
    }

    func uiFont(_ baseSize: CGFloat, weight: UIFont.Weight = .regular, monospaced: Bool = false, scalable: Bool = true) -> UIFont {
        typography.uiFont(baseSize, weight: weight, isDark: isDark, monospaced: monospaced, scalable: scalable)
    }

    func scaled(_ baseSize: CGFloat) -> CGFloat {
        typography.scaled(baseSize)
    }

    func lineSpacing(_ base: CGFloat) -> CGFloat {
        typography.lineSpacing(base)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

struct HermesLogoMark: View {
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(hex: 0x20222A), Color(hex: 0x121318)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )

            HStack(spacing: size * 0.22) {
                Capsule()
                    .fill(Color.white)
                    .frame(width: size * 0.11, height: size * 0.48)
                Capsule()
                    .fill(Color.white)
                    .frame(width: size * 0.11, height: size * 0.48)
            }

            Capsule()
                .fill(Color(hex: 0x679EFE))
                .frame(width: size * 0.56, height: size * 0.10)
                .rotationEffect(.degrees(-16))
        }
        .frame(width: size, height: size)
    }
}

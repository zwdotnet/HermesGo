import SwiftUI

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

struct AppTheme {
    let isDark: Bool

    var background: Color {
        isDark ? Color(hex: 0x111113) : Color(hex: 0xF5F6F8)
    }

    var sidebarBackground: Color {
        isDark ? Color(hex: 0x161618) : Color(hex: 0xECEEF2)
    }

    var surface: Color {
        isDark ? Color(hex: 0x1C1C20) : Color(hex: 0xFFFFFF)
    }

    var surfaceElevated: Color {
        isDark ? Color(hex: 0x242429) : Color(hex: 0xF0F2F6)
    }

    var composerBackground: Color {
        isDark ? Color(hex: 0x1D1D21) : Color(hex: 0xFFFFFF)
    }

    var userBubble: Color {
        isDark ? Color(hex: 0x25262B) : Color(hex: 0xE7EEFF)
    }

    var codeBlockBackground: Color {
        isDark ? Color(hex: 0x18181C) : Color(hex: 0xF1F3F7)
    }

    var inlineCodeBackground: Color {
        isDark ? Color(hex: 0x27282E) : Color(hex: 0xE6E9F0)
    }

    var border: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var divider: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06)
    }

    var textPrimary: Color {
        isDark ? Color(hex: 0xEAEAEF) : Color(hex: 0x141519)
    }

    var textSecondary: Color {
        isDark ? Color(hex: 0x95969E) : Color(hex: 0x5C5F6B)
    }

    var textTertiary: Color {
        isDark ? Color(hex: 0x676870) : Color(hex: 0x8C909E)
    }

    var accent: Color {
        Color(hex: 0x5B8DEF)
    }

    var accentSoft: Color {
        Color(hex: 0x5B8DEF).opacity(isDark ? 0.16 : 0.12)
    }

    var onlineGreen: Color {
        Color(hex: 0x34C759)
    }

    var warningAmber: Color {
        Color(hex: 0xF59E0B)
    }

    var dangerRed: Color {
        Color(hex: 0xEF4444)
    }

    var selectedRow: Color {
        isDark ? Color(hex: 0x27282D) : Color(hex: 0xE2E7F2)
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
                .fill(Color(hex: 0x5B8DEF))
                .frame(width: size * 0.56, height: size * 0.10)
                .rotationEffect(.degrees(-16))
        }
        .frame(width: size, height: size)
    }
}

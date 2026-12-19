import SwiftUI
import UIKit

// MARK: - AI-HUB Calibrated Typography & Font Scale System (Reusable AgentCore Foundation)

/// 4-step font scale system calibrated to AI-HUB (`small` / `standard` / `large` / `xlarge`).
enum FontScaleLevel: String, CaseIterable, Identifiable, Codable {
    case small
    case standard
    case large
    case xlarge

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .small: return "小"
        case .standard: return "标准"
        case .large: return "大"
        case .xlarge: return "特大"
        }
    }

    /// Relative multiplier against mobile base typography (16pt base body -> 13.8 / 15.2 / 16.5 / 17.6 pt).
    var multiplier: CGFloat {
        switch self {
        case .small: return 0.86
        case .standard: return 0.95
        case .large: return 1.03
        case .xlarge: return 1.10
        }
    }

    var stepIndex: Int {
        switch self {
        case .small: return 0
        case .standard: return 1
        case .large: return 2
        case .xlarge: return 3
        }
    }

    static func fromStepIndex(_ index: Int) -> FontScaleLevel {
        switch index {
        case ...0: return .small
        case 1: return .standard
        case 2: return .large
        default: return .xlarge
        }
    }
}

/// User-selectable body font design (code blocks remain monospaced).
enum AppFontStyle: String, CaseIterable, Identifiable, Codable {
    case system
    case rounded
    case serif
    case monospaced

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "系统默认"
        case .rounded: return "圆润体"
        case .serif: return "衬线体"
        case .monospaced: return "等宽体"
        }
    }

    var swiftUIDesign: Font.Design {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .monospaced: return .monospaced
        }
    }

    var uiKitDesign: UIFontDescriptor.SystemDesign {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .monospaced: return .monospaced
        }
    }
}

/// Unified typography settings + OLED dark font-weight step-down (aligned with AI-HUB `DARK_FONT_WEIGHT`).
struct TypographySettings: Equatable, Codable {
    var scaleLevel: FontScaleLevel = .standard
    var fontStyle: AppFontStyle = .system
    /// On OLED dark screens, bright text blooms visually; stepping weight down by one notch keeps strokes razor-sharp.
    var oledDarkWeightStepDown: Bool = true

    static let `default` = TypographySettings()

    func scaled(_ baseSize: CGFloat, min minSize: CGFloat = 10, max maxSize: CGFloat = 30) -> CGFloat {
        let value = (baseSize * scaleLevel.multiplier * 2.0).rounded() / 2.0
        return Swift.min(maxSize, Swift.max(minSize, value))
    }

    func lineSpacing(_ baseSpacing: CGFloat) -> CGFloat {
        (baseSpacing * scaleLevel.multiplier * 2.0).rounded() / 2.0
    }

    /// Maps nominal light-mode font weight to OLED-compensated dark-mode weight (`900->800 ... 400->300`).
    func resolvedWeight(_ weight: Font.Weight, isDark: Bool, size: CGFloat) -> Font.Weight {
        guard isDark && oledDarkWeightStepDown else { return weight }
        switch weight {
        case .black: return .heavy
        case .heavy: return .bold
        case .bold: return .semibold
        case .semibold: return .medium
        case .medium: return .regular
        case .regular:
            // Preserve legibility for tiny chrome (<14pt), step body/heading down to .light on OLED
            return size >= 14.0 ? .light : .regular
        case .light:
            return size >= 15.0 ? .thin : .light
        default:
            return weight
        }
    }

    func resolvedUIWeight(_ weight: UIFont.Weight, isDark: Bool, size: CGFloat) -> UIFont.Weight {
        guard isDark && oledDarkWeightStepDown else { return weight }
        let raw = weight.rawValue
        if raw >= UIFont.Weight.black.rawValue { return .heavy }
        if raw >= UIFont.Weight.heavy.rawValue { return .bold }
        if raw >= UIFont.Weight.bold.rawValue { return .semibold }
        if raw >= UIFont.Weight.semibold.rawValue { return .medium }
        if raw >= UIFont.Weight.medium.rawValue { return .regular }
        if raw >= UIFont.Weight.regular.rawValue { return size >= 14.0 ? .light : .regular }
        return weight
    }

    func font(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        isDark: Bool,
        monospaced: Bool = false,
        scalable: Bool = true
    ) -> Font {
        let pt = scalable ? scaled(baseSize) : baseSize
        let w = resolvedWeight(weight, isDark: isDark, size: pt)
        let design: Font.Design = monospaced ? .monospaced : fontStyle.swiftUIDesign
        return .system(size: pt, weight: w, design: design)
    }

    func uiFont(
        _ baseSize: CGFloat,
        weight: UIFont.Weight = .regular,
        isDark: Bool,
        monospaced: Bool = false,
        scalable: Bool = true
    ) -> UIFont {
        let pt = scalable ? scaled(baseSize) : baseSize
        let w = resolvedUIWeight(weight, isDark: isDark, size: pt)
        let base = UIFont.systemFont(ofSize: pt, weight: w)
        let targetDesign: UIFontDescriptor.SystemDesign = monospaced ? .monospaced : fontStyle.uiKitDesign
        if targetDesign != .default, let desc = base.fontDescriptor.withDesign(targetDesign) {
            return UIFont(descriptor: desc, size: pt)
        }
        return base
    }
}

// MARK: - AI-HUB Spring Physics & Motion Curves (iOS 15 Compatible)

/// Physics-matched spring presets ported from AI-HUB `SpringMotion` (`SPRING` table).
enum MotionCurves {
    /// Page / view transition glide (mass 0.8, stiffness 260, damping 22)
    static let page = Animation.interpolatingSpring(mass: 0.8, stiffness: 260, damping: 22)
    /// Popover & menu panel reveal (mass 0.85, stiffness 300, damping 22)
    static let panel = Animation.interpolatingSpring(mass: 0.85, stiffness: 300, damping: 22)
    /// Sheet / modal presentation (mass 0.9, stiffness 180, damping 20)
    static let sheet = Animation.interpolatingSpring(mass: 0.9, stiffness: 180, damping: 20)
    /// Smooth height expansion / composer growth (mass 0.95, stiffness 170, damping 30)
    static let grow = Animation.interpolatingSpring(mass: 0.95, stiffness: 170, damping: 30)
    /// Tactile control / pill toggle spring (mass 0.7, stiffness 420, damping 17)
    static let control = Animation.interpolatingSpring(mass: 0.7, stiffness: 420, damping: 17)
    /// Ultra-snappy press / micro feedback (mass 0.7, stiffness 700, damping 30)
    static let swift = Animation.interpolatingSpring(mass: 0.7, stiffness: 700, damping: 30)
    /// Critically damped sidebar drawer glide (AI-HUB agentDrawer: 300ms, dampingRatio 1)
    static let drawer = Animation.spring(response: 0.30, dampingFraction: 1.0)
    /// Process / folder open (AI-HUB foldOpen: 240ms, dampingRatio 1)
    static let foldOpen = Animation.spring(response: 0.24, dampingFraction: 1.0)
    /// Process / folder close (AI-HUB foldClose: 210ms, dampingRatio 1)
    static let foldClose = Animation.spring(response: 0.21, dampingFraction: 1.0)
}

// MARK: - Tactile Press-Scale Button Style

struct PressScaleButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95
    var pressedOpacity: Double = 0.88

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(MotionCurves.swift, value: configuration.isPressed)
    }
}

// MARK: - Streaming Tail Soft Fade-In Modifier

/// Subtle arrival softening for newly appended streaming paragraphs (inspired by ENRMTailFadeInAnimator).
struct StreamingSoftAppearModifier: ViewModifier {
    let isStreaming: Bool
    @State private var appeared: Bool = false

    func body(content: Content) -> some View {
        content
            .opacity(isStreaming && !appeared ? 0.55 : 1.0)
            .onAppear {
                guard isStreaming else {
                    appeared = true
                    return
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    appeared = true
                }
            }
    }
}

extension View {
    func streamingSoftAppear(_ isStreaming: Bool) -> some View {
        modifier(StreamingSoftAppearModifier(isStreaming: isStreaming))
    }
}

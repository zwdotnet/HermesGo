import SwiftUI
import UIKit

// MARK: - AI-HUB Calibrated Typography & Font Scale System (Reusable AgentAppCore Foundation)

/// 4-step font scale system calibrated to AI-HUB (`small` / `standard` / `large` / `xlarge`).
public enum FontScaleLevel: String, CaseIterable, Identifiable, Codable {
    case small
    case standard
    case large
    case xlarge

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .small: return "小"
        case .standard: return "标准"
        case .large: return "大"
        case .xlarge: return "特大"
        }
    }

    public var multiplier: CGFloat {
        switch self {
        case .small: return 0.86
        case .standard: return 0.95
        case .large: return 1.03
        case .xlarge: return 1.10
        }
    }

    public var stepIndex: Int {
        switch self {
        case .small: return 0
        case .standard: return 1
        case .large: return 2
        case .xlarge: return 3
        }
    }

    public static func fromStepIndex(_ index: Int) -> FontScaleLevel {
        switch index {
        case ...0: return .small
        case 1: return .standard
        case 2: return .large
        default: return .xlarge
        }
    }
}

/// User-selectable body font design (code blocks remain monospaced).
public enum AppFontStyle: String, CaseIterable, Identifiable, Codable {
    case system
    case rounded
    case serif
    case monospaced

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "系统默认"
        case .rounded: return "圆润体"
        case .serif: return "衬线体"
        case .monospaced: return "等宽体"
        }
    }

    public var swiftUIDesign: Font.Design {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .monospaced: return .monospaced
        }
    }

    public var uiKitDesign: UIFontDescriptor.SystemDesign {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .monospaced: return .monospaced
        }
    }
}

/// Unified typography settings + OLED dark font-weight step-down.
public struct TypographySettings: Equatable, Codable {
    public var scaleLevel: FontScaleLevel
    public var fontStyle: AppFontStyle
    public var oledDarkWeightStepDown: Bool

    public static let `default` = TypographySettings()

    public init(
        scaleLevel: FontScaleLevel = .standard,
        fontStyle: AppFontStyle = .system,
        oledDarkWeightStepDown: Bool = true
    ) {
        self.scaleLevel = scaleLevel
        self.fontStyle = fontStyle
        self.oledDarkWeightStepDown = oledDarkWeightStepDown
    }

    public func scaled(_ baseSize: CGFloat, min minSize: CGFloat = 10, max maxSize: CGFloat = 30) -> CGFloat {
        let value = (baseSize * scaleLevel.multiplier * 2.0).rounded() / 2.0
        return Swift.min(maxSize, Swift.max(minSize, value))
    }

    public func lineSpacing(_ baseSpacing: CGFloat) -> CGFloat {
        (baseSpacing * scaleLevel.multiplier * 2.0).rounded() / 2.0
    }

    public func resolvedWeight(_ weight: Font.Weight, isDark: Bool, size: CGFloat) -> Font.Weight {
        guard isDark && oledDarkWeightStepDown else { return weight }
        switch weight {
        case .black: return .heavy
        case .heavy: return .bold
        case .bold: return .semibold
        case .semibold: return .medium
        case .medium: return .regular
        case .regular:
            return size >= 14.0 ? .light : .regular
        case .light:
            return size >= 15.0 ? .thin : .light
        default:
            return weight
        }
    }

    public func resolvedUIWeight(_ weight: UIFont.Weight, isDark: Bool, size: CGFloat) -> UIFont.Weight {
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

    public func font(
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

    public func uiFont(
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

// MARK: - Spring Physics & Motion Curves (iOS 15 Compatible)

public enum MotionCurves {
    public static let page = Animation.interpolatingSpring(mass: 0.8, stiffness: 260, damping: 22)
    public static let panel = Animation.interpolatingSpring(mass: 0.85, stiffness: 300, damping: 22)
    public static let sheet = Animation.interpolatingSpring(mass: 0.9, stiffness: 180, damping: 20)
    public static let grow = Animation.interpolatingSpring(mass: 0.95, stiffness: 170, damping: 30)
    public static let control = Animation.interpolatingSpring(mass: 0.7, stiffness: 420, damping: 17)
    public static let swift = Animation.interpolatingSpring(mass: 0.7, stiffness: 700, damping: 30)
    public static let drawer = Animation.spring(response: 0.30, dampingFraction: 1.0)
    public static let foldOpen = Animation.spring(response: 0.24, dampingFraction: 1.0)
    public static let foldClose = Animation.spring(response: 0.21, dampingFraction: 1.0)
}

// MARK: - Tactile Press-Scale Button Style

public struct PressScaleButtonStyle: ButtonStyle {
    public var pressedScale: CGFloat
    public var pressedOpacity: Double

    public init(pressedScale: CGFloat = 0.95, pressedOpacity: Double = 0.88) {
        self.pressedScale = pressedScale
        self.pressedOpacity = pressedOpacity
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(MotionCurves.swift, value: configuration.isPressed)
    }
}

// MARK: - Streaming Tail Soft Fade-In Modifier

public struct StreamingSoftAppearModifier: ViewModifier {
    public let isStreaming: Bool
    @State private var appeared: Bool = false

    public init(isStreaming: Bool) {
        self.isStreaming = isStreaming
    }

    public func body(content: Content) -> some View {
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

public extension View {
    func streamingSoftAppear(_ isStreaming: Bool) -> some View {
        modifier(StreamingSoftAppearModifier(isStreaming: isStreaming))
    }
}

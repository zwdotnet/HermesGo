import SwiftUI
import UIKit

/// Native iOS 15 GPU-accelerated circular theme transition (ported from AI-HUB `DSHThemeReveal`).
/// Snapshots the outgoing theme on the key `UIWindow`, applies the new theme underneath, and punches
/// an expanding circular aperture outward from the tap origin at native 120Hz via `CAShapeLayer`.
@MainActor
final class ThemeRevealAnimator {
    static let shared = ThemeRevealAnimator()

    private static let revealDuration: CFTimeInterval = 0.42      // AI-HUB THEME_REVEAL_DURATION_MS = 420
    private static let watchdogDelay: TimeInterval = 1.22         // AI-HUB THEME_REVEAL_WATCHDOG_MS = 1220

    private var activeSnapshotView: UIView?
    private var watchdogWork: DispatchWorkItem?
    private var isAnimating: Bool = false

    private init() {}

    func reveal(from screenPoint: CGPoint?, applyTheme: @escaping () -> Void) {
        if UIAccessibility.isReduceMotionEnabled
            || ProcessInfo.processInfo.arguments.contains("--uitest-demo")
            || isAnimating {
            applyTheme()
            return
        }

        guard let window = Self.keyWindow(),
              window.bounds.width > 1,
              window.bounds.height > 1,
              let snapshot = window.snapshotView(afterScreenUpdates: false) else {
            applyTheme()
            return
        }

        cancelActiveReveal()
        isAnimating = true

        let bounds = window.bounds
        let origin = clampedOrigin(screenPoint, in: bounds)
        let maxRadius = farthestCornerDistance(from: origin, in: bounds) + 24

        snapshot.frame = bounds
        snapshot.isUserInteractionEnabled = false
        window.addSubview(snapshot)
        activeSnapshotView = snapshot

        // Apply new SwiftUI theme immediately underneath the frozen old-theme snapshot.
        applyTheme()

        // Start expanding circular aperture on the next main runloop tick so SwiftUI commits the new color scheme first.
        DispatchQueue.main.async { [weak self, weak snapshot] in
            guard let self = self, let snapshot = snapshot, snapshot.superview != nil else { return }

            let startPath = self.aperturePath(bounds: bounds, center: origin, radius: 1.0)
            let endPath = self.aperturePath(bounds: bounds, center: origin, radius: maxRadius)

            let maskLayer = CAShapeLayer()
            maskLayer.fillRule = .evenOdd
            maskLayer.path = endPath
            snapshot.layer.mask = maskLayer

            let anim = CABasicAnimation(keyPath: "path")
            anim.fromValue = startPath
            anim.toValue = endPath
            anim.duration = Self.revealDuration
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            anim.isRemovedOnCompletion = false
            anim.fillMode = .forwards

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    self?.finishActiveReveal()
                }
            }
            maskLayer.add(anim, forKey: "themeRevealAperture")
            CATransaction.commit()

            let watchdog = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    self?.finishActiveReveal()
                }
            }
            self.watchdogWork = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.watchdogDelay, execute: watchdog)
        }
    }

    func cancelActiveReveal() {
        watchdogWork?.cancel()
        watchdogWork = nil
        activeSnapshotView?.layer.mask?.removeAllAnimations()
        activeSnapshotView?.removeFromSuperview()
        activeSnapshotView = nil
        isAnimating = false
    }

    private func finishActiveReveal() {
        cancelActiveReveal()
    }

    private func aperturePath(bounds: CGRect, center: CGPoint, radius: CGFloat) -> CGPath {
        let combined = UIBezierPath(rect: bounds)
        let circleRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        combined.append(UIBezierPath(ovalIn: circleRect))
        return combined.cgPath
    }

    private func clampedOrigin(_ point: CGPoint?, in bounds: CGRect) -> CGPoint {
        guard let p = point, p.x.isFinite, p.y.isFinite else {
            return CGPoint(x: bounds.midX, y: bounds.midY)
        }
        return CGPoint(
            x: min(max(p.x, 0), bounds.width),
            y: min(max(p.y, 0), bounds.height)
        )
    }

    private func farthestCornerDistance(from origin: CGPoint, in bounds: CGRect) -> CGFloat {
        let corners = [
            CGPoint(x: bounds.minX, y: bounds.minY),
            CGPoint(x: bounds.maxX, y: bounds.minY),
            CGPoint(x: bounds.minX, y: bounds.maxY),
            CGPoint(x: bounds.maxX, y: bounds.maxY)
        ]
        return corners.map { hypot($0.x - origin.x, $0.y - origin.y) }.max() ?? hypot(bounds.width, bounds.height)
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.windows.first
    }
}

/// Captures a view's global center coordinate on screen so buttons can trigger `ThemeRevealAnimator` from their exact location.
struct GlobalCenterCaptureModifier: ViewModifier {
    @Binding var center: CGPoint

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        let f = geo.frame(in: .global)
                        center = CGPoint(x: f.midX, y: f.midY)
                    }
                    .onChange(of: geo.frame(in: .global)) { f in
                        center = CGPoint(x: f.midX, y: f.midY)
                    }
            }
        )
    }
}

extension View {
    func captureGlobalCenter(_ center: Binding<CGPoint>) -> some View {
        modifier(GlobalCenterCaptureModifier(center: center))
    }
}

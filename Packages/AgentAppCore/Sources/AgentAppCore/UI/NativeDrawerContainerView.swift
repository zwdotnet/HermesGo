import SwiftUI
import UIKit

/// Isolated observable drag state for the root drawer so live 120Hz pan updates NEVER trigger
/// re-evaluation of sidebar or chat views.
@MainActor
public final class DrawerDragController: ObservableObject {
    @Published public var dragTranslation: CGFloat = 0
    @Published public var isDragging: Bool = false

    public init() {}
}

/// Zero-nesting UIKit `UIPanGestureRecognizer` installer attached directly to the host `UIWindow`.
/// Avoids wrapping SwiftUI views in nested `UIHostingController`s or applying `CGAffineTransform` to them
/// (which causes iOS 15 hit-test coordinate drift and double-hosting session-switch lag), while still providing
/// full-screen rightward swipe to open, leftward swipe to close, horizontal scroll-view arbitration, and
/// guaranteed recovery on `.cancelled`/`.failed` so the drawer can never get stuck halfway.
public struct WindowDrawerPanInstaller: UIViewRepresentable {
    public var isOpen: Bool
    public var isEnabled: Bool
    public var drawerWidth: CGFloat
    public var onPanBegan: () -> Void
    public var onPanChanged: (CGFloat) -> Void
    public var onPanEnded: (_ targetOpen: Bool) -> Void

    public init(
        isOpen: Bool,
        isEnabled: Bool,
        drawerWidth: CGFloat,
        onPanBegan: @escaping () -> Void,
        onPanChanged: @escaping (CGFloat) -> Void,
        onPanEnded: @escaping (_ targetOpen: Bool) -> Void
    ) {
        self.isOpen = isOpen
        self.isEnabled = isEnabled
        self.drawerWidth = drawerWidth
        self.onPanBegan = onPanBegan
        self.onPanChanged = onPanChanged
        self.onPanEnded = onPanEnded
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> PanHostAnchorView {
        let v = PanHostAnchorView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onWindowChanged = { [weak coord = context.coordinator] window in
            coord?.attach(to: window)
        }
        return v
    }

    public func updateUIView(_ uiView: PanHostAnchorView, context: Context) {
        context.coordinator.parent = self
        if let win = uiView.window {
            context.coordinator.attach(to: win)
        }
    }

    public static func dismantleUIView(_ uiView: PanHostAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    public final class PanHostAnchorView: UIView {
        var onWindowChanged: ((UIWindow?) -> Void)?

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged?(window)
        }
    }

    public final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: WindowDrawerPanInstaller
        private weak var attachedWindow: UIWindow?
        private lazy var panGesture: UIPanGestureRecognizer = {
            let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            g.maximumNumberOfTouches = 1
            g.cancelsTouchesInView = true
            g.delegate = self
            return g
        }()

        init(parent: WindowDrawerPanInstaller) {
            self.parent = parent
        }

        deinit {
            detach()
        }

        func attach(to window: UIWindow?) {
            if attachedWindow === window { return }
            detach()
            guard let window = window else { return }
            window.addGestureRecognizer(panGesture)
            attachedWindow = window
        }

        func detach() {
            if let win = attachedWindow {
                win.removeGestureRecognizer(panGesture)
            }
            attachedWindow = nil
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let win = attachedWindow else { return }
            let dw = max(1, parent.drawerWidth)
            let tx = pan.translation(in: win).x
            let vx = pan.velocity(in: win).x

            switch pan.state {
            case .began:
                if !parent.isOpen {
                    win.endEditing(true)
                }
                parent.onPanBegan()

            case .changed:
                let clampedTx: CGFloat
                if !parent.isOpen {
                    clampedTx = min(dw, max(0, tx))
                } else {
                    clampedTx = max(-dw, min(0, tx))
                }
                parent.onPanChanged(clampedTx)

            case .ended:
                let targetOpen: Bool
                if !parent.isOpen {
                    targetOpen = (tx > dw * 0.28) || (vx > 360)
                } else {
                    targetOpen = !((-tx > dw * 0.26) || (vx < -360))
                }
                parent.onPanEnded(targetOpen)

            case .cancelled, .failed:
                let currentOffset = (parent.isOpen ? dw : 0) + tx
                parent.onPanEnded(currentOffset > dw * 0.5)

            default:
                break
            }
        }

        public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === panGesture,
                  let win = attachedWindow,
                  parent.isEnabled,
                  parent.drawerWidth > 1 else {
                return false
            }

            if win.rootViewController?.presentedViewController != nil {
                return false
            }

            let v = panGesture.velocity(in: win)
            let t = panGesture.translation(in: win)
            let dx = abs(v.x) > 1 ? v.x : t.x
            let dy = abs(v.x) > 1 ? v.y : t.y
            guard abs(dx) > abs(dy) * 1.25, (abs(v.x) > 12 || abs(t.x) > 6) else {
                return false
            }

            if parent.isOpen {
                return dx < 0
            } else {
                guard dx > 0 else { return false }
                let loc = panGesture.location(in: win)
                if let hit = win.hitTest(loc, with: nil), shouldYieldToSubview(hit, in: win) {
                    return false
                }
                return true
            }
        }

        public func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === panGesture,
                  parent.isEnabled,
                  let win = attachedWindow,
                  win.rootViewController?.presentedViewController == nil else {
                return false
            }
            if let sv = otherGestureRecognizer.view as? UIScrollView,
               otherGestureRecognizer === sv.panGestureRecognizer {
                let canScrollHorizontally = sv.contentSize.width > sv.bounds.width + 2
                if !canScrollHorizontally {
                    return true
                }
                if !parent.isOpen {
                    let minX = -sv.adjustedContentInset.left
                    return sv.contentOffset.x <= minX + 2
                }
            }
            return false
        }

        private func shouldYieldToSubview(_ startView: UIView, in window: UIWindow) -> Bool {
            var cur: UIView? = startView
            while let v = cur, v !== window {
                if v is UISlider || v is UISwitch {
                    return true
                }
                if let tv = v as? UITextView, tv.selectedRange.length > 0 {
                    return true
                }
                if let sv = v as? UIScrollView {
                    let canScrollHorizontally = sv.contentSize.width > sv.bounds.width + 2
                    if canScrollHorizontally {
                        let minX = -sv.adjustedContentInset.left
                        if sv.contentOffset.x > minX + 2 {
                            return true
                        }
                    }
                }
                cur = v.superview
            }
            return false
        }
    }
}

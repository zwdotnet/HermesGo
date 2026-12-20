import SwiftUI
import UIKit

/// Pure native UIKit full-screen swipeable drawer container (aligned with AI-HUB `agentDrawer` 300ms critically-damped feel).
/// Replaces SwiftUI's `DragGesture` (which gets cancelled mid-flight by `UIScrollView` and stuck halfway)
/// with a native `UIPanGestureRecognizer` that supports full-screen rightward swipe to open, leftward swipe to close,
/// intelligent conflict resolution with horizontal code/table scroll views, and guaranteed completion on cancel/fail.
struct NativeDrawerContainerView<Sidebar: View, Main: View>: UIViewControllerRepresentable {
    @Binding var isOpen: Bool
    var swipeEnabled: Bool
    var sidebarBackgroundColor: UIColor
    var onWillBeginOpening: () -> Void
    @ViewBuilder var sidebar: () -> Sidebar
    @ViewBuilder var main: () -> Main

    func makeUIViewController(context: Context) -> NativeDrawerViewController<Sidebar, Main> {
        NativeDrawerViewController(
            isOpen: isOpen,
            swipeEnabled: swipeEnabled,
            sidebarBackgroundColor: sidebarBackgroundColor,
            sidebarView: sidebar(),
            mainView: main(),
            onOpenChanged: { newOpen in
                DispatchQueue.main.async {
                    if self.isOpen != newOpen {
                        self.isOpen = newOpen
                    }
                }
            },
            onWillBeginOpening: onWillBeginOpening
        )
    }

    func updateUIViewController(_ uiViewController: NativeDrawerViewController<Sidebar, Main>, context: Context) {
        uiViewController.onOpenChanged = { newOpen in
            DispatchQueue.main.async {
                if self.isOpen != newOpen {
                    self.isOpen = newOpen
                }
            }
        }
        uiViewController.onWillBeginOpening = onWillBeginOpening
        uiViewController.update(
            isOpen: isOpen,
            swipeEnabled: swipeEnabled,
            sidebarBackgroundColor: sidebarBackgroundColor,
            sidebarView: sidebar(),
            mainView: main()
        )
    }
}

final class NativeDrawerViewController<Sidebar: View, Main: View>: UIViewController, UIGestureRecognizerDelegate {
    private let sidebarHost: UIHostingController<Sidebar>
    private let mainHost: UIHostingController<Main>
    private let sidebarContainer = UIView()
    private let mainContainer = UIView()
    private let dimView = UIView()

    private var isOpen: Bool
    private var swipeEnabled: Bool
    private var currentOffset: CGFloat = 0
    private var panStartOffset: CGFloat = 0
    private var isPanning: Bool = false
    private var animator: UIViewPropertyAnimator?
    private var lastBoundsSize: CGSize = .zero

    private lazy var panGesture: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        g.maximumNumberOfTouches = 1
        g.cancelsTouchesInView = true
        g.delegate = self
        return g
    }()

    private lazy var dimTapGesture: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(handleDimTap))
        return g
    }()

    var onOpenChanged: ((Bool) -> Void)?
    var onWillBeginOpening: (() -> Void)?

    private var drawerWidth: CGFloat {
        let w = view.bounds.width
        guard w > 1 else { return 300 }
        return min(w * 0.82, 336)
    }

    init(
        isOpen: Bool,
        swipeEnabled: Bool,
        sidebarBackgroundColor: UIColor,
        sidebarView: Sidebar,
        mainView: Main,
        onOpenChanged: @escaping (Bool) -> Void,
        onWillBeginOpening: @escaping () -> Void
    ) {
        self.isOpen = isOpen
        self.swipeEnabled = swipeEnabled
        self.sidebarHost = UIHostingController(rootView: sidebarView)
        self.mainHost = UIHostingController(rootView: mainView)
        self.onOpenChanged = onOpenChanged
        self.onWillBeginOpening = onWillBeginOpening
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = sidebarBackgroundColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        sidebarContainer.clipsToBounds = true
        view.addSubview(sidebarContainer)

        addChild(sidebarHost)
        sidebarHost.view.backgroundColor = .clear
        sidebarHost.view.frame = sidebarContainer.bounds
        sidebarHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sidebarContainer.addSubview(sidebarHost.view)
        sidebarHost.didMove(toParent: self)

        mainContainer.layer.shadowColor = UIColor.black.cgColor
        mainContainer.layer.shadowRadius = 18
        mainContainer.layer.shadowOffset = CGSize(width: -4, height: 0)
        mainContainer.layer.shadowOpacity = 0
        view.addSubview(mainContainer)

        addChild(mainHost)
        mainHost.view.backgroundColor = .clear
        mainHost.view.frame = mainContainer.bounds
        mainHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mainContainer.addSubview(mainHost.view)
        mainHost.didMove(toParent: self)

        dimView.backgroundColor = UIColor.black
        dimView.alpha = 0
        dimView.isUserInteractionEnabled = false
        dimView.addGestureRecognizer(dimTapGesture)
        mainContainer.addSubview(dimView)

        view.addGestureRecognizer(panGesture)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 1, size.height > 1 else { return }

        let sizeChanged = abs(size.width - lastBoundsSize.width) > 0.5 || abs(size.height - lastBoundsSize.height) > 0.5
        if sizeChanged {
            lastBoundsSize = size
            let dw = drawerWidth
            // Reset transforms before assigning frames so AutoLayout/bounds never skew
            sidebarContainer.transform = .identity
            mainContainer.transform = .identity
            sidebarContainer.frame = CGRect(x: 0, y: 0, width: dw, height: size.height)
            mainContainer.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            dimView.frame = mainContainer.bounds
            mainContainer.layer.shadowPath = UIBezierPath(rect: mainContainer.bounds).cgPath

            let targetOffset: CGFloat = isOpen ? dw : 0
            applyVisualOffset(targetOffset)
            updateInteractionAccessibility(open: isOpen)
        }
    }

    func update(
        isOpen newOpen: Bool,
        swipeEnabled: Bool,
        sidebarBackgroundColor: UIColor,
        sidebarView: Sidebar,
        mainView: Main
    ) {
        self.swipeEnabled = swipeEnabled
        view.backgroundColor = sidebarBackgroundColor
        sidebarHost.rootView = sidebarView
        mainHost.rootView = mainView

        if !isPanning && newOpen != self.isOpen {
            animate(toOpen: newOpen, initialVelocityX: 0, notifyBinding: false, haptic: false)
        }
    }

    // MARK: - Visual Offset & Animation

    private func applyVisualOffset(_ offset: CGFloat) {
        let dw = max(1, drawerWidth)
        let clamped = min(dw, max(0, offset))
        currentOffset = clamped
        let progress = clamped / dw

        mainContainer.transform = CGAffineTransform(translationX: clamped, y: 0)
        sidebarContainer.transform = CGAffineTransform(translationX: -dw * 0.22 * (1.0 - progress), y: 0)
        sidebarContainer.alpha = 0.40 + 0.60 * progress
        dimView.alpha = 0.45 * progress
        mainContainer.layer.shadowOpacity = progress > 0.005 ? Float(0.35 * progress) : 0
    }

    private func updateInteractionAccessibility(open: Bool) {
        sidebarContainer.isUserInteractionEnabled = open
        sidebarContainer.accessibilityElementsHidden = !open
        dimView.isUserInteractionEnabled = open
        mainHost.view.accessibilityElementsHidden = open
    }

    private func animate(toOpen targetOpen: Bool, initialVelocityX: CGFloat, notifyBinding: Bool, haptic: Bool) {
        animator?.stopAnimation(true)
        animator = nil

        let stateChanged = (targetOpen != isOpen)
        isOpen = targetOpen
        if targetOpen && stateChanged {
            onWillBeginOpening?()
        }
        if haptic && stateChanged {
            Task { @MainActor in Haptic.light() }
        }
        updateInteractionAccessibility(open: targetOpen)

        let targetOffset: CGFloat = targetOpen ? drawerWidth : 0
        let remaining = abs(targetOffset - currentOffset)
        guard remaining > 0.5 else {
            applyVisualOffset(targetOffset)
            if notifyBinding { onOpenChanged?(targetOpen) }
            return
        }

        // Convert UIKit pt/s velocity into normalized spring initial velocity vector (clamped for stability)
        let normV = min(3.5, max(-3.5, abs(initialVelocityX) / max(120, remaining)))
        let timing = UISpringTimingParameters(
            dampingRatio: 1.0,
            initialVelocity: CGVector(dx: normV, dy: 0)
        )
        let propAnim = UIViewPropertyAnimator(duration: 0.30, timingParameters: timing)
        propAnim.addAnimations { [weak self] in
            self?.applyVisualOffset(targetOffset)
        }
        propAnim.addCompletion { [weak self] _ in
            guard let self = self else { return }
            self.animator = nil
            self.applyVisualOffset(self.isOpen ? self.drawerWidth : 0)
            self.updateInteractionAccessibility(open: self.isOpen)
        }
        animator = propAnim
        propAnim.startAnimation()

        if notifyBinding {
            onOpenChanged?(targetOpen)
        }
    }

    // MARK: - Gestures

    @objc private func handleDimTap() {
        guard isOpen else { return }
        animate(toOpen: false, initialVelocityX: 0, notifyBinding: true, haptic: true)
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let dw = drawerWidth
        guard dw > 1 else { return }

        switch pan.state {
        case .began:
            isPanning = true
            if let running = animator {
                // Capture live presentation position if user grabs mid-animation
                if let presX = mainContainer.layer.presentation()?.affineTransform().tx {
                    currentOffset = min(dw, max(0, presX))
                }
                running.stopAnimation(true)
                animator = nil
                applyVisualOffset(currentOffset)
            }
            panStartOffset = currentOffset
            if !isOpen {
                view.endEditing(true)
                onWillBeginOpening?()
            }

        case .changed:
            let dx = pan.translation(in: view).x
            applyVisualOffset(panStartOffset + dx)

        case .ended:
            isPanning = false
            let vx = pan.velocity(in: view).x
            let targetOpen: Bool
            if !isOpen {
                targetOpen = (currentOffset > dw * 0.28) || (vx > 360)
            } else {
                targetOpen = !((currentOffset < dw * 0.72) || (vx < -360))
            }
            animate(toOpen: targetOpen, initialVelocityX: vx, notifyBinding: true, haptic: true)

        case .cancelled, .failed:
            // Guaranteed recovery on ANY gesture interruption — drawer can NEVER stick halfway
            isPanning = false
            let targetOpen = currentOffset > dw * 0.5
            animate(toOpen: targetOpen, initialVelocityX: 0, notifyBinding: true, haptic: false)

        default:
            break
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGesture else { return true }
        guard swipeEnabled, drawerWidth > 1 else { return false }

        let v = panGesture.velocity(in: view)
        // Strict horizontal intent check so vertical chat scrolling is never hijacked
        guard abs(v.x) > abs(v.y) * 1.25, abs(v.x) > 16 else {
            return false
        }

        if isOpen {
            // Swipe left anywhere to close drawer
            return v.x < 0
        } else {
            // Full-screen swipe right to open drawer
            guard v.x > 0 else { return false }

            let location = panGesture.location(in: view)
            if let hit = view.hitTest(location, with: nil) {
                if shouldYieldToInteractiveSubview(hit) {
                    return false
                }
            }
            return true
        }
    }

    /// Yields rightward swipe to sliders, switches, active text-selection handles, and horizontally scrolled code/tables
    /// (unless the horizontal scroll view is already at its left edge, in which case swiping right opens the drawer).
    private func shouldYieldToInteractiveSubview(_ startView: UIView) -> Bool {
        var cur: UIView? = startView
        while let v = cur, v !== view {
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

import SwiftUI
import UIKit

/// Imperative scroll handle backed by a real UIKit `UIScrollView`.
/// Holds zero `@Published` fields so attaching it as a `@StateObject` never causes SwiftUI redraws.
@MainActor
final class ChatScrollHandle: ObservableObject {
    fileprivate var onScrollToBottom: ((Bool) -> Void)?
    fileprivate var onPreserveAnchorOnNextResize: (() -> Void)?

    func scrollToBottom(animated: Bool) {
        onScrollToBottom?(animated)
    }

    /// Instructs the next content-height change to shift `contentOffset.y` by the exact height delta,
    /// keeping the tapped summary bar (or current reading line when loading older messages) anchored in place.
    func preserveAnchorOnNextResize() {
        onPreserveAnchorOnNextResize?()
    }
}

private final class ChatUIScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

private final class ChatContentHostingController<Content: View>: UIHostingController<Content> {
    var onDidLayout: (() -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onDidLayout?()
    }
}

/// Native UIKit-backed vertical chat container for iOS 15.0+.
/// Guarantees strict horizontal margins via Auto Layout, deterministic one-tap scroll-to-bottom,
/// bottom-pinning across keyboard/composer height changes, and sub-pixel anchor preservation
/// when expanding process groups upward or prepending older history.
struct NativeChatListView<Content: View>: UIViewControllerRepresentable {
    let sessionKey: String
    let scrollRequestId: Int
    let scrollRequestAnimated: Bool
    let scrollRequestOnlyIfPinned: Bool
    let backgroundColor: UIColor
    let horizontalInset: CGFloat
    let handle: ChatScrollHandle
    let onPinnedChanged: (Bool) -> Void
    let onReadingScrollChanged: (Bool) -> Void
    let onContentWidthChanged: (CGFloat) -> Void
    let onBackgroundTap: () -> Void
    var onNearTop: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    func makeUIViewController(context: Context) -> ChatScrollViewController<Content> {
        let vc = ChatScrollViewController(
            rootView: content(),
            horizontalInset: horizontalInset,
            backgroundColor: backgroundColor
        )
        vc.onPinnedChanged = onPinnedChanged
        vc.onReadingScrollChanged = onReadingScrollChanged
        vc.onContentWidthChanged = onContentWidthChanged
        vc.onBackgroundTap = onBackgroundTap
        vc.onNearTop = onNearTop
        vc.attach(to: handle)
        return vc
    }

    func updateUIViewController(_ uiViewController: ChatScrollViewController<Content>, context: Context) {
        uiViewController.onPinnedChanged = onPinnedChanged
        uiViewController.onReadingScrollChanged = onReadingScrollChanged
        uiViewController.onContentWidthChanged = onContentWidthChanged
        uiViewController.onBackgroundTap = onBackgroundTap
        uiViewController.onNearTop = onNearTop
        uiViewController.attach(to: handle)
        uiViewController.update(
            rootView: content(),
            backgroundColor: backgroundColor,
            sessionKey: sessionKey,
            scrollRequestId: scrollRequestId,
            scrollRequestAnimated: scrollRequestAnimated,
            scrollRequestOnlyIfPinned: scrollRequestOnlyIfPinned
        )
    }
}

@MainActor
final class ChatScrollViewController<Content: View>: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private enum ResizeScrollBehavior {
        case clamp
        case bottomInstant
        case bottomAnimated
        case preserveBottom
    }

    private let scrollView = ChatUIScrollView()
    private let hostVC: ChatContentHostingController<Content>
    private let horizontalInset: CGFloat
    private let pinThreshold: CGFloat = 44
    private let scrollFreezeReleaseDelay: TimeInterval = 0.30 // Aligned with AI-HUB SCROLL_FREEZE_RELEASE_MS

    private var hostWidthConstraint: NSLayoutConstraint!
    private var hostHeightConstraint: NSLayoutConstraint!

    private var currentSessionKey: String = ""
    private var lastScrollRequestId: Int = -1
    private var isPinnedToBottom: Bool = true
    private var lastReportedPinned: Bool = true
    private var isReadingScrollActive: Bool = false
    private var readingScrollReleaseWork: DispatchWorkItem?
    private var isUserInteracting: Bool = false
    private var isApplyingOffset: Bool = false
    private var isProgrammaticAnimating: Bool = false
    private var isRecalculatingHeight: Bool = false
    private var hasPerformedInitialScroll: Bool = false
    private var preserveAnchorOnNextResize: Bool = false
    private var lastBoundsSize: CGSize = .zero
    private var lastContentHeight: CGFloat = 0
    private var lastReportedContentWidth: CGFloat = 0
    private var hasNotifiedNearTopForCurrentApproach: Bool = false
    private let nearTopTriggerDistance: CGFloat = 140
    private let initialBackgroundColor: UIColor

    var onPinnedChanged: ((Bool) -> Void)?
    var onReadingScrollChanged: ((Bool) -> Void)?
    var onContentWidthChanged: ((CGFloat) -> Void)?
    var onBackgroundTap: (() -> Void)?
    var onNearTop: (() -> Void)?

    init(rootView: Content, horizontalInset: CGFloat, backgroundColor: UIColor) {
        self.hostVC = ChatContentHostingController(rootView: rootView)
        self.horizontalInset = horizontalInset
        self.initialBackgroundColor = backgroundColor
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(to handle: ChatScrollHandle) {
        handle.onScrollToBottom = { [weak self] animated in
            self?.scrollToBottom(animated: animated)
        }
        handle.onPreserveAnchorOnNextResize = { [weak self] in
            self?.preserveAnchorOnNextResize = true
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = initialBackgroundColor
        scrollView.backgroundColor = initialBackgroundColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.delaysContentTouches = false
        scrollView.canCancelContentTouches = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 18, right: 0)
        view.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        addChild(hostVC)
        let hostView = hostVC.view!
        hostView.translatesAutoresizingMaskIntoConstraints = false
        hostView.backgroundColor = .clear
        scrollView.addSubview(hostView)
        hostVC.didMove(toParent: self)

        let initialWidth = max(1, UIScreen.main.bounds.width - horizontalInset * 2)
        hostWidthConstraint = hostView.widthAnchor.constraint(equalToConstant: initialWidth)
        hostHeightConstraint = hostView.heightAnchor.constraint(equalToConstant: 1)

        // Pin leading + exact width to frameLayoutGuide and lock contentLayoutGuide.width == frameLayoutGuide.width.
        // This guarantees a constant left/right inset and makes horizontal drift mathematically impossible.
        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: horizontalInset),
            hostView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            hostView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            hostWidthConstraint,
            hostHeightConstraint,
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        ])

        hostVC.onDidLayout = { [weak self] in
            self?.handleHostedContentLayout()
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)

        // Belt-and-suspenders: if SwiftUI commits keyboard shrink across frames while pinned, finish at exact bottom.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardDidShow),
            name: UIResponder.keyboardDidShowNotification,
            object: nil
        )
    }

    @objc private func handleKeyboardDidShow() {
        guard isPinnedToBottom, !isUserInteracting else { return }
        scrollView.layoutIfNeeded()
        if distanceFromBottom > 1 {
            applyOffsetY(maxOffsetY, animated: false)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = scrollView.bounds.size
        guard bounds.width > 1, bounds.height > 1 else { return }

        let widthChanged = abs(bounds.width - lastBoundsSize.width) > 0.5
        let heightChanged = abs(bounds.height - lastBoundsSize.height) > 0.5
        lastBoundsSize = bounds

        let contentWidth = max(1, bounds.width - horizontalInset * 2)
        if widthChanged || abs(hostWidthConstraint.constant - contentWidth) > 0.5 {
            hostWidthConstraint.constant = contentWidth
            reportContentWidthIfNeeded(contentWidth)
        }

        if widthChanged || !hasPerformedInitialScroll {
            recalculateHeight(behavior: isPinnedToBottom ? .bottomInstant : .clamp)
            if !hasPerformedInitialScroll && lastContentHeight > 1 {
                hasPerformedInitialScroll = true
                if isPinnedToBottom {
                    applyOffsetY(maxOffsetY, animated: false)
                }
            }
        } else if heightChanged {
            scrollView.layoutIfNeeded()
            if isPinnedToBottom {
                applyOffsetY(maxOffsetY, animated: false)
            } else {
                let clamped = clampOffsetY(scrollView.contentOffset.y)
                if abs(clamped - scrollView.contentOffset.y) > 0.5 {
                    applyOffsetY(clamped, animated: false)
                }
            }
            if maxOffsetY <= minOffsetY + 1 || (!isPinnedToBottom && distanceFromBottom <= pinThreshold) {
                setPinnedToBottom(true)
            }
        }
    }

    func update(
        rootView: Content,
        backgroundColor: UIColor,
        sessionKey: String,
        scrollRequestId: Int,
        scrollRequestAnimated: Bool,
        scrollRequestOnlyIfPinned: Bool
    ) {
        view.backgroundColor = backgroundColor
        scrollView.backgroundColor = backgroundColor

        let previousSession = currentSessionKey
        let sessionChanged = (sessionKey != previousSession)
        let hasNewScrollRequest = (lastScrollRequestId != -1 && scrollRequestId != lastScrollRequestId)
        currentSessionKey = sessionKey
        lastScrollRequestId = scrollRequestId

        hostVC.rootView = rootView

        if sessionChanged {
            preserveAnchorOnNextResize = false
            isUserInteracting = false
            hasNotifiedNearTopForCurrentApproach = false
            setReadingScrollActive(false)
            // Cancel any leftover momentum from the previous session without blinking on new_session -> created id
            let isFirstMessagePromotion = (previousSession == "new_session" && !previousSession.isEmpty)
            isApplyingOffset = true
            let stopY = isFirstMessagePromotion ? scrollView.contentOffset.y : minOffsetY
            scrollView.setContentOffset(CGPoint(x: 0, y: stopY), animated: false)
            isApplyingOffset = false
            setPinnedToBottom(true)
            recalculateHeight(behavior: .bottomInstant)
            return
        }

        if hasNewScrollRequest {
            if !scrollRequestOnlyIfPinned || (isPinnedToBottom && !isUserInteracting) {
                scrollToBottom(animated: scrollRequestAnimated)
                return
            }
        }

        if preserveAnchorOnNextResize {
            let before = lastContentHeight
            recalculateHeight(behavior: .preserveBottom)
            if abs(lastContentHeight - before) > 0.5 {
                preserveAnchorOnNextResize = false
            }
            return
        }

        recalculateHeight(behavior: isPinnedToBottom ? .bottomInstant : .clamp)
    }

    func scrollToBottom(animated: Bool) {
        preserveAnchorOnNextResize = false
        isUserInteracting = false
        setReadingScrollActive(false)
        // Stop any active upward deceleration before jumping so UIKit never ignores the request.
        isApplyingOffset = true
        scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentOffset.y), animated: false)
        isApplyingOffset = false

        setPinnedToBottom(true)
        recalculateHeight(behavior: animated ? .bottomAnimated : .bottomInstant)
    }

    private func handleHostedContentLayout() {
        guard !isRecalculatingHeight, scrollView.bounds.width > 1 else { return }
        let width = hostWidthConstraint.constant
        guard width > 1 else { return }
        let fitting = max(1, ceil(hostVC.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        guard abs(fitting - lastContentHeight) > 0.5 else { return }

        if preserveAnchorOnNextResize {
            preserveAnchorOnNextResize = false
            recalculateHeight(behavior: .preserveBottom)
        } else {
            recalculateHeight(behavior: isPinnedToBottom ? .bottomInstant : .clamp)
        }
    }

    private func recalculateHeight(behavior: ResizeScrollBehavior) {
        guard !isRecalculatingHeight else { return }
        let width = max(1, scrollView.bounds.width > 1 ? scrollView.bounds.width - horizontalInset * 2 : hostWidthConstraint.constant)
        guard width > 1 else { return }

        isRecalculatingHeight = true
        defer { isRecalculatingHeight = false }

        let oldHeight = lastContentHeight
        let oldOffsetY = scrollView.contentOffset.y

        hostVC.view.invalidateIntrinsicContentSize()
        hostVC.view.setNeedsLayout()
        let fitting = hostVC.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let newHeight = max(1, ceil(fitting.height))
        let delta = newHeight - oldHeight

        if abs(delta) > 0.5 || abs(hostHeightConstraint.constant - newHeight) > 0.5 {
            UIView.performWithoutAnimation {
                hostHeightConstraint.constant = newHeight
                lastContentHeight = newHeight
                scrollView.setNeedsLayout()
                scrollView.layoutIfNeeded()

                switch behavior {
                case .preserveBottom:
                    if oldHeight > 1 {
                        applyOffsetY(oldOffsetY + delta, animated: false)
                    }
                case .bottomInstant:
                    applyOffsetY(maxOffsetY, animated: false)
                case .bottomAnimated:
                    break
                case .clamp:
                    let clamped = clampOffsetY(scrollView.contentOffset.y)
                    if abs(clamped - scrollView.contentOffset.y) > 0.5 || abs(scrollView.contentOffset.x) > 0.5 {
                        applyOffsetY(clamped, animated: false)
                    }
                }
            }
            if case .bottomAnimated = behavior {
                applyOffsetY(maxOffsetY, animated: true)
            }
        } else {
            switch behavior {
            case .bottomInstant:
                applyOffsetY(maxOffsetY, animated: false)
            case .bottomAnimated:
                applyOffsetY(maxOffsetY, animated: true)
            case .clamp, .preserveBottom:
                if abs(scrollView.contentOffset.x) > 0.5 {
                    applyOffsetY(scrollView.contentOffset.y, animated: false)
                }
            }
        }

        if scrollView.bounds.height > 1 {
            switch behavior {
            case .preserveBottom:
                setPinnedToBottom(maxOffsetY <= minOffsetY + 1 || distanceFromBottom <= pinThreshold)
            case .clamp:
                if maxOffsetY <= minOffsetY + 1 {
                    setPinnedToBottom(true)
                }
            case .bottomInstant, .bottomAnimated:
                break
            }
        }
    }

    // MARK: - Offset Helpers

    private var minOffsetY: CGFloat {
        -scrollView.adjustedContentInset.top
    }

    private var maxOffsetY: CGFloat {
        max(minOffsetY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
    }

    private var distanceFromBottom: CGFloat {
        maxOffsetY - scrollView.contentOffset.y
    }

    private func clampOffsetY(_ y: CGFloat) -> CGFloat {
        max(minOffsetY, min(maxOffsetY, y))
    }

    private func applyOffsetY(_ y: CGFloat, animated: Bool) {
        let target = CGPoint(x: 0, y: clampOffsetY(y))
        guard abs(scrollView.contentOffset.y - target.y) > 0.5 || abs(scrollView.contentOffset.x) > 0.5 else {
            return
        }
        isApplyingOffset = true
        if animated {
            isProgrammaticAnimating = true
            scrollView.setContentOffset(target, animated: true)
        } else {
            isProgrammaticAnimating = false
            scrollView.contentOffset = target
        }
        isApplyingOffset = false
    }

    private func setPinnedToBottom(_ pinned: Bool) {
        isPinnedToBottom = pinned
        guard pinned != lastReportedPinned else { return }
        lastReportedPinned = pinned
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onPinnedChanged?(self.lastReportedPinned)
        }
    }

    private func reportContentWidthIfNeeded(_ width: CGFloat) {
        guard abs(width - lastReportedContentWidth) > 0.5 else { return }
        lastReportedContentWidth = width
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onContentWidthChanged?(self.lastReportedContentWidth)
        }
    }

    private func setReadingScrollActive(_ active: Bool) {
        readingScrollReleaseWork?.cancel()
        readingScrollReleaseWork = nil
        guard isReadingScrollActive != active else { return }
        isReadingScrollActive = active
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onReadingScrollChanged?(self.isReadingScrollActive)
        }
    }

    private func scheduleReadingScrollRelease() {
        readingScrollReleaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.readingScrollReleaseWork = nil
            guard !self.isUserInteracting, !self.scrollView.isDragging, !self.scrollView.isDecelerating else { return }
            self.setReadingScrollActive(false)
        }
        readingScrollReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + scrollFreezeReleaseDelay, execute: work)
    }

    // MARK: - UIScrollViewDelegate & Gestures

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isUserInteracting = true
        isProgrammaticAnimating = false
        preserveAnchorOnNextResize = false
        setReadingScrollActive(true)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        isProgrammaticAnimating = false
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isUserInteracting = false
            setPinnedToBottom(distanceFromBottom <= pinThreshold)
            scheduleReadingScrollRelease()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isUserInteracting = false
        setPinnedToBottom(distanceFromBottom <= pinThreshold)
        scheduleReadingScrollRelease()
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        setPinnedToBottom(distanceFromBottom <= pinThreshold)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isApplyingOffset else { return }
        if abs(scrollView.contentOffset.x) > 0.1 {
            isApplyingOffset = true
            scrollView.contentOffset.x = 0
            isApplyingOffset = false
        }
        if !isProgrammaticAnimating && (isUserInteracting || scrollView.isDragging || scrollView.isDecelerating) {
            setPinnedToBottom(distanceFromBottom <= pinThreshold)
            let distFromTop = scrollView.contentOffset.y - minOffsetY
            if hasPerformedInitialScroll && !isPinnedToBottom && maxOffsetY > minOffsetY + 24 {
                if distFromTop <= nearTopTriggerDistance {
                    if !hasNotifiedNearTopForCurrentApproach {
                        hasNotifiedNearTopForCurrentApproach = true
                        DispatchQueue.main.async { [weak self] in
                            self?.onNearTop?()
                        }
                    }
                } else if distFromTop > nearTopTriggerDistance + 120 {
                    hasNotifiedNearTopForCurrentApproach = false
                }
            }
        }
    }

    @objc private func handleTap() {
        onBackgroundTap?()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

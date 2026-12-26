import AgentAppCore
import SwiftUI
import UIKit

/// Descriptor for one virtualized row in `VirtualizedChatListView`.
/// Carrying a lightweight `contentSignature` lets 33ms streaming and process-group toggles
/// update ONLY the 1 changed cell in place without touching the other 200+ rows.
struct ChatListRowDescriptor {
    let id: String
    let contentSignature: Int
    let estimatedHeight: CGFloat
    let topSpacing: CGFloat
    let makeView: () -> AnyView
}

/// Public-API safe-area isolator for iOS 15 `UIHostingController` cells so SwiftUI never
/// injects phantom top/bottom safe-area insets into cells near the screen edges.
private final class ZeroSafeAreaContainerView: UIView {
    override var safeAreaInsets: UIEdgeInsets { .zero }
}

private final class ChatUICollectionView: UICollectionView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

private final class CellHostingController: UIHostingController<AnyView> {
    var onDidLayout: (() -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onDidLayout?()
    }
}

/// Reused `UICollectionViewCell` holding ONE persistent `CellHostingController` per reuse pool slot.
/// Never destroys/recreates hosting controllers during scroll; sheets are hoisted to `ChatScreenView`.
private final class HostingChatCell: UICollectionViewCell {
    static let reuseId = "HermesVirtualizedChatCell"

    private let container = ZeroSafeAreaContainerView()
    private var hostVC: CellHostingController?
    private(set) var boundItemId: String?
    private var boundSignature: Int?
    private var lastMeasuredWidth: CGFloat = 0
    private var lastMeasuredHeight: CGFloat = 0
    private var isConfiguring: Bool = false
    private var isMeasuringAsync: Bool = false
    private var asyncResizePasses: Int = 0

    var onAsyncHeightChanged: ((String, CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.insetsLayoutMarginsFromSafeArea = false
        container.backgroundColor = .clear
        container.insetsLayoutMarginsFromSafeArea = false
        container.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            container.topAnchor.constraint(equalTo: contentView.topAnchor),
            container.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        boundItemId = nil
        boundSignature = nil
        asyncResizePasses = 0
        onAsyncHeightChanged = nil
    }

    /// Configures the cell with `item` and returns its exact measured height for `contentWidth`.
    @discardableResult
    func configure(
        item: ChatListRowDescriptor,
        parent: UIViewController,
        contentWidth: CGFloat,
        forceReload: Bool = false
    ) -> CGFloat {
        let sameContent = !forceReload
            && boundItemId == item.id
            && boundSignature == item.contentSignature
            && abs(lastMeasuredWidth - contentWidth) < 0.5
        if sameContent && lastMeasuredHeight > 1 {
            return lastMeasuredHeight
        }

        isConfiguring = true
        defer { isConfiguring = false }

        boundItemId = item.id
        boundSignature = item.contentSignature
        lastMeasuredWidth = contentWidth
        asyncResizePasses = 0

        let wrapped = AnyView(
            item.makeView()
                .id(item.id)
                .frame(width: contentWidth, alignment: .leading)
                .ignoresSafeArea()
        )

        if let existing = hostVC {
            if existing.parent !== parent {
                existing.willMove(toParent: nil)
                existing.removeFromParent()
                parent.addChild(existing)
                existing.didMove(toParent: parent)
            }
            existing.rootView = wrapped
        } else {
            let vc = CellHostingController(rootView: wrapped)
            vc.view.backgroundColor = .clear
            vc.view.insetsLayoutMarginsFromSafeArea = false
            vc.view.translatesAutoresizingMaskIntoConstraints = false
            parent.addChild(vc)
            container.addSubview(vc.view)
            NSLayoutConstraint.activate([
                vc.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                vc.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                vc.view.topAnchor.constraint(equalTo: container.topAnchor),
                vc.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            vc.didMove(toParent: parent)
            vc.onDidLayout = { [weak self] in
                self?.handleAsyncLayoutPass()
            }
            hostVC = vc
        }

        let measured = measureHeight(width: contentWidth, invalidateIntrinsic: true)
        lastMeasuredHeight = measured
        return measured
    }

    func measureHeight(width: CGFloat, invalidateIntrinsic: Bool = false) -> CGFloat {
        guard let vc = hostVC, width > 1 else { return max(1, lastMeasuredHeight) }
        if invalidateIntrinsic {
            vc.view.invalidateIntrinsicContentSize()
        }
        let fitting = vc.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return max(1, ceil(fitting.height))
    }

    private func handleAsyncLayoutPass() {
        // Never call setNeedsLayout() or invalidateIntrinsicContentSize() inside viewDidLayoutSubviews(),
        // otherwise CoreAnimation schedules an infinite layout loop that blocks XCTest idle detection.
        guard !isConfiguring,
              !isMeasuringAsync,
              asyncResizePasses < 3,
              let itemId = boundItemId,
              lastMeasuredWidth > 1 else { return }
        isMeasuringAsync = true
        let next = measureHeight(width: lastMeasuredWidth, invalidateIntrinsic: false)
        isMeasuringAsync = false
        guard abs(next - lastMeasuredHeight) > 1.0 else { return }
        asyncResizePasses += 1
        lastMeasuredHeight = next
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.boundItemId == itemId else { return }
            self.onAsyncHeightChanged?(itemId, next)
        }
    }
}

/// Deterministic custom vertical `UICollectionViewLayout` with per-item exact height caching.
/// Strictly locks `contentSize.width == collectionView.bounds.width` so full-screen drawer
/// swipe arbitration never misidentifies vertical chat lists as horizontal scrollers.
private final class AnchorPreservingChatLayout: UICollectionViewLayout {
    var horizontalInset: CGFloat = 18

    private(set) var items: [ChatListRowDescriptor] = []
    private var exactHeights: [String: CGFloat] = [:]
    private var cachedWidth: CGFloat = 0
    private var attributes: [UICollectionViewLayoutAttributes] = []
    private var indexById: [String: Int] = [:]
    private var totalHeight: CGFloat = 1

    func updateItems(_ newItems: [ChatListRowDescriptor], clearCache: Bool = false) {
        items = newItems
        if clearCache {
            exactHeights.removeAll(keepingCapacity: true)
        } else {
            let validIds = Set(newItems.map(\.id))
            if exactHeights.count > validIds.count + 40 {
                exactHeights = exactHeights.filter { validIds.contains($0.key) }
            }
        }
        rebuildFrames()
    }

    func clearHeightCache() {
        exactHeights.removeAll(keepingCapacity: true)
    }

    func height(forId id: String) -> CGFloat? {
        exactHeights[id]
    }

    func currentHeight(forIndex index: Int) -> CGFloat {
        guard index >= 0 && index < items.count else { return 0 }
        let item = items[index]
        return exactHeights[item.id] ?? item.estimatedHeight
    }

    @discardableResult
    func setExactHeight(_ height: CGFloat, forId id: String) -> CGFloat {
        let clamped = max(1, ceil(height))
        let previous: CGFloat
        if let cached = exactHeights[id] {
            previous = cached
        } else if let idx = indexById[id], idx < items.count {
            previous = items[idx].estimatedHeight
        } else {
            previous = clamped
        }
        exactHeights[id] = clamped
        return clamped - previous
    }

    func frame(forId id: String) -> CGRect? {
        guard let idx = indexById[id], idx < attributes.count else { return nil }
        return attributes[idx].frame
    }

    func frame(forIndex index: Int) -> CGRect? {
        guard index >= 0 && index < attributes.count else { return nil }
        return attributes[index].frame
    }

    func index(forId id: String) -> Int? {
        indexById[id]
    }

    override func prepare() {
        super.prepare()
        let boundsW = collectionView?.bounds.width ?? 0
        if boundsW > 1 {
            if cachedWidth > 1 && abs(boundsW - cachedWidth) > 0.5 {
                exactHeights.removeAll(keepingCapacity: true)
            }
            cachedWidth = boundsW
        }
        rebuildFrames()
    }

    private func rebuildFrames() {
        let rawBoundsW = collectionView?.bounds.width ?? 0
        if rawBoundsW > 1 && cachedWidth <= 1 {
            cachedWidth = rawBoundsW
        }
        let boundsW = max(1, rawBoundsW > 1 ? rawBoundsW : cachedWidth)
        let contentW = max(1, boundsW - horizontalInset * 2)
        var nextAttrs: [UICollectionViewLayoutAttributes] = []
        nextAttrs.reserveCapacity(items.count)
        var nextIndex: [String: Int] = Dictionary(minimumCapacity: items.count)
        var y: CGFloat = 0

        for (idx, item) in items.enumerated() {
            if idx > 0 {
                y += item.topSpacing
            }
            let h = exactHeights[item.id] ?? max(1, ceil(item.estimatedHeight))
            let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: idx, section: 0))
            attr.frame = CGRect(x: horizontalInset, y: y, width: contentW, height: h)
            nextAttrs.append(attr)
            nextIndex[item.id] = idx
            y += h
        }

        attributes = nextAttrs
        indexById = nextIndex
        totalHeight = max(1, y)
    }

    override var collectionViewContentSize: CGSize {
        let width = max(1, collectionView?.bounds.width ?? cachedWidth)
        return CGSize(width: width, height: totalHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !attributes.isEmpty else { return nil }
        // Binary search first attribute whose maxY >= rect.minY for O(log N + K) 120Hz scrolling
        var lo = 0
        var hi = attributes.count - 1
        var firstIdx = attributes.count
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if attributes[mid].frame.maxY >= rect.minY {
                firstIdx = mid
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }
        var result: [UICollectionViewLayoutAttributes] = []
        var i = firstIdx
        while i < attributes.count && attributes[i].frame.minY <= rect.maxY {
            result.append(attributes[i])
            i += 1
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0 && indexPath.item >= 0 && indexPath.item < attributes.count else { return nil }
        return attributes[indexPath.item]
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let cv = collectionView else { return false }
        return abs(newBounds.width - cv.bounds.width) > 0.5
    }
}

/// iOS 15.0+ truly virtualized chat list backed by `UICollectionView` + `AnchorPreservingChatLayout`.
/// Preserves exact `PROCESS_TOGGLE_Y delta=0.0`, 300ms reading-scroll freeze, bottom-pinning,
/// zero-jump upward pagination, and full-screen drawer swipe fluidity at 200+ messages.
struct VirtualizedChatListView: UIViewControllerRepresentable {
    let sessionKey: String
    let items: [ChatListRowDescriptor]
    let scrollRequestId: Int
    let scrollRequestAnimated: Bool
    let scrollRequestOnlyIfPinned: Bool
    var scrollToMessageRequest: ScrollToMessageRequest? = nil
    let backgroundColor: UIColor
    let horizontalInset: CGFloat
    let handle: ChatScrollHandle
    let onPinnedChanged: (Bool) -> Void
    var onReadingPositionChanged: ((_ isPinned: Bool, _ anchorMessageId: String?) -> Void)? = nil
    let onReadingScrollChanged: (Bool) -> Void
    let onContentWidthChanged: (CGFloat) -> Void
    let onBackgroundTap: () -> Void
    var onNearTop: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> ChatCollectionViewController {
        let vc = ChatCollectionViewController(
            horizontalInset: horizontalInset,
            backgroundColor: backgroundColor
        )
        vc.onPinnedChanged = onPinnedChanged
        vc.onReadingPositionChanged = onReadingPositionChanged
        vc.onReadingScrollChanged = onReadingScrollChanged
        vc.onContentWidthChanged = onContentWidthChanged
        vc.onBackgroundTap = onBackgroundTap
        vc.onNearTop = onNearTop
        vc.attach(to: handle)
        return vc
    }

    func updateUIViewController(_ uiViewController: ChatCollectionViewController, context: Context) {
        uiViewController.onPinnedChanged = onPinnedChanged
        uiViewController.onReadingPositionChanged = onReadingPositionChanged
        uiViewController.onReadingScrollChanged = onReadingScrollChanged
        uiViewController.onContentWidthChanged = onContentWidthChanged
        uiViewController.onBackgroundTap = onBackgroundTap
        uiViewController.onNearTop = onNearTop
        uiViewController.attach(to: handle)
        uiViewController.update(
            items: items,
            backgroundColor: backgroundColor,
            sessionKey: sessionKey,
            scrollRequestId: scrollRequestId,
            scrollRequestAnimated: scrollRequestAnimated,
            scrollRequestOnlyIfPinned: scrollRequestOnlyIfPinned,
            scrollToMessageRequest: scrollToMessageRequest
        )
    }
}

@MainActor
final class ChatCollectionViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    private let layout = AnchorPreservingChatLayout()
    private lazy var collectionView = ChatUICollectionView(frame: .zero, collectionViewLayout: layout)
    private let horizontalInset: CGFloat
    private let pinThreshold: CGFloat = 44
    private let nearTopTriggerDistance: CGFloat = 140
    private let scrollFreezeReleaseDelay: TimeInterval = 0.30
    private let initialBackgroundColor: UIColor

    private var items: [ChatListRowDescriptor] = []
    private var currentSessionKey: String = ""
    private var lastScrollRequestId: Int = -1
    private var lastMessageScrollToken: Int = -1
    private var isPinnedToBottom: Bool = true
    private var lastReportedPinned: Bool = true
    private var isReadingScrollActive: Bool = false
    private var readingScrollReleaseWork: DispatchWorkItem?
    private var isUserInteracting: Bool = false
    private var isApplyingOffset: Bool = false
    private var isProgrammaticAnimating: Bool = false
    private var isUpdatingLayout: Bool = false
    private var hasPerformedInitialScroll: Bool = false
    private var preserveAnchorOnNextResize: Bool = false
    private var hasNotifiedNearTopForCurrentApproach: Bool = false
    private var lastBoundsSize: CGSize = .zero
    private var lastReportedContentWidth: CGFloat = 0
    private var pendingMeasuredHeights: [String: CGFloat] = [:]
    private var isMeasuredHeightFlushScheduled: Bool = false

    var onPinnedChanged: ((Bool) -> Void)?
    var onReadingPositionChanged: ((_ isPinned: Bool, _ anchorMessageId: String?) -> Void)?
    var onReadingScrollChanged: ((Bool) -> Void)?
    var onContentWidthChanged: ((CGFloat) -> Void)?
    var onBackgroundTap: (() -> Void)?
    var onNearTop: (() -> Void)?

    init(horizontalInset: CGFloat, backgroundColor: UIColor) {
        self.horizontalInset = horizontalInset
        self.initialBackgroundColor = backgroundColor
        super.init(nibName: nil, bundle: nil)
        self.layout.horizontalInset = horizontalInset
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
        handle.onScrollToItem = { [weak self] itemId, animated in
            self?.scrollToMessageOrRow(id: itemId, animated: animated) ?? false
        }
        handle.onPreserveAnchorOnNextResize = { [weak self] in
            self?.preserveAnchorOnNextResize = true
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = initialBackgroundColor
        collectionView.backgroundColor = initialBackgroundColor

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isPrefetchingEnabled = false
        collectionView.alwaysBounceVertical = true
        collectionView.alwaysBounceHorizontal = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.isDirectionalLockEnabled = true
        collectionView.delaysContentTouches = false
        collectionView.canCancelContentTouches = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 18, right: 0)
        collectionView.register(HostingChatCell.self, forCellWithReuseIdentifier: HostingChatCell.reuseId)
        view.addSubview(collectionView)

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        collectionView.addGestureRecognizer(tap)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardDidShow),
            name: UIResponder.keyboardDidShowNotification,
            object: nil
        )
    }

    @objc private func handleKeyboardDidShow() {
        guard isPinnedToBottom, !isUserInteracting else { return }
        collectionView.layoutIfNeeded()
        if distanceFromBottom > 1 {
            applyOffsetY(maxOffsetY, animated: false)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = collectionView.bounds.size
        guard bounds.width > 1, bounds.height > 1 else { return }

        let widthChanged = abs(bounds.width - lastBoundsSize.width) > 0.5
        let heightChanged = abs(bounds.height - lastBoundsSize.height) > 0.5
        lastBoundsSize = bounds

        let contentWidth = max(1, bounds.width - horizontalInset * 2)
        reportContentWidthIfNeeded(contentWidth)

        if widthChanged {
            UIView.performWithoutAnimation {
                layout.clearHeightCache()
                layout.invalidateLayout()
                layout.prepare()
                collectionView.reloadData()
                if isPinnedToBottom && !items.isEmpty {
                    hasPerformedInitialScroll = true
                    jumpToLayoutBottomBeforeLayout()
                }
                collectionView.layoutIfNeeded()
                settleVisibleHeights(pinBottom: isPinnedToBottom)
                if isPinnedToBottom && !items.isEmpty {
                    applyOffsetY(maxOffsetY, animated: false)
                }
            }
        } else if !hasPerformedInitialScroll && !items.isEmpty {
            hasPerformedInitialScroll = true
            UIView.performWithoutAnimation {
                if isPinnedToBottom {
                    jumpToLayoutBottomBeforeLayout()
                    collectionView.layoutIfNeeded()
                    settleVisibleHeights(pinBottom: true)
                } else {
                    collectionView.layoutIfNeeded()
                }
            }
        } else if heightChanged {
            collectionView.layoutIfNeeded()
            if isPinnedToBottom {
                applyOffsetY(maxOffsetY, animated: false)
            } else {
                let clamped = clampOffsetY(collectionView.contentOffset.y)
                if abs(clamped - collectionView.contentOffset.y) > 0.5 {
                    applyOffsetY(clamped, animated: false)
                }
            }
            if maxOffsetY <= minOffsetY + 1 || (!isPinnedToBottom && distanceFromBottom <= pinThreshold) {
                setPinnedToBottom(true)
            }
        }
    }

    // MARK: - Update Entrypoint

    func update(
        items newItems: [ChatListRowDescriptor],
        backgroundColor: UIColor,
        sessionKey: String,
        scrollRequestId: Int,
        scrollRequestAnimated: Bool,
        scrollRequestOnlyIfPinned: Bool,
        scrollToMessageRequest: ScrollToMessageRequest? = nil
    ) {
        view.backgroundColor = backgroundColor
        collectionView.backgroundColor = backgroundColor

        let previousSession = currentSessionKey
        let sessionChanged = (sessionKey != previousSession)
        let hasNewScrollRequest = (lastScrollRequestId != -1 && scrollRequestId != lastScrollRequestId)
        let pendingTargetScroll: ScrollToMessageRequest? = {
            guard let req = scrollToMessageRequest, req.token != lastMessageScrollToken else { return nil }
            lastMessageScrollToken = req.token
            return req
        }()
        currentSessionKey = sessionKey
        lastScrollRequestId = scrollRequestId

        let oldItems = items

        if sessionChanged {
            preserveAnchorOnNextResize = false
            isUserInteracting = false
            hasNotifiedNearTopForCurrentApproach = false
            pendingMeasuredHeights.removeAll(keepingCapacity: true)
            setReadingScrollActive(false)
            let isFirstMessagePromotion = (previousSession == "new_session" && !previousSession.isEmpty)
            items = newItems
            UIView.performWithoutAnimation {
                layout.updateItems(newItems, clearCache: !isFirstMessagePromotion)
                collectionView.reloadData()
                if let targetReq = pendingTargetScroll,
                   collectionView.bounds.height > 1,
                   scrollToMessageOrRow(id: targetReq.messageId, animated: false) {
                    hasPerformedInitialScroll = true
                } else {
                    setPinnedToBottom(true)
                    if collectionView.bounds.height > 1 {
                        hasPerformedInitialScroll = true
                        // Jump directly to estimated bottom before first layoutIfNeeded so opening a 220-message
                        // conversation only instantiates the bottom viewport cells, never cells 0...210.
                        jumpToLayoutBottomBeforeLayout()
                        collectionView.layoutIfNeeded()
                        settleVisibleHeights(pinBottom: true)
                    } else {
                        isApplyingOffset = true
                        collectionView.setContentOffset(CGPoint(x: 0, y: minOffsetY), animated: false)
                        isApplyingOffset = false
                    }
                }
            }
            return
        }

        // Fast path: identical ID sequence (33ms streaming deltas, process group expand/collapse, bookmark icon toggle)
        let sameStructure = (oldItems.count == newItems.count) && zip(oldItems, newItems).allSatisfy { $0.id == $1.id }
        if sameStructure {
            applyInPlaceUpdate(oldItems: oldItems, newItems: newItems)
            if let targetReq = pendingTargetScroll {
                _ = scrollToMessageOrRow(id: targetReq.messageId, animated: targetReq.animated)
            } else if hasNewScrollRequest && (!scrollRequestOnlyIfPinned || (isPinnedToBottom && !isUserInteracting)) {
                scrollToBottom(animated: scrollRequestAnimated)
            }
            return
        }

        // Structural update: append new turn, prepend 60 older messages, remove failed message, etc.
        let anchorInfo: (id: String, screenY: CGFloat)? = {
            guard preserveAnchorOnNextResize || !isPinnedToBottom else { return nil }
            let newIdSet = Set(newItems.map(\.id))
            let visible = collectionView.indexPathsForVisibleItems.sorted { $0.item < $1.item }
            for ip in visible where ip.item < oldItems.count {
                let candidateId = oldItems[ip.item].id
                if newIdSet.contains(candidateId), let frame = layout.frame(forId: candidateId) {
                    return (candidateId, frame.minY - collectionView.contentOffset.y)
                }
            }
            return nil
        }()
        let shouldPreserveAnchor = preserveAnchorOnNextResize
        preserveAnchorOnNextResize = false

        items = newItems
        UIView.performWithoutAnimation {
            layout.updateItems(newItems, clearCache: false)
            collectionView.reloadData()
            collectionView.layoutIfNeeded()

            if shouldPreserveAnchor, let anchor = anchorInfo, let newFrame = layout.frame(forId: anchor.id) {
                applyOffsetY(newFrame.minY - anchor.screenY, animated: false)
                settleVisibleHeights(pinBottom: false, pinnedAnchorId: anchor.id, pinnedAnchorScreenY: anchor.screenY)
                setPinnedToBottom(maxOffsetY <= minOffsetY + 1 || distanceFromBottom <= pinThreshold)
            } else if hasNewScrollRequest && (!scrollRequestOnlyIfPinned || (isPinnedToBottom && !isUserInteracting)) {
                if scrollRequestAnimated {
                    setPinnedToBottom(true)
                    settleVisibleHeights(pinBottom: false)
                } else {
                    setPinnedToBottom(true)
                    applyOffsetY(maxOffsetY, animated: false)
                    settleVisibleHeights(pinBottom: true)
                }
            } else if isPinnedToBottom && !isUserInteracting {
                applyOffsetY(maxOffsetY, animated: false)
                settleVisibleHeights(pinBottom: true)
            } else if let anchor = anchorInfo, let newFrame = layout.frame(forId: anchor.id) {
                applyOffsetY(newFrame.minY - anchor.screenY, animated: false)
                settleVisibleHeights(pinBottom: false, pinnedAnchorId: anchor.id, pinnedAnchorScreenY: anchor.screenY)
            } else {
                let clamped = clampOffsetY(collectionView.contentOffset.y)
                if abs(clamped - collectionView.contentOffset.y) > 0.5 {
                    applyOffsetY(clamped, animated: false)
                }
            }
        }

        if let targetReq = pendingTargetScroll {
            _ = scrollToMessageOrRow(id: targetReq.messageId, animated: targetReq.animated)
        } else if hasNewScrollRequest && scrollRequestAnimated && (!scrollRequestOnlyIfPinned || (isPinnedToBottom && !isUserInteracting)) {
            scrollToBottom(animated: true)
        }
    }

    private func applyInPlaceUpdate(oldItems: [ChatListRowDescriptor], newItems: [ChatListRowDescriptor]) {
        items = newItems
        let contentW = currentContentWidth
        guard contentW > 1 else {
            layout.updateItems(newItems, clearCache: false)
            return
        }

        var changedIndices: [Int] = []
        for i in 0..<newItems.count {
            if oldItems[i].contentSignature != newItems[i].contentSignature {
                changedIndices.append(i)
            }
        }
        guard !changedIndices.isEmpty else { return }

        let oldOffsetY = collectionView.contentOffset.y
        let shouldPreserveBottom = preserveAnchorOnNextResize
        var totalHeightDelta: CGFloat = 0
        var aboveViewportDelta: CGFloat = 0

        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        UIView.performWithoutAnimation {
            for idx in changedIndices {
                let item = newItems[idx]
                let oldFrameMaxY = layout.frame(forIndex: idx)?.maxY ?? 0
                let ip = IndexPath(item: idx, section: 0)
                if let cell = collectionView.cellForItem(at: ip) as? HostingChatCell {
                    let measured = cell.configure(item: item, parent: self, contentWidth: contentW, forceReload: true)
                    let diff = layout.setExactHeight(measured, forId: item.id)
                    totalHeightDelta += diff
                    if oldFrameMaxY < oldOffsetY + 1 {
                        aboveViewportDelta += diff
                    }
                } else {
                    // Offscreen item mutated: clear cached height so it re-measures when scrolled into view
                    let diff = layout.setExactHeight(item.estimatedHeight, forId: item.id)
                    if oldFrameMaxY < oldOffsetY + 1 {
                        aboveViewportDelta += diff
                    }
                }
            }

            layout.updateItems(newItems, clearCache: false)
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()

            if shouldPreserveBottom {
                if abs(totalHeightDelta) > 0.5 {
                    preserveAnchorOnNextResize = false
                    applyOffsetY(oldOffsetY + totalHeightDelta, animated: false)
                }
                setPinnedToBottom(maxOffsetY <= minOffsetY + 1 || distanceFromBottom <= pinThreshold)
            } else if isPinnedToBottom && !isUserInteracting {
                applyOffsetY(maxOffsetY, animated: false)
            } else if abs(aboveViewportDelta) > 0.5 {
                applyOffsetY(oldOffsetY + aboveViewportDelta, animated: false)
            } else {
                let clamped = clampOffsetY(collectionView.contentOffset.y)
                if abs(clamped - collectionView.contentOffset.y) > 0.5 {
                    applyOffsetY(clamped, animated: false)
                }
                if maxOffsetY <= minOffsetY + 1 {
                    setPinnedToBottom(true)
                }
            }
        }
    }

    /// Converges visible cell heights in up to 3 synchronous passes so opening a 220-message
    /// conversation lands flush at the bottom with zero unmeasured estimation gap.
    private func settleVisibleHeights(
        pinBottom: Bool,
        pinnedAnchorId: String? = nil,
        pinnedAnchorScreenY: CGFloat = 0
    ) {
        let contentW = currentContentWidth
        guard contentW > 1 else { return }
        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        for _ in 0..<3 {
            collectionView.layoutIfNeeded()
            var anyChanged = false
            for cell in collectionView.visibleCells {
                guard let hostingCell = cell as? HostingChatCell,
                      let ip = collectionView.indexPath(for: hostingCell),
                      ip.item < items.count else { continue }
                let item = items[ip.item]
                let measured = hostingCell.configure(item: item, parent: self, contentWidth: contentW)
                let diff = layout.setExactHeight(measured, forId: item.id)
                if abs(diff) > 0.5 {
                    anyChanged = true
                }
            }
            guard anyChanged else { break }
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            if pinBottom {
                applyOffsetY(maxOffsetY, animated: false)
            } else if let anchorId = pinnedAnchorId, let newFrame = layout.frame(forId: anchorId) {
                applyOffsetY(newFrame.minY - pinnedAnchorScreenY, animated: false)
            }
        }
    }

    @discardableResult
    func scrollToMessageOrRow(id rawId: String, animated: Bool) -> Bool {
        let candidates = [rawId, "body-\(rawId)", "msg-\(rawId)", "proc-\(rawId)"]
        guard let matchedRowId = candidates.first(where: { layout.frame(forId: $0) != nil }),
              let targetFrame = layout.frame(forId: matchedRowId) else {
            return false
        }

        preserveAnchorOnNextResize = false
        isUserInteracting = false
        setReadingScrollActive(false)

        let topMargin: CGFloat = 20
        let desiredOffsetY = clampOffsetY(targetFrame.minY - topMargin)
        if animated && abs(collectionView.contentOffset.y - desiredOffsetY) <= max(1400, collectionView.bounds.height * 4) {
            applyOffsetY(desiredOffsetY, animated: true)
            setPinnedToBottom(maxOffsetY - desiredOffsetY <= pinThreshold)
        } else {
            UIView.performWithoutAnimation {
                applyOffsetY(desiredOffsetY, animated: false)
                collectionView.layoutIfNeeded()
                let anchorScreenY = (layout.frame(forId: matchedRowId)?.minY ?? targetFrame.minY) - collectionView.contentOffset.y
                settleVisibleHeights(pinBottom: false, pinnedAnchorId: matchedRowId, pinnedAnchorScreenY: anchorScreenY)
                setPinnedToBottom(maxOffsetY <= minOffsetY + 1 || distanceFromBottom <= pinThreshold)
            }
        }
        reportReadingPosition()
        return true
    }

    private func resolveTopVisibleMessageId() -> String? {
        let visibleTopY = collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 8
        let sortedIPs = collectionView.indexPathsForVisibleItems.sorted { $0.item < $1.item }
        for ip in sortedIPs where ip.item < items.count {
            let rowId = items[ip.item].id
            guard let frame = layout.frame(forIndex: ip.item), frame.maxY >= visibleTopY else { continue }
            if rowId.hasPrefix("msg-") { return String(rowId.dropFirst(4)) }
            if rowId.hasPrefix("body-") { return String(rowId.dropFirst(5)) }
            if rowId.hasPrefix("proc-") { return String(rowId.dropFirst(5)) }
        }
        return nil
    }

    private func reportReadingPosition() {
        let pinned = isPinnedToBottom
        let anchor = pinned ? nil : resolveTopVisibleMessageId()
        DispatchQueue.main.async { [weak self] in
            self?.onReadingPositionChanged?(pinned, anchor)
        }
    }

    func scrollToBottom(animated: Bool) {
        preserveAnchorOnNextResize = false
        isUserInteracting = false
        setReadingScrollActive(false)
        isApplyingOffset = true
        collectionView.setContentOffset(CGPoint(x: 0, y: collectionView.contentOffset.y), animated: false)
        isApplyingOffset = false

        setPinnedToBottom(true)
        collectionView.layoutIfNeeded()
        if animated && distanceFromBottom <= max(1200, collectionView.bounds.height * 4) {
            applyOffsetY(maxOffsetY, animated: true)
            reportReadingPosition()
        } else {
            UIView.performWithoutAnimation {
                applyOffsetY(maxOffsetY, animated: false)
                settleVisibleHeights(pinBottom: true)
            }
            reportReadingPosition()
        }
    }

    // MARK: - UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int { 1 }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: HostingChatCell.reuseId, for: indexPath) as? HostingChatCell else {
            return UICollectionViewCell()
        }
        guard indexPath.item < items.count else { return cell }
        let item = items[indexPath.item]
        let contentW = currentContentWidth
        let hadExact = (layout.height(forId: item.id) != nil)
        let measured = cell.configure(item: item, parent: self, contentWidth: contentW)

        cell.onAsyncHeightChanged = { [weak self] itemId, nextHeight in
            self?.handleAsyncCellResize(itemId: itemId, nextHeight: nextHeight)
        }

        if !isUpdatingLayout {
            let currentH = layout.currentHeight(forIndex: indexPath.item)
            if !hadExact || abs(measured - currentH) > 0.5 {
                enqueueMeasuredHeight(itemId: item.id, height: measured)
            }
        }
        return cell
    }

    private func enqueueMeasuredHeight(itemId: String, height: CGFloat) {
        pendingMeasuredHeights[itemId] = height
        guard !isMeasuredHeightFlushScheduled else { return }
        isMeasuredHeightFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingMeasuredHeights()
        }
    }

    private func flushPendingMeasuredHeights() {
        isMeasuredHeightFlushScheduled = false
        guard !pendingMeasuredHeights.isEmpty else { return }
        let batch = pendingMeasuredHeights
        pendingMeasuredHeights.removeAll(keepingCapacity: true)
        guard !isUpdatingLayout else { return }

        let oldOffsetY = collectionView.contentOffset.y
        let compensationCutoffY = oldOffsetY + collectionView.bounds.height * 0.48
        var aboveDelta: CGFloat = 0
        var anyChanged = false

        for (itemId, exactHeight) in batch {
            guard let resolvedIdx = layout.index(forId: itemId),
                  resolvedIdx < items.count else { continue }
            let oldFrame = layout.frame(forIndex: resolvedIdx)
            let diff = layout.setExactHeight(exactHeight, forId: itemId)
            if abs(diff) > 0.5 {
                anyChanged = true
                if let f = oldFrame, f.maxY <= compensationCutoffY {
                    aboveDelta += diff
                }
            }
        }
        guard anyChanged else { return }

        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        UIView.performWithoutAnimation {
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()

            if isPinnedToBottom && !isUserInteracting {
                applyOffsetY(maxOffsetY, animated: false)
            } else if abs(aboveDelta) > 0.5 {
                // Compensate offscreen/top-entering cell estimate error so upward fling stays rock steady
                applyOffsetY(oldOffsetY + aboveDelta, animated: false)
            }
        }
    }

    private func handleAsyncCellResize(itemId: String, nextHeight: CGFloat) {
        guard !isUpdatingLayout,
              let idx = layout.index(forId: itemId) else { return }
        let oldOffsetY = collectionView.contentOffset.y
        let oldFrame = layout.frame(forIndex: idx)
        let diff = layout.setExactHeight(nextHeight, forId: itemId)
        guard abs(diff) > 0.5 else { return }

        isUpdatingLayout = true
        defer { isUpdatingLayout = false }

        UIView.performWithoutAnimation {
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()

            if preserveAnchorOnNextResize {
                preserveAnchorOnNextResize = false
                applyOffsetY(oldOffsetY + diff, animated: false)
                setPinnedToBottom(maxOffsetY <= minOffsetY + 1 || distanceFromBottom <= pinThreshold)
            } else if isPinnedToBottom && !isUserInteracting {
                applyOffsetY(maxOffsetY, animated: false)
            } else if let f = oldFrame, f.maxY <= oldOffsetY + collectionView.bounds.height * 0.45 {
                applyOffsetY(oldOffsetY + diff, animated: false)
            }
        }
    }

    // MARK: - Offset & Pin Helpers

    private var currentContentWidth: CGFloat {
        let bw = collectionView.bounds.width > 1 ? collectionView.bounds.width : UIScreen.main.bounds.width
        return max(1, bw - horizontalInset * 2)
    }

    private var minOffsetY: CGFloat {
        -collectionView.adjustedContentInset.top
    }

    private var maxOffsetY: CGFloat {
        max(minOffsetY, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
    }

    private func jumpToLayoutBottomBeforeLayout() {
        let layoutH = layout.collectionViewContentSize.height
        let targetY = max(minOffsetY, layoutH - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        isApplyingOffset = true
        isProgrammaticAnimating = false
        collectionView.contentOffset = CGPoint(x: 0, y: targetY)
        isApplyingOffset = false
    }

    private var distanceFromBottom: CGFloat {
        maxOffsetY - collectionView.contentOffset.y
    }

    private func clampOffsetY(_ y: CGFloat) -> CGFloat {
        max(minOffsetY, min(maxOffsetY, y))
    }

    private func applyOffsetY(_ y: CGFloat, animated: Bool) {
        let target = CGPoint(x: 0, y: clampOffsetY(y))
        guard abs(collectionView.contentOffset.y - target.y) > 0.5 || abs(collectionView.contentOffset.x) > 0.5 else {
            return
        }
        isApplyingOffset = true
        if animated {
            isProgrammaticAnimating = true
            collectionView.setContentOffset(target, animated: true)
        } else {
            isProgrammaticAnimating = false
            collectionView.contentOffset = target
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
            guard !self.isUserInteracting, !self.collectionView.isDragging, !self.collectionView.isDecelerating else { return }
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
        if isPinnedToBottom {
            UIView.performWithoutAnimation {
                settleVisibleHeights(pinBottom: true)
            }
        }
        reportReadingPosition()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isUserInteracting = false
            setPinnedToBottom(distanceFromBottom <= pinThreshold)
            reportReadingPosition()
            scheduleReadingScrollRelease()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isUserInteracting = false
        setPinnedToBottom(distanceFromBottom <= pinThreshold)
        reportReadingPosition()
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

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // When user has an active inline text selection, let taps on that UITextView interact with
        // the selection handles & native Copy/Look Up/Share menu instead of resigning first responder.
        var cur = touch.view
        while let v = cur, v !== collectionView {
            if let tv = v as? UITextView, tv.selectedRange.length > 0 {
                return false
            }
            cur = v.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

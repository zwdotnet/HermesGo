import SwiftUI
import UIKit

/// Backend-agnostic iOS 15.0+ native inline selectable rich text component.
/// Uses a non-scrolling read-only `UITextView` paired with a single offscreen main-thread measuring
/// `UITextView` + `NSCache` so SwiftUI & `VirtualizedChatListView` receive exact 0.0pt deterministic
/// dimensions on pass 0 (preserving `PROCESS_TOGGLE_Y delta=0.0` and zero main-thread layout loops).
/// Uses a custom link attribute + `UITapGestureRecognizer` via `UITextInput` so links route cleanly
/// to the app's in-app browser with 0 deprecation warnings across iOS 15–18 / Xcode 16.
struct SelectableRichTextView: View {
    /// Custom `NSAttributedString.Key` used instead of `.link` so iOS never triggers deprecated
    /// `UITextItemInteraction` delegate warnings or opens external Safari behind the app's back.
    static let customLinkAttributeKey = NSAttributedString.Key("HermesGoCustomLinkURL")

    let attributedText: NSAttributedString
    let cacheKey: String
    let maxWidth: CGFloat
    let minWidth: CGFloat
    let shrinkToFitWidth: Bool
    let tintColor: UIColor
    let onOpenURL: ((URL) -> Void)?

    init(
        attributedText: NSAttributedString,
        cacheKey: String,
        maxWidth: CGFloat,
        minWidth: CGFloat = 1,
        shrinkToFitWidth: Bool = false,
        tintColor: UIColor = .systemBlue,
        onOpenURL: ((URL) -> Void)? = nil
    ) {
        self.attributedText = attributedText
        self.cacheKey = cacheKey
        self.maxWidth = maxWidth
        self.minWidth = minWidth
        self.shrinkToFitWidth = shrinkToFitWidth
        self.tintColor = tintColor
        self.onOpenURL = onOpenURL
    }

    var body: some View {
        let measured = SelectableRichTextSizer.measure(
            attributedText: attributedText,
            cacheKey: cacheKey,
            maxWidth: maxWidth
        )
        let resolvedWidth: CGFloat = shrinkToFitWidth
            ? max(minWidth, min(maxWidth, measured.width))
            : max(minWidth, maxWidth.isFinite ? maxWidth : measured.width)
        let resolvedHeight: CGFloat = max(1, measured.height)

        SelectableRichTextRepresentable(
            attributedText: attributedText,
            cacheKey: cacheKey,
            tintColor: tintColor,
            onOpenURL: onOpenURL
        )
        .frame(width: resolvedWidth, height: resolvedHeight, alignment: .leading)
    }
}

@MainActor
enum SelectableRichTextSizer {
    private static let sizeCache: NSCache<NSString, NSValue> = {
        let c = NSCache<NSString, NSValue>()
        c.countLimit = 800
        return c
    }()

    /// Single offscreen measuring `UITextView` matching the exact TextKit engine of the running iOS
    /// (TextKit 1 on iOS 15, TextKit 2 on iOS 16–18) for 0.00pt height agreement.
    private static let measuringTextView: UITextView = {
        let tv = UITextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.adjustsFontForContentSizeCategory = false
        tv.dataDetectorTypes = []
        return tv
    }()

    static func measure(
        attributedText: NSAttributedString,
        cacheKey: String,
        maxWidth: CGFloat
    ) -> CGSize {
        guard attributedText.length > 0, maxWidth > 1 else {
            return CGSize(width: 1, height: 1)
        }
        let widthBucket = maxWidth.isFinite ? Int((maxWidth * 2.0).rounded()) : -1
        let fullKey = "\(cacheKey)|\(widthBucket)" as NSString
        if let cached = sizeCache.object(forKey: fullKey) {
            return cached.cgSizeValue
        }

        measuringTextView.attributedText = attributedText
        // Use bounded finite CoreText limits (never CGFloat.greatestFiniteMagnitude) to avoid iOS 15-18 TextKit overflow.
        let safeMaxW: CGFloat = maxWidth.isFinite ? min(65_536, maxWidth) : 65_536
        let fit = measuringTextView.sizeThatFits(CGSize(width: safeMaxW, height: 1_000_000))
        let result = CGSize(
            width: max(1, ceil(min(safeMaxW, fit.width))),
            height: max(1, ceil(fit.height))
        )
        sizeCache.setObject(NSValue(cgSize: result), forKey: fullKey)
        return result
    }

    static func clearCache() {
        sizeCache.removeAllObjects()
    }
}

private final class RichInlineSelectableTextView: UITextView {
    var lastCacheKey: String = ""
    var onOpenURL: ((URL) -> Void)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configureDefaults()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureDefaults() {
        isEditable = false
        isSelectable = true
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        delaysContentTouches = false
        adjustsFontForContentSizeCategory = false
        dataDetectorTypes = []
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)

        let linkTap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        linkTap.cancelsTouchesInView = false
        linkTap.delegate = self
        addGestureRecognizer(linkTap)
    }

    @objc private func handleLinkTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended,
              selectedRange.length == 0,
              let onOpenURL = onOpenURL,
              let attrText = attributedText,
              attrText.length > 0 else { return }

        let point = gesture.location(in: self)
        guard let textPos = closestPosition(to: point) else { return }
        let rawOffset = offset(from: beginningOfDocument, to: textPos)

        // Check tapped character and its immediate left neighbor (tap right half of glyph maps to offset + 1)
        let candidates = [rawOffset, rawOffset - 1]
        for idx in candidates {
            guard idx >= 0 && idx < attrText.length else { continue }
            guard let url = attrText.attribute(SelectableRichTextView.customLinkAttributeKey, at: idx, effectiveRange: nil) as? URL else {
                continue
            }
            if let startPos = position(from: beginningOfDocument, offset: idx),
               let endPos = position(from: startPos, offset: 1),
               let range = textRange(from: startPos, to: endPos) {
                let rect = firstRect(for: range).insetBy(dx: -8, dy: -6)
                if rect.contains(point) {
                    onOpenURL(url)
                    return
                }
            }
        }
    }
}

extension RichInlineSelectableTextView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

private struct SelectableRichTextRepresentable: UIViewRepresentable {
    let attributedText: NSAttributedString
    let cacheKey: String
    let tintColor: UIColor
    let onOpenURL: ((URL) -> Void)?

    func makeUIView(context: Context) -> RichInlineSelectableTextView {
        let tv = RichInlineSelectableTextView(frame: .zero, textContainer: nil)
        tv.tintColor = tintColor
        tv.onOpenURL = onOpenURL
        tv.attributedText = attributedText
        tv.lastCacheKey = cacheKey
        return tv
    }

    func updateUIView(_ uiView: RichInlineSelectableTextView, context: Context) {
        uiView.tintColor = tintColor
        uiView.onOpenURL = onOpenURL
        // Only overwrite attributedText when content/style actually changed so active selection handles survive unrelated updates
        if uiView.lastCacheKey != cacheKey {
            uiView.selectedRange = NSRange(location: 0, length: 0)
            uiView.attributedText = attributedText
            uiView.lastCacheKey = cacheKey
        }
    }
}

import SwiftUI
import UIKit

/// Backend-agnostic iOS 15.0+ native inline selectable rich text component.
/// Uses a non-scrolling read-only `UITextView` paired with a single offscreen main-thread measuring
/// `UITextView` + `NSCache` so SwiftUI & virtualized lists receive exact 0.0pt deterministic
/// dimensions on pass 0 (preserving `PROCESS_TOGGLE_Y delta=0.0` and zero main-thread layout loops).
public struct SelectableRichTextView: View {
    public static let customLinkAttributeKey = NSAttributedString.Key("AgentAppCoreCustomLinkURL")
    /// Custom inline code background color drawn per-line-fragment tightly around actual glyphs
    /// (preventing UIKit's default `.backgroundColor` from bleeding to the right edge or across
    /// list `headIndent` gutters when an inline code span wraps across multiple lines).
    public static let inlineCodeBackgroundAttributeKey = NSAttributedString.Key("AgentAppCoreInlineCodeBackground")

    public let attributedText: NSAttributedString
    public let cacheKey: String
    public let maxWidth: CGFloat
    public let minWidth: CGFloat
    public let shrinkToFitWidth: Bool
    public let tintColor: UIColor
    public let onOpenURL: ((URL) -> Void)?

    public init(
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

    public var body: some View {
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
public enum SelectableRichTextSizer {
    private static let sizeCache: NSCache<NSString, NSValue> = {
        let c = NSCache<NSString, NSValue>()
        c.countLimit = 800
        return c
    }()

    private static let measuringTextView: UITextView = {
        let tv = makeTextKit1TextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.adjustsFontForContentSizeCategory = false
        tv.dataDetectorTypes = []
        return tv
    }()

    fileprivate static func makeTextKit1TextView() -> RichInlineSelectableTextView {
        let storage = NSTextStorage()
        let layoutManager = InlineCodePillLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return RichInlineSelectableTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44), textContainer: container)
    }

    public static func measure(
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

        let safeMaxW: CGFloat = maxWidth.isFinite ? min(65_536, maxWidth) : 65_536
        measuringTextView.textContainer.size = CGSize(width: safeMaxW, height: CGFloat.greatestFiniteMagnitude)
        measuringTextView.attributedText = attributedText
        let fit = measuringTextView.sizeThatFits(CGSize(width: safeMaxW, height: 1_000_000))
        let result = CGSize(
            width: max(1, ceil(min(safeMaxW, fit.width))),
            height: max(1, ceil(fit.height))
        )
        sizeCache.setObject(NSValue(cgSize: result), forKey: fullKey)
        return result
    }

    public static func clearCache() {
        sizeCache.removeAllObjects()
    }
}

private final class InlineCodePillLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0, glyphsToShow.length > 0 else { return }

        let fullCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard fullCharRange.length > 0 else { return }

        let nsText = storage.string as NSString
        storage.enumerateAttribute(
            SelectableRichTextView.inlineCodeBackgroundAttributeKey,
            in: fullCharRange,
            options: []
        ) { value, attrCharRange, _ in
            guard let bgColor = value as? UIColor, attrCharRange.length > 0 else { return }
            let runGlyphRange = glyphRange(forCharacterRange: attrCharRange, actualCharacterRange: nil)
            guard runGlyphRange.length > 0 else { return }

            let spanFont = (storage.attribute(.font, at: attrCharRange.location, effectiveRange: nil) as? UIFont)

            bgColor.setFill()
            enumerateLineFragments(forGlyphRange: runGlyphRange) { lineRect, usedRect, container, lineGlyphRange, _ in
                var segGlyphRange = NSIntersectionRange(runGlyphRange, lineGlyphRange)
                guard segGlyphRange.length > 0 else { return }

                // Trim trailing newlines or soft-wrap whitespace glyphs so line-1 pills never bleed right
                while segGlyphRange.length > 0 {
                    let lastGlyphIdx = segGlyphRange.location + segGlyphRange.length - 1
                    let lastCharIdx = self.characterIndexForGlyph(at: lastGlyphIdx)
                    guard lastCharIdx < nsText.length else { break }
                    let ch = nsText.character(at: lastCharIdx)
                    if ch == 0x0A || ch == 0x0D || ch == 0x20 || ch == 0x09 {
                        segGlyphRange.length -= 1
                    } else {
                        break
                    }
                }
                while segGlyphRange.length > 0 {
                    let firstCharIdx = self.characterIndexForGlyph(at: segGlyphRange.location)
                    guard firstCharIdx < nsText.length else { break }
                    let ch = nsText.character(at: firstCharIdx)
                    if ch == 0x0A || ch == 0x0D {
                        segGlyphRange.location += 1
                        segGlyphRange.length -= 1
                    } else {
                        break
                    }
                }
                guard segGlyphRange.length > 0 else { return }

                // Skip empty fragments consisting solely of narrow no-break spaces (U+202F)
                let segCharRange = self.characterRange(forGlyphRange: segGlyphRange, actualGlyphRange: nil)
                guard segCharRange.location != NSNotFound, NSMaxRange(segCharRange) <= nsText.length else { return }
                let segStr = nsText.substring(with: segCharRange)
                if segStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return
                }

                var rect = self.boundingRect(forGlyphRange: segGlyphRange, in: container)
                guard rect.width > 0.5 && rect.height > 0.5 else { return }

                // Clamp strictly inside the line fragment's used glyph bounds (never into list headIndent or right empty space)
                var clampedMinX = max(rect.minX, usedRect.minX)
                var clampedMaxX = min(rect.maxX, usedRect.maxX)
                guard clampedMaxX > clampedMinX + 0.5 else { return }

                // Add subtle breathing room on soft-wrapped edges lacking U+202F padding while staying strictly inside bounds
                let firstChar = nsText.character(at: segCharRange.location)
                let lastChar = nsText.character(at: NSMaxRange(segCharRange) - 1)
                if firstChar != 0x202F {
                    clampedMinX = max(lineRect.minX, max(usedRect.minX - 1.5, clampedMinX - 1.5))
                }
                if lastChar != 0x202F {
                    clampedMaxX = min(lineRect.maxX, clampedMaxX + 2.5)
                }
                rect.origin.x = clampedMinX
                rect.size.width = clampedMaxX - clampedMinX

                // Anchor pill vertically to actual glyph baseline & code font ascender/descender so it stays
                // perfectly centered next to CJK characters and never bleeds into inter-line `lineSpacing`.
                if let font = spanFont {
                    let baselineY = lineRect.origin.y + self.location(forGlyphAt: segGlyphRange.location).y
                    let pillTop = max(lineRect.minY, baselineY - font.ascender - 2.0)
                    let pillBottom = min(lineRect.maxY, baselineY - font.descender + 2.0)
                    if pillBottom > pillTop + 1.0 {
                        rect.origin.y = pillTop
                        rect.size.height = pillBottom - pillTop
                    }
                } else {
                    rect.origin.y += 0.5
                    rect.size.height = max(1, rect.size.height - 1.0)
                }
                rect.origin.x += origin.x
                rect.origin.y += origin.y

                UIBezierPath(roundedRect: rect, cornerRadius: 4.5).fill()
            }
        }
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
        let tv = SelectableRichTextSizer.makeTextKit1TextView()
        tv.tintColor = tintColor
        tv.onOpenURL = onOpenURL
        tv.attributedText = attributedText
        tv.lastCacheKey = cacheKey
        return tv
    }

    func updateUIView(_ uiView: RichInlineSelectableTextView, context: Context) {
        uiView.tintColor = tintColor
        uiView.onOpenURL = onOpenURL
        if uiView.lastCacheKey != cacheKey {
            uiView.selectedRange = NSRange(location: 0, length: 0)
            uiView.attributedText = attributedText
            uiView.lastCacheKey = cacheKey
        }
    }
}

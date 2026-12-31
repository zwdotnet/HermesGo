import AgentAppCore
import SwiftUI
import UIKit

private enum RenderSegment: Identifiable {
    case proseRun(id: Int, blocks: [MarkdownBlock], firstBlock: MarkdownBlock)
    case singleBlock(id: Int, block: MarkdownBlock)

    var id: Int {
        switch self {
        case .proseRun(let id, _, _): return id
        case .singleBlock(let id, _): return id
        }
    }

    var firstBlock: MarkdownBlock {
        switch self {
        case .proseRun(_, _, let first): return first
        case .singleBlock(_, let block): return block
        }
    }

    var lastBlock: MarkdownBlock {
        switch self {
        case .proseRun(_, let blocks, let first): return blocks.last ?? first
        case .singleBlock(_, let block): return block
        }
    }
}

private final class CachedMarkdownBlocks: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

private final class CachedInlineAttr: NSObject {
    let attr: AttributedString
    init(_ attr: AttributedString) { self.attr = attr }
}

/// AI-HUB calibrated mobile-first Markdown renderer:
/// - Pure SwiftUI `Text` while actively streaming (zero `UITextView` churn at 33ms deltas).
/// - Coalesced native UIKit `SelectableRichTextView` once completed so users can directly long-press
///   and drag-select arbitrary text across headings, paragraphs, lists, quotes, and code blocks inline
///   without opening a separate raw-text sheet, while keeping only 1–2 `UITextView`s per visible cell.
struct MarkdownRendererView: View, Equatable {
    let markdown: String
    let theme: AppTheme
    var contentWidth: CGFloat = max(280, UIScreen.main.bounds.width - 36)
    var isStreaming: Bool = false
    var linkContext: LinkContext = .empty
    var onLoadImageData: ((String) async throws -> Data)? = nil
    var onPreviewImage: ((UIImage) -> Void)? = nil
    var onOpenFullscreenTable: ((FullscreenTablePayload) -> Void)? = nil
    var onOpenURL: ((URL) -> Void)? = nil

    @State private var fullscreenTable: FullscreenTablePayload?
    @State private var copiedBlockId: Int?

    static func == (lhs: MarkdownRendererView, rhs: MarkdownRendererView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.theme == rhs.theme
            && abs(lhs.contentWidth - rhs.contentWidth) < 0.5
            && lhs.isStreaming == rhs.isStreaming
            && lhs.linkContext == rhs.linkContext
    }

    private static let blockCache: NSCache<NSString, CachedMarkdownBlocks> = {
        let c = NSCache<NSString, CachedMarkdownBlocks>()
        c.countLimit = 250
        return c
    }()

    private static let inlineCache: NSCache<NSString, CachedInlineAttr> = {
        let c = NSCache<NSString, CachedInlineAttr>()
        c.countLimit = 800
        return c
    }()

    private var cachedBlocks: [MarkdownBlock] {
        if isStreaming {
            return MarkdownParser.parse(markdown)
        }
        let key = markdown as NSString
        if let hit = Self.blockCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = MarkdownParser.parse(markdown)
        if markdown.count >= 4 {
            Self.blockCache.setObject(CachedMarkdownBlocks(parsed), forKey: key)
        }
        return parsed
    }

    var body: some View {
        let blocks = cachedBlocks
        Group {
            if isStreaming {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        let prev: MarkdownBlock? = index > 0 ? blocks[index - 1] : nil
                        blockView(block)
                            .padding(.top, topSpacing(for: block, after: prev))
                            .streamingSoftAppear(index == blocks.count - 1)
                    }
                }
            } else {
                let segments = Self.coalesceSegments(blocks)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { index, seg in
                        let prevBlock: MarkdownBlock? = index > 0 ? segments[index - 1].lastBlock : nil
                        segmentView(seg)
                            .padding(.top, topSpacing(for: seg.firstBlock, after: prevBlock))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $fullscreenTable) { payload in
            FullscreenTableSheet(payload: payload, theme: theme, linkContext: linkContext)
        }
    }

    private static func isProseMergeable(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .paragraph, .bulletItem, .numberedItem:
            return true
        default:
            return false
        }
    }

    private static func coalesceSegments(_ blocks: [MarkdownBlock]) -> [RenderSegment] {
        var segments: [RenderSegment] = []
        var currentProse: [MarkdownBlock] = []

        func flushProse() {
            guard let first = currentProse.first else { return }
            segments.append(.proseRun(id: first.id, blocks: currentProse, firstBlock: first))
            currentProse.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            if isProseMergeable(block) {
                currentProse.append(block)
            } else {
                flushProse()
                segments.append(.singleBlock(id: block.id, block: block))
            }
        }
        flushProse()
        return segments
    }

    @ViewBuilder
    private func segmentView(_ segment: RenderSegment) -> some View {
        switch segment {
        case .proseRun(_, let runBlocks, _):
            let built = buildCoalescedProseNSAttributed(runBlocks)
            SelectableRichTextView(
                attributedText: built.attributed,
                cacheKey: built.cacheKey,
                maxWidth: max(120, contentWidth),
                shrinkToFitWidth: false,
                tintColor: UIColor(theme.accent),
                onOpenURL: onOpenURL
            )
        case .singleBlock(_, let block):
            selectableSingleBlockView(block)
        }
    }

    @ViewBuilder
    private func selectableSingleBlockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .taskItem(_, let indent, let checked, let text):
            let scaledSize = theme.scaled(16)
            let leadingPad = CGFloat(min(indent, 3)) * 18
            let textW = max(100, contentWidth - leadingPad - 26)
            let built = buildSingleInlineNSAttributed(
                text,
                baseSize: 16,
                weight: .regular,
                textColor: UIColor(checked ? theme.textSecondary : theme.textPrimary),
                lineSpacing: theme.lineSpacing(6.5),
                isBoldContext: false,
                cacheSalt: "task-\(checked ? 1 : 0)"
            )
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: max(13, scaledSize - 1), weight: .medium))
                    .foregroundColor(checked ? theme.accent : theme.textTertiary)
                    .padding(.top, 2.5)
                SelectableRichTextView(
                    attributedText: built.attributed,
                    cacheKey: built.cacheKey,
                    maxWidth: textW,
                    shrinkToFitWidth: false,
                    tintColor: UIColor(theme.accent),
                    onOpenURL: onOpenURL
                )
            }
            .padding(.leading, leadingPad)

        case .blockquote(_, let text):
            let textW = max(100, contentWidth - 14)
            let built = buildSingleInlineNSAttributed(
                text,
                baseSize: 15,
                weight: .regular,
                textColor: UIColor(theme.textSecondary),
                lineSpacing: theme.lineSpacing(5.5),
                isBoldContext: false,
                cacheSalt: "quote"
            )
            SelectableRichTextView(
                attributedText: built.attributed,
                cacheKey: built.cacheKey,
                maxWidth: textW,
                shrinkToFitWidth: false,
                tintColor: UIColor(theme.accent),
                onOpenURL: onOpenURL
            )
            .padding(.leading, 14)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(theme.accent.opacity(0.5))
                    .frame(width: 3),
                alignment: .leading
            )

        case .codeBlock(let id, let language, let code):
            selectableCodeBlockView(id: id, language: language, code: code)

        default:
            blockView(block)
        }
    }

    private func selectableCodeBlockView(id: Int, language: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(theme.textSecondary)
                Spacer()
                Button {
                    Haptic.light()
                    UIPasteboard.general.string = code
                    copiedBlockId = id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        if copiedBlockId == id { copiedBlockId = nil }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedBlockId == id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                        Text(copiedBlockId == id ? "已复制" : "复制")
                            .font(.system(size: 12))
                    }
                    .foregroundColor(copiedBlockId == id ? theme.onlineGreen : theme.textSecondary)
                }
                .buttonStyle(PressScaleButtonStyle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(theme.surfaceElevated.opacity(theme.isDark ? 0.65 : 0.85))

            Divider().background(theme.divider)

            if CodeSyntaxHighlighter.isDiffLanguage(language) {
                DiffBlockView(
                    diffText: code,
                    theme: theme,
                    fontSize: max(11.5, theme.scaled(13))
                )
            } else {
                let codeFontSize = max(12, theme.scaled(13.5))
                let codeFont = UIFont.monospacedSystemFont(ofSize: codeFontSize, weight: .regular)
                let nsCode = CodeSyntaxHighlighter.highlightNSAttributed(
                    code: code,
                    language: language,
                    font: codeFont,
                    lineSpacing: 4,
                    isDark: theme.isDark,
                    isStreaming: false
                )
                let codeKey = "code|\(theme.isDark ? "D" : "L")|\(Int(codeFontSize * 10))|\(language.lowercased())|\(code.hashValue)|\(code.count)"
                ScrollView(.horizontal, showsIndicators: false) {
                    SelectableRichTextView(
                        attributedText: nsCode,
                        cacheKey: codeKey,
                        maxWidth: 65_536,
                        minWidth: max(120, contentWidth - 28),
                        shrinkToFitWidth: true,
                        tintColor: UIColor(theme.accent),
                        onOpenURL: nil
                    )
                    .padding(14)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(theme.codeBlockBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(theme.border, lineWidth: 0.8)
        )
    }

    private func buildCoalescedProseNSAttributed(_ runBlocks: [MarkdownBlock]) -> (attributed: NSAttributedString, cacheKey: String) {
        let result = NSMutableAttributedString()
        var keyHasher = Hasher()
        keyHasher.combine("prose")
        keyHasher.combine(theme.isDark)
        keyHasher.combine(theme.typography.scaleLevel.rawValue)
        keyHasher.combine(theme.typography.fontStyle.rawValue)
        keyHasher.combine(theme.typography.oledDarkWeightStepDown)
        keyHasher.combine(linkContext.baseURL?.absoluteString)
        keyHasher.combine(linkContext.profileName)
        keyHasher.combine(linkContext.sessionId)

        let textPrimaryUI = UIColor(theme.textPrimary)
        let textSecondaryUI = UIColor(theme.textSecondary)
        let textTertiaryUI = UIColor(theme.textTertiary)

        for (idx, block) in runBlocks.enumerated() {
            let prev: MarkdownBlock? = idx > 0 ? runBlocks[idx - 1] : nil
            let spacingBefore: CGFloat = idx == 0 ? 0 : topSpacing(for: block, after: prev)

            let blockAttr: NSMutableAttributedString
            switch block {
            case .heading(_, let level, let text):
                keyHasher.combine("h\(level)")
                keyHasher.combine(text)
                let baseSize: CGFloat = level == 1 ? 22 : (level == 2 ? 19.5 : (level == 3 ? 17 : 16))
                let weight: UIFont.Weight = level <= 2 ? .bold : .semibold
                let para = NSMutableParagraphStyle()
                para.lineSpacing = theme.lineSpacing(level <= 2 ? 5 : 4)
                para.paragraphSpacingBefore = spacingBefore
                blockAttr = Self.makeInlineNSMutableAttributed(
                    text,
                    theme: theme,
                    baseSize: baseSize,
                    baseWeight: weight,
                    textColor: textPrimaryUI,
                    paragraphStyle: para,
                    isBoldContext: true,
                    linkContext: linkContext
                )

            case .paragraph(_, let text):
                keyHasher.combine("p")
                keyHasher.combine(text)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = theme.lineSpacing(6.5)
                para.paragraphSpacingBefore = spacingBefore
                blockAttr = Self.makeInlineNSMutableAttributed(
                    text,
                    theme: theme,
                    baseSize: 16,
                    baseWeight: .regular,
                    textColor: textPrimaryUI,
                    paragraphStyle: para,
                    isBoldContext: false,
                    linkContext: linkContext
                )

            case .bulletItem(_, let indent, let text):
                keyHasher.combine("b\(indent)")
                keyHasher.combine(text)
                let lead = CGFloat(min(indent, 3)) * 18 + 2
                let tabLoc = lead + 15
                let para = NSMutableParagraphStyle()
                para.lineSpacing = theme.lineSpacing(6.5)
                para.paragraphSpacingBefore = spacingBefore
                para.firstLineHeadIndent = lead
                para.headIndent = tabLoc
                para.tabStops = [NSTextTab(textAlignment: .left, location: tabLoc)]

                let bulletGlyph = indent > 0 ? "◦\t" : "•\t"
                let bulletFont = theme.uiFont(16, weight: .semibold)
                blockAttr = NSMutableAttributedString(string: bulletGlyph, attributes: [
                    .font: bulletFont,
                    .foregroundColor: textTertiaryUI,
                    .paragraphStyle: para
                ])
                blockAttr.append(Self.makeInlineNSMutableAttributed(
                    text,
                    theme: theme,
                    baseSize: 16,
                    baseWeight: .regular,
                    textColor: textPrimaryUI,
                    paragraphStyle: para,
                    isBoldContext: false,
                    linkContext: linkContext
                ))

            case .numberedItem(_, let indent, let numberStr, let text):
                keyHasher.combine("n\(indent)\(numberStr)")
                keyHasher.combine(text)
                let lead = CGFloat(min(indent, 3)) * 18
                let tabLoc = lead + max(22, CGFloat(numberStr.count) * 9 + 8)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = theme.lineSpacing(6.5)
                para.paragraphSpacingBefore = spacingBefore
                para.firstLineHeadIndent = lead
                para.headIndent = tabLoc
                para.tabStops = [NSTextTab(textAlignment: .left, location: tabLoc)]

                let numPt = theme.scaled(15.5)
                let numWeight = theme.typography.resolvedUIWeight(.medium, isDark: theme.isDark, size: numPt)
                let numFont = UIFont.monospacedDigitSystemFont(ofSize: numPt, weight: numWeight)
                blockAttr = NSMutableAttributedString(string: "\(numberStr)\t", attributes: [
                    .font: numFont,
                    .foregroundColor: textSecondaryUI,
                    .paragraphStyle: para
                ])
                blockAttr.append(Self.makeInlineNSMutableAttributed(
                    text,
                    theme: theme,
                    baseSize: 16,
                    baseWeight: .regular,
                    textColor: textPrimaryUI,
                    paragraphStyle: para,
                    isBoldContext: false,
                    linkContext: linkContext
                ))

            default:
                blockAttr = NSMutableAttributedString()
            }

            if idx + 1 < runBlocks.count, blockAttr.length > 0 {
                let tailAttrs = blockAttr.attributes(at: blockAttr.length - 1, effectiveRange: nil)
                var nlAttrs: [NSAttributedString.Key: Any] = [:]
                if let p = tailAttrs[.paragraphStyle] { nlAttrs[.paragraphStyle] = p }
                if let f = tailAttrs[.font] { nlAttrs[.font] = f }
                blockAttr.append(NSAttributedString(string: "\n", attributes: nlAttrs))
            }
            result.append(blockAttr)
        }

        let sig = "prose|\(keyHasher.finalize())|\(result.length)"
        return (NSAttributedString(attributedString: result), sig)
    }

    private func buildSingleInlineNSAttributed(
        _ text: String,
        baseSize: CGFloat,
        weight: UIFont.Weight,
        textColor: UIColor,
        lineSpacing: CGFloat,
        isBoldContext: Bool,
        cacheSalt: String
    ) -> (attributed: NSAttributedString, cacheKey: String) {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        let attr = Self.makeInlineNSMutableAttributed(
            text,
            theme: theme,
            baseSize: baseSize,
            baseWeight: weight,
            textColor: textColor,
            paragraphStyle: para,
            isBoldContext: isBoldContext,
            linkContext: linkContext
        )
        var h = Hasher()
        h.combine(cacheSalt)
        h.combine(theme.isDark)
        h.combine(theme.typography.scaleLevel.rawValue)
        h.combine(theme.typography.fontStyle.rawValue)
        h.combine(theme.typography.oledDarkWeightStepDown)
        h.combine(linkContext.baseURL?.absoluteString)
        h.combine(text)
        return (NSAttributedString(attributedString: attr), "\(cacheSalt)|\(h.finalize())|\(attr.length)")
    }

    /// Converts inline Markdown (bold, italic, inline code pills, links, `MEDIA:` rewriting, strikethrough)
    /// into UIKit `NSMutableAttributedString` preserving exact AI-HUB typography & OLED weight step-down.
    private static func makeInlineNSMutableAttributed(
        _ raw: String,
        theme: AppTheme,
        baseSize: CGFloat,
        baseWeight: UIFont.Weight,
        textColor: UIColor,
        paragraphStyle: NSParagraphStyle,
        isBoldContext: Bool,
        linkContext: LinkContext
    ) -> NSMutableAttributedString {
        let cleaned = MarkdownParser.replaceLineBreaks(raw)
        let baseFont = theme.uiFont(baseSize, weight: baseWeight)
        let scaledSize = theme.scaled(baseSize)

        guard let parsed = MarkdownParser.parseInlineAttributed(cleaned, linkContext: linkContext) else {
            return NSMutableAttributedString(string: cleaned, attributes: [
                .font: baseFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraphStyle
            ])
        }

        let boldFont = theme.uiFont(baseSize, weight: .bold)
        let italicFont: UIFont = {
            if let desc = baseFont.fontDescriptor.withSymbolicTraits(baseFont.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                return UIFont(descriptor: desc, size: scaledSize)
            }
            return UIFont.italicSystemFont(ofSize: scaledSize)
        }()
        let boldItalicFont: UIFont = {
            if let desc = boldFont.fontDescriptor.withSymbolicTraits(boldFont.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                return UIFont(descriptor: desc, size: scaledSize)
            }
            return boldFont
        }()

        let codeSize = max(12.0, scaledSize - 2.0)
        let codeWeight = theme.typography.resolvedUIWeight(isBoldContext ? .semibold : .regular, isDark: theme.isDark, size: codeSize)
        let codeFont = UIFont.monospacedSystemFont(ofSize: codeSize, weight: codeWeight)
        let codeBg = UIColor(theme.inlineCodeBackground)
        let linkColor = UIColor(theme.accent)

        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let rawSegment = String(parsed[run.range].characters)
            guard !rawSegment.isEmpty else { continue }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraphStyle
            ]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    attrs[.font] = codeFont
                    attrs[SelectableRichTextView.inlineCodeBackgroundAttributeKey] = codeBg
                } else {
                    let isBold = intent.contains(.stronglyEmphasized)
                    let isItalic = intent.contains(.emphasized)
                    if isBold && isItalic {
                        attrs[.font] = boldItalicFont
                    } else if isBold {
                        attrs[.font] = boldFont
                    } else if isItalic {
                        attrs[.font] = italicFont
                    }
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            let displaySegment: String
            if let url = run.link {
                attrs[.foregroundColor] = linkColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[SelectableRichTextView.customLinkAttributeKey] = url
                let lowerSeg = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowerSeg.hasPrefix("@file:") || lowerSeg.hasPrefix("media:/") {
                    displaySegment = MarkdownParser.displayFilenameForFileRef(rawSegment)
                } else {
                    displaySegment = rawSegment
                }
            } else {
                displaySegment = rawSegment
            }
            out.append(NSAttributedString(string: displaySegment, attributes: attrs))
        }
        return out
    }

    /// Selectable `NSAttributedString` builder for user bubbles with bare intranet/HTTPS/`MEDIA:` linkification.
    static func buildPlainLinkedNSAttributed(
        _ rawInput: String,
        theme: AppTheme,
        linkContext: LinkContext
    ) -> (attributed: NSAttributedString, cacheKey: String) {
        let raw = MarkdownParser.stripAttachedContextFooter(rawInput)
        let baseFont = theme.uiFont(16, weight: .regular)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = theme.lineSpacing(5)
        let textColor = UIColor(theme.textPrimary)
        let linkColor = UIColor(theme.accent)

        let out = NSMutableAttributedString()
        if raw.contains("://")
            || raw.localizedCaseInsensitiveContains("MEDIA:/")
            || raw.localizedCaseInsensitiveContains("@file:") {
            var attr = AttributedString(raw)
            MarkdownParser.applyBareURLDetection(&attr, linkContext: linkContext)
            for run in attr.runs {
                let seg = String(attr[run.range].characters)
                guard !seg.isEmpty else { continue }
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: para
                ]
                let displaySeg: String
                if let url = run.link {
                    attrs[.foregroundColor] = linkColor
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[SelectableRichTextView.customLinkAttributeKey] = url
                    let lowerSeg = seg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if lowerSeg.hasPrefix("@file:") || lowerSeg.hasPrefix("media:/") {
                        displaySeg = MarkdownParser.displayFilenameForFileRef(seg)
                    } else {
                        displaySeg = seg
                    }
                } else {
                    displaySeg = seg
                }
                out.append(NSAttributedString(string: displaySeg, attributes: attrs))
            }
        } else {
            out.append(NSAttributedString(string: raw, attributes: [
                .font: baseFont,
                .foregroundColor: textColor,
                .paragraphStyle: para
            ]))
        }

        var h = Hasher()
        h.combine("user-bubble")
        h.combine(theme.isDark)
        h.combine(theme.typography.scaleLevel.rawValue)
        h.combine(theme.typography.fontStyle.rawValue)
        h.combine(theme.typography.oledDarkWeightStepDown)
        h.combine(linkContext.baseURL?.absoluteString)
        h.combine(raw)
        h.combine(out.string)
        return (NSAttributedString(attributedString: out), "ub|\(h.finalize())|\(out.length)")
    }

    // Generous vertical rhythm calibrated to AI-HUB mobile reading hierarchy
    private func topSpacing(for block: MarkdownBlock, after prev: MarkdownBlock?) -> CGFloat {
        guard let prev = prev else { return 0 }
        let scale = theme.typography.scaleLevel.multiplier
        let base: CGFloat
        switch block {
        case .heading(_, let level, _):
            if level == 1 { base = 24 }
            else if level == 2 { base = 22 }
            else if level == 3 { base = 18 }
            else { base = 14 }
        case .divider:
            base = 18
        case .bulletItem, .taskItem, .numberedItem:
            if prev.isList { base = 10 }
            else if case .heading = prev { base = 10 }
            else { base = 12 }
        case .codeBlock, .table, .image, .fileAttachment:
            if case .heading = prev { base = 10 }
            else { base = 14 }
        case .blockquote:
            base = 12
        case .paragraph:
            if case .heading(_, let level, _) = prev {
                base = level <= 2 ? 10 : 8
            } else if prev.isList {
                base = 14
            } else if case .divider = prev {
                base = 16
            } else if case .table = prev {
                base = 16
            } else if case .codeBlock = prev {
                base = 14
            } else if case .image = prev {
                base = 12
            } else if case .fileAttachment = prev {
                base = 12
            } else {
                base = 14
            }
        }
        return (base * scale).rounded()
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            let baseSize: CGFloat = level == 1 ? 22 : (level == 2 ? 19.5 : (level == 3 ? 17 : 16))
            let scaledSize = theme.scaled(baseSize)
            let weight: Font.Weight = level <= 2 ? .bold : .semibold
            inlineText(text, baseFontSize: scaledSize, isBoldContext: true)
                .font(theme.font(baseSize, weight: weight))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(theme.lineSpacing(level <= 2 ? 5 : 4))
                .fixedSize(horizontal: false, vertical: true)

        case .paragraph(_, let text):
            let scaledSize = theme.scaled(16)
            inlineText(text, baseFontSize: scaledSize, isBoldContext: false)
                .font(theme.font(16))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(theme.lineSpacing(6.5))
                .fixedSize(horizontal: false, vertical: true)

        case .bulletItem(_, let indent, let text):
            let scaledSize = theme.scaled(16)
            HStack(alignment: .top, spacing: 10) {
                if indent > 0 {
                    Circle()
                        .stroke(theme.textTertiary, lineWidth: 1.1)
                        .frame(width: 5, height: 5)
                        .padding(.top, scaledSize * 0.52)
                } else {
                    Circle()
                        .fill(theme.textTertiary)
                        .frame(width: 5.5, height: 5.5)
                        .padding(.top, scaledSize * 0.52)
                }
                inlineText(text, baseFontSize: scaledSize, isBoldContext: false)
                    .font(theme.font(16))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(theme.lineSpacing(6.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(min(indent, 3)) * 18 + 2)

        case .taskItem(_, let indent, let checked, let text):
            let scaledSize = theme.scaled(16)
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: max(13, scaledSize - 1), weight: .medium))
                    .foregroundColor(checked ? theme.accent : theme.textTertiary)
                    .padding(.top, 2.5)
                inlineText(text, baseFontSize: scaledSize, isBoldContext: false)
                    .font(theme.font(16))
                    .foregroundColor(checked ? theme.textSecondary : theme.textPrimary)
                    .lineSpacing(theme.lineSpacing(6.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(min(indent, 3)) * 18)

        case .numberedItem(_, let indent, let index, let text):
            let scaledSize = theme.scaled(16)
            HStack(alignment: .top, spacing: 6) {
                Text(index)
                    .font(theme.font(15.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(theme.textSecondary)
                    .frame(minWidth: 18, alignment: .leading)
                inlineText(text, baseFontSize: scaledSize, isBoldContext: false)
                    .font(theme.font(16))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(theme.lineSpacing(6.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(min(indent, 3)) * 18)

        case .blockquote(_, let text):
            let scaledSize = theme.scaled(15)
            inlineText(text, baseFontSize: scaledSize, isBoldContext: false)
                .font(theme.font(15))
                .foregroundColor(theme.textSecondary)
                .lineSpacing(theme.lineSpacing(5.5))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(theme.accent.opacity(0.5))
                        .frame(width: 3),
                    alignment: .leading
                )
                .fixedSize(horizontal: false, vertical: true)

        case .image(_, let alt, let rawURL):
            let resolvedURL = LinkResolver.resolve(rawURL, context: linkContext)?.absoluteString ?? rawURL
            VStack(alignment: .leading, spacing: 6) {
                if let loader = onLoadImageData {
                    AuthenticatedRemoteImageView(
                        urlString: resolvedURL,
                        theme: theme,
                        isInlineCard: true,
                        cacheScope: linkContext.cacheScope,
                        loadData: loader,
                        onPreview: { img in
                            onPreviewImage?(img)
                        }
                    )
                }
                if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(alt)
                        .font(.system(size: 12.5))
                        .foregroundColor(theme.textTertiary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .fileAttachment(_, let rawRef, let filePath):
            fileAttachmentCardView(rawRef: rawRef, filePath: filePath)

        case .codeBlock(let id, let language, let code):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.isEmpty ? "code" : language)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(theme.textSecondary)
                    Spacer()
                    Button {
                        Haptic.light()
                        UIPasteboard.general.string = code
                        copiedBlockId = id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            if copiedBlockId == id { copiedBlockId = nil }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedBlockId == id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11))
                            Text(copiedBlockId == id ? "已复制" : "复制")
                                .font(.system(size: 12))
                        }
                        .foregroundColor(copiedBlockId == id ? theme.onlineGreen : theme.textSecondary)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.surfaceElevated.opacity(theme.isDark ? 0.65 : 0.85))

                Divider().background(theme.divider)

                if CodeSyntaxHighlighter.isDiffLanguage(language) {
                    DiffBlockView(
                        diffText: code,
                        theme: theme,
                        fontSize: max(11.5, theme.scaled(13))
                    )
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(CodeSyntaxHighlighter.highlight(
                            code: code,
                            language: language,
                            isDark: theme.isDark,
                            isStreaming: isStreaming
                        ))
                        .font(.system(size: max(12, theme.scaled(13.5)), design: .monospaced))
                        .lineSpacing(4)
                        .padding(14)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .background(theme.codeBlockBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(theme.border, lineWidth: 0.8)
            )

        case .table(_, let headers, let rows):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer()
                    Button {
                        Haptic.light()
                        let payload = FullscreenTablePayload(headers: headers, rows: rows)
                        if let onOpenFullscreenTable = onOpenFullscreenTable {
                            onOpenFullscreenTable(payload)
                        } else {
                            fullscreenTable = payload
                        }
                    } label: {
                        Text("全屏查看")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.accent)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                }

                let minTotalWidth = max(240, contentWidth)
                ScrollView(.horizontal, showsIndicators: false) {
                    tableGrid(headers: headers, rows: rows, minTotalWidth: minTotalWidth)
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(theme.isDark ? theme.sunken : Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(theme.divider, lineWidth: 0.8)
                )
            }

        case .divider:
            Rectangle()
                .fill(theme.divider)
                .frame(height: 0.8)
                .frame(maxWidth: .infinity)
        }
    }

    private func fileAttachmentCardView(rawRef: String, filePath: String) -> some View {
        let nsPath = filePath as NSString
        let resolvedName = MarkdownParser.displayFilenameForFileRef(rawRef)
        let filename = resolvedName.isEmpty
            ? (nsPath.lastPathComponent.isEmpty ? filePath : nsPath.lastPathComponent)
            : resolvedName
        let dirPath = nsPath.deletingLastPathComponent
        let ext = nsPath.pathExtension.lowercased()
        let (iconName, badgeColor) = Self.fileIconAndColor(forExtension: ext, accent: theme.accent)

        return Button {
            Haptic.light()
            if let resolved = LinkResolver.resolve(rawRef, context: linkContext) {
                onOpenURL?(resolved)
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(badgeColor.opacity(theme.isDark ? 0.18 : 0.12))
                    Image(systemName: iconName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(badgeColor)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 3) {
                    Text(filename)
                        .font(theme.font(14.5, weight: .semibold, scalable: false))
                        .foregroundColor(theme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if !ext.isEmpty {
                            Text(ext.uppercased())
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(badgeColor)
                        }
                        if !dirPath.isEmpty && dirPath != "." && dirPath != "/" {
                            Text(dirPath)
                                .font(.system(size: 11.5))
                                .foregroundColor(theme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: 6)

                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(theme.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(theme.border, lineWidth: 0.8)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressScaleButtonStyle(pressedScale: 0.985))
        .contextMenu {
            Button {
                if let resolved = LinkResolver.resolve(rawRef, context: linkContext) {
                    onOpenURL?(resolved)
                }
            } label: {
                Label("下载文件", systemImage: "arrow.down.circle")
            }
            Button {
                UIPasteboard.general.string = filePath
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
        }
    }

    private static func fileIconAndColor(forExtension ext: String, accent: Color) -> (String, Color) {
        switch ext {
        case "ppt", "pptx", "key":
            return ("rectangle.on.rectangle.angled", Color(hex: 0xF97316))
        case "pdf":
            return ("doc.richtext.fill", Color(hex: 0xEF4444))
        case "doc", "docx", "pages", "rtf":
            return ("doc.text.fill", Color(hex: 0x3B82F6))
        case "xls", "xlsx", "csv", "numbers":
            return ("tablecells.fill", Color(hex: 0x10B981))
        case "zip", "tar", "gz", "tgz", "7z", "rar":
            return ("doc.zipper", Color(hex: 0x8B5CF6))
        case "mp3", "wav", "m4a", "aac", "ogg", "flac":
            return ("waveform", Color(hex: 0xEC4899))
        case "mp4", "mov", "mkv", "webm", "avi":
            return ("film.fill", Color(hex: 0x6366F1))
        case "md", "txt", "json", "yaml", "yml", "xml", "log", "py", "swift", "js", "ts", "sh":
            return ("doc.plaintext.fill", accent)
        default:
            return ("doc.fill", accent)
        }
    }

    private func computeColumnWidths(headers: [String], rows: [[String]], colCount: Int, minTotalWidth: CGFloat) -> [CGFloat] {
        var raw = (0..<colCount).map { c -> CGFloat in
            var maxLen = c < headers.count ? visualLength(headers[c]) : 4
            for row in rows where c < row.count {
                let cell = MarkdownParser.replaceLineBreaks(row[c])
                for seg in cell.components(separatedBy: "\n") {
                    maxLen = max(maxLen, visualLength(seg))
                }
            }
            return min(230, max(84, CGFloat(maxLen) * 8.2 + 28))
        }
        let sum = raw.reduce(0, +)
        if sum > 0 && sum < minTotalWidth {
            let scale = minTotalWidth / sum
            raw = raw.map { $0 * scale }
        }
        return raw
    }

    private func visualLength(_ text: String) -> Int {
        var total = 0
        for scalar in text.unicodeScalars {
            total += (scalar.value > 0x2E80) ? 2 : 1
        }
        return total
    }

    private func tableGrid(headers: [String], rows: [[String]], minTotalWidth: CGFloat) -> some View {
        let colCount = max(1, max(headers.count, rows.map { $0.count }.max() ?? 1))
        let widths = computeColumnWidths(headers: headers, rows: rows, colCount: colCount, minTotalWidth: minTotalWidth)
        let totalWidth = widths.reduce(0, +)
        let headerSize = theme.scaled(14)
        let cellSize = theme.scaled(14.5)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<colCount, id: \.self) { c in
                    let cell = c < headers.count ? headers[c] : ""
                    inlineText(cell, baseFontSize: headerSize, isBoldContext: true)
                        .font(theme.font(14, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .frame(width: widths[c], alignment: .leading)
                }
            }
            .frame(width: totalWidth, alignment: .leading)
            .background(theme.isDark ? Color.white.opacity(0.045) : theme.sunken)

            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Rectangle()
                    .fill(theme.divider)
                    .frame(width: totalWidth, height: 0.7)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { c in
                        let cell = c < row.count ? MarkdownParser.replaceLineBreaks(row[c]) : ""
                        inlineText(cell, baseFontSize: cellSize, isBoldContext: false)
                            .font(theme.font(14.5))
                            .foregroundColor(theme.textPrimary)
                            .lineSpacing(theme.lineSpacing(4))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .frame(width: widths[c], alignment: .leading)
                    }
                }
                .frame(width: totalWidth, alignment: .leading)
            }
        }
        .frame(width: totalWidth, alignment: .leading)
    }

    // MARK: - Inline Markdown (Fast Pure SwiftUI Text with MEDIA: / Intranet Link Auto-Detection)

    private func inlineText(_ raw: String, baseFontSize: CGFloat, isBoldContext: Bool) -> Text {
        Self.renderInlineText(
            raw,
            theme: theme,
            baseFontSize: baseFontSize,
            isBoldContext: isBoldContext,
            isStreaming: isStreaming,
            linkContext: linkContext
        )
    }

    static func renderInlineText(
        _ raw: String,
        theme: AppTheme,
        baseFontSize: CGFloat,
        isBoldContext: Bool,
        isStreaming: Bool = false,
        linkContext: LinkContext = .empty
    ) -> Text {
        let cleaned = MarkdownParser.replaceLineBreaks(raw)
        let typoKey = "\(theme.typography.scaleLevel.rawValue)-\(theme.typography.fontStyle.rawValue)-\(theme.typography.oledDarkWeightStepDown ? 1 : 0)"
        let ctxKey = "\(linkContext.baseURL?.absoluteString ?? "")|\(linkContext.profileName)|\(linkContext.sessionId ?? "")"
        let cacheKey = "\(theme.isDark ? "D" : "L")|\(typoKey)|\(ctxKey)|\(Int(baseFontSize * 10))|\(isBoldContext ? "B" : "R")|\(cleaned)" as NSString
        if !isStreaming, let hit = inlineCache.object(forKey: cacheKey) {
            return Text(hit.attr)
        }

        if var attr = MarkdownParser.parseInlineAttributed(cleaned, linkContext: linkContext) {
            let codeSize = max(12.0, baseFontSize - 2.0)
            let codeWeight = theme.typography.resolvedWeight(isBoldContext ? .semibold : .regular, isDark: theme.isDark, size: codeSize)
            let boldFont = theme.font(baseFontSize, weight: .bold, scalable: false)
            let codeRanges = attr.runs.compactMap { $0.inlinePresentationIntent?.contains(.code) == true ? $0.range : nil }
            let boldRanges = attr.runs.compactMap { run -> Range<AttributedString.Index>? in
                guard let intent = run.inlinePresentationIntent else { return nil }
                if intent.contains(.code) { return nil }
                return intent.contains(.stronglyEmphasized) ? run.range : nil
            }
            let linkRanges = attr.runs.compactMap { $0.link != nil ? $0.range : nil }
            for range in boldRanges {
                attr[range].swiftUI.font = boldFont
            }
            for range in codeRanges {
                attr[range].swiftUI.font = .system(size: codeSize, weight: codeWeight, design: .monospaced)
                attr[range].swiftUI.backgroundColor = theme.inlineCodeBackground
            }
            for range in linkRanges {
                attr[range].swiftUI.foregroundColor = theme.accent
                attr[range].swiftUI.underlineStyle = .single
            }
            if !isStreaming && cleaned.count >= 2 && cleaned.count < 2000 {
                inlineCache.setObject(CachedInlineAttr(attr), forKey: cacheKey)
            }
            return Text(attr)
        }
        return Text(cleaned)
    }

    /// Ultra-fast pure SwiftUI `Text` builder for user bubbles with bare intranet/HTTPS URL linkification.
    static func renderPlainLinkedText(_ raw: String, theme: AppTheme, linkContext: LinkContext) -> Text {
        guard raw.contains("://") || raw.localizedCaseInsensitiveContains("MEDIA:/") else {
            return Text(raw)
        }
        var attr = AttributedString(raw)
        MarkdownParser.applyBareURLDetection(&attr, linkContext: linkContext)
        let linkRanges = attr.runs.compactMap { $0.link != nil ? $0.range : nil }
        for range in linkRanges {
            attr[range].swiftUI.foregroundColor = theme.accent
            attr[range].swiftUI.underlineStyle = .single
        }
        return Text(attr)
    }
}

struct FullscreenTableSheet: View {
    let payload: FullscreenTablePayload
    let theme: AppTheme
    var linkContext: LinkContext = .empty
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            ScrollView([.horizontal, .vertical]) {
                let colCount = max(1, max(payload.headers.count, payload.rows.map { $0.count }.max() ?? 1))
                let headerSize = theme.scaled(14)
                let cellSize = theme.scaled(14.5)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<colCount, id: \.self) { c in
                            let text = c < payload.headers.count ? payload.headers[c] : ""
                            MarkdownRendererView.renderInlineText(
                                text,
                                theme: theme,
                                baseFontSize: headerSize,
                                isBoldContext: true,
                                linkContext: linkContext
                            )
                            .font(theme.font(14, weight: .semibold))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: 200, alignment: .leading)
                            .padding(12)
                        }
                    }
                    .background(theme.surfaceElevated)

                    ForEach(Array(payload.rows.enumerated()), id: \.offset) { _, row in
                        Divider().background(theme.divider)
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(0..<colCount, id: \.self) { c in
                                let cell = c < row.count ? row[c] : ""
                                MarkdownRendererView.renderInlineText(
                                    cell,
                                    theme: theme,
                                    baseFontSize: cellSize,
                                    isBoldContext: false,
                                    linkContext: linkContext
                                )
                                .font(theme.font(14.5))
                                .foregroundColor(theme.textPrimary)
                                .lineSpacing(theme.lineSpacing(4))
                                .frame(width: 200, alignment: .leading)
                                .padding(12)
                            }
                        }
                    }
                }
                .padding(12)
            }
            .background(theme.background.ignoresSafeArea())
            .navigationTitle("表格详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

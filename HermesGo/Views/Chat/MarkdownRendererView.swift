import SwiftUI
import UIKit

enum MarkdownBlock: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
    case taskItem(id: Int, indent: Int, checked: Bool, text: String)
    case numberedItem(id: Int, indent: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case codeBlock(id: Int, language: String, code: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case divider(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .bulletItem(let id, _, _),
             .taskItem(let id, _, _, _),
             .numberedItem(let id, _, _, _),
             .blockquote(let id, _),
             .codeBlock(let id, _, _),
             .table(let id, _, _),
             .divider(let id):
            return id
        }
    }

    var isList: Bool {
        switch self {
        case .bulletItem, .taskItem, .numberedItem: return true
        default: return false
        }
    }
}

struct FullscreenTablePayload: Identifiable {
    let id = UUID()
    let headers: [String]
    let rows: [[String]]
}

private final class CachedMarkdownBlocks: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

private final class CachedInlineAttr: NSObject {
    let attr: AttributedString
    init(_ attr: AttributedString) { self.attr = attr }
}

/// AI-HUB calibrated mobile-first Markdown renderer with budgeted syntax highlighting,
/// OLED weight compensation, native partial text selection, intranet/external link detection,
/// task lists, and cached block/inline parsing for silky 120Hz scrolling.
struct MarkdownRendererView: View, Equatable {
    let markdown: String
    let theme: AppTheme
    var contentWidth: CGFloat = max(280, UIScreen.main.bounds.width - 36)
    var isStreaming: Bool = false
    var baseURL: URL? = nil
    var onOpenURL: ((URL) -> Void)? = nil

    @Environment(\.openURL) private var environmentOpenURL
    @State private var fullscreenTable: FullscreenTablePayload?
    @State private var copiedBlockId: Int?

    static func == (lhs: MarkdownRendererView, rhs: MarkdownRendererView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.theme == rhs.theme
            && abs(lhs.contentWidth - rhs.contentWidth) < 0.5
            && lhs.isStreaming == rhs.isStreaming
            && lhs.baseURL == rhs.baseURL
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

    private static let nsAttrCache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 800
        return c
    }()

    private static let cjkBoldRegex = try? NSRegularExpression(pattern: #"\*\*([^\*\n]+?)\*\*"#)
    private static let brRegex = try? NSRegularExpression(pattern: #"(?i)<br\s*/?>"#)
    private static let mdLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]\n]+)\]\(([^)\n]+)\)"#)
    private static let bareURLRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>()\[\]'"，。！？；：、]+"#)

    private var cachedBlocks: [MarkdownBlock] {
        // Bypass block cache while streaming so transient deltas never evict settled history messages.
        if isStreaming {
            return Self.parse(markdown)
        }
        let key = markdown as NSString
        if let hit = Self.blockCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = Self.parse(markdown)
        if markdown.count >= 4 {
            Self.blockCache.setObject(CachedMarkdownBlocks(parsed), forKey: key)
        }
        return parsed
    }

    var body: some View {
        let blocks = cachedBlocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                let prev: MarkdownBlock? = index > 0 ? blocks[index - 1] : nil
                blockView(block)
                    .padding(.top, topSpacing(for: block, after: prev))
                    .streamingSoftAppear(isStreaming && index == blocks.count - 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $fullscreenTable) { payload in
            FullscreenTableSheet(payload: payload, theme: theme, baseURL: baseURL)
        }
    }

    private func handleOpenURL(_ url: URL) {
        if let handler = onOpenURL {
            handler(url)
        } else {
            environmentOpenURL(url)
        }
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
        case .codeBlock, .table:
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
            } else {
                base = 14
            }
        }
        return (base * scale).rounded()
    }

    @ViewBuilder
    private func renderedRichText(
        _ raw: String,
        baseSize: CGFloat,
        weight: Font.Weight = .regular,
        uiWeight: UIFont.Weight = .regular,
        lineSpacingBase: CGFloat,
        textColor: Color,
        isBoldContext: Bool = false,
        maxWidth: CGFloat
    ) -> some View {
        let scaledSize = theme.scaled(baseSize)
        if isStreaming {
            inlineText(raw, baseFontSize: scaledSize, isBoldContext: isBoldContext)
                .font(theme.font(baseSize, weight: weight))
                .foregroundColor(textColor)
                .lineSpacing(theme.lineSpacing(lineSpacingBase))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let nsAttr = Self.renderNSAttributedText(
                raw,
                theme: theme,
                baseSize: baseSize,
                uiWeight: uiWeight,
                lineSpacingBase: lineSpacingBase,
                textColor: textColor,
                isBoldContext: isBoldContext,
                baseURL: baseURL
            )
            SelectableAttributedText(
                attributedText: nsAttr,
                maxWidth: max(100, maxWidth),
                linkTintColor: UIColor(theme.accent),
                onOpenURL: handleOpenURL
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            let baseSize: CGFloat = level == 1 ? 22 : (level == 2 ? 19.5 : (level == 3 ? 17 : 16))
            let weight: Font.Weight = level <= 2 ? .bold : .semibold
            let uiWeight: UIFont.Weight = level <= 2 ? .bold : .semibold
            renderedRichText(
                text,
                baseSize: baseSize,
                weight: weight,
                uiWeight: uiWeight,
                lineSpacingBase: level <= 2 ? 5 : 4,
                textColor: theme.textPrimary,
                isBoldContext: true,
                maxWidth: contentWidth
            )

        case .paragraph(_, let text):
            renderedRichText(
                text,
                baseSize: 16,
                lineSpacingBase: 6.5,
                textColor: theme.textPrimary,
                isBoldContext: false,
                maxWidth: contentWidth
            )

        case .bulletItem(_, let indent, let text):
            let scaledSize = theme.scaled(16)
            let leadPad = CGFloat(min(indent, 3)) * 18 + 2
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
                renderedRichText(
                    text,
                    baseSize: 16,
                    lineSpacingBase: 6.5,
                    textColor: theme.textPrimary,
                    isBoldContext: false,
                    maxWidth: contentWidth - leadPad - 16
                )
            }
            .padding(.leading, leadPad)

        case .taskItem(_, let indent, let checked, let text):
            let scaledSize = theme.scaled(16)
            let leadPad = CGFloat(min(indent, 3)) * 18
            let iconSize = max(13, scaledSize - 1)
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundColor(checked ? theme.accent : theme.textTertiary)
                    .padding(.top, 2.5)
                renderedRichText(
                    text,
                    baseSize: 16,
                    lineSpacingBase: 6.5,
                    textColor: checked ? theme.textSecondary : theme.textPrimary,
                    isBoldContext: false,
                    maxWidth: contentWidth - leadPad - iconSize - 12
                )
            }
            .padding(.leading, leadPad)

        case .numberedItem(_, let indent, let index, let text):
            let leadPad = CGFloat(min(indent, 3)) * 18
            HStack(alignment: .top, spacing: 6) {
                Text(index)
                    .font(theme.font(15.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(theme.textSecondary)
                    .frame(minWidth: 18, alignment: .leading)
                renderedRichText(
                    text,
                    baseSize: 16,
                    lineSpacingBase: 6.5,
                    textColor: theme.textPrimary,
                    isBoldContext: false,
                    maxWidth: contentWidth - leadPad - 26
                )
            }
            .padding(.leading, leadPad)

        case .blockquote(_, let text):
            renderedRichText(
                text,
                baseSize: 15,
                lineSpacingBase: 5.5,
                textColor: theme.textSecondary,
                isBoldContext: false,
                maxWidth: contentWidth - 14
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
            .fixedSize(horizontal: false, vertical: true)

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
                        .textSelection(.enabled)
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
                        fullscreenTable = FullscreenTablePayload(headers: headers, rows: rows)
                    } label: {
                        Text("全屏查看")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.accent)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                }

                // Stretch narrow tables to full available width (fixes right-side header band overhang)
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

    private func computeColumnWidths(headers: [String], rows: [[String]], colCount: Int, minTotalWidth: CGFloat) -> [CGFloat] {
        var raw = (0..<colCount).map { c -> CGFloat in
            var maxLen = c < headers.count ? visualLength(headers[c]) : 4
            for row in rows where c < row.count {
                let cell = Self.replaceLineBreaks(row[c])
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
                        let cell = c < row.count ? Self.replaceLineBreaks(row[c]) : ""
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

    // MARK: - Inline Markdown (SwiftUI Streaming Path + UIKit Selectable NSAttributedString Path)

    private func inlineText(_ raw: String, baseFontSize: CGFloat, isBoldContext: Bool) -> Text {
        Self.renderInlineText(
            raw,
            theme: theme,
            baseFontSize: baseFontSize,
            isBoldContext: isBoldContext,
            isStreaming: isStreaming,
            baseURL: baseURL
        )
    }

    static func renderInlineText(
        _ raw: String,
        theme: AppTheme,
        baseFontSize: CGFloat,
        isBoldContext: Bool,
        isStreaming: Bool = false,
        baseURL: URL? = nil
    ) -> Text {
        let cleaned = replaceLineBreaks(raw)
        let typoKey = "\(theme.typography.scaleLevel.rawValue)-\(theme.typography.fontStyle.rawValue)-\(theme.typography.oledDarkWeightStepDown ? 1 : 0)"
        let hostKey = baseURL?.host ?? ""
        let cacheKey = "\(theme.isDark ? "D" : "L")|\(typoKey)|\(hostKey)|\(Int(baseFontSize * 10))|\(isBoldContext ? "B" : "R")|\(cleaned)" as NSString
        if !isStreaming, let hit = inlineCache.object(forKey: cacheKey) {
            return Text(hit.attr)
        }

        if var attr = parseInlineAttributed(cleaned, baseURL: baseURL) {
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

    /// Builds a cached UIKit `NSAttributedString` for `SelectableAttributedText` preserving OLED weights,
    /// CJK bold fallback, non-breaking inline code pills, line spacing, and auto-detected intranet/external links.
    static func renderNSAttributedText(
        _ raw: String,
        theme: AppTheme,
        baseSize: CGFloat,
        uiWeight: UIFont.Weight,
        lineSpacingBase: CGFloat,
        textColor: Color,
        isBoldContext: Bool,
        baseURL: URL?
    ) -> NSAttributedString {
        let cleaned = replaceLineBreaks(raw)
        let typoKey = "\(theme.typography.scaleLevel.rawValue)-\(theme.typography.fontStyle.rawValue)-\(theme.typography.oledDarkWeightStepDown ? 1 : 0)"
        let hostKey = baseURL?.host ?? ""
        let colorKey = textColor == theme.textSecondary ? "S" : "P"
        let cacheKey = "NS|\(theme.isDark ? "D" : "L")|\(typoKey)|\(hostKey)|\(colorKey)|\(Int(baseSize * 10))|\(Int(lineSpacingBase * 10))|\(isBoldContext ? "B" : "R")|\(cleaned)" as NSString
        if let hit = nsAttrCache.object(forKey: cacheKey) {
            return hit
        }

        let scaledSize = theme.scaled(baseSize)
        let baseFont = theme.uiFont(baseSize, weight: uiWeight)
        let boldFont = theme.uiFont(baseSize, weight: .bold)
        let italicFont: UIFont = {
            if let desc = baseFont.fontDescriptor.withSymbolicTraits(.traitItalic) {
                return UIFont(descriptor: desc, size: scaledSize)
            }
            return baseFont
        }()
        let codeSize = max(12.0, scaledSize - 2.0)
        let codeFont = theme.uiFont(codeSize, weight: isBoldContext ? .semibold : .regular, monospaced: true, scalable: false)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = theme.lineSpacing(lineSpacingBase)
        paragraph.lineBreakMode = .byWordWrapping

        let baseColor = UIColor(textColor)
        let codeBg = UIColor(theme.inlineCodeBackground)
        let accentColor = UIColor(theme.accent)

        let result = NSMutableAttributedString()
        if let parsed = parseInlineAttributed(cleaned, baseURL: baseURL) {
            for run in parsed.runs {
                let text = String(parsed[run.range].characters)
                guard !text.isEmpty else { continue }
                let intent = run.inlinePresentationIntent ?? []
                var attrs: [NSAttributedString.Key: Any] = [
                    .paragraphStyle: paragraph,
                    .foregroundColor: baseColor,
                    .font: baseFont
                ]
                if intent.contains(.code) {
                    attrs[.font] = codeFont
                    attrs[.backgroundColor] = codeBg
                } else if intent.contains(.stronglyEmphasized) {
                    attrs[.font] = boldFont
                } else if intent.contains(.emphasized) {
                    attrs[.font] = italicFont
                }
                if let link = run.link {
                    attrs[.link] = link
                    attrs[.foregroundColor] = accentColor
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                result.append(NSAttributedString(string: text, attributes: attrs))
            }
        } else {
            result.append(NSAttributedString(string: cleaned, attributes: [
                .font: baseFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraph
            ]))
        }

        if cleaned.count >= 2 && cleaned.count < 3000 {
            nsAttrCache.setObject(result, forKey: cacheKey)
        }
        return result
    }

    /// Plain-text selectable `NSAttributedString` builder for user bubbles (with bare LAN/HTTPS URL auto-linking).
    static func renderPlainSelectableText(
        _ raw: String,
        theme: AppTheme,
        baseSize: CGFloat = 16,
        lineSpacingBase: CGFloat = 5,
        baseURL: URL? = nil
    ) -> NSAttributedString {
        let baseFont = theme.uiFont(baseSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = theme.lineSpacing(lineSpacingBase)
        paragraph.lineBreakMode = .byWordWrapping

        let mutable = NSMutableAttributedString(string: raw, attributes: [
            .font: baseFont,
            .foregroundColor: UIColor(theme.textPrimary),
            .paragraphStyle: paragraph
        ])

        if let regex = bareURLRegex {
            let ns = raw as NSString
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let candidate = ns.substring(with: m.range)
                if let resolved = LinkResolver.resolve(candidate, baseURL: baseURL) {
                    mutable.addAttributes([
                        .link: resolved,
                        .foregroundColor: UIColor(theme.accent),
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ], range: m.range)
                }
            }
        }
        return mutable
    }

    private static func parseInlineAttributed(_ cleaned: String, baseURL: URL?) -> AttributedString? {
        let normalizedLinks = normalizeMarkdownLinks(cleaned, baseURL: baseURL)
        let prepared = prepareInlineMarkdown(normalizedLinks)
        guard var attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) else {
            return nil
        }
        // Normalize any relative/unencoded link that survived CommonMark parsing
        let existingLinks = attr.runs.compactMap { run -> (Range<AttributedString.Index>, URL)? in
            guard let url = run.link else { return nil }
            return (run.range, url)
        }
        for (range, url) in existingLinks {
            if let resolved = LinkResolver.resolve(url.absoluteString, baseURL: baseURL) {
                attr[range].link = resolved
            }
        }
        applyFallbackCJKInlineEmphasis(&attr)
        applyBareURLDetection(&attr, baseURL: baseURL)
        return attr
    }

    /// Normalizes `[label](rawTarget)` links (relative `/api/...`, bare `192.168.x.x:...`, spaces/CJK filenames)
    /// before CommonMark parsing so intranet download links always become tappable `.link` runs.
    private static func normalizeMarkdownLinks(_ input: String, baseURL: URL?) -> String {
        guard input.contains("]("), let regex = mdLinkRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            guard match.numberOfRanges == 3 else { continue }
            let urlRange = match.range(at: 2)
            let rawTarget = ns.substring(with: urlRange)
            if let resolved = LinkResolver.resolve(rawTarget, baseURL: baseURL) {
                let replacement = resolved.absoluteString
                if replacement != rawTarget {
                    mutable.replaceCharacters(in: urlRange, with: replacement)
                }
            }
        }
        return mutable as String
    }

    /// Auto-linkifies bare `http://` / `https://` URLs (including LAN IPs & custom ports) outside code spans.
    private static func applyBareURLDetection(_ attr: inout AttributedString, baseURL: URL?) {
        let plain = String(attr.characters)
        guard plain.contains("://"), let regex = bareURLRegex else { return }
        let ns = plain as NSString
        let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard let strRange = Range(match.range, in: plain) else { continue }
            let rawCandidate = String(plain[strRange])
            guard let resolved = LinkResolver.resolve(rawCandidate, baseURL: baseURL) else { continue }
            // Trim trailing punctuation from highlighted range to match resolved URL cleanly
            var trimmedLen = rawCandidate.count
            while trimmedLen > 0 {
                let sub = String(rawCandidate.prefix(trimmedLen))
                if LinkResolver.resolve(sub, baseURL: baseURL)?.absoluteString == resolved.absoluteString {
                    let prev = trimmedLen - 1
                    if prev > 0, let prevResolved = LinkResolver.resolve(String(rawCandidate.prefix(prev)), baseURL: baseURL),
                       prevResolved.absoluteString == resolved.absoluteString {
                        trimmedLen = prev
                        continue
                    }
                    break
                }
                break
            }
            let startOff = plain.distance(from: plain.startIndex, to: strRange.lowerBound)
            let endOff = startOff + trimmedLen
            let attrStart = attr.index(attr.startIndex, offsetByCharacters: startOff)
            let attrEnd = attr.index(attr.startIndex, offsetByCharacters: endOff)
            let alreadyCodeOrLink = attr[attrStart..<attrEnd].runs.contains {
                $0.inlinePresentationIntent?.contains(.code) == true || $0.link != nil
            }
            if !alreadyCodeOrLink {
                attr[attrStart..<attrEnd].link = resolved
            }
        }
    }

    /// Wraps single-backtick inline code spans with Narrow No-Break Space (`U+202F`) for clean pill breathing room,
    /// while properly skipping backslash-escaped backticks (`\``) and multi-backtick spans (`` ``...`` ``).
    private static func prepareInlineMarkdown(_ input: String) -> String {
        guard input.contains("`") else { return input }
        let chars = Array(input)
        let n = chars.count
        var result = ""
        result.reserveCapacity(n + 16)
        var i = 0

        while i < n {
            // Preserve escaped characters (including `\``) verbatim
            if chars[i] == "\\" && i + 1 < n {
                result.append(chars[i])
                result.append(chars[i + 1])
                i += 2
                continue
            }

            if chars[i] == "`" {
                let tickStart = i
                while i < n && chars[i] == "`" { i += 1 }
                let tickCount = i - tickStart

                // Find matching closing run of exact length `tickCount`
                var scan = i
                var matchStart: Int? = nil
                while scan < n {
                    if chars[scan] == "`" {
                        let runStart = scan
                        while scan < n && chars[scan] == "`" { scan += 1 }
                        if scan - runStart == tickCount {
                            matchStart = runStart
                            break
                        }
                    } else {
                        scan += 1
                    }
                }

                if let closeStart = matchStart, closeStart > i {
                    let inner = chars[i..<closeStart]
                    let hasNewline = inner.contains("\n")
                    if tickCount == 1 && !hasNewline {
                        // Use Narrow No-Break Space (U+202F) so CoreText never breaks line right after leading pad
                        result.append("`\u{202F}")
                        result.append(contentsOf: inner)
                        result.append("\u{202F}`")
                    } else {
                        // Preserve multi-backtick span untouched so CommonMark strips outer delimiters accurately
                        result.append(contentsOf: chars[tickStart..<(closeStart + tickCount)])
                    }
                    i = closeStart + tickCount
                    continue
                } else {
                    // Unclosed backtick run -> emit verbatim
                    result.append(contentsOf: chars[tickStart..<i])
                    continue
                }
            }

            result.append(chars[i])
            i += 1
        }
        return result
    }

    private static func applyFallbackCJKInlineEmphasis(_ attr: inout AttributedString) {
        let plain = String(attr.characters)
        guard plain.contains("**"), let regex = cjkBoldRegex else { return }
        let ns = plain as NSString
        let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            guard match.numberOfRanges == 2,
                  let fullRange = Range(match.range, in: plain),
                  let innerRange = Range(match.range(at: 1), in: plain) else {
                continue
            }
            let fullStartOff = plain.distance(from: plain.startIndex, to: fullRange.lowerBound)
            let fullEndOff = plain.distance(from: plain.startIndex, to: fullRange.upperBound)
            let innerStartOff = plain.distance(from: plain.startIndex, to: innerRange.lowerBound)
            let innerEndOff = plain.distance(from: plain.startIndex, to: innerRange.upperBound)
            let attrFullStart = attr.index(attr.startIndex, offsetByCharacters: fullStartOff)
            let attrFullEnd = attr.index(attr.startIndex, offsetByCharacters: fullEndOff)
            let attrInnerStart = attr.index(attr.startIndex, offsetByCharacters: innerStartOff)
            let attrInnerEnd = attr.index(attr.startIndex, offsetByCharacters: innerEndOff)
            // Skip matches inside code spans
            let isCode = attr[attrFullStart..<attrFullEnd].runs.contains { $0.inlinePresentationIntent?.contains(.code) == true }
            if isCode { continue }
            var inner = AttributedString(attr[attrInnerStart..<attrInnerEnd])
            var intent = inner.inlinePresentationIntent ?? []
            intent.insert(.stronglyEmphasized)
            inner.inlinePresentationIntent = intent
            attr.replaceSubrange(attrFullStart..<attrFullEnd, with: inner)
        }
    }

    static func replaceLineBreaks(_ input: String) -> String {
        guard input.contains("<"), let regex = brRegex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "\n")
    }

    // MARK: - Block Parser

    static func parse(_ source: String) -> [MarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var i = 0
        var nextId = 0

        func makeId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        func leadingSpaces(_ s: String) -> Int {
            var count = 0
            for ch in s {
                if ch == " " { count += 1 }
                else if ch == "\t" { count += 2 }
                else { break }
            }
            return count
        }

        func isTaskStart(_ trimmed: String) -> (checked: Bool, body: String)? {
            let prefixes: [(String, Bool)] = [
                ("- [ ] ", false), ("* [ ] ", false),
                ("- [x] ", true), ("- [X] ", true),
                ("* [x] ", true), ("* [X] ", true)
            ]
            for (p, checked) in prefixes {
                if trimmed.hasPrefix(p) {
                    return (checked, String(trimmed.dropFirst(p.count)))
                }
            }
            return nil
        }

        func isNumberedStart(_ trimmed: String) -> (index: String, body: String)? {
            guard let dotIdx = trimmed.firstIndex(of: "."), dotIdx > trimmed.startIndex else { return nil }
            let prefix = trimmed[..<dotIdx]
            let rest = trimmed[trimmed.index(after: dotIdx)...]
            guard prefix.count <= 3, prefix.allSatisfy({ $0.isNumber }), rest.first == " " else { return nil }
            return ("\(prefix).", String(rest.dropFirst()))
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                i += 1
                var codeLines: [String] = []
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.codeBlock(id: makeId(), language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider(id: makeId()))
                i += 1
                continue
            }

            // Headings (H1–H4)
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let level = min(4, hashes.count)
                let after = trimmed.dropFirst(hashes.count)
                if after.first == " " {
                    blocks.append(.heading(id: makeId(), level: level, text: String(after.dropFirst())))
                    i += 1
                    continue
                }
            }

            // Table (header + separator row)
            if trimmed.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rl = lines[i].trimmingCharacters(in: .whitespaces)
                    if rl.isEmpty || !rl.contains("|") { break }
                    rows.append(splitTableRow(rl))
                    i += 1
                }
                blocks.append(.table(id: makeId(), headers: headers, rows: rows))
                continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                var quoteLines: [String] = []
                while i < lines.count {
                    let ql = lines[i].trimmingCharacters(in: .whitespaces)
                    if ql.hasPrefix("> ") {
                        quoteLines.append(String(ql.dropFirst(2)))
                    } else if ql == ">" {
                        quoteLines.append("")
                    } else {
                        break
                    }
                    i += 1
                }
                blocks.append(.blockquote(id: makeId(), text: quoteLines.joined(separator: "\n")))
                continue
            }

            // Task list item (`- [ ]` / `- [x]`)
            if let task = isTaskStart(trimmed) {
                let indent = leadingSpaces(line) / 2
                blocks.append(.taskItem(id: makeId(), indent: indent, checked: task.checked, text: task.body))
                i += 1
                continue
            }

            // Bullet item (supports nested indentation)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                let indent = leadingSpaces(line) / 2
                blocks.append(.bulletItem(id: makeId(), indent: indent, text: String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Numbered item
            if let num = isNumberedStart(trimmed) {
                let indent = leadingSpaces(line) / 2
                blocks.append(.numberedItem(id: makeId(), indent: indent, index: num.index, text: num.body))
                i += 1
                continue
            }

            // Paragraph (collect consecutive plain lines)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextTrim = lines[i].trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty || nextTrim.hasPrefix("```") || nextTrim.hasPrefix("#")
                    || isTaskStart(nextTrim) != nil
                    || nextTrim.hasPrefix("- ") || nextTrim.hasPrefix("* ") || nextTrim.hasPrefix("• ")
                    || nextTrim.hasPrefix("> ") || nextTrim == "---" || nextTrim == "***" || nextTrim == "___"
                    || isNumberedStart(nextTrim) != nil {
                    break
                }
                if nextTrim.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]) {
                    break
                }
                paraLines.append(lines[i])
                i += 1
            }
            blocks.append(.paragraph(id: makeId(), text: paraLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

struct FullscreenTableSheet: View {
    let payload: FullscreenTablePayload
    let theme: AppTheme
    var baseURL: URL? = nil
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
                                baseURL: baseURL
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
                                    baseURL: baseURL
                                )
                                .font(theme.font(14.5))
                                .foregroundColor(theme.textPrimary)
                                .lineSpacing(theme.lineSpacing(4))
                                .textSelection(.enabled)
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

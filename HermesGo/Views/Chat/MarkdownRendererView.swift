import SwiftUI
import UIKit

enum MarkdownBlock: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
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
        case .bulletItem, .numberedItem: return true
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

/// DSH-inspired mobile-first Markdown renderer with cached block & inline parsing for silky iOS 15 scrolling.
struct MarkdownRendererView: View, Equatable {
    let markdown: String
    let theme: AppTheme
    var contentWidth: CGFloat = max(280, UIScreen.main.bounds.width - 36)
    var isStreaming: Bool = false
    @State private var fullscreenTable: FullscreenTablePayload?
    @State private var copiedBlockId: Int?

    static func == (lhs: MarkdownRendererView, rhs: MarkdownRendererView) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.theme.isDark == rhs.theme.isDark
            && abs(lhs.contentWidth - rhs.contentWidth) < 0.5
            && lhs.isStreaming == rhs.isStreaming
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

    private static let cjkBoldRegex = try? NSRegularExpression(pattern: #"\*\*([^\*\n]+?)\*\*"#)
    private static let brRegex = try? NSRegularExpression(pattern: #"(?i)<br\s*/?>"#)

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
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $fullscreenTable) { payload in
            FullscreenTableSheet(payload: payload, theme: theme)
        }
    }

    // Generous vertical rhythm calibrated to DSH mobile reading hierarchy
    private func topSpacing(for block: MarkdownBlock, after prev: MarkdownBlock?) -> CGFloat {
        guard let prev = prev else { return 0 }
        switch block {
        case .heading(_, let level, _):
            if level == 1 { return 24 }
            if level == 2 { return 22 }
            if level == 3 { return 18 }
            return 14
        case .divider:
            return 18
        case .bulletItem, .numberedItem:
            if prev.isList { return 10 }
            if case .heading = prev { return 10 }
            return 12
        case .codeBlock, .table:
            if case .heading = prev { return 10 }
            return 14
        case .blockquote:
            return 12
        case .paragraph:
            if case .heading(_, let level, _) = prev {
                return level <= 2 ? 10 : 8
            }
            if prev.isList { return 14 }
            if case .divider = prev { return 16 }
            if case .table = prev { return 16 }
            if case .codeBlock = prev { return 14 }
            return 14
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            let size: CGFloat = level == 1 ? 22 : (level == 2 ? 19.5 : (level == 3 ? 17 : 16))
            let weight: Font.Weight = level <= 2 ? .bold : .semibold
            inlineText(text, baseFontSize: size, isBoldContext: true)
                .font(.system(size: size, weight: weight))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(level <= 2 ? 5 : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

        case .paragraph(_, let text):
            inlineText(text, baseFontSize: 16, isBoldContext: false)
                .font(.system(size: 16))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(6.5)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

        case .bulletItem(_, let indent, let text):
            HStack(alignment: .top, spacing: 10) {
                if indent > 0 {
                    Circle()
                        .stroke(theme.textTertiary, lineWidth: 1.1)
                        .frame(width: 5, height: 5)
                        .padding(.top, 8.5)
                } else {
                    Circle()
                        .fill(theme.textTertiary)
                        .frame(width: 5.5, height: 5.5)
                        .padding(.top, 8.5)
                }
                inlineText(text, baseFontSize: 16, isBoldContext: false)
                    .font(.system(size: 16))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(6.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(min(indent, 3)) * 18 + 2)

        case .numberedItem(_, let indent, let index, let text):
            HStack(alignment: .top, spacing: 6) {
                Text(index)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .frame(minWidth: 18, alignment: .leading)
                inlineText(text, baseFontSize: 16, isBoldContext: false)
                    .font(.system(size: 16))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(6.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(min(indent, 3)) * 18)

        case .blockquote(_, let text):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(theme.textTertiary.opacity(0.45))
                    .frame(width: 3)
                inlineText(text, baseFontSize: 15, isBoldContext: false)
                    .font(.system(size: 15))
                    .foregroundColor(theme.textSecondary)
                    .lineSpacing(5.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)

        case .codeBlock(let id, let language, let code):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.isEmpty ? "code" : language)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(theme.textSecondary)
                    Spacer()
                    Button {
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
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.surfaceElevated.opacity(0.75))

                Divider().background(theme.divider)

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(size: 13.5, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(14)
                }
                .fixedSize(horizontal: false, vertical: true)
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
                        fullscreenTable = FullscreenTablePayload(headers: headers, rows: rows)
                    } label: {
                        Text("全屏查看")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                // Stretch narrow tables to full available width (fixes right-side header band overhang)
                let minTotalWidth = max(240, contentWidth)
                ScrollView(.horizontal, showsIndicators: false) {
                    tableGrid(headers: headers, rows: rows, minTotalWidth: minTotalWidth)
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(theme.isDark ? Color(hex: 0x16171B) : Color(hex: 0xFAFAFB))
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
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<colCount, id: \.self) { c in
                    let cell = c < headers.count ? headers[c] : ""
                    inlineText(cell, baseFontSize: 14, isBoldContext: true)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .frame(width: widths[c], alignment: .leading)
                }
            }
            .frame(width: totalWidth, alignment: .leading)
            .background(theme.isDark ? Color.white.opacity(0.04) : Color(hex: 0xF3F4F6))

            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Rectangle()
                    .fill(theme.divider)
                    .frame(width: totalWidth, height: 0.7)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { c in
                        let cell = c < row.count ? Self.replaceLineBreaks(row[c]) : ""
                        inlineText(cell, baseFontSize: 14.5, isBoldContext: false)
                            .font(.system(size: 14.5))
                            .foregroundColor(theme.textPrimary)
                            .lineSpacing(4)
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

    // MARK: - Inline Markdown (with CJK punctuation bold fix & subtle DSH inline code pill)

    private func inlineText(_ raw: String, baseFontSize: CGFloat, isBoldContext: Bool) -> Text {
        let cleaned = Self.replaceLineBreaks(raw)
        let cacheKey = "\(theme.isDark ? "D" : "L")|\(Int(baseFontSize * 10))|\(isBoldContext ? "B" : "R")|\(cleaned)" as NSString
        if let hit = Self.inlineCache.object(forKey: cacheKey) {
            return Text(hit.attr)
        }

        // Pad inline backtick spans with thin space so background tint has clean breathing room like DSH
        let prepared = Self.prepareInlineMarkdown(cleaned)
        if var attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            let codeSize = max(12.5, baseFontSize - 2.0)
            let codeRanges = attr.runs.compactMap { $0.inlinePresentationIntent?.contains(.code) == true ? $0.range : nil }
            let linkRanges = attr.runs.compactMap { $0.link != nil ? $0.range : nil }
            for range in codeRanges {
                attr[range].swiftUI.font = .system(size: codeSize, weight: isBoldContext ? .semibold : .regular, design: .monospaced)
                attr[range].swiftUI.backgroundColor = theme.inlineCodeBackground
            }
            for range in linkRanges {
                attr[range].swiftUI.foregroundColor = theme.accent
                attr[range].swiftUI.underlineStyle = .single
            }
            // Fix leftover literal **「...」** / **（...）** that CommonMark flanking rules skipped
            Self.applyFallbackCJKInlineEmphasis(&attr)
            if !isStreaming && cleaned.count >= 2 && cleaned.count < 2000 {
                Self.inlineCache.setObject(CachedInlineAttr(attr), forKey: cacheKey)
            }
            return Text(attr)
        }
        return Text(cleaned)
    }

    private static func prepareInlineMarkdown(_ input: String) -> String {
        guard input.contains("`") else { return input }
        // Wrap single-backtick inline code contents with thin spaces without touching escaped backticks
        var result = ""
        result.reserveCapacity(input.count + 16)
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "`" {
                let next = input.index(after: i)
                if let close = input[next...].firstIndex(of: "`"), close > next {
                    let inner = input[next..<close]
                    if !inner.contains("\n") && !inner.isEmpty {
                        result.append("`\u{2009}")
                        result.append(contentsOf: inner)
                        result.append("\u{2009}`")
                        i = input.index(after: close)
                        continue
                    }
                }
            }
            result.append(input[i])
            i = input.index(after: i)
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

    private static func replaceLineBreaks(_ input: String) -> String {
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
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            ScrollView([.horizontal, .vertical]) {
                let colCount = max(1, max(payload.headers.count, payload.rows.map { $0.count }.max() ?? 1))
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(0..<colCount, id: \.self) { c in
                            Text(c < payload.headers.count ? payload.headers[c] : "")
                                .font(.system(size: 14, weight: .semibold))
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
                                let cell = c < row.count ? row[c].replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "<br/>", with: "\n") : ""
                                Text(cell)
                                    .font(.system(size: 14.5))
                                    .foregroundColor(theme.textPrimary)
                                    .lineSpacing(4)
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

import SwiftUI
import UIKit

enum MarkdownBlock: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, text: String)
    case numberedItem(id: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case codeBlock(id: Int, language: String, code: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case divider(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .bulletItem(let id, _),
             .numberedItem(let id, _, _),
             .blockquote(let id, _),
             .codeBlock(let id, _, _),
             .table(let id, _, _),
             .divider(let id):
            return id
        }
    }
}

struct FullscreenTablePayload: Identifiable {
    let id = UUID()
    let headers: [String]
    let rows: [[String]]
}

struct MarkdownRendererView: View {
    let markdown: String
    let theme: AppTheme
    @State private var fullscreenTable: FullscreenTablePayload?
    @State private var copiedBlockId: Int?

    var body: some View {
        let blocks = Self.parse(markdown)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                blockView(block)
            }
        }
        .sheet(item: $fullscreenTable) { payload in
            FullscreenTableSheet(payload: payload, theme: theme)
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            inlineText(text)
                .font(.system(size: level == 1 ? 20 : (level == 2 ? 17.5 : 15.5), weight: .bold))
                .foregroundColor(theme.textPrimary)
                .padding(.top, level == 1 ? 8 : 5)
                .padding(.bottom, 1)

        case .paragraph(_, let text):
            inlineText(text)
                .font(.system(size: 15.5))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(4.5)
                .fixedSize(horizontal: false, vertical: true)

        case .bulletItem(_, let text):
            HStack(alignment: .top, spacing: 8) {
                Text("•")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(theme.textSecondary)
                    .padding(.top, 1)
                inlineText(text)
                    .font(.system(size: 15))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 4)

        case .numberedItem(_, let index, let text):
            HStack(alignment: .top, spacing: 6) {
                Text(index)
                    .font(.system(size: 14.5, weight: .medium, design: .monospaced))
                    .foregroundColor(theme.textSecondary)
                    .padding(.top, 1)
                inlineText(text)
                    .font(.system(size: 15))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 2)

        case .blockquote(_, let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(theme.accent.opacity(0.6))
                    .frame(width: 3)
                inlineText(text)
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 3)

        case .codeBlock(let id, let language, let code):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.isEmpty ? "code" : language)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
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
                                .font(.system(size: 11.5))
                        }
                        .foregroundColor(copiedBlockId == id ? theme.onlineGreen : theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.surfaceElevated.opacity(0.7))

                Divider().background(theme.divider)

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                        .textSelection(.enabled)
                        .padding(12)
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
                        fullscreenTable = FullscreenTablePayload(headers: headers, rows: rows)
                    } label: {
                        Text("全屏查看")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    tableGrid(headers: headers, rows: rows)
                }
                .background(theme.surface.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(theme.border, lineWidth: 0.8)
                )
            }

        case .divider:
            Divider().background(theme.divider).padding(.vertical, 4)
        }
    }

    private func computeColumnWidths(headers: [String], rows: [[String]], colCount: Int) -> [CGFloat] {
        (0..<colCount).map { c in
            var maxLen = c < headers.count ? visualLength(headers[c]) : 4
            for row in rows {
                if c < row.count {
                    maxLen = max(maxLen, visualLength(row[c].replacingOccurrences(of: "<br>", with: " ")))
                }
            }
            return min(210, max(82, CGFloat(maxLen) * 7.8 + 26))
        }
    }

    private func visualLength(_ text: String) -> Int {
        var total = 0
        for scalar in text.unicodeScalars {
            total += (scalar.value > 0x2E80) ? 2 : 1
        }
        return total
    }

    private func tableGrid(headers: [String], rows: [[String]]) -> some View {
        let colCount = max(headers.count, rows.map { $0.count }.max() ?? 1)
        let widths = computeColumnWidths(headers: headers, rows: rows, colCount: colCount)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<colCount, id: \.self) { c in
                    let cell = c < headers.count ? headers[c] : ""
                    inlineText(cell)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: widths[c], alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                }
            }
            .background(theme.surfaceElevated.opacity(0.55))

            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Divider().background(theme.divider)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { c in
                        let cell = c < row.count ? row[c].replacingOccurrences(of: "<br>", with: "\n") : ""
                        inlineText(cell)
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: widths[c], alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                }
            }
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let cleaned = raw.replacingOccurrences(of: "<br>", with: "\n")
        if var attr = try? AttributedString(
            markdown: cleaned,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            for run in attr.runs {
                if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                    attr[run.range].swiftUI.backgroundColor = theme.inlineCodeBackground
                }
            }
            return Text(attr)
        }
        return Text(cleaned)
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

            // Headings
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let level = min(3, hashes.count)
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

            // Bullet item
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                blocks.append(.bulletItem(id: makeId(), text: String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Numbered item
            if let dotIdx = trimmed.firstIndex(of: "."), dotIdx > trimmed.startIndex {
                let prefix = trimmed[..<dotIdx]
                let rest = trimmed[trimmed.index(after: dotIdx)...]
                if prefix.allSatisfy({ $0.isNumber }) && rest.first == " " {
                    blocks.append(.numberedItem(id: makeId(), index: "\(prefix).", text: String(rest.dropFirst())))
                    i += 1
                    continue
                }
            }

            // Paragraph (collect consecutive plain lines)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextTrim = lines[i].trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty || nextTrim.hasPrefix("```") || nextTrim.hasPrefix("#")
                    || nextTrim.hasPrefix("- ") || nextTrim.hasPrefix("* ")
                    || nextTrim.hasPrefix("> ") || nextTrim == "---" {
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
                let colCount = max(payload.headers.count, payload.rows.map { $0.count }.max() ?? 1)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(0..<colCount, id: \.self) { c in
                            Text(c < payload.headers.count ? payload.headers[c] : "")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(theme.textSecondary)
                                .frame(width: 200, alignment: .leading)
                                .padding(12)
                        }
                    }
                    .background(theme.surfaceElevated)

                    ForEach(Array(payload.rows.enumerated()), id: \.offset) { _, row in
                        Divider().background(theme.divider)
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(0..<colCount, id: \.self) { c in
                                let cell = c < row.count ? row[c].replacingOccurrences(of: "<br>", with: "\n") : ""
                                Text(cell)
                                    .font(.system(size: 14))
                                    .foregroundColor(theme.textPrimary)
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

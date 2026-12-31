import AgentAppCore
import Foundation

// MARK: - Pure Markdown AST & Block/Inline Parser (Separated from UI Rendering for Direct Unit Testing)

enum MarkdownBlock: Identifiable, Equatable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
    case taskItem(id: Int, indent: Int, checked: Bool, text: String)
    case numberedItem(id: Int, indent: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case codeBlock(id: Int, language: String, code: String)
    case image(id: Int, alt: String, url: String)
    case fileAttachment(id: Int, rawRef: String, filePath: String)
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
             .image(let id, _, _),
             .fileAttachment(let id, _, _),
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

struct FullscreenTablePayload: Identifiable, Equatable {
    let id = UUID()
    let headers: [String]
    let rows: [[String]]
}

enum MarkdownParser {
    private static let cjkBoldRegex = try? NSRegularExpression(pattern: #"\*\*([^\*\n]+?)\*\*"#)
    private static let brRegex = try? NSRegularExpression(pattern: #"(?i)<br\s*/?>"#)
    private static let mdImageRegex = try? NSRegularExpression(pattern: #"!\[([^\]\n]*)\]\(((?:[^()\n]|\([^()\n]*\))+)\)"#)
    private static let mdLinkRegex = try? NSRegularExpression(pattern: #"(?<!!)\[([^\]\n]+)\]\(((?:[^()\n]|\([^()\n]*\))+)\)"#)
    /// Matches `https://...`, `http://...`, `MEDIA:/...`, and `@file:...` (including balanced parentheses
    /// like `(6)`, balanced brackets like `[终稿]`, and quoted `@file:"/path with spaces/a (1).pptx"`).
    private static let bareURLRegex = try? NSRegularExpression(
        pattern: #"(?:(?i:@file):"[^"\n]+"|(?:https?://|(?i:MEDIA):/|(?i:@file):)(?:[^\s<>'"，。！？；：、()\[\]]+|\([^\s<>'"，。！？；：、()]*\)|\[[^\s<>'"，。！？；：、\[\]]*\])+)"#
    )
    private static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff"
    ]
    private static let stagedPrefixRegex = try? NSRegularExpression(pattern: #"^web-[0-9a-fA-F]{16}-"#)
    /// Matches Hermes Gateway's model-facing `--- Attached Context ---` / `--- Context Warnings ---`
    /// footer appended to persisted user messages with `@file:` / `@folder:` references.
    private static let attachedContextFooterRegex = try? NSRegularExpression(
        pattern: #"(?:^|\n)--- (?:Attached Context ---[ \t]*\r?\n\s*(?:(?:📄|🧾|📎|📁|🌐|📌|🖼\uFE0F?|🎵|🎬|🔊)\s+|@(?:file|folder|url|image|tool|terminal):)|Context Warnings ---[ \t]*\r?\n\s*- )"#
    )
    private static let summaryFileRefRegex = try? NSRegularExpression(
        pattern: #"(?:(?i:@file|@image):"[^"\n]+"|(?:(?i:MEDIA):/|(?i:@file|@image):)(?:[^\s<>'"，。！？；：、()\[\]]+|\([^\s<>'"，。！？；：、()]*\)|\[[^\s<>'"，。！？；：、\[\]]*\])+)"#
    )
    private static let contextRefExtractRegex = try? NSRegularExpression(
        pattern: #"@(?:file|folder|url|image|tool|terminal):(?:"[^"\n]+"|'[^'\n]+'|`[^`\n]+`|\S+)"#
    )
    private static let filenameMapLock = NSLock()
    private static let filenameMapDefaultsKey = "hermesgo.uploadedFilenameMap.v1"
    private static var uploadedFilenameMap: [String: String] = {
        (UserDefaults.standard.dictionary(forKey: "hermesgo.uploadedFilenameMap.v1") as? [String: String]) ?? [:]
    }()

    /// Remembers the user's original display filename (e.g. `双11.mp3`, `报告.docx`) keyed by the server's
    /// unique staged basename (e.g. `web-3f47ed8014307ba4-attachment.docx`) so bubbles show the true filename
    /// even when upstream sanitizes non-ASCII filenames on disk.
    static func recordUploadedFilename(serverPathOrRef: String, originalFilename: String) {
        let cleanOriginal = originalFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOriginal.isEmpty else { return }
        let key = rawBasename(fromFileRef: serverPathOrRef)
        guard !key.isEmpty else { return }
        filenameMapLock.lock()
        if uploadedFilenameMap.count >= 256 {
            let keepKeys = Array(uploadedFilenameMap.keys.suffix(128))
            var trimmed: [String: String] = [:]
            for k in keepKeys { trimmed[k] = uploadedFilenameMap[k] }
            uploadedFilenameMap = trimmed
        }
        uploadedFilenameMap[key] = cleanOriginal
        let snapshot = uploadedFilenameMap
        filenameMapLock.unlock()
        UserDefaults.standard.set(snapshot, forKey: filenameMapDefaultsKey)
    }

    static func removeRecordedUploadedFilename(serverPathOrRef: String) {
        let key = rawBasename(fromFileRef: serverPathOrRef)
        guard !key.isEmpty else { return }
        filenameMapLock.lock()
        uploadedFilenameMap.removeValue(forKey: key)
        let snapshot = uploadedFilenameMap
        filenameMapLock.unlock()
        UserDefaults.standard.set(snapshot, forKey: filenameMapDefaultsKey)
    }

    private static func rawBasename(fromFileRef rawRef: String) -> String {
        var s = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        if lower.hasPrefix("@file:") {
            s = String(s.dropFirst(6))
        } else if lower.hasPrefix("media:") {
            s = String(s.dropFirst(6))
        } else if lower.hasPrefix("@image:") {
            s = String(s.dropFirst(7))
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2 && ((s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'"))) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (s as NSString).lastPathComponent
    }

    /// Extracts clean `文件名.扩展名` from `@file:...` / `MEDIA:...` references:
    /// prefers the recorded original filename when present, otherwise strips directory components
    /// and Hermes's `web-<16hex>-` staging prefix.
    static func displayFilenameForFileRef(_ rawRef: String) -> String {
        let base = rawBasename(fromFileRef: rawRef)
        guard !base.isEmpty else { return rawRef }
        filenameMapLock.lock()
        let recorded = uploadedFilenameMap[base]
        filenameMapLock.unlock()
        if let recorded = recorded, !recorded.isEmpty {
            return recorded
        }
        if let regex = stagedPrefixRegex {
            let range = NSRange(location: 0, length: (base as NSString).length)
            let stripped = regex.stringByReplacingMatches(in: base, range: range, withTemplate: "")
            if !stripped.isEmpty {
                return stripped
            }
        }
        return base
    }

    /// Strips Hermes Gateway's model-facing `--- Attached Context ---` / `--- Context Warnings ---`
    /// footer appended to persisted user turns with `@file:` attachments (mirroring official Desktop
    /// `hydration.ts`), while preserving any `@file:` ref omitted from older backends' prose.
    static func stripAttachedContextFooter(_ text: String) -> String {
        guard text.contains("--- Attached Context ---") || text.contains("--- Context Warnings ---"),
              let regex = attachedContextFooterRegex else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        // Pick first match outside triple-backtick code fences (falling back to first match).
        var chosenLoc: Int? = nil
        for m in matches {
            let prefix = ns.substring(to: m.range.location)
            let fenceCount = prefix.components(separatedBy: "```").count - 1
            if fenceCount % 2 == 0 {
                chosenLoc = m.range.location
                break
            }
        }
        let cutLoc = chosenLoc ?? matches[0].range.location
        let visibleText = ns.substring(to: cutLoc).trimmingCharacters(in: .whitespacesAndNewlines)
        let footer = ns.substring(from: cutLoc)

        var missingRefs: [String] = []
        if let refRegex = contextRefExtractRegex {
            let footerNS = footer as NSString
            var seen = Set<String>()
            for m in refRegex.matches(in: footer, range: NSRange(location: 0, length: footerNS.length)) {
                let ref = footerNS.substring(with: m.range)
                guard ref.lowercased().hasPrefix("@file:"), seen.insert(ref).inserted else { continue }
                if !visibleText.contains(ref) {
                    missingRefs.append(ref)
                }
            }
        }
        if missingRefs.isEmpty {
            return visibleText
        }
        if visibleText.isEmpty {
            return missingRefs.joined(separator: "\n")
        }
        return "\(missingRefs.joined(separator: "\n"))\n\(visibleText)"
    }

    /// Rewrites `@file:` / `MEDIA:/` / `@image:` paths and strips `--- Attached Context ---` in
    /// session titles & previews so file-only conversations show `双11.mp3` instead of `@file:.hermes/...`.
    static func humanizeFileRefsInSummary(_ raw: String) -> String {
        let cleaned = stripAttachedContextFooter(raw)
        guard cleaned.localizedCaseInsensitiveContains("@file:")
            || cleaned.localizedCaseInsensitiveContains("media:/")
            || cleaned.localizedCaseInsensitiveContains("@image:"),
              let regex = summaryFileRefRegex else {
            return cleaned
        }
        let ns = cleaned as NSString
        let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return cleaned }
        let mutable = NSMutableString(string: cleaned)
        for m in matches.reversed() {
            let token = ns.substring(with: m.range)
            let friendly = displayFilenameForFileRef(token)
            mutable.replaceCharacters(in: m.range, with: friendly)
        }
        return (mutable as String)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Inline Normalization & Parsing

    static func replaceLineBreaks(_ input: String) -> String {
        guard input.contains("<"), let regex = brRegex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "\n")
    }

    static func parseInlineAttributed(_ cleaned: String, linkContext: LinkContext) -> AttributedString? {
        let normalizedLinks = normalizeMarkdownLinks(cleaned, linkContext: linkContext)
        let prepared = prepareInlineMarkdown(normalizedLinks)
        guard var attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) else {
            return nil
        }
        // Rewrite any surviving `MEDIA:` / relative / unencoded link into a real HTTP(S) URL
        let existingLinks = attr.runs.compactMap { run -> (Range<AttributedString.Index>, URL)? in
            guard let url = run.link else { return nil }
            return (run.range, url)
        }
        for (range, url) in existingLinks {
            if let resolved = LinkResolver.resolve(url.absoluteString, context: linkContext) {
                attr[range].link = resolved
            }
        }
        applyFallbackCJKInlineEmphasis(&attr)
        applyBareURLDetection(&attr, linkContext: linkContext)
        return attr
    }

    /// Rewrites `[label](MEDIA:/...)`, relative `/api/...`, bare `192.168.x.x:...`, and CJK/space URLs
    /// before CommonMark parsing so every intranet & gateway download link opens reliably on tap.
    static func normalizeMarkdownLinks(_ input: String, linkContext: LinkContext) -> String {
        guard input.contains("]("), let regex = mdLinkRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            guard match.numberOfRanges == 3 else { continue }
            let urlRange = match.range(at: 2)
            let rawTarget = ns.substring(with: urlRange)
            if let resolved = LinkResolver.resolve(rawTarget, context: linkContext) {
                let replacement = resolved.absoluteString
                if replacement != rawTarget {
                    mutable.replaceCharacters(in: urlRange, with: replacement)
                }
            }
        }
        return mutable as String
    }

    /// Auto-linkifies bare `http://`, `https://`, `MEDIA:/...`, and `@file:...` strings outside code spans.
    static func applyBareURLDetection(_ attr: inout AttributedString, linkContext: LinkContext) {
        let plain = String(attr.characters)
        guard plain.contains("://")
            || plain.localizedCaseInsensitiveContains("media:/")
            || plain.localizedCaseInsensitiveContains("@file:"),
              let regex = bareURLRegex else { return }
        let ns = plain as NSString
        let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard let strRange = Range(match.range, in: plain) else { continue }
            let rawCandidate = String(plain[strRange])
            guard let resolved = LinkResolver.resolve(rawCandidate, context: linkContext) else { continue }
            var trimmedLen = rawCandidate.count
            while trimmedLen > 0 {
                let sub = String(rawCandidate.prefix(trimmedLen))
                if LinkResolver.resolve(sub, context: linkContext)?.absoluteString == resolved.absoluteString {
                    let prev = trimmedLen - 1
                    if prev > 0, let prevResolved = LinkResolver.resolve(String(rawCandidate.prefix(prev)), context: linkContext),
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
    static func prepareInlineMarkdown(_ input: String) -> String {
        guard input.contains("`") else { return input }
        let chars = Array(input)
        let n = chars.count
        var result = ""
        result.reserveCapacity(n + 16)
        var i = 0

        while i < n {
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
                        result.append("`\u{202F}")
                        result.append(contentsOf: inner)
                        result.append("\u{202F}`")
                    } else {
                        result.append(contentsOf: chars[tickStart..<(closeStart + tickCount)])
                    }
                    i = closeStart + tickCount
                    continue
                } else {
                    result.append(contentsOf: chars[tickStart..<i])
                    continue
                }
            }

            result.append(chars[i])
            i += 1
        }
        return result
    }

    static func applyFallbackCJKInlineEmphasis(_ attr: inout AttributedString) {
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
            let isCode = attr[attrFullStart..<attrFullEnd].runs.contains { $0.inlinePresentationIntent?.contains(.code) == true }
            if isCode { continue }
            var inner = AttributedString(attr[attrInnerStart..<attrInnerEnd])
            var intent = inner.inlinePresentationIntent ?? []
            intent.insert(.stronglyEmphasized)
            inner.inlinePresentationIntent = intent
            attr.replaceSubrange(attrFullStart..<attrFullEnd, with: inner)
        }
    }

    // MARK: - Block Parser (With Inline/Standalone `![alt](MEDIA:/...)` Image Extraction)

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

        func parseStandaloneMediaOrFileRef(_ trimmed: String) -> (rawRef: String, filePath: String, isImage: Bool)? {
            let lower = trimmed.lowercased()
            let rawAfterPrefix: String
            if lower.hasPrefix("media:") {
                rawAfterPrefix = String(trimmed.dropFirst(6))
            } else if lower.hasPrefix("@file:") {
                rawAfterPrefix = String(trimmed.dropFirst(6))
            } else {
                return nil
            }
            var path = rawAfterPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.count >= 2 && ((path.hasPrefix("\"") && path.hasSuffix("\"")) || (path.hasPrefix("'") && path.hasSuffix("'"))) {
                path = String(path.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !path.isEmpty, (path.hasPrefix("/") || lower.hasPrefix("@file:")) else { return nil }
            // Standalone file paths never contain sentence-ending Chinese punctuation followed by more prose
            guard !path.contains("\n") else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            return (trimmed, path, imageFileExtensions.contains(ext))
        }

        func appendParagraphSplittingImages(_ text: String) {
            guard text.contains("!["), let regex = mdImageRegex else {
                blocks.append(.paragraph(id: makeId(), text: text))
                return
            }
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else {
                blocks.append(.paragraph(id: makeId(), text: text))
                return
            }
            var cursor = 0
            for m in matches {
                if m.range.location > cursor {
                    let before = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !before.isEmpty {
                        blocks.append(.paragraph(id: makeId(), text: before))
                    }
                }
                let alt = ns.substring(with: m.range(at: 1))
                let url = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                blocks.append(.image(id: makeId(), alt: alt, url: url))
                cursor = m.range.location + m.range.length
            }
            if cursor < ns.length {
                let after = ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    blocks.append(.paragraph(id: makeId(), text: after))
                }
            }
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

            // Standalone `MEDIA:/path/to/file.pptx` or `@file:/path/to/file.pdf` line -> direct clickable file card (or image)
            if let ref = parseStandaloneMediaOrFileRef(trimmed) {
                if ref.isImage && trimmed.lowercased().hasPrefix("media:") {
                    let fname = (ref.filePath as NSString).lastPathComponent
                    blocks.append(.image(id: makeId(), alt: fname, url: ref.rawRef))
                } else {
                    blocks.append(.fileAttachment(id: makeId(), rawRef: ref.rawRef, filePath: ref.filePath))
                }
                i += 1
                continue
            }

            // Paragraph (collect consecutive plain lines, splitting out any `![alt](url)` image blocks)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextTrim = lines[i].trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty || nextTrim.hasPrefix("```") || nextTrim.hasPrefix("#")
                    || isTaskStart(nextTrim) != nil
                    || nextTrim.hasPrefix("- ") || nextTrim.hasPrefix("* ") || nextTrim.hasPrefix("• ")
                    || nextTrim.hasPrefix("> ") || nextTrim == "---" || nextTrim == "***" || nextTrim == "___"
                    || isNumberedStart(nextTrim) != nil
                    || parseStandaloneMediaOrFileRef(nextTrim) != nil {
                    break
                }
                if nextTrim.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]) {
                    break
                }
                paraLines.append(lines[i])
                i += 1
            }
            appendParagraphSplittingImages(paraLines.joined(separator: "\n"))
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

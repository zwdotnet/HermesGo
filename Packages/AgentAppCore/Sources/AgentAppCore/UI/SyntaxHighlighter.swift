import SwiftUI
import UIKit

// MARK: - Zero-Dependency Budgeted Syntax Highlighter (Calibrated to AI-HUB 8-Token Palette)

private final class CachedHighlightedCode: NSObject {
    let attributed: AttributedString
    init(_ attributed: AttributedString) { self.attributed = attributed }
}

public enum CodeSyntaxHighlighter {
    /// Aligned with AI-HUB `HIGHLIGHT_SCAN_BUDGET = 250_000` and mobile frame-budget cap.
    public static let scanBudget: Int = 250_000
    public static let maxHighlightLength: Int = 24_000

    public enum TokenKind {
        case plain
        case keyword
        case string
        case comment
        case constant
        case parameter
        case function
        case number
    }

    private struct Palette {
        let plain: Color
        let keyword: Color
        let string: Color
        let comment: Color
        let constant: Color
        let parameter: Color
        let function: Color
        let number: Color

        func color(for kind: TokenKind) -> Color {
            switch kind {
            case .plain: return plain
            case .keyword: return keyword
            case .string: return string
            case .comment: return comment
            case .constant: return constant
            case .parameter: return parameter
            case .function: return function
            case .number: return number
            }
        }
    }

    // Exact AI-HUB `TOKEN_COLORS` & `DEFAULT_CODE_FG` (Dark)
    private static let darkPalette = Palette(
        plain: Color(hex: 0xF9FAFB),
        keyword: Color(hex: 0xFAA2C1),
        string: Color(hex: 0x69DB7C),
        comment: Color(hex: 0xADB5BD),
        constant: Color(hex: 0x4DABF7),
        parameter: Color(hex: 0xFFA94D),
        function: Color(hex: 0xB197FC),
        number: Color(hex: 0x8CE99A)
    )

    // Exact AI-HUB `LIGHT_TOKEN_COLORS` & `LIGHT_CODE_FG` (Light)
    private static let lightPalette = Palette(
        plain: Color(hex: 0x2B2D31),
        keyword: Color(hex: 0xA626A4),
        string: Color(hex: 0x2B7530),
        comment: Color(hex: 0x5F646C),
        constant: Color(hex: 0x0B5FB8),
        parameter: Color(hex: 0x8A5300),
        function: Color(hex: 0x6B3FA0),
        number: Color(hex: 0x1F6F43)
    )

    private static let cache: NSCache<NSString, CachedHighlightedCode> = {
        let c = NSCache<NSString, CachedHighlightedCode>()
        c.countLimit = 180
        return c
    }()

    private static let nsCache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 180
        return c
    }()

    private enum LangFamily {
        case swift
        case python
        case jsTs
        case shell
        case json
        case yaml
        case go
        case rust
        case sql
        case cLike
        case markup
        case generic
    }

    private static func resolveLanguage(_ raw: String) -> LangFamily {
        let l = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch l {
        case "swift": return .swift
        case "python", "py", "py3": return .python
        case "js", "javascript", "ts", "typescript", "jsx", "tsx", "mjs", "cjs": return .jsTs
        case "sh", "bash", "zsh", "shell", "shellsession", "console", "terminal": return .shell
        case "json", "jsonc", "json5": return .json
        case "yaml", "yml": return .yaml
        case "go", "golang": return .go
        case "rust", "rs": return .rust
        case "sql", "sqlite", "postgres", "postgresql", "mysql": return .sql
        case "c", "h", "cpp", "c++", "cc", "cxx", "hpp", "objc", "objective-c", "m", "mm", "java", "kt", "kotlin", "cs", "csharp", "dart": return .cLike
        case "html", "xml", "svg", "plist", "css", "scss": return .markup
        default: return .generic
        }
    }

    private static let swiftKeywords: Set<String> = [
        "import", "struct", "class", "enum", "protocol", "extension", "actor", "func", "init", "deinit",
        "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "while", "repeat",
        "return", "throw", "throws", "rethrows", "try", "catch", "do", "break", "continue", "in", "where",
        "as", "is", "async", "await", "some", "any", "public", "private", "fileprivate", "internal", "open",
        "static", "final", "override", "mutating", "nonmutating", "weak", "unowned", "lazy", "inout",
        "typealias", "associatedtype", "defer", "get", "set", "willSet", "didSet", "nonisolated", "convenience"
    ]

    private static let pythonKeywords: Set<String> = [
        "import", "from", "as", "def", "class", "return", "yield", "if", "elif", "else", "for", "while",
        "break", "continue", "pass", "try", "except", "finally", "raise", "with", "lambda", "and", "or",
        "not", "in", "is", "global", "nonlocal", "del", "assert", "async", "await", "match", "case"
    ]

    private static let jsKeywords: Set<String> = [
        "import", "export", "from", "default", "function", "const", "let", "var", "class", "extends",
        "implements", "interface", "type", "enum", "namespace", "return", "if", "else", "switch", "case",
        "for", "while", "do", "break", "continue", "try", "catch", "finally", "throw", "new", "delete",
        "typeof", "instanceof", "in", "of", "async", "await", "yield", "void", "as", "readonly", "public",
        "private", "protected", "static", "abstract", "override", "keyof", "infer", "satisfies"
    ]

    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac",
        "function", "return", "exit", "export", "local", "readonly", "unset", "set", "shift", "source",
        "sudo", "cd", "ls", "cat", "grep", "awk", "sed", "find", "curl", "git", "docker", "systemctl",
        "nginx", "python", "python3", "npm", "pnpm", "brew", "xcodebuild", "echo", "printf", "mkdir", "rm",
        "cp", "mv", "chmod", "wg", "ip", "ssh", "scp", "ping", "uci", "ss", "journalctl", "tailscale", "hermes"
    ]

    private static let goKeywords: Set<String> = [
        "package", "import", "func", "type", "struct", "interface", "map", "chan", "var", "const",
        "if", "else", "switch", "case", "default", "select", "for", "range", "return", "go", "defer",
        "break", "continue", "goto", "fallthrough"
    ]

    private static let rustKeywords: Set<String> = [
        "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "type", "mod", "pub",
        "use", "crate", "super", "self", "Self", "if", "else", "match", "for", "while", "loop", "in",
        "return", "break", "continue", "async", "await", "move", "ref", "where", "unsafe", "extern", "as", "dyn"
    ]

    private static let sqlKeywords: Set<String> = [
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE",
        "TABLE", "ALTER", "DROP", "INDEX", "VIEW", "JOIN", "INNER", "LEFT", "RIGHT", "OUTER", "FULL",
        "ON", "AS", "AND", "OR", "NOT", "IN", "IS", "NULL", "LIKE", "BETWEEN", "ORDER", "BY", "GROUP",
        "HAVING", "LIMIT", "OFFSET", "DISTINCT", "UNION", "ALL", "CASE", "WHEN", "THEN", "ELSE", "END",
        "ASC", "DESC", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "DEFAULT", "COUNT", "SUM", "AVG", "MIN", "MAX",
        "WITH", "EXISTS", "PRAGMA", "BEGIN", "COMMIT", "ROLLBACK"
    ]

    private static let cLikeKeywords: Set<String> = [
        "include", "define", "ifdef", "ifndef", "endif", "pragma", "class", "struct", "enum", "union",
        "namespace", "template", "typename", "using", "typedef", "public", "private", "protected",
        "virtual", "override", "final", "static", "const", "constexpr", "extern", "inline", "volatile",
        "auto", "void", "int", "long", "short", "char", "float", "double", "bool", "unsigned", "signed",
        "if", "else", "switch", "case", "default", "for", "while", "do", "break", "continue", "return",
        "try", "catch", "throw", "new", "delete", "sizeof", "interface", "extends", "implements", "import",
        "package", "val", "var", "fun", "object", "data", "sealed", "when", "suspend"
    ]

    private static let commonConstants: Set<String> = [
        "true", "false", "nil", "null", "None", "True", "False", "undefined", "NaN", "Infinity",
        "self", "Self", "this", "super", "YES", "NO", "NULL", "OK", "ERR"
    ]

    private static func keywords(for family: LangFamily) -> Set<String> {
        switch family {
        case .swift: return swiftKeywords
        case .python: return pythonKeywords
        case .jsTs: return jsKeywords
        case .shell: return shellKeywords
        case .go: return goKeywords
        case .rust: return rustKeywords
        case .sql: return sqlKeywords
        case .cLike: return cLikeKeywords
        case .generic: return swiftKeywords.union(pythonKeywords).union(jsKeywords)
        case .json, .yaml, .markup: return []
        }
    }

    public static func isDiffLanguage(_ language: String) -> Bool {
        let l = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return l == "diff" || l == "patch" || l == "udiff"
    }

    public static func highlight(
        code: String,
        language: String,
        isDark: Bool,
        isStreaming: Bool = false
    ) -> AttributedString {
        let palette = isDark ? darkPalette : lightPalette
        guard !code.isEmpty else { return AttributedString("") }

        // Exceeds frame-safe character cap -> fast plain text fallback
        if code.count > maxHighlightLength {
            var plain = AttributedString(code)
            plain.swiftUI.foregroundColor = palette.plain
            return plain
        }

        let cacheKey = "\(isDark ? "D" : "L")|\(language.lowercased())|\(code)" as NSString
        if !isStreaming, let hit = cache.object(forKey: cacheKey) {
            return hit.attributed
        }

        let family = resolveLanguage(language)
        let result = scan(code: code, family: family, palette: palette)

        if !isStreaming && code.count >= 6 {
            cache.setObject(CachedHighlightedCode(result), forKey: cacheKey)
        }
        return result
    }

    /// UIKit `NSAttributedString` variant for native inline-selectable code blocks on iOS 15.0+.
    public static func highlightNSAttributed(
        code: String,
        language: String,
        font: UIFont,
        lineSpacing: CGFloat = 4,
        isDark: Bool,
        isStreaming: Bool = false
    ) -> NSAttributedString {
        guard !code.isEmpty else { return NSAttributedString(string: "") }
        let cacheKey = "\(isDark ? "D" : "L")|\(language.lowercased())|\(Int(font.pointSize * 10))|\(Int(lineSpacing * 10))|\(code)" as NSString
        if !isStreaming, let hit = nsCache.object(forKey: cacheKey) {
            return hit
        }

        let palette = isDark ? darkPalette : lightPalette
        let swiftAttr = highlight(code: code, language: language, isDark: isDark, isStreaming: isStreaming)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        para.lineBreakMode = .byClipping

        let mutable = NSMutableAttributedString()
        for run in swiftAttr.runs {
            let text = String(swiftAttr[run.range].characters)
            let uiColor = UIColor(run.swiftUI.foregroundColor ?? palette.plain)
            mutable.append(NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: uiColor,
                .paragraphStyle: para
            ]))
        }

        let immutable = NSAttributedString(attributedString: mutable)
        if !isStreaming && code.count >= 6 {
            nsCache.setObject(immutable, forKey: cacheKey)
        }
        return immutable
    }

    // MARK: - Single-Pass Linear Tokenizer with Scan Budget

    private static func scan(code: String, family: LangFamily, palette: Palette) -> AttributedString {
        let chars = Array(code)
        let n = chars.count
        let kwSet = keywords(for: family)
        let supportsHashComment = (family == .python || family == .shell || family == .yaml || family == .generic)
        let supportsSlashComment = (family == .swift || family == .jsTs || family == .go || family == .rust || family == .cLike || family == .json || family == .generic)
        let supportsDashComment = (family == .sql)
        let isSQL = (family == .sql)

        var output = AttributedString()
        var plainBuffer: [Character] = []
        plainBuffer.reserveCapacity(128)
        var i = 0
        var ops = 0

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            var seg = AttributedString(String(plainBuffer))
            seg.swiftUI.foregroundColor = palette.plain
            output.append(seg)
            plainBuffer.removeAll(keepingCapacity: true)
        }

        func emit(_ slice: ArraySlice<Character>, kind: TokenKind) {
            flushPlain()
            var seg = AttributedString(String(slice))
            seg.swiftUI.foregroundColor = palette.color(for: kind)
            output.append(seg)
        }

        while i < n {
            ops += 1
            if ops >= scanBudget {
                plainBuffer.append(contentsOf: chars[i..<n])
                break
            }

            let c = chars[i]

            // 1. Line comments: // ... or # ... or -- ...
            if supportsSlashComment && c == "/" && i + 1 < n && chars[i + 1] == "/" {
                let start = i
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                emit(chars[start..<i], kind: .comment)
                continue
            }
            if supportsSlashComment && c == "/" && i + 1 < n && chars[i + 1] == "*" {
                let start = i
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(n, i + 2)
                emit(chars[start..<i], kind: .comment)
                continue
            }
            if supportsHashComment && c == "#" {
                // Skip Swift #if/#available or preprocessor directives in generic mode when followed by letters without space? Still highlight nicely as comment/keyword
                let start = i
                i += 1
                while i < n && chars[i] != "\n" { i += 1 }
                emit(chars[start..<i], kind: .comment)
                continue
            }
            if supportsDashComment && c == "-" && i + 1 < n && chars[i + 1] == "-" {
                let start = i
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                emit(chars[start..<i], kind: .comment)
                continue
            }

            // 2. HTML / XML tags
            if family == .markup && c == "<" {
                let start = i
                i += 1
                if i + 2 < n && chars[i] == "!" && chars[i + 1] == "-" && chars[i + 2] == "-" {
                    i += 3
                    while i + 2 < n && !(chars[i] == "-" && chars[i + 1] == "-" && chars[i + 2] == ">") { i += 1 }
                    i = min(n, i + 3)
                    emit(chars[start..<i], kind: .comment)
                    continue
                }
                if i < n && chars[i] == "/" { i += 1 }
                let nameStart = i
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == ":" || chars[i] == "_") {
                    i += 1
                }
                if i > nameStart {
                    emit(chars[start..<i], kind: .keyword)
                    continue
                }
                plainBuffer.append(c)
                continue
            }

            // 3. Quoted strings ("...", '...', `...`)
            if c == "\"" || c == "'" || (c == "`" && (family == .jsTs || family == .go || family == .shell || family == .sql)) {
                let quote = c
                let start = i
                // Triple quotes """ or '''
                if (quote == "\"" || quote == "'") && i + 2 < n && chars[i + 1] == quote && chars[i + 2] == quote {
                    i += 3
                    while i + 2 < n && !(chars[i] == quote && chars[i + 1] == quote && chars[i + 2] == quote) {
                        if chars[i] == "\\" { i += 1 }
                        i += 1
                    }
                    i = min(n, i + 3)
                    emit(chars[start..<i], kind: .string)
                    continue
                }
                i += 1
                while i < n && chars[i] != quote && (quote == "`" || chars[i] != "\n") {
                    if chars[i] == "\\" && i + 1 < n {
                        i += 2
                        continue
                    }
                    i += 1
                }
                if i < n && chars[i] == quote { i += 1 }

                // JSON key detection: `"key":` -> highlight key as parameter
                if family == .json && quote == "\"" {
                    var look = i
                    while look < n && (chars[look] == " " || chars[look] == "\t") { look += 1 }
                    if look < n && chars[look] == ":" {
                        emit(chars[start..<i], kind: .parameter)
                        continue
                    }
                }
                emit(chars[start..<i], kind: .string)
                continue
            }

            // 4. Attributes / Decorators (@MainActor, @Published, @decorator) or Shell vars ($VAR)
            if (c == "@" && (family == .swift || family == .python || family == .jsTs || family == .cLike || family == .generic))
                || (c == "$" && family == .shell) {
                let start = i
                i += 1
                if c == "$" && i < n && chars[i] == "{" {
                    while i < n && chars[i] != "}" && chars[i] != "\n" { i += 1 }
                    if i < n && chars[i] == "}" { i += 1 }
                    emit(chars[start..<i], kind: .parameter)
                    continue
                }
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") { i += 1 }
                if i > start + 1 {
                    emit(chars[start..<i], kind: .parameter)
                    continue
                }
                plainBuffer.append(c)
                continue
            }

            // 5. Shell flags (--foo, -rf)
            if family == .shell && c == "-" && (i == 0 || chars[i - 1] == " " || chars[i - 1] == "\t") {
                let start = i
                i += 1
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == "_") { i += 1 }
                if i > start + 1 {
                    emit(chars[start..<i], kind: .parameter)
                    continue
                }
                plainBuffer.append(c)
                continue
            }

            // 6. Numbers (hex 0x..., int, float, IPv4/semver dotted sequences, scientific)
            if c.isNumber && (i == 0 || !isIdentChar(chars[i - 1])) {
                let start = i
                if c == "0" && i + 1 < n && (chars[i + 1] == "x" || chars[i + 1] == "X") {
                    i += 2
                    while i < n && (chars[i].isHexDigit || chars[i] == "_") { i += 1 }
                } else {
                    while i < n && (chars[i].isNumber || chars[i] == "_") { i += 1 }
                    while i + 1 < n && chars[i] == "." && chars[i + 1].isNumber {
                        i += 1
                        while i < n && (chars[i].isNumber || chars[i] == "_") { i += 1 }
                    }
                    if i < n && (chars[i] == "e" || chars[i] == "E") {
                        let expStart = i
                        i += 1
                        if i < n && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                        if i < n && chars[i].isNumber {
                            while i < n && chars[i].isNumber { i += 1 }
                        } else {
                            i = expStart
                        }
                    }
                }
                emit(chars[start..<i], kind: .number)
                continue
            }

            // 7. Identifiers, keywords, constants, YAML keys, function calls, capitalized types
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < n && (isIdentChar(chars[i]) || (family == .yaml && chars[i] == "-")) {
                    i += 1
                }
                let word = String(chars[start..<i])

                // YAML key: `foo-bar:` at start of line or after indent/dash
                if family == .yaml {
                    var look = i
                    while look < n && chars[look] == " " { look += 1 }
                    if look < n && chars[look] == ":" && (look + 1 >= n || chars[look + 1] == " " || chars[look + 1] == "\n") {
                        emit(chars[start..<i], kind: .parameter)
                        continue
                    }
                }

                if isSQL && kwSet.contains(word.uppercased()) {
                    emit(chars[start..<i], kind: .keyword)
                    continue
                }
                if kwSet.contains(word) {
                    emit(chars[start..<i], kind: .keyword)
                    continue
                }
                if family == .shell && isShellCommandPosition(chars: chars, tokenStart: start) {
                    emit(chars[start..<i], kind: .function)
                    continue
                }
                if commonConstants.contains(word) {
                    emit(chars[start..<i], kind: .constant)
                    continue
                }

                // Function call lookahead `foo(`
                var look = i
                while look < n && chars[look] == " " { look += 1 }
                if look < n && chars[look] == "(" {
                    emit(chars[start..<i], kind: .function)
                    continue
                }

                // Capitalized type / constant identifier (e.g. `AppTheme`, `URLSession`, `MAX_LEN`)
                if let first = word.first, first.isUppercase, word.count >= 2, family != .yaml, family != .shell {
                    emit(chars[start..<i], kind: .constant)
                    continue
                }

                plainBuffer.append(contentsOf: chars[start..<i])
                continue
            }

            plainBuffer.append(c)
            i += 1
        }

        flushPlain()
        return output
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        c == "_" || c.isLetter
    }

    private static func isIdentChar(_ c: Character) -> Bool {
        c == "_" || c.isLetter || c.isNumber
    }

    private static func isShellCommandPosition(chars: [Character], tokenStart: Int) -> Bool {
        var j = tokenStart - 1
        while j >= 0 && (chars[j] == " " || chars[j] == "\t") { j -= 1 }
        if j < 0 { return true }
        let prev = chars[j]
        return prev == "\n" || prev == "|" || prev == ";" || prev == "&"
    }
}

// MARK: - Line-Colored Unified Diff Viewer (Reusable for Tool InlineDiff & Markdown Diff Blocks)

public struct DiffBlockView: View {
    public let diffText: String
    public let theme: AppTheme
    public var fontSize: CGFloat
    public var collapsedLineLimit: Int

    @State private var isFullyExpanded: Bool = false

    public init(diffText: String, theme: AppTheme, fontSize: CGFloat = 12.5, collapsedLineLimit: Int = 180) {
        self.diffText = diffText
        self.theme = theme
        self.fontSize = fontSize
        self.collapsedLineLimit = max(40, collapsedLineLimit)
    }

    private struct DiffLine: Identifiable {
        enum Kind {
            case added
            case removed
            case hunk
            case header
            case context
        }
        let id: Int
        let lineNumber: Int
        let kind: Kind
        let text: String
    }

    private var parsedLines: [DiffLine] {
        let raw = diffText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return raw.enumerated().map { idx, line in
            let kind: DiffLine.Kind
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                kind = .header
            } else if line.hasPrefix("@@") {
                kind = .hunk
            } else if line.hasPrefix("+") {
                kind = .added
            } else if line.hasPrefix("-") {
                kind = .removed
            } else {
                kind = .context
            }
            return DiffLine(id: idx, lineNumber: idx + 1, kind: kind, text: line)
        }
    }

    public var body: some View {
        let allLines = parsedLines
        let isTruncated = !isFullyExpanded && allLines.count > collapsedLineLimit
        let visibleLines = isTruncated ? Array(allLines.prefix(collapsedLineLimit)) : allLines
        let hiddenCount = allLines.count - visibleLines.count
        let gutterWidth: CGFloat = allLines.count >= 100 ? 34 : 26

        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(item.lineNumber)")
                                .font(.system(size: max(10.5, fontSize - 1.5), design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(theme.textTertiary.opacity(0.65))
                                .frame(width: gutterWidth, alignment: .trailing)

                            Text(item.text.isEmpty ? " " : item.text)
                                .font(.system(size: fontSize, weight: item.kind == .header ? .semibold : .regular, design: .monospaced))
                                .foregroundColor(textColor(for: item.kind))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(backgroundColor(for: item.kind))
                    }
                }
                .padding(.vertical, 8)
                .frame(minWidth: 260, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)

            if isTruncated {
                Divider().background(theme.divider)
                Button {
                    Haptic.selection()
                    isFullyExpanded = true
                } label: {
                    HStack(spacing: 6) {
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text("展开剩余 \(hiddenCount) 行（共 \(allLines.count) 行）")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                    }
                    .foregroundColor(theme.accent)
                    .padding(.vertical, 8)
                    .background(theme.surfaceElevated.opacity(theme.isDark ? 0.45 : 0.7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func textColor(for kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: return theme.diffAddedText
        case .removed: return theme.diffRemovedText
        case .hunk: return theme.diffHunkText
        case .header: return theme.textSecondary
        case .context: return theme.textPrimary
        }
    }

    private func backgroundColor(for kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: return theme.diffAddedBg
        case .removed: return theme.diffRemovedBg
        case .hunk: return theme.diffHunkBg
        case .header, .context: return Color.clear
        }
    }
}

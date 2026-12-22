import Foundation

/// Backend-agnostic helpers for recognizing unified diffs and producing compact one-line tool argument summaries.
public enum ToolPayloadFormatter {
    public static func looksLikeUnifiedDiff(_ text: String) -> Bool {
        guard text.count >= 24 else { return false }
        let hasHunk = text.contains("\n@@ ") || text.hasPrefix("@@ ")
        let hasHeader = (text.contains("--- ") && text.contains("+++ ")) || text.contains("diff --git ")
        return hasHunk && hasHeader
    }

    public static func compactArgsSummary(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let data = trimmed.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let preferredKeys = ["command", "description", "path", "file_path", "question", "query", "url", "pattern", "message", "code"]
            for key in preferredKeys {
                if let val = dict[key] as? String, !val.isEmpty {
                    let oneLine = val.replacingOccurrences(of: "\n", with: " ")
                    return String(oneLine.prefix(72))
                }
            }
            let pairs = dict.prefix(2).map { "\($0.key)=\(String(describing: $0.value).prefix(28))" }
            return pairs.joined(separator: ", ")
        }
        return String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(72))
    }
}

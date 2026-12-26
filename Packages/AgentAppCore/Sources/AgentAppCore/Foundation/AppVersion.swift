import Foundation

public enum AppVersion {
    public static func shortVersion(from infoDictionary: [String: Any]?) -> String {
        let raw = (infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "unknown" : raw
    }

    public static func buildNumber(from infoDictionary: [String: Any]?) -> String {
        let raw = (infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "unknown" : raw
    }

    public static func displayString(from infoDictionary: [String: Any]?) -> String {
        let ver = shortVersion(from: infoDictionary)
        return ver == "unknown" ? "未知版本" : "v\(ver)"
    }

    public static func fullDisplayString(from infoDictionary: [String: Any]?) -> String {
        let ver = shortVersion(from: infoDictionary)
        let build = buildNumber(from: infoDictionary)
        if ver == "unknown" && build == "unknown" {
            return "未知版本"
        }
        if build == "unknown" {
            return "v\(ver)"
        }
        return "v\(ver) (\(build))"
    }

    public static var shortVersion: String {
        shortVersion(from: Bundle.main.infoDictionary)
    }

    public static var buildNumber: String {
        buildNumber(from: Bundle.main.infoDictionary)
    }

    public static var displayString: String {
        displayString(from: Bundle.main.infoDictionary)
    }

    public static var fullDisplayString: String {
        fullDisplayString(from: Bundle.main.infoDictionary)
    }
}

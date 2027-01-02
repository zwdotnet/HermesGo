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

    public static func releaseChannel(from infoDictionary: [String: Any]?) -> String {
        (infoDictionary?["AppReleaseChannel"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    public static func isReleaseBuild(from infoDictionary: [String: Any]?) -> Bool {
        releaseChannel(from: infoDictionary) == "release"
    }

    /// User-facing version text for Settings / About screens:
    /// - Formal release builds (`AppReleaseChannel == "release"`): `"vX.Y.Z"`
    /// - Development / prerelease builds: `"vX.Y.Z (build)"`
    public static func settingsDisplayString(from infoDictionary: [String: Any]?) -> String {
        isReleaseBuild(from: infoDictionary)
            ? displayString(from: infoDictionary)
            : fullDisplayString(from: infoDictionary)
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

    public static var isReleaseBuild: Bool {
        isReleaseBuild(from: Bundle.main.infoDictionary)
    }

    public static var settingsDisplayString: String {
        settingsDisplayString(from: Bundle.main.infoDictionary)
    }
}

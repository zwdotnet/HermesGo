import Foundation

public enum AppVersion {
    public static var shortVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
    }

    public static var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }

    public static var displayString: String {
        "v\(shortVersion)"
    }

    public static var fullDisplayString: String {
        "v\(shortVersion) (\(buildNumber))"
    }
}

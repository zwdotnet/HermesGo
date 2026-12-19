import Foundation

enum AppVersion {
    static var shortVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
    }

    static var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "6"
    }

    static var displayString: String {
        "v\(shortVersion)"
    }

    static var fullDisplayString: String {
        "v\(shortVersion) (\(buildNumber))"
    }
}

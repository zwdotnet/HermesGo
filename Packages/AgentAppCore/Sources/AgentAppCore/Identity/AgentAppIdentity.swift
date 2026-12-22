import Foundation

/// Host-app identity & storage namespace configuration for `AgentAppCore`.
/// Defaults remain backward-compatible with existing HermesGo user data on disk and in Keychain;
/// future multi-agent hosts (e.g., Agent-Hub) can call `configure(_:)` at app launch before accessing stores.
public struct AgentAppIdentity: Equatable, Sendable {
    public var appName: String
    public var storageDirectoryName: String
    public var keychainService: String
    public var logFileName: String
    public var subsystemPrefix: String
    public var notificationPrefix: String

    public init(
        appName: String = "HermesGo",
        storageDirectoryName: String = "HermesGo",
        keychainService: String = "dev.hermesgo.app",
        logFileName: String = "hermesgo.log",
        subsystemPrefix: String = "dev.hermesgo",
        notificationPrefix: String = "hermes"
    ) {
        self.appName = appName
        self.storageDirectoryName = storageDirectoryName
        self.keychainService = keychainService
        self.logFileName = logFileName
        self.subsystemPrefix = subsystemPrefix
        self.notificationPrefix = notificationPrefix
    }

    public static let hermesGoDefault = AgentAppIdentity()

    private static let lock = NSLock()
    private static var _current: AgentAppIdentity = .hermesGoDefault

    public static var current: AgentAppIdentity {
        lock.lock()
        defer { lock.unlock() }
        return _current
    }

    public static func configure(_ identity: AgentAppIdentity) {
        lock.lock()
        _current = identity
        lock.unlock()
    }
}

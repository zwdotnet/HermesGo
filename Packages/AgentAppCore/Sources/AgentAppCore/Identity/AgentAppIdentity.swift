import Foundation

/// Host-app identity & storage namespace configuration for `AgentAppCore`.
/// Defaults remain backward-compatible with existing HermesGo user data on disk and in Keychain;
/// future multi-agent hosts (e.g., Agent-Hub) can call `configure(_:)` at app launch before accessing stores.
public struct AgentAppIdentity: Equatable, Sendable {
    public var appName: String
    public var storageDirectoryName: String
    public var keychainService: String
    public var keychainSecretPrefix: String
    public var logFileName: String
    public var subsystemPrefix: String
    public var notificationPrefix: String

    public init(
        appName: String = "HermesGo",
        storageDirectoryName: String = "HermesGo",
        keychainService: String = "dev.hermesgo.app",
        keychainSecretPrefix: String = "hermesgo.server.secret",
        logFileName: String = "hermesgo.log",
        subsystemPrefix: String = "dev.hermesgo",
        notificationPrefix: String = "hermes"
    ) {
        self.appName = appName
        self.storageDirectoryName = storageDirectoryName
        self.keychainService = keychainService
        self.keychainSecretPrefix = keychainSecretPrefix
        self.logFileName = logFileName
        self.subsystemPrefix = subsystemPrefix
        self.notificationPrefix = notificationPrefix
    }

    public static let hermesGoDefault = AgentAppIdentity()

    private static let lock = NSLock()
    private static var _current: AgentAppIdentity = .hermesGoDefault
    private static var _hasLockedStoragePaths: Bool = false

    public static var current: AgentAppIdentity {
        lock.lock()
        defer { lock.unlock() }
        return _current
    }

    /// Marks that one or more file/SQLite singletons have captured `current` directory paths.
    public static func markStorageInitialized() {
        lock.lock()
        _hasLockedStoragePaths = true
        lock.unlock()
    }

    public static func configure(_ identity: AgentAppIdentity) {
        lock.lock()
        let locked = _hasLockedStoragePaths
        let changedPaths = (_current.storageDirectoryName != identity.storageDirectoryName)
            || (_current.logFileName != identity.logFileName)
            || (_current.keychainService != identity.keychainService)
        _current = identity
        lock.unlock()

        if locked && changedPaths {
            assertionFailure("AgentAppIdentity.configure(_:) must be called before accessing AgentAppCore storage singletons.")
        }
    }
}

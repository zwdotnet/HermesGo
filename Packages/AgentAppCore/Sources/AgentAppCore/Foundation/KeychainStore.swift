import Foundation
import Security

public struct KeychainDriver {
    public var update: (_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    public var add: (_ attributes: [String: Any]) -> OSStatus
    public var copyMatching: (_ query: [String: Any]) -> (OSStatus, Data?)
    public var delete: (_ query: [String: Any]) -> OSStatus

    public init(
        update: @escaping (_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus,
        add: @escaping (_ attributes: [String: Any]) -> OSStatus,
        copyMatching: @escaping (_ query: [String: Any]) -> (OSStatus, Data?),
        delete: @escaping (_ query: [String: Any]) -> OSStatus
    ) {
        self.update = update
        self.add = add
        self.copyMatching = copyMatching
        self.delete = delete
    }

    public static let system = KeychainDriver(
        update: { query, attrs in
            SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        },
        add: { attrs in
            SecItemAdd(attrs as CFDictionary, nil)
        },
        copyMatching: { query in
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result as? Data)
        },
        delete: { query in
            SecItemDelete(query as CFDictionary)
        }
    )
}

public enum KeychainStore {
    private static let driverLock = NSLock()
    private static var testingDriverOverride: KeychainDriver?

    private static var service: String {
        AgentAppIdentity.current.keychainService
    }

    private static var currentDriver: KeychainDriver {
        driverLock.lock()
        defer { driverLock.unlock() }
        return testingDriverOverride ?? .system
    }

    /// Injects an isolated `KeychainDriver` for unit tests running inside unentitled `xctest` bundles.
    public static func setTestingDriver(_ driver: KeychainDriver?) {
        driverLock.lock()
        testingDriverOverride = driver
        driverLock.unlock()
    }

    /// Updates an existing Keychain entry atomically via `SecItemUpdate`, falling back to `SecItemAdd`
    /// only when the item does not yet exist. Never deletes an existing secret before verifying the write.
    @discardableResult
    public static func save(_ value: String, forKey key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let driver = currentDriver
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = driver.update(matchQuery, updateAttributes)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = driver.add(addQuery)
            if addStatus == errSecSuccess {
                return true
            }
            AppLogger.shared.error("Keychain", "SecItemAdd failed for key=\(key) status=\(addStatus)")
            return false
        }
        AppLogger.shared.error("Keychain", "SecItemUpdate failed for key=\(key) status=\(updateStatus)")
        return false
    }

    public static func load(forKey key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let (status, data) = currentDriver.copyMatching(query)
        guard status == errSecSuccess, let data = data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func delete(forKey key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service
        ]
        let status = currentDriver.delete(query)
        if status == errSecSuccess || status == errSecItemNotFound {
            return true
        }
        AppLogger.shared.warn("Keychain", "SecItemDelete failed for key=\(key) status=\(status)")
        return false
    }
}

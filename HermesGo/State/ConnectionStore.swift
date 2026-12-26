import AgentAppCore
import Foundation

/// Isolated server profile & connection status domain.
/// Real-time 2-second latency updates remain further isolated in `NetworkTelemetry`.
@MainActor
final class ConnectionStore: ObservableObject {
    private enum Keys {
        static let servers = "hermesgo.servers.v1"
        static let activeServerId = "hermesgo.activeServerId.v1"
    }

    @Published var servers: [ServerProfile] = []
    @Published var activeServerId: UUID?
    @Published var connectionState: ConnectionState = .disconnected
    @Published var serverVersion: String = ""
    @Published var serverCommit: String = ""
    @Published var currentUserDisplay: String = ""

    let telemetry = NetworkTelemetry()

    var activeServer: ServerProfile? {
        servers.first(where: { $0.id == activeServerId }) ?? servers.first
    }

    var activeServerKey: String {
        activeServerId?.uuidString ?? activeServer?.id.uuidString ?? "default"
    }

    init() {
        loadSavedServers()
    }

    private func loadSavedServers() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.servers),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data) {
            servers = decoded
        }
        if let idStr = defaults.string(forKey: Keys.activeServerId),
           let uuid = UUID(uuidString: idStr) {
            activeServerId = uuid
        } else {
            activeServerId = servers.first?.id
        }
    }

    func saveServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: Keys.servers)
        }
        UserDefaults.standard.set(activeServerId?.uuidString, forKey: Keys.activeServerId)
    }

    func upsertServer(_ profile: ServerProfile, secret: String) {
        let previous = servers.first(where: { $0.id == profile.id })
        if profile.authMode == .none {
            KeychainStore.delete(forKey: profile.keychainSecretKey)
        } else if !secret.isEmpty {
            KeychainStore.save(secret, forKey: profile.keychainSecretKey)
        } else if previous != nil && !profile.canReuseStoredSecret(from: previous) {
            KeychainStore.delete(forKey: profile.keychainSecretKey)
        }
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        saveServers()
    }

    @discardableResult
    func removeServer(_ profile: ServerProfile) -> Bool {
        KeychainStore.delete(forKey: profile.keychainSecretKey)
        LocalDraftOutboxStore.shared.removeAllDrafts(forServer: profile.id)
        LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: profile.id)
        LocalCacheDatabase.shared.deleteServer(serverId: profile.id.uuidString)
        let wasActive = (activeServerId == profile.id)
        servers.removeAll(where: { $0.id == profile.id })
        saveServers()
        return wasActive
    }
}

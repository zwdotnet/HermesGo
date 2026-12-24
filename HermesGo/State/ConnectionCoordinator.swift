import AgentAppCore
import Foundation
import Network
import SwiftUI

/// Manages server CRUD, `AgentBackend` handshake & switching, `NWPathMonitor` route observation,
/// foreground/background scene lifecycle, exponential-backoff reconnect, and live 4-way diagnostics.
@MainActor
final class ConnectionCoordinator {
    private weak var store: AppStore?

    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastAppliedNetworkChannel: NetworkChannelKind?
    private var lastAppliedNetworkSatisfied: Bool?
    private var lastAppliedNetworkSignature: String = ""

    private(set) var shouldAutoReconnect: Bool = false
    private(set) var isInBackground: Bool = false
    private(set) var lastConnectedAt: Date?

    private var isConnectInFlight: Bool = false
    private var hasExistingAuthCookie: Bool = false
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var enteredBackgroundAt: Date?

    func attach(to store: AppStore) {
        self.store = store
    }

    func resetReconnectBackoff() {
        reconnectAttempt = 0
    }

    func markGatewayReady() {
        guard let store = store else { return }
        reconnectAttempt = 0
        lastConnectedAt = Date()
        store.connection.connectionState = .connected(version: store.connection.serverVersion)
    }

    // MARK: - App Lifecycle

    func handleScenePhase(_ phase: ScenePhase) {
        guard let store = store, !store.isDemoMode else { return }
        switch phase {
        case .active:
            isInBackground = false
            NotificationActionManager.shared.endBackgroundGraceTask()
            let backgroundDuration = enteredBackgroundAt.map { Date().timeIntervalSince($0) } ?? 0
            enteredBackgroundAt = nil
            store.backend.setPausedForBackground(false)
            if store.timeline.isStreaming {
                store.streamEngine.startStreamWatchdogIfNeeded()
            }
            guard shouldAutoReconnect, let server = store.connection.activeServer else { return }
            if !store.backend.isConnected || !store.connection.connectionState.isConnected {
                reconnectAttempt = 0
                Task { await connect(to: server, userInitiated: false, silentToast: true) }
            } else {
                let connectedBefore = self.lastConnectedAt
                let needsReconcile = store.timeline.isStreaming
                    || (store.sessionList.selectedSessionId != nil && backgroundDuration >= 10)
                Task { [weak self] in
                    guard let self = self, let store = self.store else { return }
                    do {
                        let ms = try await store.backend.sendProtocolPing(timeoutSeconds: 3)
                        store.telemetry.recordSuccess(ms)
                        AppLogger.shared.net("App", "foreground resume ping ok (\(ms) ms)")
                        if needsReconcile {
                            await store.streamEngine.reconcileActiveSession(forceReconnectIfUnhealthy: false)
                            await store.sessionCoordinator.refreshActiveSessionStatuses()
                        }
                    } catch {
                        guard self.lastConnectedAt == connectedBefore else { return }
                        AppLogger.shared.warn("App", "foreground resume ping failed: \(error.localizedDescription), reconnecting")
                        if self.shouldAutoReconnect {
                            self.reconnectAttempt = 0
                            await self.connect(to: server, userInitiated: false, silentToast: true)
                        }
                    }
                }
            }
        case .background:
            isInBackground = true
            enteredBackgroundAt = Date()
            store.composer.speechInput.stopRecording()
            if store.preferences.backgroundNotificationsEnabled
                && (store.timeline.isStreaming || !store.sessionList.runningSessionIds.isEmpty) {
                NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentStreaming")
            }
            store.backend.setPausedForBackground(true)
            store.streamEngine.stopStreamWatchdog()
            store.composer.flushCurrentDraftImmediately()
            LocalDraftOutboxStore.shared.flush()
            reconnectTask?.cancel()
            reconnectTask = nil
            pathDebounceTask?.cancel()
            pathDebounceTask = nil
            NetworkMetricsStore.shared.flush()
            AppLogger.shared.net("App", "entered background")
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - NWPathMonitor

    private nonisolated static func classifyChannel(_ path: NWPath) -> (NetworkChannelKind, Bool) {
        let hasVPN = path.availableInterfaces.contains { $0.name.hasPrefix("utun") }
        if path.usesInterfaceType(.wiredEthernet) { return (.wired, hasVPN) }
        if path.usesInterfaceType(.wifi) { return (.wifi, hasVPN) }
        if path.usesInterfaceType(.cellular) { return (hasVPN ? .cellularVPN : .cellular, hasVPN) }
        return (.other, hasVPN)
    }

    func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let (channel, hasVPN) = Self.classifyChannel(path)
            let satisfied = (path.status == .satisfied)
            let meaningfulIfaces = path.availableInterfaces
                .filter { !$0.name.hasPrefix("awdl") && !$0.name.hasPrefix("llw") && !$0.name.hasPrefix("lo") }
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            let sig = "\(satisfied)-\(channel.rawValue)-\(meaningfulIfaces)"
            Task { @MainActor [weak self] in
                guard let self = self, let store = self.store else { return }
                store.telemetry.channel = channel
                store.telemetry.isVPNActive = hasVPN
                store.telemetry.isNetworkSatisfied = satisfied

                if self.lastAppliedNetworkChannel == nil {
                    self.lastAppliedNetworkChannel = channel
                    self.lastAppliedNetworkSatisfied = satisfied
                    self.lastAppliedNetworkSignature = sig
                    return
                }

                self.pathDebounceTask?.cancel()
                self.pathDebounceTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self = self, let store = self.store else { return }
                    self.pathDebounceTask = nil
                    let prevChannel = self.lastAppliedNetworkChannel
                    let prevSatisfied = self.lastAppliedNetworkSatisfied
                    let prevSig = self.lastAppliedNetworkSignature
                    self.lastAppliedNetworkChannel = channel
                    self.lastAppliedNetworkSatisfied = satisfied
                    self.lastAppliedNetworkSignature = sig

                    let primaryChanged = (prevChannel != channel) || (prevSatisfied != satisfied)
                    let routeChanged = (prevSig != sig)
                    guard primaryChanged || routeChanged else { return }
                    AppLogger.shared.net("NWPath", "changed satisfied=\(satisfied) channel=\(channel.rawValue) vpn=\(hasVPN) ifaces=[\(meaningfulIfaces)]")

                    guard !self.isInBackground,
                          self.shouldAutoReconnect,
                          let server = store.connection.activeServer,
                          satisfied else { return }
                    let justConnected = self.lastConnectedAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
                    if !store.backend.isConnected || (primaryChanged && !justConnected) {
                        self.reconnectAttempt = 0
                        await self.connect(to: server, userInitiated: false, silentToast: true)
                    } else if routeChanged || primaryChanged {
                        do {
                            let ms = try await store.backend.sendProtocolPing(timeoutSeconds: 1.5)
                            store.telemetry.recordSuccess(ms)
                        } catch {
                            AppLogger.shared.warn("NWPath", "probe failed after route change, reconnecting")
                            self.reconnectAttempt = 0
                            await self.connect(to: server, userInitiated: false, silentToast: true)
                        }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).netmonitor"))
        self.pathMonitor = monitor
    }

    // MARK: - Server CRUD & Connection

    func saveServer(_ profile: ServerProfile, secret: String, connectImmediately: Bool = true) {
        guard let store = store else { return }
        store.connection.upsertServer(profile, secret: secret)
        if connectImmediately && !store.isDemoMode {
            Task { await connect(to: profile, overrideSecret: secret.isEmpty ? nil : secret, userInitiated: true) }
        }
    }

    func deleteServer(_ profile: ServerProfile) {
        guard let store = store else { return }
        let wasActive = store.connection.removeServer(profile)
        if wasActive {
            disconnect()
        }
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        guard let store = store else { throw AgentBackendError.notConnected }
        let targetBackend = (profile.backendKind == store.backend.backendKind)
            ? store.backend
            : (store.backendRegistry.makeBackend(for: profile.backendKind) ?? store.backend)
        return try await targetBackend.testConnection(profile: profile, secret: secret)
    }

    func connect(
        to profile: ServerProfile,
        overrideSecret: String? = nil,
        userInitiated: Bool = true,
        silentToast: Bool = false,
        cancelPendingReconnect: Bool = true
    ) async {
        guard let store = store else { return }
        if isConnectInFlight && !userInitiated { return }
        isConnectInFlight = true
        defer { isConnectInFlight = false }

        if cancelPendingReconnect {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        if userInitiated {
            reconnectAttempt = 0
        }
        shouldAutoReconnect = true
        store.sessionCoordinator.cancelInFlightAttachTasks()
        store.ensureBackend(for: profile.backendKind)
        store.backend.disconnect(notify: false, clearCookies: false)
        store.timeline.activeRuntimeSessionId = nil

        guard let baseURL = profile.normalizedBaseURL else {
            shouldAutoReconnect = false
            store.connection.connectionState = .error("服务器地址无效")
            return
        }

        let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        let serverChanged = (store.connection.activeServerId != profile.id)
        if serverChanged {
            store.composer.flushCurrentDraftImmediately()
        }
        store.connection.activeServerId = profile.id
        store.sessionList.activeServerKey = profile.id.uuidString
        if serverChanged {
            store.timeline.clearMemoryCache()
            RemoteImageMemoryCache.shared.clear()
            store.sessionCoordinator.resetOnServerSwitch()
            store.modelConfig.resetForServerSwitch()
            hasExistingAuthCookie = false
            store.sessionList.runningSessionIds.removeAll()
            store.sessionList.unreadSessionIds.removeAll()
            store.backend.disconnect(notify: false, clearCookies: true)
            store.sessionList.sessions = []
            store.sessionList.archivedSessions = []
            store.sessionList.selectedSessionId = nil
            store.timeline.resetForNewSession(
                model: store.modelConfig.currentModel,
                provider: store.modelConfig.currentProvider
            )
            store.sessionCoordinator.hydrateOfflineSnapshot(for: profile)
        }
        if overrideSecret != nil {
            hasExistingAuthCookie = false
        }
        store.connection.saveServers()
        store.connection.connectionState = reconnectAttempt > 0 ? .reconnecting(attempt: reconnectAttempt) : .connecting
        AppLogger.shared.net("Conn", "connect attempt=\(reconnectAttempt) userInitiated=\(userInitiated) server=\(profile.name) kind=\(profile.backendKind.rawValue) auth=\(profile.authMode.rawValue)")

        do {
            let handshake = try await store.backend.connect(
                profile: profile,
                baseURL: baseURL,
                secret: secret,
                reuseAuthCookie: !userInitiated && hasExistingAuthCookie && overrideSecret == nil,
                isInBackground: isInBackground
            )
            store.telemetry.latencyMs = handshake.latencyMs
            store.connection.serverVersion = handshake.version
            store.connection.serverCommit = handshake.commit
            if let user = handshake.userDisplay {
                store.connection.currentUserDisplay = user
            }
            hasExistingAuthCookie = handshake.hasAuthCookie

            if reconnectAttempt > 0 {
                store.telemetry.reconnectCount += 1
            }
            reconnectAttempt = 0
            lastConnectedAt = Date()
            store.connection.connectionState = .connected(version: handshake.version)
            store.navigation.isServerSetupPresented = false
            store.syncRealtimePingPreference()
            AppLogger.shared.net("Conn", "connected \(profile.backendKind.rawValue) v\(handshake.version) (\(handshake.commit))")

            let needArchived = !store.sessionCoordinator.hasLoadedArchivedOnce || store.navigation.sidebarTab == .archived
            Task { await store.sessionCoordinator.refreshSessions(includeArchived: needArchived) }
            Task { await store.sessionCoordinator.refreshWorkspaces() }
            Task { await store.controlCoordinator.refreshModels() }
            Task { await store.sessionCoordinator.refreshActiveSessionStatuses() }

            if let existing = store.sessionList.selectedSessionId {
                Task { await store.streamEngine.reconcileAfterReconnect(sessionId: existing) }
            }
        } catch let backendErr as AgentBackendError {
            store.telemetry.lastErrorSummary = backendErr.localizedDescription
            AppLogger.shared.error("Conn", "connect backend error: \(backendErr.localizedDescription)")
            store.telemetry.latencyMs = nil
            store.connection.connectionState = .error(backendErr.localizedDescription)
            if backendErr.isUnauthorized {
                shouldAutoReconnect = false
                store.showToast(backendErr.localizedDescription)
            } else {
                if !silentToast { store.showToast(backendErr.localizedDescription) }
                scheduleReconnect()
            }
        } catch {
            store.telemetry.lastErrorSummary = error.localizedDescription
            AppLogger.shared.error("Conn", "connect error: \(error.localizedDescription)")
            store.telemetry.latencyMs = nil
            store.connection.connectionState = .error(error.localizedDescription)
            if !silentToast { store.showToast(error.localizedDescription) }
            scheduleReconnect()
        }
    }

    func disconnect() {
        guard let store = store else { return }
        shouldAutoReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        store.sessionCoordinator.resetOnDisconnect()
        store.timeline.discardPendingStreamDeltas()
        store.streamEngine.stopStreamWatchdog()
        store.streamEngine.clearTurnStartTimes()
        reconnectAttempt = 0
        hasExistingAuthCookie = false
        store.backend.disconnect(notify: false, clearCookies: true)
        store.connection.connectionState = .disconnected
        store.telemetry.latencyMs = nil
        store.timeline.activeRuntimeSessionId = nil
        store.timeline.activeSessionRevision = 0
        store.timeline.activeExecutionGeneration = 0
        store.sessionList.runningSessionIds.removeAll()
        store.sessionList.unreadSessionIds.removeAll()
        store.timeline.activeTurnStartedAt = nil
        lastConnectedAt = nil
        store.timeline.clearMemoryCache()
    }

    func scheduleReconnect() {
        guard let store = store,
              !store.isDemoMode,
              shouldAutoReconnect,
              !isInBackground,
              let server = store.connection.activeServer else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        let delays: [Double] = [1, 2, 3, 5, 8, 12, 15]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        store.connection.connectionState = .reconnecting(attempt: reconnectAttempt)
        store.telemetry.latencyMs = nil
        AppLogger.shared.net("Conn", "scheduling reconnect #\(reconnectAttempt) in \(Int(delay))s")
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.shouldAutoReconnect, !self.isInBackground else { return }
            self.reconnectTask = nil
            await self.connect(to: server, userInitiated: false, silentToast: true, cancelPendingReconnect: false)
        }
    }

    func runLiveNetworkDiagnostics() async -> LiveDiagnosticResult {
        guard let store = store else {
            return LiveDiagnosticResult(
                measuredAt: Date(),
                wsSpacedSamples: [], wsSpacedError: "未初始化",
                wsBurstSamples: [], wsBurstError: "未初始化",
                rpcSpacedSamples: [], rpcSpacedError: "未初始化",
                tcpDirectSamples: [], tcpDirectError: "未初始化"
            )
        }
        store.telemetry.isRunningDiagnostic = true
        defer { store.telemetry.isRunningDiagnostic = false }

        if store.isDemoMode {
            try? await Task.sleep(nanoseconds: 450_000_000)
            let demo = LiveDiagnosticResult(
                measuredAt: Date(),
                wsSpacedSamples: [3, 4, 29, 3, 4],
                wsSpacedError: nil,
                wsBurstSamples: [3, 3, 3, 4, 3],
                wsBurstError: nil,
                rpcSpacedSamples: [4, 5, 4, 4, 4],
                rpcSpacedError: nil,
                tcpDirectSamples: [2, 2, 3, 2, 2],
                tcpDirectError: nil
            )
            store.telemetry.lastDiagnostic = demo
            return demo
        }

        let res = await store.backend.measureDiagnostics(
            baseURL: store.connection.activeServer?.normalizedBaseURL,
            channel: store.telemetry.channel,
            isVPNActive: store.telemetry.isVPNActive
        )
        if let last = res.wsSpacedSamples.last { store.telemetry.recordSuccess(last) }
        if let lastRpc = res.rpcSpacedSamples.last { store.telemetry.lastRpcPingMs = lastRpc }
        store.telemetry.lastDiagnostic = res
        return res
    }
}

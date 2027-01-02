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
    private(set) var connectGeneration: UInt64 = 0

    private var isConnectInFlight: Bool = false
    private var activeConnectTask: Task<Void, Never>?
    private var activeServerContextSignature: String?
    private var hasExistingAuthCookie: Bool = false
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var enteredBackgroundAt: Date?

    static func contextSignature(for profile: ServerProfile) -> String {
        "\(profile.id.uuidString)|\(profile.credentialScopeIdentity ?? profile.baseURLString)|\(profile.profileName)"
    }

    func attach(to store: AppStore) {
        self.store = store
    }

    func recordInitialServerContext(_ profile: ServerProfile) {
        activeServerContextSignature = Self.contextSignature(for: profile)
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
                            // Pause session reconciliation while waiting on human approval or clarify answer
                            if !store.timeline.isAwaitingInteractiveInput {
                                await store.streamEngine.reconcileActiveSession(forceReconnectIfUnhealthy: false)
                            }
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
            store.sessionCoordinator.flushPendingReadingPositionImmediately()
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

    // MARK: - Server CRUD, Context Isolation & Generation-Guarded Connection

    /// Single authoritative entry point for switching server profiles or applying destructive target edits.
    /// Flushes the outgoing server context (unless deleted), cancels all in-flight tasks/uploads, purges
    /// cross-server UI/session/model/attachment state, and hydrates the incoming server's offline snapshot.
    func switchServerContextIfNeeded(to target: ServerProfile?, previousWasDeleted: Bool = false) {
        guard let store = store else { return }
        let nextSig = target.map { Self.contextSignature(for: $0) }
        let serverIdChanged = (store.connection.activeServerId != target?.id)
        let scopeChanged = (activeServerContextSignature != nil && activeServerContextSignature != nextSig)

        guard serverIdChanged || scopeChanged || previousWasDeleted else {
            if activeServerContextSignature == nil {
                activeServerContextSignature = nextSig
            }
            return
        }

        if !previousWasDeleted && store.connection.activeServerId != nil {
            store.composer.flushCurrentDraftImmediately()
        }

        // If the same profile UUID was edited to point to a different origin/account/profileName, purge stale cached transcripts
        if !serverIdChanged, scopeChanged, let target = target {
            LocalCacheDatabase.shared.deleteServer(serverId: target.id.uuidString)
            store.composer.clearStagedImages(forServerId: target.id)
        }

        store.promptPipeline.cancelUploadsForServerSwitch()
        store.sessionCoordinator.resetOnDisconnect()
        store.sessionCoordinator.resetOnServerSwitch()
        store.timeline.discardPendingStreamDeltas()
        store.streamEngine.stopStreamWatchdog()
        store.streamEngine.clearTurnStartTimes()
        store.timeline.clearMemoryCache()
        RemoteImageMemoryCache.shared.clear()
        store.modelConfig.resetForServerSwitch()
        hasExistingAuthCookie = false
        store.sessionList.runningSessionIds.removeAll()
        store.sessionList.unreadSessionIds.removeAll()
        store.sessionList.isCurrentSessionStreaming = false
        store.backend.disconnect(notify: false, clearCookies: true)
        store.sessionList.sessions = []
        store.sessionList.archivedSessions = []
        store.sessionList.selectedSessionId = nil
        store.composer.selectedWorkspaceCwd = ""
        store.connection.serverVersion = ""
        store.connection.serverCommit = ""
        store.connection.currentUserDisplay = ""
        store.timeline.resetForNewSession(
            model: store.modelConfig.currentModel,
            provider: store.modelConfig.currentProvider
        )

        store.connection.activeServerId = target?.id
        store.sessionList.activeServerKey = target?.id.uuidString ?? "default"
        activeServerContextSignature = nextSig
        store.connection.saveServers()

        if let target = target {
            store.sessionCoordinator.hydrateOfflineSnapshot(for: target)
        } else {
            store.timeline.hydrateBookmarks(serverId: "default", currentSessionId: nil)
            store.composer.updateDraftContext(serverId: nil, sessionId: nil, restoreSaved: true)
        }
    }

    func saveServer(_ profile: ServerProfile, secret: String, connectImmediately: Bool = true) {
        guard let store = store else { return }
        let previous = store.connection.servers.first(where: { $0.id == profile.id })
        let canReuseSecret = profile.canReuseStoredSecret(from: previous)
        let effectiveOverrideSecret: String?
        if !secret.isEmpty {
            effectiveOverrideSecret = secret
        } else if canReuseSecret {
            effectiveOverrideSecret = nil
        } else {
            effectiveOverrideSecret = ""
        }

        store.connection.upsertServer(profile, secret: secret)
        if connectImmediately && !store.isDemoMode {
            Task { await connect(to: profile, overrideSecret: effectiveOverrideSecret, userInitiated: true) }
        } else if store.connection.activeServerId == nil || store.connection.activeServerId == profile.id {
            switchServerContextIfNeeded(to: profile)
        }
    }

    func deleteServer(_ profile: ServerProfile) {
        guard let store = store else { return }
        let wasActive = (store.connection.activeServerId == profile.id)
        if wasActive {
            let currentKey = store.composer.activeDraftKey
            store.composer.discardDraftAndAttachments(for: currentKey)
            store.composer.clearStagedImages(forServerId: profile.id)
            disconnect()
        } else {
            store.composer.clearStagedImages(forServerId: profile.id)
        }
        _ = store.connection.removeServer(profile)
        if wasActive {
            let nextServer = store.connection.servers.first
            switchServerContextIfNeeded(to: nextServer, previousWasDeleted: true)
            if nextServer == nil {
                store.navigation.isServerSetupPresented = true
            }
        }
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        guard let store = store else { throw AgentBackendError.notConnected }
        let targetBackend: AgentBackend
        if profile.backendKind == store.backend.backendKind {
            targetBackend = store.backend
        } else if let resolved = store.backendRegistry.makeBackend(for: profile.backendKind) {
            targetBackend = resolved
        } else {
            throw AgentBackendError.unsupported("当前客户端未注册 \(profile.backendKind.displayName) 协议适配器")
        }
        return try await targetBackend.testConnection(profile: profile, secret: secret)
    }

    func connect(
        to profile: ServerProfile,
        overrideSecret: String? = nil,
        userInitiated: Bool = true,
        silentToast: Bool = false,
        cancelPendingReconnect: Bool = true
    ) async {
        guard store != nil else { return }
        if isConnectInFlight && !userInitiated { return }

        connectGeneration &+= 1
        let myGen = connectGeneration
        activeConnectTask?.cancel()

        if cancelPendingReconnect {
            reconnectTask?.cancel()
            reconnectTask = nil
        }

        let task = Task { @MainActor [weak self] in
            guard let self = self, let store = self.store, self.connectGeneration == myGen else { return }
            self.isConnectInFlight = true
            defer {
                if self.connectGeneration == myGen {
                    self.isConnectInFlight = false
                    self.activeConnectTask = nil
                }
            }

            if userInitiated {
                self.reconnectAttempt = 0
            }
            self.shouldAutoReconnect = true
            store.sessionCoordinator.cancelInFlightAttachTasks()
            self.switchServerContextIfNeeded(to: profile)

            guard store.ensureBackend(for: profile.backendKind) else {
                let msg = "当前客户端未注册 \(profile.backendKind.displayName) 协议适配器"
                self.shouldAutoReconnect = false
                store.connection.connectionState = .error(msg)
                if !silentToast { store.showToast(msg) }
                return
            }

            store.backend.disconnect(notify: false, clearCookies: false)
            store.timeline.activeRuntimeSessionId = nil

            guard let baseURL = profile.normalizedBaseURL else {
                self.shouldAutoReconnect = false
                store.connection.connectionState = .error("服务器地址无效")
                return
            }

            let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
            if overrideSecret != nil {
                self.hasExistingAuthCookie = false
            }
            store.connection.saveServers()
            store.connection.connectionState = self.reconnectAttempt > 0
                ? .reconnecting(attempt: self.reconnectAttempt)
                : .connecting
            AppLogger.shared.net("Conn", "connect gen=\(myGen) attempt=\(self.reconnectAttempt) userInitiated=\(userInitiated) server=\(profile.name) kind=\(profile.backendKind.rawValue) auth=\(profile.authMode.rawValue)")

            do {
                let handshake = try await store.backend.connect(
                    profile: profile,
                    baseURL: baseURL,
                    secret: secret,
                    reuseAuthCookie: !userInitiated && self.hasExistingAuthCookie && overrideSecret == nil,
                    isInBackground: self.isInBackground
                )
                guard !Task.isCancelled, self.connectGeneration == myGen else { return }

                store.telemetry.latencyMs = handshake.latencyMs
                store.connection.serverVersion = handshake.version
                store.connection.serverCommit = handshake.commit
                store.connection.currentUserDisplay = handshake.userDisplay ?? ""
                self.hasExistingAuthCookie = handshake.hasAuthCookie

                if self.reconnectAttempt > 0 {
                    store.telemetry.reconnectCount += 1
                }
                self.reconnectAttempt = 0
                self.lastConnectedAt = Date()
                store.connection.connectionState = .connected(version: handshake.version)
                store.navigation.isServerSetupPresented = false
                store.syncRealtimePingPreference()
                AppLogger.shared.net("Conn", "connected gen=\(myGen) \(profile.backendKind.rawValue) v\(handshake.version) (\(handshake.commit))")

                let needArchived = !store.sessionCoordinator.hasLoadedArchivedOnce || store.navigation.sidebarTab == .archived
                Task { await store.sessionCoordinator.refreshSessions(includeArchived: needArchived) }
                Task { await store.sessionCoordinator.refreshWorkspaces() }
                Task { await store.controlCoordinator.refreshModels() }
                Task { await store.sessionCoordinator.refreshActiveSessionStatuses() }

                if let existing = store.sessionList.selectedSessionId {
                    Task { await store.streamEngine.reconcileAfterReconnect(sessionId: existing) }
                }
            } catch is CancellationError {
                return
            } catch let backendErr as AgentBackendError {
                guard !Task.isCancelled, self.connectGeneration == myGen else { return }
                store.telemetry.lastErrorSummary = backendErr.localizedDescription
                AppLogger.shared.error("Conn", "connect backend error: \(backendErr.localizedDescription)")
                store.telemetry.latencyMs = nil
                store.connection.connectionState = .error(backendErr.localizedDescription)
                if backendErr.isUnauthorized {
                    self.shouldAutoReconnect = false
                    store.showToast(backendErr.localizedDescription)
                } else {
                    if !silentToast { store.showToast(backendErr.localizedDescription) }
                    self.scheduleReconnect()
                }
            } catch {
                guard !Task.isCancelled, self.connectGeneration == myGen else { return }
                store.telemetry.lastErrorSummary = error.localizedDescription
                AppLogger.shared.error("Conn", "connect error: \(error.localizedDescription)")
                store.telemetry.latencyMs = nil
                store.connection.connectionState = .error(error.localizedDescription)
                if !silentToast { store.showToast(error.localizedDescription) }
                self.scheduleReconnect()
            }
        }
        activeConnectTask = task
        await task.value
    }

    func disconnect() {
        guard let store = store else { return }
        connectGeneration &+= 1
        activeConnectTask?.cancel()
        activeConnectTask = nil
        isConnectInFlight = false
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
        store.sessionList.isCurrentSessionStreaming = false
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

import Foundation
import Network
import SwiftUI
import UIKit

/// Thin zero-`@Published` application coordinator that owns the focused state domain stores
/// and the `AgentBackend` boundary. Views inject `AppStore` for action dispatch without incurring
/// cross-domain SwiftUI redraws, and observe ONLY the specific domain store(s) they render.
@MainActor
final class AppStore: ObservableObject {
    // MARK: - Domain Stores (Redraw-Isolated)
    let preferences = AppPreferencesStore()
    let navigation = AppNavigationStore()
    let connection = ConnectionStore()
    let sessionList = SessionListStore()
    let timeline = ChatTimelineStore()
    let composer = ComposerStore()
    let modelConfig = ModelConfigStore()

    // MARK: - Backend Boundary
    let backend: AgentBackend
    var telemetry: NetworkTelemetry { connection.telemetry }
    let isDemoMode: Bool

    // MARK: - Internal Connection & Lifecycle State
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastAppliedNetworkChannel: NetworkChannelKind?
    private var lastAppliedNetworkSatisfied: Bool?
    private var lastAppliedNetworkSignature: String = ""

    private var shouldAutoReconnect: Bool = false
    private var isConnectInFlight: Bool = false
    private var isInBackground: Bool = false
    private var hasExistingAuthCookie: Bool = false
    private var hasLoadedArchivedOnce: Bool = false
    private var pendingSessionsRefresh: Bool = false
    private var pendingIncludeArchived: Bool = false
    private var sessionsRefreshDebounceTask: Task<Void, Never>?
    private var inFlightAttachTasks: [String: Task<String?, Never>] = [:]
    private var turnStartTimes: [String: Date] = [:]
    private var lastConnectedAt: Date?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var sessionOpenToken: Int = 0

    // Watchdog state
    private var lastStreamEventAt: Date?
    private var lastWatchdogReconcileAt: Date = .distantPast
    private var streamWatchdogTask: Task<Void, Never>?
    private var isReconcilingSession: Bool = false
    private var enteredBackgroundAt: Date?
    private let streamWatchdogTickNs: UInt64 = 5_000_000_000
    private let streamStalledThreshold: TimeInterval = 18.0
    private let streamSilentThreshold: TimeInterval = 35.0
    private let streamReconcileInterval: TimeInterval = 15.0

    // MARK: - Convenience Accessors (Non-Published)

    var browserAuthCookies: [HTTPCookie] { backend.authCookies }
    var browserAuthBearerToken: String? { backend.authBearerToken }

    var currentLinkContext: LinkContext {
        LinkContext(
            baseURL: connection.activeServer?.normalizedBaseURL,
            profileName: connection.activeServer?.profileName ?? "default",
            sessionId: sessionList.selectedSessionId ?? timeline.activeRuntimeSessionId
        )
    }

    // MARK: - Init

    init(demoMode: Bool = false, backend: AgentBackend = HermesBackend()) {
        self.isDemoMode = demoMode
        self.backend = backend

        sessionList.isDemoMode = demoMode
        timeline.isDemoMode = demoMode
        composer.isDemoMode = demoMode
        LocalDraftOutboxStore.shared.isDemoMode = demoMode
        LocalCacheDatabase.shared.isDemoMode = demoMode
        NotificationActionManager.shared.configure(isDemoMode: demoMode)
        NotificationActionManager.shared.onApprovalAction = { [weak self] approvalId, sessionId, choice in
            guard let self = self else { return }
            await self.handleBackgroundNotificationApproval(approvalId: approvalId, sessionId: sessionId, choice: choice)
        }
        NotificationActionManager.shared.onOpenSession = { [weak self] sessionId in
            guard let self = self else { return }
            await self.openSession(id: sessionId)
        }

        timeline.onStreamingChanged = { [weak self] streaming in
            self?.composer.isTurnStreaming = streaming
        }

        setupBackendCallbacks()

        if demoMode {
            DemoDataSeeder.seed(store: self)
        } else {
            AppLogger.shared.info("App", "HermesGo \(AppVersion.fullDisplayString) launched")
            if let server = connection.activeServer {
                hydrateOfflineSnapshot(for: server)
                startNetworkMonitor()
                Task { await connect(to: server, userInitiated: true) }
            } else {
                composer.updateDraftContext(serverId: nil, sessionId: nil, restoreSaved: true)
                startNetworkMonitor()
                navigation.isServerSetupPresented = true
            }
        }
    }

    /// Cold-start instant hydration from SQLite: populates sidebar, bookmarks, and auto-restores
    /// the last opened session immediately (<20ms) so cached history is readable even offline.
    private func hydrateOfflineSnapshot(for server: ServerProfile) {
        let serverId = server.id.uuidString
        sessionList.hydrateFromCache(serverId: serverId)
        timeline.hydrateBookmarks(serverId: serverId, currentSessionId: nil)

        if let lastSessionId = LocalCacheDatabase.shared.lastOpenedSessionIdSync(serverId: serverId) {
            let cachedMsgs = timeline.cachedMessages(serverId: serverId, sessionId: lastSessionId)
            let hasSummary = sessionList.sessions.contains(where: { $0.id == lastSessionId })
                || sessionList.archivedSessions.contains(where: { $0.id == lastSessionId })
            if hasSummary || (cachedMsgs?.isEmpty == false) {
                sessionList.selectedSessionId = lastSessionId
                let uiState = LocalCacheDatabase.shared.loadSessionUIStateSync(serverId: serverId, sessionId: lastSessionId)
                if let msgs = cachedMsgs {
                    timeline.messages = mergeOutboxEntries(into: msgs, sessionId: lastSessionId)
                    timeline.updateTurnCount()
                }
                timeline.oldestCursor = uiState?.oldestCursor
                timeline.hasMoreHistory = uiState?.hasMoreRemote ?? false
                timeline.loadedRemoteRowCount = uiState?.loadedRemoteRowCount ?? 0
                timeline.refreshBookmarkIdSet(forSessionId: lastSessionId)
                if let summary = sessionList.selectedSession {
                    if let cwd = summary.cwd, !cwd.isEmpty {
                        composer.selectedWorkspaceCwd = cwd
                    }
                    applySummaryUsage(summary)
                }
                composer.updateDraftContext(serverId: server.id, sessionId: lastSessionId, restoreSaved: true)
                timeline.requestScrollToBottom(animated: false)
                return
            }
        }

        composer.updateDraftContext(serverId: server.id, sessionId: nil, restoreSaved: true)
    }

    // MARK: - Navigation & Links

    func showToast(_ message: String, duration: Double = 2.8) {
        navigation.showToast(message, duration: duration)
    }

    func setSidebarTab(_ tab: SidebarTab) {
        navigation.sidebarTab = tab
        sessionList.activeTab = tab
        if tab == .archived {
            Task { await refreshSessions(includeArchived: true) }
        }
    }

    func openLink(_ rawURL: URL) {
        openLinkString(rawURL.absoluteString)
    }

    func openLinkString(_ raw: String) {
        guard let resolved = LinkResolver.resolve(raw, context: currentLinkContext) else {
            showToast("无法识别链接地址")
            return
        }
        if LinkResolver.isWebURL(resolved) {
            navigation.activeOverlay = .none
            navigation.activeBrowserRequest = BrowserLaunchRequest(url: resolved)
        } else {
            UIApplication.shared.open(resolved)
        }
    }

    func fetchAuthenticatedImageData(from urlString: String) async throws -> Data {
        try await backend.fetchImageData(from: urlString, sessionId: sessionList.selectedSessionId)
    }

    // MARK: - Background Notifications & Quick Approval Reply

    func setBackgroundNotificationsEnabled(_ enabled: Bool) async {
        if !enabled {
            preferences.backgroundNotificationsEnabled = false
            return
        }
        if isDemoMode {
            preferences.backgroundNotificationsEnabled = true
            showToast("已开启后台通知与审批回包")
            return
        }
        let granted = await NotificationActionManager.shared.requestAuthorizationIfNeeded()
        if granted {
            preferences.backgroundNotificationsEnabled = true
            showToast("已开启后台通知与审批回包")
        } else {
            preferences.backgroundNotificationsEnabled = false
            showToast("请在系统设置中允许 HermesGo 通知权限")
        }
    }

    private func handleBackgroundNotificationApproval(approvalId: String, sessionId: String, choice: String) async {
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "HermesApprovalReply")
        defer {
            if !timeline.isStreaming && sessionList.runningSessionIds.isEmpty {
                NotificationActionManager.shared.endBackgroundGraceTask()
            }
        }
        if !backend.isConnected, let server = connection.activeServer {
            await connect(to: server, userInitiated: false, silentToast: true)
        }
        if let existing = timeline.pendingApprovals.first(where: { $0.id == approvalId || $0.promptId == approvalId }) {
            await respondApproval(existing, choice: choice)
            return
        }
        let synthetic = PendingApprovalRequest(
            id: approvalId,
            rpcId: nil,
            promptId: approvalId,
            executionGeneration: timeline.activeExecutionGeneration,
            sessionId: sessionId.isEmpty ? (timeline.activeRuntimeSessionId ?? sessionList.selectedSessionId ?? "") : sessionId,
            kind: "command",
            command: "",
            description: "",
            path: nil,
            host: nil,
            risk: nil,
            choices: ["once", "session", "deny"]
        )
        await respondApproval(synthetic, choice: choice)
    }

    private func postBackgroundApprovalIfNeeded(_ req: PendingApprovalRequest) {
        guard isInBackground, preferences.backgroundNotificationsEnabled else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "HermesApprovalWait")
        let title = sessionList.sessions.first(where: { $0.id == req.sessionId })?.displayTitle
            ?? sessionList.selectedSession?.displayTitle
            ?? "HermesGo"
        let detail = !req.command.isEmpty ? req.command : (req.path ?? req.host ?? req.description)
        NotificationActionManager.shared.postApprovalNotification(
            approvalId: req.promptId ?? req.id,
            sessionId: req.sessionId,
            sessionTitle: title,
            commandSummary: detail
        )
    }

    // MARK: - App Lifecycle & Network Monitoring

    func handleScenePhase(_ phase: ScenePhase) {
        guard !isDemoMode else { return }
        switch phase {
        case .active:
            isInBackground = false
            NotificationActionManager.shared.endBackgroundGraceTask()
            let backgroundDuration = enteredBackgroundAt.map { Date().timeIntervalSince($0) } ?? 0
            enteredBackgroundAt = nil
            backend.setPausedForBackground(false)
            if timeline.isStreaming {
                startStreamWatchdogIfNeeded()
            }
            guard shouldAutoReconnect, let server = connection.activeServer else { return }
            if !backend.isConnected || !connection.connectionState.isConnected {
                reconnectAttempt = 0
                Task { await connect(to: server, userInitiated: false, silentToast: true) }
            } else {
                let connectedBefore = self.lastConnectedAt
                let needsReconcile = timeline.isStreaming || (sessionList.selectedSessionId != nil && backgroundDuration >= 10)
                Task {
                    do {
                        let ms = try await backend.sendProtocolPing(timeoutSeconds: 3)
                        telemetry.recordSuccess(ms)
                        AppLogger.shared.net("App", "foreground resume ping ok (\(ms) ms)")
                        if needsReconcile {
                            await reconcileActiveSession(forceReconnectIfUnhealthy: false)
                            await refreshActiveSessionStatuses()
                        }
                    } catch {
                        guard self.lastConnectedAt == connectedBefore else { return }
                        AppLogger.shared.warn("App", "foreground resume ping failed: \(error.localizedDescription), reconnecting")
                        if shouldAutoReconnect {
                            reconnectAttempt = 0
                            await connect(to: server, userInitiated: false, silentToast: true)
                        }
                    }
                }
            }
        case .background:
            isInBackground = true
            enteredBackgroundAt = Date()
            composer.speechInput.stopRecording()
            if preferences.backgroundNotificationsEnabled && (timeline.isStreaming || !sessionList.runningSessionIds.isEmpty) {
                NotificationActionManager.shared.beginBackgroundGraceTask(reason: "HermesStreaming")
            }
            backend.setPausedForBackground(true)
            stopStreamWatchdog()
            composer.flushCurrentDraftImmediately()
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

    private nonisolated static func classifyChannel(_ path: NWPath) -> (NetworkChannelKind, Bool) {
        let hasVPN = path.availableInterfaces.contains { $0.name.hasPrefix("utun") }
        if path.usesInterfaceType(.wiredEthernet) { return (.wired, hasVPN) }
        if path.usesInterfaceType(.wifi) { return (.wifi, hasVPN) }
        if path.usesInterfaceType(.cellular) { return (hasVPN ? .cellularVPN : .cellular, hasVPN) }
        return (.other, hasVPN)
    }

    private func startNetworkMonitor() {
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
                guard let self = self else { return }
                self.telemetry.channel = channel
                self.telemetry.isVPNActive = hasVPN
                self.telemetry.isNetworkSatisfied = satisfied

                if self.lastAppliedNetworkChannel == nil {
                    self.lastAppliedNetworkChannel = channel
                    self.lastAppliedNetworkSatisfied = satisfied
                    self.lastAppliedNetworkSignature = sig
                    return
                }

                self.pathDebounceTask?.cancel()
                self.pathDebounceTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self = self else { return }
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

                    guard !self.isInBackground, self.shouldAutoReconnect, let server = self.connection.activeServer, satisfied else { return }
                    let justConnected = self.lastConnectedAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
                    if !self.backend.isConnected || (primaryChanged && !justConnected) {
                        self.reconnectAttempt = 0
                        await self.connect(to: server, userInitiated: false, silentToast: true)
                    } else if routeChanged || primaryChanged {
                        do {
                            let ms = try await self.backend.sendProtocolPing(timeoutSeconds: 1.5)
                            self.telemetry.recordSuccess(ms)
                        } catch {
                            AppLogger.shared.warn("NWPath", "probe failed after route change, reconnecting")
                            self.reconnectAttempt = 0
                            await self.connect(to: server, userInitiated: false, silentToast: true)
                        }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.hermesgo.netmonitor"))
        self.pathMonitor = monitor
    }

    // MARK: - Server CRUD & Connection

    func saveServer(_ profile: ServerProfile, secret: String, connectImmediately: Bool = true) {
        connection.upsertServer(profile, secret: secret)
        if connectImmediately && !isDemoMode {
            Task { await connect(to: profile, overrideSecret: secret.isEmpty ? nil : secret, userInitiated: true) }
        }
    }

    func deleteServer(_ profile: ServerProfile) {
        let wasActive = connection.removeServer(profile)
        if wasActive {
            disconnect()
        }
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        try await backend.testConnection(profile: profile, secret: secret)
    }

    func connect(
        to profile: ServerProfile,
        overrideSecret: String? = nil,
        userInitiated: Bool = true,
        silentToast: Bool = false,
        cancelPendingReconnect: Bool = true
    ) async {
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
        cancelInFlightAttachTasks()
        backend.disconnect(notify: false, clearCookies: false)
        timeline.activeRuntimeSessionId = nil

        guard let baseURL = profile.normalizedBaseURL else {
            shouldAutoReconnect = false
            connection.connectionState = .error("服务器地址无效")
            return
        }

        let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        let serverChanged = (connection.activeServerId != profile.id)
        if serverChanged {
            composer.flushCurrentDraftImmediately()
        }
        connection.activeServerId = profile.id
        if serverChanged {
            timeline.clearMemoryCache()
            RemoteImageMemoryCache.shared.clear()
            hasLoadedArchivedOnce = false
            hasExistingAuthCookie = false
            sessionList.runningSessionIds.removeAll()
            sessionList.unreadSessionIds.removeAll()
            backend.disconnect(notify: false, clearCookies: true)
            sessionList.sessions = []
            sessionList.archivedSessions = []
            sessionList.selectedSessionId = nil
            timeline.resetForNewSession(model: modelConfig.currentModel, provider: modelConfig.currentProvider)
            hydrateOfflineSnapshot(for: profile)
        }
        if overrideSecret != nil {
            hasExistingAuthCookie = false
        }
        connection.saveServers()
        connection.connectionState = reconnectAttempt > 0 ? .reconnecting(attempt: reconnectAttempt) : .connecting
        AppLogger.shared.net("Conn", "connect attempt=\(reconnectAttempt) userInitiated=\(userInitiated) server=\(profile.name) auth=\(profile.authMode.rawValue)")

        do {
            let handshake = try await backend.connect(
                profile: profile,
                baseURL: baseURL,
                secret: secret,
                reuseAuthCookie: !userInitiated && hasExistingAuthCookie && overrideSecret == nil,
                isInBackground: isInBackground
            )
            telemetry.latencyMs = handshake.latencyMs
            connection.serverVersion = handshake.version
            connection.serverCommit = handshake.commit
            if let user = handshake.userDisplay {
                connection.currentUserDisplay = user
            }
            hasExistingAuthCookie = handshake.hasAuthCookie

            if reconnectAttempt > 0 {
                telemetry.reconnectCount += 1
            }
            reconnectAttempt = 0
            lastConnectedAt = Date()
            connection.connectionState = .connected(version: handshake.version)
            navigation.isServerSetupPresented = false
            AppLogger.shared.net("Conn", "connected Hermes v\(handshake.version) (\(handshake.commit))")

            let needArchived = !hasLoadedArchivedOnce || navigation.sidebarTab == .archived
            Task { await refreshSessions(includeArchived: needArchived) }
            Task { await refreshWorkspaces() }
            Task { await refreshModels() }
            Task { await refreshActiveSessionStatuses() }

            if let existing = sessionList.selectedSessionId {
                Task { await reconcileAfterReconnect(sessionId: existing) }
            }
        } catch let httpErr as HermesHTTPError {
            telemetry.lastErrorSummary = httpErr.localizedDescription
            AppLogger.shared.error("Conn", "connect HTTP error: \(httpErr.localizedDescription)")
            telemetry.latencyMs = nil
            connection.connectionState = .error(httpErr.localizedDescription)
            if case .unauthorized = httpErr {
                shouldAutoReconnect = false
                showToast(httpErr.localizedDescription)
            } else {
                if !silentToast { showToast(httpErr.localizedDescription) }
                scheduleReconnect()
            }
        } catch {
            telemetry.lastErrorSummary = error.localizedDescription
            AppLogger.shared.error("Conn", "connect error: \(error.localizedDescription)")
            telemetry.latencyMs = nil
            connection.connectionState = .error(error.localizedDescription)
            if !silentToast { showToast(error.localizedDescription) }
            scheduleReconnect()
        }
    }

    func disconnect() {
        shouldAutoReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        sessionsRefreshDebounceTask?.cancel()
        sessionsRefreshDebounceTask = nil
        timeline.discardPendingStreamDeltas()
        stopStreamWatchdog()
        cancelInFlightAttachTasks()
        reconnectAttempt = 0
        hasExistingAuthCookie = false
        hasLoadedArchivedOnce = false
        pendingSessionsRefresh = false
        pendingIncludeArchived = false
        backend.disconnect(notify: false, clearCookies: true)
        connection.connectionState = .disconnected
        telemetry.latencyMs = nil
        timeline.activeRuntimeSessionId = nil
        timeline.activeSessionRevision = 0
        timeline.activeExecutionGeneration = 0
        sessionList.runningSessionIds.removeAll()
        sessionList.unreadSessionIds.removeAll()
        turnStartTimes.removeAll()
        timeline.activeTurnStartedAt = nil
        lastConnectedAt = nil
        timeline.clearMemoryCache()
    }

    private func cancelInFlightAttachTasks() {
        for (_, task) in inFlightAttachTasks {
            task.cancel()
        }
        inFlightAttachTasks.removeAll()
    }

    private func scheduleReconnect() {
        guard !isDemoMode, shouldAutoReconnect, !isInBackground, let server = connection.activeServer else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        let delays: [Double] = [1, 2, 3, 5, 8, 12, 15]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        connection.connectionState = .reconnecting(attempt: reconnectAttempt)
        telemetry.latencyMs = nil
        AppLogger.shared.net("Conn", "scheduling reconnect #\(reconnectAttempt) in \(Int(delay))s")
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.shouldAutoReconnect, !self.isInBackground else { return }
            self.reconnectTask = nil
            await self.connect(to: server, userInitiated: false, silentToast: true, cancelPendingReconnect: false)
        }
    }

    func runLiveNetworkDiagnostics() async -> LiveDiagnosticResult {
        telemetry.isRunningDiagnostic = true
        defer { telemetry.isRunningDiagnostic = false }

        if isDemoMode {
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
            telemetry.lastDiagnostic = demo
            return demo
        }

        let res = await backend.measureDiagnostics(
            baseURL: connection.activeServer?.normalizedBaseURL,
            channel: telemetry.channel,
            isVPNActive: telemetry.isVPNActive
        )
        if let last = res.wsSpacedSamples.last { telemetry.recordSuccess(last) }
        if let lastRpc = res.rpcSpacedSamples.last { telemetry.lastRpcPingMs = lastRpc }
        telemetry.lastDiagnostic = res
        return res
    }

    // MARK: - Workspaces & Sessions

    func refreshWorkspaces() async {
        guard !isDemoMode else { return }
        do {
            let (fetched, defCwd) = try await backend.fetchWorkspaces()
            sessionList.defaultWorkspaceCwd = defCwd
            sessionList.mergeWorkspaces(fetched: fetched)
            if composer.selectedWorkspaceCwd.isEmpty && !defCwd.isEmpty {
                composer.selectedWorkspaceCwd = defCwd
            }
        } catch {
            sessionList.mergeWorkspaces(fetched: [])
        }
    }

    func scheduleRefreshSessions(delayMs: UInt64 = 800, includeArchived: Bool = false) {
        guard !isDemoMode else { return }
        if includeArchived { pendingIncludeArchived = true }
        sessionsRefreshDebounceTask?.cancel()
        sessionsRefreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.sessionsRefreshDebounceTask = nil
            let wantArchived = self.pendingIncludeArchived || includeArchived
            self.pendingIncludeArchived = false
            await self.refreshSessions(includeArchived: wantArchived)
        }
    }

    func refreshSessions(includeArchived: Bool = false) async {
        guard !isDemoMode else { return }
        if sessionList.isLoadingSessions {
            pendingSessionsRefresh = true
            pendingIncludeArchived = pendingIncludeArchived || includeArchived
            return
        }
        sessionList.isLoadingSessions = true
        defer {
            sessionList.isLoadingSessions = false
            if pendingSessionsRefresh {
                pendingSessionsRefresh = false
                let nextArchived = pendingIncludeArchived
                pendingIncludeArchived = false
                Task { [weak self] in
                    await self?.refreshSessions(includeArchived: nextArchived)
                }
            }
        }
        do {
            if includeArchived {
                async let active = backend.fetchSessions(archived: "exclude", limit: 100, offset: 0)
                async let archived = backend.fetchSessions(archived: "only", limit: 50, offset: 0)
                sessionList.sessions = try await active
                sessionList.archivedSessions = (try? await archived) ?? []
                hasLoadedArchivedOnce = true
            } else {
                sessionList.sessions = try await backend.fetchSessions(archived: "exclude", limit: 100, offset: 0)
            }
            sessionList.mergeWorkspaces(fetched: sessionList.workspaces)
            if sessionList.expandedWorkspaces.isEmpty, let first = sessionList.groupedWorkspaces.first {
                sessionList.expandedWorkspaces.insert(first.name)
            }
            sessionList.persistSessionsToCache(serverId: connection.activeServerKey, includeArchived: includeArchived)
            if backend.isConnected {
                Task { await refreshActiveSessionStatuses() }
            }
        } catch {
            if sessionList.sessions.isEmpty {
                showToast("加载会话失败: \(error.localizedDescription)")
            }
        }
    }

    func refreshActiveSessionStatuses() async {
        guard !isDemoMode, backend.isConnected else { return }
        guard let rows = await backend.fetchActiveSessionStatuses(
            profileName: connection.activeServer?.profileName,
            currentSessionId: sessionList.selectedSessionId
        ) else { return }

        var nextRunning = Set<String>()
        for row in rows {
            guard let sid = (row["id"] as? String) ?? (row["session_key"] as? String), !sid.isEmpty else { continue }
            let status = (row["status"] as? String ?? "").lowercased()
            if status == "working" || status == "starting" || status == "waiting" {
                nextRunning.insert(sid)
            }
        }
        let finished = sessionList.runningSessionIds.subtracting(nextRunning)
        for sid in finished where sid != sessionList.selectedSessionId && sid != timeline.activeRuntimeSessionId {
            sessionList.unreadSessionIds.insert(sid)
            sessionList.locallyReadSessionAt.removeValue(forKey: sid)
        }
        if timeline.isStreaming {
            if let sel = sessionList.selectedSessionId { nextRunning.insert(sel) }
            if let rt = timeline.activeRuntimeSessionId { nextRunning.insert(rt) }
        }
        if sessionList.runningSessionIds != nextRunning {
            sessionList.runningSessionIds = nextRunning
        }
    }

    // MARK: - Streaming Watchdog & Reconciliation

    private func startStreamWatchdogIfNeeded() {
        guard !isDemoMode, !isInBackground, timeline.isStreaming else { return }
        if lastStreamEventAt == nil {
            lastStreamEventAt = Date()
        }
        guard streamWatchdogTask == nil else { return }
        let tickNs = streamWatchdogTickNs
        streamWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNs)
                guard !Task.isCancelled, let self = self else { return }
                await self.runStreamWatchdogTick()
            }
        }
    }

    private func stopStreamWatchdog() {
        streamWatchdogTask?.cancel()
        streamWatchdogTask = nil
        lastStreamEventAt = nil
    }

    private func runStreamWatchdogTick() async {
        guard !isDemoMode, !isInBackground, timeline.isStreaming else {
            stopStreamWatchdog()
            return
        }
        guard timeline.pendingApprovals.isEmpty, timeline.pendingClarifies.isEmpty else { return }
        guard !isReconcilingSession else { return }

        let now = Date()
        let referenceTime = lastStreamEventAt ?? timeline.activeTurnStartedAt ?? now
        let silentFor = now.timeIntervalSince(referenceTime)
        let sinceLastReconcile = now.timeIntervalSince(lastWatchdogReconcileAt)

        if silentFor >= streamSilentThreshold && sinceLastReconcile >= streamReconcileInterval {
            AppLogger.shared.warn("Watchdog", "stream silent for \(Int(silentFor))s, verifying WS and reconciling")
            await reconcileActiveSession(forceReconnectIfUnhealthy: true)
        } else if silentFor >= streamStalledThreshold && sinceLastReconcile >= streamReconcileInterval {
            AppLogger.shared.warn("Watchdog", "stream stalled for \(Int(silentFor))s, reconciling via session.resume")
            await reconcileActiveSession(forceReconnectIfUnhealthy: false)
        }
    }

    private func reconcileAfterReconnect(sessionId: String) async {
        _ = await attachRuntimeSession(storedId: sessionId, showError: false)
        guard sessionList.selectedSessionId == sessionId else { return }
        if !timeline.isStreaming {
            await refreshTranscriptForCurrentSession(sessionId: sessionId, onlyIfPinned: true)
        }
    }

    func reconcileActiveSession(forceReconnectIfUnhealthy: Bool) async {
        guard !isDemoMode, !isReconcilingSession, let sid = sessionList.selectedSessionId else { return }
        isReconcilingSession = true
        lastWatchdogReconcileAt = Date()
        defer { isReconcilingSession = false }

        if !backend.isConnected {
            if let server = connection.activeServer, shouldAutoReconnect {
                await connect(to: server, userInitiated: false, silentToast: true)
            }
            return
        }

        if forceReconnectIfUnhealthy {
            do {
                let ms = try await backend.sendProtocolPing(timeoutSeconds: 2.5)
                telemetry.recordSuccess(ms)
            } catch {
                AppLogger.shared.warn("Watchdog", "WS ping failed during silent stream: \(error.localizedDescription), reconnecting")
                if let server = connection.activeServer, shouldAutoReconnect {
                    reconnectAttempt = 0
                    await connect(to: server, userInitiated: false, silentToast: true)
                }
                return
            }
        }

        let wasStreaming = timeline.isStreaming
        do {
            let res = try await backend.resumeSession(
                sessionId: sid,
                profileName: connection.activeServer?.profileName,
                timeoutSeconds: 12
            )
            guard sessionList.selectedSessionId == sid else { return }
            timeline.activeRuntimeSessionId = res.runtimeSessionId
            if let rev = res.revision { timeline.activeSessionRevision = rev }
            if let gen = res.executionGeneration { timeline.activeExecutionGeneration = gen }
            if let info = res.info { applySessionLiveInfo(info) }
            for p in res.prompts { ingestCanonicalPendingPrompt(p, sessionId: res.runtimeSessionId) }

            let serverRunning = res.running ?? false
            if serverRunning {
                timeline.isStreaming = true
                sessionList.runningSessionIds.insert(sid)
                sessionList.runningSessionIds.insert(res.runtimeSessionId)
                startStreamWatchdogIfNeeded()
            } else {
                timeline.flushPendingStreamDeltas()
                if let idx = timeline.currentStreamingMessageIndex() {
                    timeline.messages[idx].isStreaming = false
                }
                timeline.isStreaming = false
                timeline.statusLine = nil
                timeline.activeTurnStartedAt = nil
                timeline.lastStreamMessageId = nil
                sessionList.runningSessionIds.remove(sid)
                sessionList.runningSessionIds.remove(res.runtimeSessionId)
                stopStreamWatchdog()
                if wasStreaming {
                    AppLogger.shared.info("Watchdog", "session completed while silent/backgrounded, syncing transcript sid=\(sid.prefix(16))")
                }
                await refreshTranscriptForCurrentSession(sessionId: sid, onlyIfPinned: true)
                scheduleRefreshSessions()
            }
        } catch {
            AppLogger.shared.warn("Watchdog", "reconcile session.resume failed: \(error.localizedDescription)")
        }
    }

    private func refreshTranscriptForCurrentSession(sessionId: String, onlyIfPinned: Bool) async {
        do {
            let page = try await backend.fetchMessagesPage(sessionId: sessionId, limit: 60, beforeCursor: nil, offset: 0)
            guard sessionList.selectedSessionId == sessionId, timeline.lastStreamMessageId == nil else { return }
            let mergedLatest = mergeOutboxEntries(into: page.messages, sessionId: sessionId)
            let combined = preserveAlreadyLoadedOlderPrefix(existing: timeline.messages, freshLatest: mergedLatest)
            let serverId = connection.activeServerKey
            timeline.persistMessages(combined, serverId: serverId, sessionId: sessionId)

            if combined.count == mergedLatest.count {
                timeline.oldestCursor = page.nextBeforeCursor
                timeline.hasMoreHistory = page.hasMore
                timeline.loadedRemoteRowCount = page.rawRowCount
            }
            timeline.hasSyncedCurrentSession = true
            persistSessionUIState(sessionId: sessionId, isPinnedToBottom: true)

            let changed = hasTranscriptChanged(old: timeline.messages, new: combined)
            if changed {
                timeline.messages = combined
                timeline.updateTurnCount()
                timeline.requestScrollToBottom(animated: false, onlyIfPinned: onlyIfPinned)
            }
        } catch {
            AppLogger.shared.warn("Session", "background transcript sync failed sid=\(sessionId.prefix(16)): \(error.localizedDescription)")
        }
    }

    private func preserveAlreadyLoadedOlderPrefix(existing: [ChatMessage], freshLatest: [ChatMessage]) -> [ChatMessage] {
        guard !existing.isEmpty, let firstFreshId = freshLatest.first?.id,
              let splitIndex = existing.firstIndex(where: { $0.id == firstFreshId }),
              splitIndex > 0 else {
            return freshLatest
        }
        let olderPrefix = Array(existing.prefix(splitIndex))
        let freshIds = Set(freshLatest.map { $0.id })
        let dedupedPrefix = olderPrefix.filter { !freshIds.contains($0.id) }
        return dedupedPrefix + freshLatest
    }

    private func hasTranscriptChanged(old: [ChatMessage], new: [ChatMessage]) -> Bool {
        old.count != new.count
            || old.last?.id != new.last?.id
            || old.last?.text != new.last?.text
            || old.last?.reasoning != new.last?.reasoning
            || old.last?.toolCalls.count != new.last?.toolCalls.count
            || old.last?.durationSeconds != new.last?.durationSeconds
    }

    private func mergeOutboxEntries(into serverMessages: [ChatMessage], sessionId: String) -> [ChatMessage] {
        let pending = LocalDraftOutboxStore.shared.entries(forServer: connection.activeServerId, sessionId: sessionId)
        guard !pending.isEmpty else { return serverMessages }
        var combined = serverMessages
        let recentUserTexts = Set(
            serverMessages
                .suffix(8)
                .filter { $0.role == .user }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        for entry in pending {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && recentUserTexts.contains(trimmed) {
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: entry.id)
                continue
            }
            if combined.contains(where: { $0.id == entry.id || ($0.submissionId != nil && $0.submissionId == entry.submissionId) }) {
                continue
            }
            combined.append(ChatMessage(
                id: entry.id,
                role: .user,
                text: entry.text,
                timestamp: Date(timeIntervalSince1970: entry.createdAt),
                sendStatus: entry.state == .sending ? .sending : .failed,
                sendStatusDetail: entry.lastError,
                submissionId: entry.submissionId,
                attachmentRefs: entry.attachments
            ))
        }
        return combined
    }

    private func resolveActiveTurnStart(for sessionId: String?) -> Date {
        if let sid = sessionId, let tracked = turnStartTimes[sid] {
            return tracked
        }
        if let lastUser = timeline.messages.last(where: { $0.role == .user }) {
            let diff = Date().timeIntervalSince(lastUser.timestamp)
            if diff >= 0 && diff <= 7200 {
                return lastUser.timestamp
            }
        }
        return Date()
    }

    private func applySummaryUsage(_ summary: SessionSummary) {
        let inp = summary.inputTokens ?? 0
        let out = summary.outputTokens ?? 0
        if inp + out > 0 {
            timeline.usage.inputTokens = inp
            timeline.usage.outputTokens = out
            timeline.usage.totalTokens = inp + out
        }
        if let tc = summary.toolCallCount, tc > 0 {
            timeline.usage.calls = tc
        }
    }

    private func persistSessionUIState(sessionId: String, isPinnedToBottom: Bool) {
        guard !isDemoMode else { return }
        let state = SessionUIStateRecord(
            serverId: connection.activeServerKey,
            sessionId: sessionId,
            lastOpenedAt: Date().timeIntervalSince1970,
            isPinnedToBottom: isPinnedToBottom,
            anchorMessageId: timeline.messages.last?.id,
            oldestCursor: timeline.oldestCursor,
            hasMoreRemote: timeline.hasMoreHistory,
            loadedRemoteRowCount: timeline.loadedRemoteRowCount,
            lastSyncedAt: timeline.hasSyncedCurrentSession ? Date().timeIntervalSince1970 : 0
        )
        LocalCacheDatabase.shared.saveSessionUIState(state)
    }

    // MARK: - Session Navigation, Upward Pagination, Fork & CRUD

    func startNewSession(cwd: String? = nil) {
        composer.flushCurrentDraftImmediately()
        composer.speechInput.stopRecording()
        stopStreamWatchdog()
        sessionOpenToken &+= 1
        navigation.activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            navigation.isDrawerOpen = false
        }
        sessionList.selectedSessionId = nil
        timeline.resetForNewSession(model: modelConfig.currentModel, provider: modelConfig.currentProvider)
        if let cwd = cwd, !cwd.isEmpty {
            composer.selectedWorkspaceCwd = cwd
        } else if composer.selectedWorkspaceCwd.isEmpty && !sessionList.defaultWorkspaceCwd.isEmpty {
            composer.selectedWorkspaceCwd = sessionList.defaultWorkspaceCwd
        }
        composer.updateDraftContext(serverId: connection.activeServerId, sessionId: nil, restoreSaved: true)
    }

    func openSession(id: String) async {
        let isSameSession = (sessionList.selectedSessionId == id && !timeline.messages.isEmpty)
        if !isSameSession {
            composer.flushCurrentDraftImmediately()
            composer.speechInput.stopRecording()
            timeline.discardPendingStreamDeltas()
            stopStreamWatchdog()
        }
        sessionOpenToken &+= 1
        let myToken = sessionOpenToken

        navigation.activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            navigation.isDrawerOpen = false
        }
        sessionList.selectedSessionId = id
        timeline.refreshBookmarkIdSet(forSessionId: id)
        if !isSameSession {
            composer.updateDraftContext(serverId: connection.activeServerId, sessionId: id, restoreSaved: true)
        }
        sessionList.markSessionRead(id)

        if !isSameSession {
            timeline.activeRuntimeSessionId = nil
            timeline.activeSessionRevision = 0
            timeline.activeExecutionGeneration = 0
            timeline.pendingApprovals = []
            timeline.pendingClarifies = []
            timeline.statusLine = nil
            timeline.lastStreamMessageId = nil
            timeline.hasMoreHistory = false
            timeline.isLoadingOlderMessages = false
            timeline.olderHistoryError = nil
            timeline.oldestCursor = nil
            timeline.loadedRemoteRowCount = 0
            timeline.hasSyncedCurrentSession = false
            timeline.isStreaming = sessionList.runningSessionIds.contains(id)
            timeline.activeTurnStartedAt = timeline.isStreaming ? resolveActiveTurnStart(for: id) : nil
            if timeline.isStreaming {
                startStreamWatchdogIfNeeded()
            }
            timeline.usage = SessionUsage()
        }

        if let summary = sessionList.selectedSession {
            if let cwd = summary.cwd, !cwd.isEmpty { composer.selectedWorkspaceCwd = cwd }
            applySummaryUsage(summary)
        }

        if isDemoMode {
            DemoDataSeeder.loadDemoMessages(into: self, for: id)
            timeline.refreshBookmarkIdSet(forSessionId: id)
            timeline.requestScrollToBottom()
            return
        }

        let serverId = connection.activeServerKey
        let cached = timeline.cachedMessages(serverId: serverId, sessionId: id)
        let savedUIState = LocalCacheDatabase.shared.loadSessionUIStateSync(serverId: serverId, sessionId: id)
        if let cached = cached {
            if !isSameSession {
                timeline.messages = mergeOutboxEntries(into: cached, sessionId: id)
                timeline.updateTurnCount()
                timeline.oldestCursor = savedUIState?.oldestCursor
                timeline.hasMoreHistory = savedUIState?.hasMoreRemote ?? false
                timeline.loadedRemoteRowCount = savedUIState?.loadedRemoteRowCount ?? 0
            }
            timeline.isLoadingMessages = false
            timeline.requestScrollToBottom()
        } else if !isSameSession {
            timeline.messages = []
            timeline.isLoadingMessages = true
        }
        persistSessionUIState(sessionId: id, isPinnedToBottom: true)

        if backend.isConnected && timeline.activeRuntimeSessionId == nil {
            Task { [weak self] in
                await self?.attachRuntimeSession(storedId: id, showError: false)
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let page = try await backend.fetchMessagesPage(sessionId: id, limit: 60, beforeCursor: nil, offset: 0)
            guard sessionOpenToken == myToken, sessionList.selectedSessionId == id, timeline.lastStreamMessageId == nil else { return }
            let loaded = mergeOutboxEntries(into: page.messages, sessionId: id)
            let elapsed = max(1, Int((Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0).rounded()))
            timeline.persistMessages(loaded, serverId: serverId, sessionId: id)
            timeline.oldestCursor = page.nextBeforeCursor
            timeline.hasMoreHistory = page.hasMore
            timeline.loadedRemoteRowCount = page.rawRowCount
            timeline.hasSyncedCurrentSession = true
            persistSessionUIState(sessionId: id, isPinnedToBottom: true)

            if cached == nil || hasTranscriptChanged(old: timeline.messages, new: loaded) {
                timeline.messages = loaded
                timeline.updateTurnCount()
                timeline.requestScrollToBottom()
            }
            timeline.isLoadingMessages = false
            AppLogger.shared.info("Session", "opened sid=\(id.prefix(16)) msgs=\(loaded.count) hasMore=\(page.hasMore) cached=\(cached != nil) (\(elapsed) ms)")
        } catch {
            guard sessionOpenToken == myToken else { return }
            timeline.isLoadingMessages = false
            AppLogger.shared.error("Session", "fetch messages failed sid=\(id.prefix(16)): \(error.localizedDescription)")
            if cached == nil {
                showToast("加载历史消息失败: \(error.localizedDescription)")
            }
        }
    }

    /// Loads the next older page of messages using Hermes `before_cursor` (or `offset` fallback),
    /// calling `beforePrepend()` right before mutating `timeline.messages` so scroll anchor stays locked.
    func loadOlderMessages(beforePrepend: @escaping () -> Void) async {
        guard !isDemoMode,
              let sid = sessionList.selectedSessionId,
              timeline.hasMoreHistory,
              !timeline.isLoadingOlderMessages else { return }

        let myToken = sessionOpenToken
        timeline.isLoadingOlderMessages = true
        timeline.olderHistoryError = nil
        defer {
            if sessionOpenToken == myToken {
                timeline.isLoadingOlderMessages = false
            }
        }

        do {
            let cursor = timeline.oldestCursor
            let fallbackOffset = (cursor == nil) ? max(timeline.loadedRemoteRowCount, timeline.messages.count) : 0
            let page = try await backend.fetchMessagesPage(
                sessionId: sid,
                limit: 60,
                beforeCursor: cursor,
                offset: fallbackOffset
            )
            guard sessionOpenToken == myToken, sessionList.selectedSessionId == sid else { return }

            let existingIds = Set(timeline.messages.map { $0.id })
            let freshOlder = page.messages.filter { !existingIds.contains($0.id) }

            timeline.oldestCursor = page.nextBeforeCursor
            timeline.loadedRemoteRowCount += page.rawRowCount
            timeline.hasMoreHistory = page.hasMore && !freshOlder.isEmpty

            if !freshOlder.isEmpty {
                beforePrepend()
                timeline.messages.insert(contentsOf: freshOlder, at: 0)
                timeline.updateTurnCount()
                timeline.persistMessages(timeline.messages, serverId: connection.activeServerKey, sessionId: sid)
            }
            persistSessionUIState(sessionId: sid, isPinnedToBottom: false)
            AppLogger.shared.info("Session", "loaded older page sid=\(sid.prefix(16)) added=\(freshOlder.count) hasMore=\(timeline.hasMoreHistory)")
        } catch {
            guard sessionOpenToken == myToken else { return }
            timeline.olderHistoryError = error.localizedDescription
            AppLogger.shared.warn("Session", "load older messages failed sid=\(sid.prefix(16)): \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func attachRuntimeSession(storedId: String, showError: Bool) async -> String? {
        guard backend.isConnected else { return nil }
        if let existingTask = inFlightAttachTasks[storedId] {
            let result = await existingTask.value
            if result == nil && showError {
                showToast("恢复会话失败，请稍后重试")
            }
            return result
        }
        let task = Task<String?, Never> { [weak self] in
            guard let self = self else { return nil }
            defer { self.inFlightAttachTasks.removeValue(forKey: storedId) }
            do {
                let res = try await self.backend.resumeSession(
                    sessionId: storedId,
                    profileName: self.connection.activeServer?.profileName,
                    timeoutSeconds: 30
                )
                guard !Task.isCancelled, self.sessionList.selectedSessionId == storedId || self.sessionList.selectedSessionId == nil else {
                    return nil
                }
                self.timeline.activeRuntimeSessionId = res.runtimeSessionId
                if let rev = res.revision { self.timeline.activeSessionRevision = rev }
                if let gen = res.executionGeneration { self.timeline.activeExecutionGeneration = gen }
                if let running = res.running {
                    self.timeline.isStreaming = running
                    if running {
                        self.sessionList.runningSessionIds.insert(storedId)
                        self.sessionList.runningSessionIds.insert(res.runtimeSessionId)
                        if self.timeline.activeTurnStartedAt == nil {
                            self.timeline.activeTurnStartedAt = self.resolveActiveTurnStart(for: storedId)
                        }
                        self.startStreamWatchdogIfNeeded()
                    } else {
                        self.timeline.flushPendingStreamDeltas()
                        if let idx = self.timeline.currentStreamingMessageIndex() {
                            self.timeline.messages[idx].isStreaming = false
                        }
                        self.timeline.lastStreamMessageId = nil
                        self.sessionList.runningSessionIds.remove(storedId)
                        self.sessionList.runningSessionIds.remove(res.runtimeSessionId)
                        self.timeline.activeTurnStartedAt = nil
                        self.stopStreamWatchdog()
                    }
                }
                if let info = res.info { self.applySessionLiveInfo(info) }
                for p in res.prompts { self.ingestCanonicalPendingPrompt(p, sessionId: res.runtimeSessionId) }
                return res.runtimeSessionId
            } catch {
                self.timeline.activeRuntimeSessionId = nil
                AppLogger.shared.error("Session", "attach/resume failed sid=\(storedId.prefix(16)): \(error.localizedDescription)")
                if showError {
                    self.showToast("恢复会话失败: \(error.localizedDescription)")
                }
                return nil
            }
        }
        inFlightAttachTasks[storedId] = task
        return await task.value
    }

    func renameSession(_ session: SessionSummary, to newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            if let idx = sessionList.sessions.firstIndex(where: { $0.id == session.id }) {
                sessionList.sessions[idx].title = trimmed
            }
            return
        }
        do {
            try await backend.renameSession(sessionId: session.id, title: trimmed)
            if let idx = sessionList.sessions.firstIndex(where: { $0.id == session.id }) {
                sessionList.sessions[idx].title = trimmed
            }
            await refreshSessions()
        } catch {
            showToast("重命名失败: \(error.localizedDescription)")
        }
    }

    func deleteSession(_ session: SessionSummary) async {
        if isDemoMode {
            sessionList.sessions.removeAll(where: { $0.id == session.id })
            if sessionList.selectedSessionId == session.id { startNewSession() }
            return
        }
        do {
            try await backend.deleteSession(sessionId: session.id)
            LocalDraftOutboxStore.shared.clearDraft(for: LocalDraftOutboxStore.draftKey(serverId: connection.activeServerId, sessionId: session.id))
            for entry in LocalDraftOutboxStore.shared.entries(forServer: connection.activeServerId, sessionId: session.id) {
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: entry.id)
            }
            LocalCacheDatabase.shared.deleteSession(serverId: connection.activeServerKey, sessionId: session.id)
            timeline.bookmarks.removeAll(where: { $0.sessionId == session.id })
            if sessionList.selectedSessionId == session.id {
                startNewSession()
            }
            await refreshSessions()
            showToast("已删除会话")
        } catch {
            showToast("删除失败: \(error.localizedDescription)")
        }
    }

    func archiveSession(_ session: SessionSummary, archived: Bool) async {
        if isDemoMode {
            if archived, let item = sessionList.sessions.first(where: { $0.id == session.id }) {
                sessionList.sessions.removeAll(where: { $0.id == session.id })
                var copy = item
                copy.archived = true
                sessionList.archivedSessions.insert(copy, at: 0)
            }
            return
        }
        guard backend.isConnected else {
            showToast("请先连接服务器")
            return
        }
        do {
            try await backend.archiveSession(sessionId: session.id, archived: archived)
            await refreshSessions(includeArchived: true)
            showToast(archived ? "已归档" : "已取消归档")
        } catch {
            showToast("操作失败: \(error.localizedDescription)")
        }
    }

    func forkSession(_ session: SessionSummary) async {
        let suggestedTitle = "\(session.displayTitle) (分支)"
        if isDemoMode {
            let newId = "demo-fork-\(UUID().uuidString.prefix(6))"
            let forked = sessionList.insertOptimisticSession(
                id: newId,
                title: suggestedTitle,
                preview: session.preview,
                cwd: session.cwd,
                model: session.model ?? modelConfig.currentModel,
                parentSessionId: session.id,
                running: false,
                serverId: connection.activeServerKey
            )
            sessionList.selectedSessionId = forked.id
            if timeline.messages.isEmpty {
                DemoDataSeeder.loadDemoMessages(into: self, for: session.id)
            }
            timeline.refreshBookmarkIdSet(forSessionId: forked.id)
            withAnimation(MotionCurves.drawer) { navigation.isDrawerOpen = false }
            showToast("已创建分支会话")
            return
        }

        do {
            let isCurrent = (sessionList.selectedSessionId == session.id)
            let result = try await backend.branchSession(
                sessionId: session.id,
                runtimeSessionId: isCurrent ? timeline.activeRuntimeSessionId : nil,
                throughMessageId: nil,
                prefixMessageCount: nil,
                title: nil,
                cwd: session.cwd,
                expectedRevision: isCurrent ? timeline.activeSessionRevision : 0,
                expectedGeneration: isCurrent ? timeline.activeExecutionGeneration : 0,
                profileName: connection.activeServer?.profileName
            )
            if isCurrent, let rev = result.parentRevision {
                timeline.activeSessionRevision = rev
            }
            sessionList.insertOptimisticSession(
                id: result.sessionId,
                title: result.title ?? suggestedTitle,
                preview: session.preview,
                cwd: result.cwd ?? session.cwd,
                model: session.model ?? modelConfig.currentModel,
                parentSessionId: session.id,
                running: false,
                serverId: connection.activeServerKey
            )
            showToast("已创建分支会话")
            await openSession(id: result.sessionId)
            scheduleRefreshSessions(delayMs: 600)
        } catch {
            showToast("创建分支失败: \(error.localizedDescription)")
        }
    }

    /// Creates a new branched session starting from a specific assistant message node
    /// (`through_message_id` on canonical Hermes Gateway, or `count` on legacy `session.branch`).
    func branchSession(at message: ChatMessage) async {
        guard !message.isStreaming else {
            showToast("请等待当前回复完成后再创建分支")
            return
        }
        guard let parentId = sessionList.selectedSessionId else {
            showToast("当前会话尚未保存，发送消息后可创建分支")
            return
        }
        let parentSession = sessionList.selectedSession
        let parentTitle = parentSession?.displayTitle ?? "对话"

        guard let msgIndex = timeline.messages.firstIndex(where: { $0.id == message.id }) else {
            showToast("未找到目标消息节点")
            return
        }
        let prefixSlice = Array(timeline.messages.prefix(msgIndex + 1))

        if isDemoMode {
            let newId = "demo-branch-\(UUID().uuidString.prefix(6))"
            let forked = sessionList.insertOptimisticSession(
                id: newId,
                title: "\(parentTitle) (分支)",
                preview: parentSession?.preview ?? message.text,
                cwd: parentSession?.cwd ?? composer.selectedWorkspaceCwd,
                model: parentSession?.model ?? modelConfig.currentModel,
                parentSessionId: parentId,
                running: false,
                serverId: connection.activeServerKey
            )
            sessionList.selectedSessionId = forked.id
            timeline.messages = prefixSlice
            timeline.updateTurnCount()
            timeline.refreshBookmarkIdSet(forSessionId: forked.id)
            timeline.requestScrollToBottom(animated: false)
            showToast("已从该节点创建分支会话")
            return
        }

        if !backend.isConnected, let server = connection.activeServer {
            await connect(to: server, userInitiated: true, silentToast: true)
        }
        guard backend.isConnected else {
            showToast("当前未连接到 Hermes")
            return
        }

        // Resolve authoritative SQLite `historyRowId` for canonical `through_message_id`.
        var throughRowId = timeline.messages[msgIndex].historyRowId
        if throughRowId == nil {
            if let page = try? await backend.fetchMessagesPage(sessionId: parentId, limit: 60, beforeCursor: nil, offset: 0) {
                let targetText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let exact = page.messages.first(where: { $0.id == message.id }), let rid = exact.historyRowId {
                    throughRowId = rid
                } else if !targetText.isEmpty,
                          let matched = page.messages.last(where: {
                              $0.role == message.role
                                  && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == targetText
                          }),
                          let rid = matched.historyRowId {
                    throughRowId = rid
                }
                if let resolved = throughRowId,
                   let idx = timeline.messages.firstIndex(where: { $0.id == message.id }) {
                    timeline.messages[idx].historyRowId = resolved
                }
            }
        }

        let lastConversationalId = timeline.messages.last(where: { $0.role == .user || $0.role == .assistant })?.id
        let isLatestNode = (lastConversationalId == message.id)
        if throughRowId == nil && !isLatestNode {
            showToast("该消息节点尚未完成服务端持久化，请稍后再试")
            return
        }

        // Visible user+assistant prefix count for legacy `session.branch` fallback.
        let visiblePrefixCount = prefixSlice.filter {
            ($0.role == .user || $0.role == .assistant)
                && (!$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.images.isEmpty)
        }.count

        var runtimeId = timeline.activeRuntimeSessionId
        if runtimeId == nil || timeline.activeSessionRevision <= 0 {
            runtimeId = await attachRuntimeSession(storedId: parentId, showError: false)
        }

        do {
            let result = try await backend.branchSession(
                sessionId: parentId,
                runtimeSessionId: runtimeId,
                throughMessageId: throughRowId,
                prefixMessageCount: isLatestNode ? nil : max(1, visiblePrefixCount),
                title: nil,
                cwd: parentSession?.cwd ?? composer.selectedWorkspaceCwd,
                expectedRevision: timeline.activeSessionRevision,
                expectedGeneration: timeline.activeExecutionGeneration,
                profileName: connection.activeServer?.profileName
            )
            if let rev = result.parentRevision {
                timeline.activeSessionRevision = rev
            }
            sessionList.insertOptimisticSession(
                id: result.sessionId,
                title: result.title ?? "\(parentTitle) (分支)",
                preview: parentSession?.preview ?? message.text,
                cwd: result.cwd ?? parentSession?.cwd ?? composer.selectedWorkspaceCwd,
                model: parentSession?.model ?? modelConfig.currentModel,
                parentSessionId: parentId,
                running: false,
                serverId: connection.activeServerKey
            )
            showToast("已从该节点创建分支会话")
            await openSession(id: result.sessionId)
            scheduleRefreshSessions(delayMs: 600)
        } catch {
            showToast("创建分支失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Bookmarks & Cache Maintenance

    func toggleBookmark(for message: ChatMessage) {
        guard let sid = sessionList.selectedSessionId else {
            showToast("新对话发送消息后可收藏")
            return
        }
        let title = sessionList.selectedSession?.displayTitle ?? "对话"
        let added = timeline.toggleBookmark(
            message: message,
            serverId: connection.activeServerKey,
            sessionId: sid,
            sessionTitle: title
        )
        showToast(added ? "已收藏到书签" : "已取消收藏", duration: 1.8)
    }

    func openBookmarkedSession(_ record: BookmarkedMessageRecord) async {
        navigation.isBookmarksPresented = false
        await openSession(id: record.sessionId)
    }

    func clearLocalCache() {
        timeline.clearMemoryCache()
        DiskImageCache.shared.clearAll()
        LocalCacheDatabase.shared.clearCacheKeepingBookmarks()
        showToast("已清理本地会话与图片缓存（已保留收藏）")
    }

    // MARK: - Sending Messages, Queued Control & Slash Commands

    func sendCurrentMessage() async {
        let trimmed = composer.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !composer.isUploadingAnyImage else {
            showToast("图片仍在上传中，请稍候")
            return
        }
        guard !composer.hasFailedStagedImages else {
            showToast("有图片上传失败，请点击缩略图重试或移除")
            return
        }
        guard !trimmed.isEmpty || composer.hasReadyStagedImages else { return }
        navigation.activeOverlay = .none

        let outgoingText = trimmed
        let readyImages = composer.stagedImages.filter { $0.serverPath != nil }
        composer.clearAfterSend()

        if outgoingText.hasPrefix("/") && readyImages.isEmpty {
            await executeSlashCommand(outgoingText)
            return
        }

        if isDemoMode {
            let chatImgs = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
            simulateDemoReply(for: outgoingText, images: chatImgs)
            return
        }

        if !backend.isConnected, let server = connection.activeServer {
            await connect(to: server, userInitiated: true, silentToast: true)
        }

        guard backend.isConnected else {
            showToast("当前未连接到 Hermes")
            composer.composerText = outgoingText
            composer.stagedImages = readyImages
            return
        }

        sessionOpenToken &+= 1
        timeline.isLoadingMessages = false

        let submissionId = UUID().uuidString.lowercased()
        let attachmentRefs = readyImages.compactMap { item -> OutboxAttachmentRef? in
            guard let path = item.serverPath else { return nil }
            return OutboxAttachmentRef(path: path, mime: item.mimeType)
        }
        let localImages: [ChatImageItem] = readyImages.compactMap { item in
            guard let data = item.image.jpegData(compressionQuality: 0.72) else { return nil }
            let diskKey = DiskImageCache.shared.storeDataSync(data)
            return ChatImageItem(diskCacheKey: diskKey)
        }
        let nowDate = Date()
        let userMsg = ChatMessage(
            role: .user,
            text: outgoingText,
            timestamp: nowDate,
            images: localImages,
            sendStatus: .sending,
            submissionId: submissionId,
            attachmentRefs: attachmentRefs
        )
        let wasAlreadyStreaming = timeline.isStreaming
        var addedAssistantId: String? = nil
        var batch: [ChatMessage] = [userMsg]
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            timeline.lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            batch.append(assistantMsg)
            timeline.isStreaming = true
            timeline.activeTurnStartedAt = nowDate
            lastStreamEventAt = nowDate
            timeline.statusLine = nil
            startStreamWatchdogIfNeeded()
        }
        timeline.messages.append(contentsOf: batch)
        timeline.updateTurnCount()
        timeline.requestScrollToBottom(animated: false)

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: userMsg.id,
            submissionId: submissionId,
            serverId: connection.activeServerKey,
            sessionId: sessionList.selectedSessionId ?? "__new__",
            text: outgoingText,
            attachments: attachmentRefs,
            createdAt: nowDate.timeIntervalSince1970,
            state: .sending,
            lastError: nil
        ))

        await submitUserMessage(
            msgId: userMsg.id,
            submissionId: submissionId,
            text: outgoingText,
            attachmentRefs: attachmentRefs,
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming
        )
    }

    func retryFailedMessage(_ message: ChatMessage) async {
        guard message.role == .user, message.sendStatus == .failed else { return }
        if isDemoMode {
            if let idx = timeline.messages.lastIndex(where: { $0.id == message.id }) {
                timeline.messages[idx].sendStatus = nil
                timeline.messages[idx].sendStatusDetail = nil
            }
            timeline.messages.append(ChatMessage(
                role: .assistant,
                text: "已重发并收到：「\(message.text.isEmpty ? "图片" : message.text)」（演示模式）。",
                tokenCount: 640
            ))
            timeline.updateTurnCount()
            timeline.requestScrollToBottom(animated: true)
            showToast("重试发送成功")
            return
        }

        if !backend.isConnected, let server = connection.activeServer {
            await connect(to: server, userInitiated: true, silentToast: true)
        }
        guard backend.isConnected else {
            if let idx = timeline.messages.lastIndex(where: { $0.id == message.id }) {
                timeline.messages[idx].sendStatusDetail = "当前未连接到 Hermes"
            }
            showToast("当前未连接到 Hermes")
            return
        }

        let submissionId = message.submissionId ?? UUID().uuidString.lowercased()
        let nowDate = Date()
        if let idx = timeline.messages.lastIndex(where: { $0.id == message.id }) {
            timeline.messages[idx].sendStatus = .sending
            timeline.messages[idx].sendStatusDetail = nil
            timeline.messages[idx].submissionId = submissionId
        }
        let wasAlreadyStreaming = timeline.isStreaming
        var addedAssistantId: String? = nil
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            timeline.lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            timeline.messages.append(assistantMsg)
            timeline.isStreaming = true
            timeline.activeTurnStartedAt = nowDate
            lastStreamEventAt = nowDate
            timeline.statusLine = nil
            startStreamWatchdogIfNeeded()
            timeline.requestScrollToBottom(animated: true)
        }

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: message.id,
            submissionId: submissionId,
            serverId: connection.activeServerKey,
            sessionId: sessionList.selectedSessionId ?? "__new__",
            text: message.text,
            attachments: message.attachmentRefs,
            createdAt: message.timestamp.timeIntervalSince1970,
            state: .sending,
            lastError: nil
        ))

        await submitUserMessage(
            msgId: message.id,
            submissionId: submissionId,
            text: message.text,
            attachmentRefs: message.attachmentRefs,
            addedAssistantId: addedAssistantId,
            wasAlreadyStreaming: wasAlreadyStreaming
        )
    }

    func dismissFailedMessage(_ message: ChatMessage) {
        timeline.messages.removeAll { $0.id == message.id }
        LocalDraftOutboxStore.shared.removeOutboxEntry(id: message.id)
        timeline.updateTurnCount()
        if let sid = sessionList.selectedSessionId {
            timeline.persistMessages(timeline.messages, serverId: connection.activeServerKey, sessionId: sid)
        }
    }

    func cancelQueuedMessage(_ message: ChatMessage) async {
        guard message.role == .user, message.sendStatus == .queued else { return }
        if isDemoMode {
            timeline.messages.removeAll { $0.id == message.id }
            timeline.updateTurnCount()
            showToast("已撤回排队消息")
            return
        }
        guard let runtimeId = timeline.activeRuntimeSessionId ?? sessionList.selectedSessionId else {
            showToast("当前会话不可用")
            return
        }
        do {
            try await backend.cancelQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                submissionId: message.submissionId,
                profileName: connection.activeServer?.profileName
            )
            timeline.messages.removeAll { $0.id == message.id }
            timeline.updateTurnCount()
            showToast("已撤回排队消息")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func editQueuedMessage(_ message: ChatMessage, newText: String) async {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, message.role == .user, message.sendStatus == .queued else { return }
        if isDemoMode {
            if let idx = timeline.messages.lastIndex(where: { $0.id == message.id }) {
                timeline.messages[idx].text = trimmed
            }
            showToast("已更新排队消息")
            return
        }
        guard let runtimeId = timeline.activeRuntimeSessionId ?? sessionList.selectedSessionId else {
            showToast("当前会话不可用")
            return
        }
        do {
            let res = try await backend.replaceQueuedPrompt(
                runtimeSessionId: runtimeId,
                admissionId: message.admissionId,
                submissionId: message.submissionId,
                newText: trimmed,
                profileName: connection.activeServer?.profileName
            )
            if let idx = timeline.messages.lastIndex(where: { $0.id == message.id }) {
                timeline.messages[idx].text = res.text
                if let aid = res.newAdmissionId {
                    timeline.messages[idx].admissionId = aid
                }
            }
            showToast("已更新排队消息")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func submitUserMessage(
        msgId: String,
        submissionId: String,
        text outgoingText: String,
        attachmentRefs: [OutboxAttachmentRef],
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool
    ) async {
        guard let runtimeId = await ensureLiveSession(firstPromptPreview: outgoingText) else {
            markUserMessageFailed(
                msgId: msgId,
                errorText: "无法建立会话，请检查连接后重试",
                runtimeId: nil,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming
            )
            return
        }

        if let sid = sessionList.selectedSessionId {
            LocalDraftOutboxStore.shared.updateSessionId(entryId: msgId, sessionId: sid)
        }

        if !wasAlreadyStreaming {
            if timeline.activeTurnStartedAt == nil { timeline.activeTurnStartedAt = Date() }
            turnStartTimes[runtimeId] = timeline.activeTurnStartedAt
        }
        sessionList.runningSessionIds.insert(runtimeId)
        if let sid = sessionList.selectedSessionId {
            sessionList.runningSessionIds.insert(sid)
            timeline.persistMessages(timeline.messages, serverId: connection.activeServerKey, sessionId: sid)
        }

        do {
            let res = try await backend.submitPrompt(
                runtimeSessionId: runtimeId,
                submissionId: submissionId,
                text: outgoingText.isEmpty ? "请查看我发送的图片" : outgoingText,
                attachments: attachmentRefs,
                profileName: connection.activeServer?.profileName
            )
            lastStreamEventAt = Date()
            if let gen = res.executionGeneration { timeline.activeExecutionGeneration = gen }
            if let rev = res.revision { timeline.activeSessionRevision = rev }
            if let uIdx = timeline.messages.lastIndex(where: { $0.id == msgId }) {
                timeline.messages[uIdx].sendStatus = res.isQueued ? .queued : nil
                timeline.messages[uIdx].sendStatusDetail = nil
                if let aid = res.admissionId {
                    timeline.messages[uIdx].admissionId = aid
                }
            }
            LocalDraftOutboxStore.shared.removeOutboxEntry(id: msgId)
            scheduleRefreshSessions()
        } catch {
            markUserMessageFailed(
                msgId: msgId,
                errorText: error.localizedDescription,
                runtimeId: runtimeId,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming
            )
        }
    }

    private func markUserMessageFailed(
        msgId: String,
        errorText: String,
        runtimeId: String?,
        addedAssistantId: String?,
        wasAlreadyStreaming: Bool
    ) {
        if let uIdx = timeline.messages.lastIndex(where: { $0.id == msgId }) {
            timeline.messages[uIdx].sendStatus = .failed
            timeline.messages[uIdx].sendStatusDetail = errorText
        }
        LocalDraftOutboxStore.shared.markFailed(id: msgId, error: errorText)
        if !wasAlreadyStreaming {
            timeline.flushPendingStreamDeltas()
            timeline.isStreaming = false
            timeline.statusLine = nil
            timeline.activeTurnStartedAt = nil
            stopStreamWatchdog()
            if let rt = runtimeId { sessionList.runningSessionIds.remove(rt) }
            if let sid = sessionList.selectedSessionId { sessionList.runningSessionIds.remove(sid) }
            if let aId = addedAssistantId,
               let aIdx = timeline.messages.lastIndex(where: { $0.id == aId }),
               timeline.messages[aIdx].text.isEmpty && !timeline.messages[aIdx].hasProcess {
                timeline.messages.remove(at: aIdx)
                timeline.lastStreamMessageId = nil
            } else {
                timeline.appendErrorToCurrentAssistant(errorText)
            }
        }
        if let sid = sessionList.selectedSessionId {
            timeline.persistMessages(timeline.messages, serverId: connection.activeServerKey, sessionId: sid)
        }
    }

    func executeSlashCommand(_ command: String) async {
        navigation.activeOverlay = .none
        if command == "/new" || command == "/clear" {
            startNewSession(cwd: composer.selectedWorkspaceCwd)
            showToast("已新建空白对话")
            return
        }
        if command == "/cron" {
            navigation.isCronSheetPresented = true
            return
        }
        if isDemoMode {
            timeline.messages.append(ChatMessage(role: .user, text: command))
            timeline.messages.append(ChatMessage(role: .assistant, text: "已执行指令 `\(command)`（演示模式）。"))
            return
        }
        guard backend.isConnected, let runtimeId = await ensureLiveSession(firstPromptPreview: command) else {
            showToast("未连接到 Hermes")
            return
        }
        timeline.messages.append(ChatMessage(role: .user, text: command))
        do {
            let output = try await backend.executeSlashCommand(
                runtimeSessionId: runtimeId,
                command: command,
                profileName: connection.activeServer?.profileName
            )
            timeline.messages.append(ChatMessage(role: .assistant, text: output))
            timeline.requestScrollToBottom()
            scheduleRefreshSessions()
        } catch {
            timeline.messages.append(ChatMessage(role: .assistant, text: "", errorMessage: error.localizedDescription))
        }
    }

    func stopStreaming() async {
        timeline.flushPendingStreamDeltas()
        if isDemoMode {
            timeline.isStreaming = false
            timeline.statusLine = nil
            stopStreamWatchdog()
            if let idx = timeline.currentStreamingMessageIndex() {
                timeline.messages[idx].isStreaming = false
            }
            return
        }
        guard let runtimeId = timeline.activeRuntimeSessionId, backend.isConnected else {
            timeline.isStreaming = false
            stopStreamWatchdog()
            return
        }
        do {
            if let gen = try await backend.interruptSession(
                runtimeSessionId: runtimeId,
                executionGeneration: timeline.activeExecutionGeneration,
                profileName: connection.activeServer?.profileName
            ) {
                timeline.activeExecutionGeneration = gen
            }
            timeline.statusLine = "正在中断..."
        } catch {
            showToast("中断失败: \(error.localizedDescription)")
        }
    }

    private func ensureLiveSession(firstPromptPreview: String?) async -> String? {
        if let existing = timeline.activeRuntimeSessionId {
            return existing
        }
        if let storedId = sessionList.selectedSessionId {
            return await attachRuntimeSession(storedId: storedId, showError: true)
        }
        do {
            let res = try await backend.createSession(
                cwd: composer.selectedWorkspaceCwd.isEmpty ? nil : composer.selectedWorkspaceCwd,
                model: modelConfig.currentModel.isEmpty ? nil : modelConfig.currentModel,
                provider: modelConfig.currentProvider.isEmpty ? nil : modelConfig.currentProvider,
                reasoning: modelConfig.currentModelSupportsReasoning ? modelConfig.reasoningEffort.rawValue : nil,
                profileName: connection.activeServer?.profileName
            )
            timeline.activeRuntimeSessionId = res.runtimeSessionId
            sessionList.selectedSessionId = res.storedSessionId
            if let rev = res.revision { timeline.activeSessionRevision = rev }
            if let gen = res.executionGeneration { timeline.activeExecutionGeneration = gen }
            if let info = res.info { applySessionLiveInfo(info) }

            // Optimistically insert the new session into sidebar & SQLite immediately!
            let preview = (firstPromptPreview?.isEmpty == false) ? firstPromptPreview : "新对话"
            sessionList.insertOptimisticSession(
                id: res.storedSessionId,
                title: nil,
                preview: preview,
                cwd: composer.selectedWorkspaceCwd,
                model: modelConfig.currentModel,
                running: true,
                serverId: connection.activeServerKey
            )
            composer.updateDraftContext(serverId: connection.activeServerId, sessionId: res.storedSessionId, restoreSaved: false)
            persistSessionUIState(sessionId: res.storedSessionId, isPinnedToBottom: true)
            return res.runtimeSessionId
        } catch {
            showToast("创建会话失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Image Upload

    func uploadImages(_ images: [UIImage], compress: Bool = true) async {
        for image in images {
            await uploadImage(image, compress: compress)
        }
    }

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        let item = StagedImageAttachment(image: image, compress: compress, isUploading: true)
        composer.stagedImages.append(item)
        await performImageUpload(id: item.id, image: image, compress: compress)
    }

    func retryUploadStagedImage(_ item: StagedImageAttachment) async {
        guard let idx = composer.stagedImages.firstIndex(where: { $0.id == item.id }),
              !composer.stagedImages[idx].isUploading else { return }
        composer.stagedImages[idx].isUploading = true
        composer.stagedImages[idx].errorMessage = nil
        await performImageUpload(id: item.id, image: item.image, compress: item.compress)
    }

    private func performImageUpload(id: UUID, image: UIImage, compress: Bool) async {
        if isDemoMode {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let idx = composer.stagedImages.firstIndex(where: { $0.id == id }) {
                composer.stagedImages[idx].isUploading = false
                composer.stagedImages[idx].errorMessage = nil
                composer.stagedImages[idx].serverPath = "/tmp/demo_\(id.uuidString.prefix(6)).jpg"
            }
            return
        }

        guard let data = await ImagePreparer.prepareJPEGData(from: image, compress: compress) else {
            if let idx = composer.stagedImages.firstIndex(where: { $0.id == id }) {
                composer.stagedImages[idx].isUploading = false
                composer.stagedImages[idx].errorMessage = "图片编码失败"
            }
            showToast("图片编码失败")
            return
        }
        do {
            let filename = "ios_\(Int(Date().timeIntervalSince1970))_\(id.uuidString.prefix(4)).jpg"
            let path = try await backend.uploadImage(data: data, filename: filename, mimeType: "image/jpeg")
            if let idx = composer.stagedImages.firstIndex(where: { $0.id == id }) {
                composer.stagedImages[idx].serverPath = path
                composer.stagedImages[idx].errorMessage = nil
                composer.stagedImages[idx].isUploading = false
            }
        } catch {
            if let idx = composer.stagedImages.firstIndex(where: { $0.id == id }) {
                composer.stagedImages[idx].isUploading = false
                composer.stagedImages[idx].errorMessage = error.localizedDescription
            }
            showToast("图片上传失败，点击缩略图可重试")
        }
    }

    // MARK: - Models, Reasoning Effort & Approval Mode

    func refreshModels(refresh: Bool = false) async {
        guard !isDemoMode else { return }
        modelConfig.isLoadingModels = true
        defer { modelConfig.isLoadingModels = false }
        async let optionsTask = backend.fetchModelOptions(refresh: refresh)
        async let prefsTask = backend.fetchUIPreferences()

        if let prefs = try? await prefsTask {
            modelConfig.visibleModelKeys = prefs.visibleModelKeys
            modelConfig.modelEffortPresets = prefs.modelEffortPresets
        }
        do {
            let res = try await optionsTask
            modelConfig.modelProviders = res.providers.filter { !$0.models.isEmpty }
            if modelConfig.currentModel.isEmpty, let m = res.model, !m.isEmpty {
                modelConfig.currentModel = m
                if let p = res.provider, !p.isEmpty {
                    modelConfig.currentProvider = p
                }
            } else if modelConfig.currentProvider.isEmpty && !modelConfig.currentModel.isEmpty {
                if let match = modelConfig.modelProviders.first(where: { $0.models.contains(modelConfig.currentModel) }) {
                    modelConfig.currentProvider = match.slug
                }
            }
            modelConfig.clampReasoningEffortToCurrentModel()
        } catch {
            // Non-fatal
        }
    }

    func selectModel(provider: String, model: String) async {
        let prevProvider = modelConfig.currentProvider
        let prevModel = modelConfig.currentModel
        let prevEffort = modelConfig.reasoningEffort

        modelConfig.currentProvider = provider
        modelConfig.currentModel = model
        timeline.usage.model = model
        timeline.usage.provider = provider

        if let presetRaw = modelConfig.modelEffortPresets["\(provider)::\(model)"],
           let preset = ReasoningEffortLevel.parse(presetRaw) {
            modelConfig.reasoningEffort = preset
        }
        modelConfig.clampReasoningEffortToCurrentModel()

        if isDemoMode {
            showToast("已切换: \(ModelConfigStore.shortModelName(model))")
            return
        }

        func rollbackModel() {
            modelConfig.currentProvider = prevProvider
            modelConfig.currentModel = prevModel
            timeline.usage.provider = prevProvider
            timeline.usage.model = prevModel
            modelConfig.reasoningEffort = prevEffort
        }

        if let runtimeId = timeline.activeRuntimeSessionId, backend.isConnected {
            do {
                let updated = try await backend.mutateSessionModel(
                    runtimeSessionId: runtimeId,
                    provider: provider,
                    model: model,
                    reasoning: modelConfig.currentModelSupportsReasoning ? modelConfig.reasoningEffort.rawValue : nil,
                    expectedRevision: timeline.activeSessionRevision,
                    expectedGeneration: timeline.activeExecutionGeneration,
                    profileName: connection.activeServer?.profileName
                )
                timeline.activeSessionRevision = updated.revision
                timeline.activeExecutionGeneration = updated.generation
                showToast("已切换为 \(modelConfig.currentModelShortName)")
            } catch {
                rollbackModel()
                showToast("切换模型失败: \(error.localizedDescription)")
            }
        } else {
            do {
                try await backend.setDefaultModel(provider: provider, model: model)
                showToast("默认模型已设为 \(modelConfig.currentModelShortName)")
            } catch {
                rollbackModel()
                showToast("保存模型失败: \(error.localizedDescription)")
            }
        }
    }

    func setReasoningEffort(_ level: ReasoningEffortLevel) async {
        guard level != modelConfig.reasoningEffort else { return }
        let previous = modelConfig.reasoningEffort
        modelConfig.reasoningEffort = level
        if isDemoMode { return }
        guard backend.isConnected, let runtimeId = timeline.activeRuntimeSessionId else { return }
        do {
            try await backend.setReasoningEffort(
                runtimeSessionId: runtimeId,
                effort: level.rawValue,
                profileName: connection.activeServer?.profileName
            )
        } catch {
            modelConfig.reasoningEffort = previous
            showToast("设置推理等级失败: \(error.localizedDescription)")
        }
    }

    func applyApprovalMode(_ mode: ApprovalModeOption) async {
        let previous = modelConfig.approvalMode
        navigation.activeOverlay = .none
        if isDemoMode {
            modelConfig.approvalMode = mode
            showToast("审批模式: \(mode.title)")
            return
        }
        guard backend.isConnected else {
            showToast("请先连接服务器")
            return
        }
        modelConfig.approvalMode = mode
        do {
            try await backend.setApprovalMode(mode: mode.rawValue, profileName: connection.activeServer?.profileName)
            showToast("已切换为 \(mode.title)")
        } catch {
            modelConfig.approvalMode = previous
            showToast("设置审批模式失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Approvals, Clarify & Cron

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        timeline.pendingApprovals.removeAll(where: { $0.id == request.id })
        NotificationActionManager.shared.clearPendingApprovalNotification(approvalId: request.promptId ?? request.id)
        if isDemoMode {
            showToast("审批已提交: \(choice)")
            return
        }
        await backend.respondApproval(
            request: request,
            choice: choice,
            fallbackGeneration: timeline.activeExecutionGeneration,
            profileName: connection.activeServer?.profileName
        )
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        timeline.pendingClarifies.removeAll(where: { $0.id == request.id })
        if isDemoMode {
            showToast("已提交回答")
            return
        }
        await backend.respondClarify(
            request: request,
            answers: answers,
            fallbackGeneration: timeline.activeExecutionGeneration,
            profileName: connection.activeServer?.profileName
        )
    }

    func refreshCronJobs() async {
        if isDemoMode { return }
        modelConfig.isLoadingCron = true
        defer { modelConfig.isLoadingCron = false }
        do {
            modelConfig.cronJobs = try await backend.fetchCronJobs()
        } catch {
            showToast("加载定时任务失败: \(error.localizedDescription)")
        }
    }

    func toggleCronJob(_ job: CronJobItem) async {
        let nextPaused = !job.paused
        if isDemoMode {
            if let idx = modelConfig.cronJobs.firstIndex(where: { $0.id == job.id }) {
                modelConfig.cronJobs[idx].paused = nextPaused
                modelConfig.cronJobs[idx].enabled = !nextPaused
                modelConfig.cronJobs[idx].state = nextPaused ? "paused" : "scheduled"
            }
            return
        }
        do {
            try await backend.setCronPaused(jobId: job.id, paused: nextPaused)
            await refreshCronJobs()
        } catch {
            showToast("切换状态失败: \(error.localizedDescription)")
        }
    }

    func triggerCronJob(_ job: CronJobItem) async {
        if isDemoMode {
            showToast("已触发任务: \(job.name)")
            return
        }
        do {
            try await backend.triggerCronJob(jobId: job.id)
            showToast("已触发立即执行: \(job.name)")
        } catch {
            showToast("触发失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Backend Event Dispatch

    private func setupBackendCallbacks() {
        backend.onLatencyMeasured = { [weak self] ms in
            Task { @MainActor in
                self?.telemetry.recordSuccess(ms)
            }
        }
        backend.onPingSample = { [weak self] ok, rttMs, isAppLayer in
            Task { @MainActor in
                guard let self = self else { return }
                if isAppLayer {
                    if ok, let ms = rttMs { self.telemetry.lastRpcPingMs = ms }
                    return
                }
                NetworkMetricsStore.shared.record(ok: ok, rttMs: rttMs, channel: self.telemetry.channel)
            }
        }
        backend.onDisconnect = { [weak self] _, reason in
            Task { @MainActor in
                guard let self = self else { return }
                self.timeline.activeRuntimeSessionId = nil
                self.telemetry.latencyMs = nil
                self.telemetry.lastDisconnectReason = reason
                if self.shouldAutoReconnect && !self.isInBackground {
                    self.scheduleReconnect()
                } else {
                    self.connection.connectionState = .disconnected
                }
            }
        }
        backend.onEvent = { [weak self] type, sessionId, execGen, payload in
            Task { @MainActor in
                self?.handleWSEvent(type: type, sessionId: sessionId, executionGeneration: execGen, payload: payload)
            }
        }
        backend.onServerRequest = { [weak self] rpcId, method, params in
            Task { @MainActor in
                await self?.handleWSServerRequest(rpcId: rpcId, method: method, params: params)
            }
        }
    }

    private func isEventForCurrentSession(_ sessionId: String?) -> Bool {
        guard let sid = sessionId, !sid.isEmpty else { return true }
        return sid == timeline.activeRuntimeSessionId || sid == sessionList.selectedSessionId
    }

    private func handleWSEvent(type: String, sessionId: String?, executionGeneration: Int?, payload: [String: Any]) {
        if let gen = executionGeneration, isEventForCurrentSession(sessionId) {
            timeline.activeExecutionGeneration = gen
        }

        if type == "sessions.changed" {
            scheduleRefreshSessions()
            return
        }
        if type == "gateway.ready" {
            reconnectAttempt = 0
            lastConnectedAt = Date()
            connection.connectionState = .connected(version: connection.serverVersion)
            Task {
                await backend.advertiseClientCapabilities(appVersion: AppVersion.shortVersion)
            }
            return
        }

        if let sid = sessionId, !sid.isEmpty {
            let isCurrent = (sid == timeline.activeRuntimeSessionId || sid == sessionList.selectedSessionId)
            if type == "message.start" {
                sessionList.runningSessionIds.insert(sid)
                if isCurrent, let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.insert(sel) }
                turnStartTimes[sid] = Date()
            } else if type == "message.complete" || type == "error" {
                sessionList.runningSessionIds.remove(sid)
                if isCurrent, let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.remove(sel) }
                if !isCurrent {
                    turnStartTimes.removeValue(forKey: sid)
                    if type == "message.complete" {
                        sessionList.unreadSessionIds.insert(sid)
                        sessionList.locallyReadSessionAt.removeValue(forKey: sid)
                        if isInBackground && preferences.backgroundNotificationsEnabled {
                            let title = sessionList.sessions.first(where: { $0.id == sid })?.displayTitle ?? "后台会话"
                            let preview = (payload["text"] as? String) ?? ""
                            NotificationActionManager.shared.postCompletionNotification(
                                sessionId: sid,
                                sessionTitle: title,
                                preview: preview
                            )
                            if sessionList.runningSessionIds.isEmpty && timeline.pendingApprovals.isEmpty {
                                NotificationActionManager.shared.endBackgroundGraceTask()
                            }
                        }
                    }
                }
            }
        }

        guard isEventForCurrentSession(sessionId) else { return }
        lastStreamEventAt = Date()

        switch type {
        case "message.start":
            timeline.isStreaming = true
            let startNow = timeline.activeTurnStartedAt ?? Date()
            timeline.activeTurnStartedAt = startNow
            startStreamWatchdogIfNeeded()
            for i in timeline.messages.indices where timeline.messages[i].role == .user && (timeline.messages[i].sendStatus == .queued || timeline.messages[i].sendStatus == .sending) {
                timeline.messages[i].sendStatus = nil
                timeline.messages[i].sendStatusDetail = nil
            }
            let idx = timeline.ensureStreamingAssistantMessage()
            if timeline.messages[idx].startedAt == nil {
                timeline.messages[idx].startedAt = startNow
            }
            timeline.statusLine = nil

        case "message.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                timeline.enqueueStreamDelta(text: text)
            }

        case "message.interim":
            if let text = payload["text"] as? String, !text.isEmpty {
                timeline.flushPendingStreamDeltas()
                let already = (payload["already_streamed"] as? Bool) ?? false
                let idx = timeline.ensureStreamingAssistantMessage()
                if !already {
                    if !timeline.messages[idx].text.isEmpty { timeline.messages[idx].text += "\n\n" }
                    timeline.messages[idx].text += text
                }
            }

        case "reasoning.delta", "thinking.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                timeline.enqueueStreamDelta(reasoning: text)
            }

        case "reasoning.available":
            if let text = payload["text"] as? String, !text.isEmpty {
                timeline.flushPendingStreamDeltas()
                let idx = timeline.ensureStreamingAssistantMessage()
                if timeline.messages[idx].reasoning.isEmpty {
                    timeline.messages[idx].reasoning = text
                }
            }

        case "tool.start":
            timeline.flushPendingStreamDeltas()
            let toolId = (payload["tool_id"] as? String) ?? UUID().uuidString
            let name = (payload["name"] as? String) ?? "tool"
            let rawArgs: String
            if let s = payload["args_text"] as? String {
                rawArgs = s
            } else if let args = payload["args"] as? [String: Any],
                      let d = try? JSONSerialization.data(withJSONObject: args, options: .prettyPrinted),
                      let s = String(data: d, encoding: .utf8) {
                rawArgs = s
            } else {
                rawArgs = ""
            }
            let summary = (payload["preview"] as? String)
                ?? (payload["context"] as? String)
                ?? HermesHTTPClient.compactArgsSummary(rawArgs)
            let idx = timeline.ensureStreamingAssistantMessage()
            if !timeline.messages[idx].toolCalls.contains(where: { $0.id == toolId }) {
                timeline.messages[idx].toolCalls.append(ToolCallItem(
                    id: toolId,
                    name: name,
                    argsSummary: summary,
                    rawArgs: rawArgs,
                    status: .running,
                    durationSeconds: nil,
                    summary: nil,
                    resultText: nil,
                    inlineDiff: nil,
                    progressPercent: nil,
                    progressMessage: nil
                ))
            }

        case "tool.progress":
            if let toolId = payload["tool_id"] as? String,
               let mIdx = timeline.currentStreamingMessageIndex(),
               let tIdx = timeline.messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
                timeline.messages[mIdx].toolCalls[tIdx].progressPercent = payload["percent"] as? Int
                timeline.messages[mIdx].toolCalls[tIdx].progressMessage = payload["message"] as? String
            }

        case "tool.complete":
            timeline.flushPendingStreamDeltas()
            let toolId = (payload["tool_id"] as? String) ?? ""
            if let mIdx = timeline.currentStreamingMessageIndex(),
               let tIdx = timeline.messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
                let okFlag = payload["ok"] as? Bool
                let isErrorFlag = (payload["is_error"] as? Bool) ?? (payload["failed"] as? Bool) ?? false
                let statusStr = (payload["status"] as? String)?.lowercased() ?? ""
                let errorStr = (payload["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let didFail = (okFlag == false)
                    || isErrorFlag
                    || statusStr == "failed"
                    || statusStr == "error"
                    || statusStr == "denied"
                    || !errorStr.isEmpty
                timeline.messages[mIdx].toolCalls[tIdx].status = didFail ? .failed : .completed
                timeline.messages[mIdx].toolCalls[tIdx].durationSeconds = payload["duration_s"] as? Double
                let rawSummary = payload["summary"] as? String
                timeline.messages[mIdx].toolCalls[tIdx].summary = (rawSummary?.isEmpty == false) ? rawSummary : (errorStr.isEmpty ? nil : errorStr)
                let rawResult = payload["result_text"] as? String
                let rawDiff = payload["inline_diff"] as? String
                if let d = rawDiff, !d.isEmpty {
                    timeline.messages[mIdx].toolCalls[tIdx].inlineDiff = d
                    timeline.messages[mIdx].toolCalls[tIdx].resultText = (rawResult?.isEmpty == false) ? rawResult : (errorStr.isEmpty ? nil : errorStr)
                } else if let r = rawResult, HermesHTTPClient.looksLikeUnifiedDiff(r) {
                    timeline.messages[mIdx].toolCalls[tIdx].inlineDiff = r
                } else {
                    timeline.messages[mIdx].toolCalls[tIdx].resultText = (rawResult?.isEmpty == false) ? rawResult : (errorStr.isEmpty ? nil : errorStr)
                }
            }

        case "message.complete":
            timeline.flushPendingStreamDeltas()
            timeline.isStreaming = false
            timeline.statusLine = nil
            stopStreamWatchdog()
            if let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.remove(sel) }
            if let rt = timeline.activeRuntimeSessionId { sessionList.runningSessionIds.remove(rt) }
            let idx = timeline.ensureStreamingAssistantMessage()
            timeline.messages[idx].isStreaming = false
            let reused = (payload["response_reused"] as? Bool) ?? false
            if !reused, let finalText = payload["text"] as? String, !finalText.isEmpty {
                if timeline.messages[idx].text.isEmpty || (payload["response_transformed"] as? Bool) == true {
                    timeline.messages[idx].text = finalText
                }
            }
            if let reasoning = payload["reasoning"] as? String, !reasoning.isEmpty, timeline.messages[idx].reasoning.isEmpty {
                timeline.messages[idx].reasoning = reasoning
            }
            if let err = payload["error"] as? String, !err.isEmpty {
                timeline.messages[idx].errorMessage = err
            }
            if let rowId = (payload["message_id"] as? Int) ?? (payload["row_id"] as? Int), rowId > 0 {
                timeline.messages[idx].historyRowId = rowId
            }
            let usageDict = payload["usage"] as? [String: Any]
            if let usageDict = usageDict {
                timeline.applyUsage(usageDict)
                if let total = timeline.usage.totalTokens, total > 0 {
                    timeline.messages[idx].tokenCount = total
                }
            }
            let startedAt = sessionId.flatMap { turnStartTimes.removeValue(forKey: $0) } ?? timeline.activeTurnStartedAt
            timeline.activeTurnStartedAt = nil
            if let explicit = (payload["duration_s"] as? Double) ?? (usageDict?["duration_s"] as? Double), explicit >= 0 {
                timeline.messages[idx].durationSeconds = explicit
            } else if let s = startedAt {
                timeline.messages[idx].durationSeconds = max(0, Date().timeIntervalSince(s))
            }
            for i in timeline.messages[idx].toolCalls.indices where timeline.messages[idx].toolCalls[i].status == .running {
                timeline.messages[idx].toolCalls[i].status = .completed
            }
            timeline.lastStreamMessageId = nil
            timeline.updateTurnCount()
            timeline.requestScrollToBottom(animated: true, onlyIfPinned: true)
            if let sid = sessionList.selectedSessionId {
                timeline.persistMessages(timeline.messages, serverId: connection.activeServerKey, sessionId: sid)
                persistSessionUIState(sessionId: sid, isPinnedToBottom: true)
            }
            if isInBackground && preferences.backgroundNotificationsEnabled {
                let targetSid = sessionList.selectedSessionId ?? sessionId ?? ""
                let title = sessionList.selectedSession?.displayTitle ?? "HermesGo"
                NotificationActionManager.shared.postCompletionNotification(
                    sessionId: targetSid,
                    sessionTitle: title,
                    preview: timeline.messages[idx].text
                )
                if sessionList.runningSessionIds.isEmpty && timeline.pendingApprovals.isEmpty {
                    NotificationActionManager.shared.endBackgroundGraceTask()
                }
            }
            scheduleRefreshSessions()

        case "session.usage":
            if let usageDict = payload["usage"] as? [String: Any] {
                timeline.applyUsage(usageDict)
            } else {
                timeline.applyUsage(payload)
            }

        case "session.info":
            applySessionLiveInfo(payload)

        case "session.updated":
            if let rev = payload["revision"] as? Int { timeline.activeSessionRevision = rev }
            if let gen = payload["execution_generation"] as? Int { timeline.activeExecutionGeneration = gen }

        case "approval.request":
            ingestCanonicalPendingPrompt(payload, sessionId: sessionId ?? timeline.activeRuntimeSessionId ?? "", forcedPromptType: "approval")

        case "clarify.request":
            ingestCanonicalPendingPrompt(payload, sessionId: sessionId ?? timeline.activeRuntimeSessionId ?? "", forcedPromptType: "clarify")

        case "approval.cancelled", "request.cancel":
            if let pid = (payload["prompt_id"] as? String) ?? (payload["request_id"] as? String) {
                timeline.pendingApprovals.removeAll(where: { $0.promptId == pid || $0.id == pid })
                timeline.pendingClarifies.removeAll(where: { $0.promptId == pid || $0.id == pid })
                NotificationActionManager.shared.clearPendingApprovalNotification(approvalId: pid)
            }

        case "status.update":
            if let text = payload["text"] as? String, !text.isEmpty {
                timeline.statusLine = text
            }

        case "error":
            timeline.flushPendingStreamDeltas()
            timeline.isStreaming = false
            timeline.statusLine = nil
            timeline.activeTurnStartedAt = nil
            stopStreamWatchdog()
            if let sid = sessionId { turnStartTimes.removeValue(forKey: sid) }
            if let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.remove(sel) }
            if let rt = timeline.activeRuntimeSessionId { sessionList.runningSessionIds.remove(rt) }
            let msg = (payload["message"] as? String) ?? (payload["error"] as? String) ?? "发生未知错误"
            timeline.appendErrorToCurrentAssistant(msg)

        case "notice":
            if let msg = payload["message"] as? String, !msg.isEmpty {
                showToast(msg)
            }

        default:
            break
        }
    }

    private func ingestCanonicalPendingPrompt(_ p: [String: Any], sessionId: String, forcedPromptType: String? = nil) {
        let rawPromptType = forcedPromptType
            ?? (p["prompt_type"] as? String)
            ?? (p["type"] as? String)
            ?? (p["kind"] as? String)
            ?? "approval"
        let promptId = (p["prompt_id"] as? String) ?? (p["request_id"] as? String) ?? UUID().uuidString
        let gen = (p["execution_generation"] as? Int) ?? timeline.activeExecutionGeneration
        if rawPromptType.lowercased() == "clarify" {
            var questions: [ClarifyQuestionItem] = []
            if let rawQs = p["questions"] as? [[String: Any]], !rawQs.isEmpty {
                questions = rawQs.enumerated().compactMap { idx, q -> ClarifyQuestionItem? in
                    guard let text = q["question"] as? String, !text.isEmpty else { return nil }
                    let qid = (q["qid"] as? String) ?? "\(promptId)-q\(idx)"
                    return ClarifyQuestionItem(
                        qid: qid,
                        question: text,
                        choices: (q["choices"] as? [String]) ?? [],
                        multiSelect: (q["multi_select"] as? Bool) ?? false
                    )
                }
            } else if let question = p["question"] as? String, !question.isEmpty {
                questions = [
                    ClarifyQuestionItem(
                        qid: promptId,
                        question: question,
                        choices: (p["choices"] as? [String]) ?? [],
                        multiSelect: (p["multi_select"] as? Bool) ?? false
                    )
                ]
            }
            guard !questions.isEmpty else { return }
            let req = PendingClarifyRequest(
                id: promptId,
                rpcId: nil,
                promptId: promptId,
                executionGeneration: gen,
                sessionId: sessionId,
                questions: questions
            )
            if !timeline.pendingClarifies.contains(where: { $0.id == req.id }) {
                timeline.pendingClarifies.append(req)
            }
        } else {
            let command = (p["command"] as? String) ?? ""
            let path = p["path"] as? String
            let host = p["host"] as? String
            let resolvedKind: String = {
                let raw = ((p["approval_kind"] as? String) ?? (p["kind"] as? String) ?? "").lowercased()
                if raw == "access" || raw == "path" || raw == "directory" || raw == "file" { return "access" }
                if raw == "network" || raw == "host" || raw == "http" { return "network" }
                if raw == "command" || raw == "shell" || raw == "exec" { return "command" }
                if let h = host, !h.isEmpty { return "network" }
                if let pa = path, !pa.isEmpty, command.isEmpty { return "access" }
                return "command"
            }()
            let req = PendingApprovalRequest(
                id: promptId,
                rpcId: nil,
                promptId: promptId,
                executionGeneration: gen,
                sessionId: sessionId,
                kind: resolvedKind,
                command: command,
                description: (p["description"] as? String) ?? "请求执行操作",
                path: path,
                host: host,
                risk: p["risk"] as? String,
                choices: (p["choices"] as? [String]) ?? ["once", "session", "deny"]
            )
            if !timeline.pendingApprovals.contains(where: { $0.id == req.id }) {
                timeline.pendingApprovals.append(req)
                postBackgroundApprovalIfNeeded(req)
            }
        }
    }

    private func handleWSServerRequest(rpcId: AnyCodableValue, method: String, params: [String: Any]) async {
        let sessionId = (params["session_id"] as? String) ?? timeline.activeRuntimeSessionId ?? ""
        let idStr = rpcId.stringValue ?? UUID().uuidString

        switch method {
        case "approval":
            let req = PendingApprovalRequest(
                id: idStr,
                rpcId: rpcId,
                promptId: nil,
                executionGeneration: nil,
                sessionId: sessionId,
                kind: (params["kind"] as? String) ?? "command",
                command: (params["command"] as? String) ?? "",
                description: (params["description"] as? String) ?? "请求执行操作",
                path: params["path"] as? String,
                host: params["host"] as? String,
                risk: params["risk"] as? String,
                choices: (params["choices"] as? [String]) ?? ["once", "session", "deny"]
            )
            if !timeline.pendingApprovals.contains(where: { $0.id == req.id }) {
                timeline.pendingApprovals.append(req)
                postBackgroundApprovalIfNeeded(req)
            }

        case "clarify":
            let rawQs = (params["questions"] as? [[String: Any]]) ?? []
            let questions = rawQs.compactMap { q -> ClarifyQuestionItem? in
                guard let qid = q["qid"] as? String, let text = q["question"] as? String else { return nil }
                return ClarifyQuestionItem(
                    qid: qid,
                    question: text,
                    choices: (q["choices"] as? [String]) ?? [],
                    multiSelect: (q["multi_select"] as? Bool) ?? false
                )
            }
            if !questions.isEmpty {
                let req = PendingClarifyRequest(
                    id: idStr,
                    rpcId: rpcId,
                    promptId: nil,
                    executionGeneration: nil,
                    sessionId: sessionId,
                    questions: questions
                )
                timeline.pendingClarifies.append(req)
            }

        default:
            await backend.respondErrorToServerRequest(rpcId: rpcId, code: -32601, message: "Method not supported by HermesGo")
        }
    }

    private func applySessionLiveInfo(_ info: [String: Any]) {
        if let m = info["model"] as? String, !m.isEmpty { modelConfig.currentModel = m }
        if let p = info["provider"] as? String, !p.isEmpty { modelConfig.currentProvider = p }
        if let cwd = info["cwd"] as? String, !cwd.isEmpty { composer.selectedWorkspaceCwd = cwd }
        if let running = info["running"] as? Bool {
            timeline.isStreaming = running
            if running {
                if let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.insert(sel) }
                if let rt = timeline.activeRuntimeSessionId { sessionList.runningSessionIds.insert(rt) }
                startStreamWatchdogIfNeeded()
            } else {
                if let sel = sessionList.selectedSessionId { sessionList.runningSessionIds.remove(sel) }
                if let rt = timeline.activeRuntimeSessionId { sessionList.runningSessionIds.remove(rt) }
                stopStreamWatchdog()
            }
        }
        if let rev = info["revision"] as? Int { timeline.activeSessionRevision = rev }
        if let gen = info["execution_generation"] as? Int { timeline.activeExecutionGeneration = gen }
        if let modeStr = info["approval_mode"] as? String, let mode = ApprovalModeOption(rawValue: modeStr.lowercased()) {
            modelConfig.approvalMode = mode
        }
        if let effRaw = info["reasoning_effort"] as? String, let eff = ReasoningEffortLevel.parse(effRaw) {
            modelConfig.reasoningEffort = eff
        }
        if let u = info["usage"] as? [String: Any] {
            timeline.applyUsage(u)
        }
    }

    private func simulateDemoReply(for text: String, images: [ChatImageItem] = []) {
        if sessionList.selectedSessionId == nil {
            let created = sessionList.insertOptimisticSession(
                id: "demo-new-\(UUID().uuidString.prefix(4))",
                title: nil,
                preview: text,
                cwd: composer.selectedWorkspaceCwd,
                model: modelConfig.currentModel,
                running: false,
                serverId: connection.activeServerKey
            )
            sessionList.selectedSessionId = created.id
        }
        timeline.messages.append(ChatMessage(role: .user, text: text, images: images))
        timeline.messages.append(ChatMessage(
            role: .assistant,
            text: "收到：「\(text.isEmpty ? "图片" : text)」（演示模式）。",
            tokenCount: 820
        ))
        timeline.updateTurnCount()
        timeline.requestScrollToBottom(animated: true)
    }
}

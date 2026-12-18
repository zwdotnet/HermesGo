import Foundation
import Network
import SwiftUI
import UIKit

enum ComposerOverlay: Equatable {
    case none
    case modelSettings
    case modelPicker
    case actions
    case permissions
}

enum SidebarTab: String, CaseIterable {
    case active = "工作区"
    case archived = "已归档"
}

@MainActor
final class AppStore: ObservableObject {
    // MARK: - Persistence Keys
    private enum Keys {
        static let servers = "hermesgo.servers.v1"
        static let activeServerId = "hermesgo.activeServerId.v1"
        static let colorScheme = "hermesgo.colorScheme.v1"
        static let keepScreenAwake = "hermesgo.keepScreenAwake.v1"
        static let enterToSend = "hermesgo.enterToSend.v1"
        static let pinnedIds = "hermesgo.pinnedIds.v1"
        static let approvalMode = "hermesgo.approvalMode.v2"
        static let reasoningEffort = "hermesgo.reasoningEffort.v1"
        static let showAllModels = "hermesgo.showAllModels.v1"
        static let readSessionTimestamps = "hermesgo.readSessionTs.v1"
    }

    // MARK: - Services
    let http = HermesHTTPClient()
    let ws = HermesWebSocketClient()
    let telemetry = NetworkTelemetry()
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var lastAppliedNetworkChannel: NetworkChannelKind?
    private var lastAppliedNetworkSatisfied: Bool?
    private var lastAppliedNetworkSignature: String = ""

    // MARK: - Mode
    let isDemoMode: Bool

    // MARK: - Servers & Connection
    @Published var servers: [ServerProfile] = []
    @Published var activeServerId: UUID?
    @Published var connectionState: ConnectionState = .disconnected
    @Published var serverVersion: String = ""
    @Published var serverCommit: String = ""
    @Published var currentUserDisplay: String = ""

    // MARK: - Navigation & Overlays
    @Published var isDrawerOpen: Bool = false
    @Published var sidebarTab: SidebarTab = .active
    @Published var isSettingsPresented: Bool = false
    @Published var isServerSetupPresented: Bool = false
    @Published var isCronSheetPresented: Bool = false
    @Published var isNetworkReportPresented: Bool = false
    @Published var activeOverlay: ComposerOverlay = .none
    @Published var toastMessage: String?

    // MARK: - Sessions & Workspaces
    @Published var sessions: [SessionSummary] = []
    @Published var archivedSessions: [SessionSummary] = []
    @Published var workspaces: [WorkspaceOption] = []
    @Published var defaultWorkspaceCwd: String = ""
    @Published var selectedSessionId: String?
    @Published var activeRuntimeSessionId: String?
    @Published var activeSessionRevision: Int = 0
    @Published var activeExecutionGeneration: Int = 0
    @Published var scrollToBottomToken: Int = 0
    var scrollToBottomAnimated: Bool = false
    @Published var isLoadingSessions: Bool = false
    @Published var isLoadingMessages: Bool = false
    @Published var sessionSearchText: String = ""
    @Published var pinnedSessionIds: Set<String> = []
    @Published var runningSessionIds: Set<String> = []
    @Published var unreadSessionIds: Set<String> = []
    @Published var expandedWorkspaces: Set<String> = []
    @Published var fullyExpandedWorkspaceFolders: Set<String> = []

    // MARK: - Chat State
    @Published var messages: [ChatMessage] = []
    @Published var composerText: String = ""
    @Published var isStreaming: Bool = false
    @Published var activeTurnStartedAt: Date?
    @Published var statusLine: String?
    @Published var usage: SessionUsage = SessionUsage()
    @Published var pendingApprovals: [PendingApprovalRequest] = []
    @Published var pendingClarifies: [PendingClarifyRequest] = []
    @Published var stagedImages: [StagedImageAttachment] = []
    @Published var selectedWorkspaceCwd: String = ""

    // MARK: - Models & Reasoning Effort
    @Published var modelProviders: [ModelProviderGroup] = []
    @Published var visibleModelKeys: Set<String>? = nil
    @Published var modelEffortPresets: [String: String] = [:]
    @Published var currentModel: String = ""
    @Published var currentProvider: String = ""
    @Published var isLoadingModels: Bool = false
    @Published var modelSearchText: String = ""
    @Published var showAllModels: Bool = false {
        didSet { UserDefaults.standard.set(showAllModels, forKey: Keys.showAllModels) }
    }
    @Published var reasoningEffort: ReasoningEffortLevel = .medium {
        didSet { UserDefaults.standard.set(reasoningEffort.rawValue, forKey: Keys.reasoningEffort) }
    }

    // MARK: - Cron
    @Published var cronJobs: [CronJobItem] = []
    @Published var isLoadingCron: Bool = false

    // MARK: - Preferences
    @Published var colorSchemePreference: AppColorSchemePreference = .dark {
        didSet { UserDefaults.standard.set(colorSchemePreference.rawValue, forKey: Keys.colorScheme) }
    }
    @Published var keepScreenAwake: Bool = false {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: Keys.keepScreenAwake)
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        }
    }
    @Published var enterToSend: Bool = false {
        didSet { UserDefaults.standard.set(enterToSend, forKey: Keys.enterToSend) }
    }
    @Published var approvalMode: ApprovalModeOption = .smart {
        didSet { UserDefaults.standard.set(approvalMode.rawValue, forKey: Keys.approvalMode) }
    }

    // MARK: - Internal Connection Control
    private var shouldAutoReconnect: Bool = false
    private var isConnectInFlight: Bool = false
    private var isInBackground: Bool = false
    private var hasExistingAuthCookie: Bool = false
    private var hasLoadedArchivedOnce: Bool = false
    private var pendingSessionsRefresh: Bool = false
    private var pendingIncludeArchived: Bool = false
    private var sessionsRefreshDebounceTask: Task<Void, Never>?
    private var inFlightAttachTasks: [String: Task<String?, Never>] = [:]
    private var locallyReadSessionAt: [String: Double] = [:]
    private var turnStartTimes: [String: Date] = [:]
    private var lastConnectedAt: Date?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var toastTask: Task<Void, Never>?
    private var lastStreamMessageId: String?
    private var sessionMessagesCache: [String: [ChatMessage]] = [:]
    private var sessionCacheOrder: [String] = []
    private let maxCachedSessions = 16
    private var sessionOpenToken: Int = 0

    var activeServer: ServerProfile? {
        servers.first(where: { $0.id == activeServerId }) ?? servers.first
    }

    var selectedSession: SessionSummary? {
        guard let id = selectedSessionId else { return nil }
        return sessions.first(where: { $0.id == id }) ?? archivedSessions.first(where: { $0.id == id })
    }

    var currentModelShortName: String {
        if currentModel.isEmpty { return "选择模型" }
        return Self.shortModelName(currentModel)
    }

    var currentWorkspaceDisplayName: String {
        if let match = workspaces.first(where: { $0.path == selectedWorkspaceCwd }) {
            return match.name.replacingOccurrences(of: " (默认)", with: "")
        }
        if !selectedWorkspaceCwd.isEmpty {
            let last = (selectedWorkspaceCwd as NSString).lastPathComponent
            return last.isEmpty ? selectedWorkspaceCwd : last
        }
        if !defaultWorkspaceCwd.isEmpty {
            let last = (defaultWorkspaceCwd as NSString).lastPathComponent
            return last.isEmpty ? "默认工作区" : last
        }
        return "默认工作区"
    }

    var isUploadingAnyImage: Bool {
        stagedImages.contains(where: { $0.isUploading })
    }

    var hasReadyStagedImages: Bool {
        stagedImages.contains(where: { $0.serverPath != nil && !$0.isUploading })
    }

    static func shortModelName(_ model: String) -> String {
        if let slash = model.lastIndex(of: "/") {
            return String(model[model.index(after: slash)...])
        }
        return model
    }

    func isModelSelected(provider: String, model: String) -> Bool {
        guard currentModel == model else { return false }
        if currentProvider.isEmpty { return true }
        return currentProvider == provider
    }

    var currentModelCapabilities: ModelCapabilities? {
        if let group = modelProviders.first(where: { $0.slug == currentProvider }) {
            return group.capabilities?[currentModel]
        }
        return nil
    }

    var currentModelSupportsReasoning: Bool {
        if let cap = currentModelCapabilities, let r = cap.reasoning {
            return r
        }
        return true
    }

    var supportedEffortsForCurrentModel: [ReasoningEffortLevel] {
        let cap = currentModelCapabilities
        if let declared = cap?.reasoningEfforts, !declared.isEmpty {
            let parsed = declared.compactMap { ReasoningEffortLevel.parse($0) }
            if !parsed.isEmpty {
                var unique: [ReasoningEffortLevel] = []
                for level in ReasoningEffortLevel.allCases where parsed.contains(level) {
                    unique.append(level)
                }
                if !unique.isEmpty { return unique }
            }
        }
        if cap?.canDisableReasoning == false {
            return [.low, .medium, .high, .max]
        }
        return ReasoningEffortLevel.standardLadder
    }

    var displayModelProviders: [ModelProviderGroup] {
        if showAllModels {
            return modelProviders
        }
        // If synced from Hermes Web/Desktop ui-preferences, honor exact `provider::model` allowlist & `provider::` hide-all sentinels
        if let visible = visibleModelKeys, !visible.isEmpty {
            return modelProviders.compactMap { group in
                let sentinel = "\(group.slug)::"
                let hasSentinel = visible.contains(sentinel)
                let kept = group.models.filter { model in
                    if isModelSelected(provider: group.slug, model: model) {
                        return true
                    }
                    let key = "\(group.slug)::\(model)"
                    if visible.contains(key) { return true }
                    if hasSentinel { return false }
                    return false
                }
                guard !kept.isEmpty else { return nil }
                return ModelProviderGroup(
                    slug: group.slug,
                    name: group.name,
                    models: kept,
                    isCurrent: group.isCurrent,
                    isUserDefined: group.isUserDefined,
                    source: group.source,
                    authenticated: group.authenticated,
                    freeTier: group.freeTier,
                    featuredModels: group.featuredModels,
                    capabilities: group.capabilities
                )
            }
        }
        // Fallback when ui-preferences is unavailable: hide built-in official `nous` free-tier catalog unless selected
        return modelProviders.filter { group in
            if group.slug == currentProvider { return true }
            if group.slug.lowercased() == "nous" || group.freeTier == true { return false }
            return true
        }
    }

    var filteredSessions: [SessionSummary] {
        let pool = (sidebarTab == .active) ? sessions : archivedSessions
        let q = sessionSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [SessionSummary]
        if q.isEmpty {
            filtered = pool
        } else {
            filtered = pool.filter {
                $0.displayTitle.lowercased().contains(q)
                    || ($0.preview ?? "").lowercased().contains(q)
                    || $0.workspaceName.lowercased().contains(q)
            }
        }
        return filtered.sorted { a, b in
            let ap = isPinned(a)
            let bp = isPinned(b)
            if ap != bp { return ap }
            return a.sortTimestamp > b.sortTimestamp
        }
    }

    var groupedWorkspaces: [(name: String, cwd: String, items: [SessionSummary])] {
        var map: [String: (cwd: String, items: [SessionSummary])] = [:]
        var order: [String] = []
        for s in filteredSessions {
            let name = s.workspaceName
            if map[name] == nil {
                order.append(name)
                map[name] = (cwd: s.cwd ?? "", items: [])
            }
            map[name]?.items.append(s)
        }
        return order.compactMap { name in
            guard let entry = map[name] else { return nil }
            return (name: name, cwd: entry.cwd, items: entry.items)
        }
    }

    // MARK: - Init

    init(demoMode: Bool = false) {
        self.isDemoMode = demoMode
        loadPreferences()
        setupWebSocketCallbacks()

        if demoMode {
            seedDemoData()
        } else {
            AppLogger.shared.info("App", "HermesGo v0.1.4 (5) launched")
            startNetworkMonitor()
            if let server = activeServer {
                Task { await connect(to: server, userInitiated: true) }
            } else {
                isServerSetupPresented = true
            }
        }
    }

    private func loadPreferences() {
        let defaults = UserDefaults.standard
        if let rawScheme = defaults.string(forKey: Keys.colorScheme),
           let pref = AppColorSchemePreference(rawValue: rawScheme) {
            colorSchemePreference = pref
        }
        keepScreenAwake = defaults.bool(forKey: Keys.keepScreenAwake)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        enterToSend = defaults.bool(forKey: Keys.enterToSend)
        showAllModels = defaults.bool(forKey: Keys.showAllModels)
        if let rawApproval = defaults.string(forKey: Keys.approvalMode),
           let mode = ApprovalModeOption(rawValue: rawApproval) {
            approvalMode = mode
        }
        if let rawEffort = defaults.string(forKey: Keys.reasoningEffort),
           let effort = ReasoningEffortLevel.parse(rawEffort) {
            reasoningEffort = effort
        }
        if let pins = defaults.array(forKey: Keys.pinnedIds) as? [String] {
            pinnedSessionIds = Set(pins)
        }
        if let readMap = defaults.dictionary(forKey: Keys.readSessionTimestamps) as? [String: Double] {
            locallyReadSessionAt = readMap
        }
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

    private func saveServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: Keys.servers)
        }
        UserDefaults.standard.set(activeServerId?.uuidString, forKey: Keys.activeServerId)
    }

    func showToast(_ message: String, duration: Double = 2.8) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    func toggleThemeQuick() {
        colorSchemePreference = (colorSchemePreference == .dark) ? .light : .dark
    }

    func isPinned(_ session: SessionSummary) -> Bool {
        pinnedSessionIds.contains(session.id) || (session.pinned == true)
    }

    func togglePin(_ session: SessionSummary) {
        if pinnedSessionIds.contains(session.id) {
            pinnedSessionIds.remove(session.id)
        } else {
            pinnedSessionIds.insert(session.id)
        }
        UserDefaults.standard.set(Array(pinnedSessionIds), forKey: Keys.pinnedIds)
    }

    func isSessionRunning(_ session: SessionSummary) -> Bool {
        (session.id == selectedSessionId && isStreaming)
            || runningSessionIds.contains(session.id)
            || (session.running == true)
    }

    func isSessionUnread(_ session: SessionSummary) -> Bool {
        guard !isSessionRunning(session), session.id != selectedSessionId else { return false }
        if unreadSessionIds.contains(session.id) { return true }
        guard session.unread == true else { return false }
        if let readAt = locallyReadSessionAt[session.id], session.sortTimestamp <= readAt + 1.0 {
            return false
        }
        return true
    }

    private func markSessionRead(_ id: String) {
        unreadSessionIds.remove(id)
        let summaryTs = sessions.first(where: { $0.id == id })?.sortTimestamp
            ?? archivedSessions.first(where: { $0.id == id })?.sortTimestamp
            ?? 0
        locallyReadSessionAt[id] = max(Date().timeIntervalSince1970, summaryTs)
        persistReadTimestamps()
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions[idx].unread = false
        }
        if let idx = archivedSessions.firstIndex(where: { $0.id == id }) {
            archivedSessions[idx].unread = false
        }
    }

    private func persistReadTimestamps() {
        guard !isDemoMode else { return }
        if locallyReadSessionAt.count > 200 {
            let kept = locallyReadSessionAt.sorted { $0.value > $1.value }.prefix(200)
            locallyReadSessionAt = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(locallyReadSessionAt, forKey: Keys.readSessionTimestamps)
    }

    /// Queries canonical `session.active_list` (non-blocking owner-read lane) for real running turns.
    func refreshActiveSessionStatuses() async {
        guard !isDemoMode, ws.isConnected else { return }
        var params: [String: Any] = [:]
        if let profile = activeServer?.profileName, !profile.isEmpty {
            params["profile"] = profile
        }
        if let sel = selectedSessionId {
            params["current_session_id"] = sel
        }
        guard let res = try? await ws.request(method: "session.active_list", params: params, timeoutSeconds: 8, quietLog: true),
              let rows = res["sessions"] as? [[String: Any]] else {
            return
        }
        var nextRunning = Set<String>()
        for row in rows {
            guard let sid = (row["id"] as? String) ?? (row["session_key"] as? String), !sid.isEmpty else { continue }
            let status = (row["status"] as? String ?? "").lowercased()
            if status == "working" || status == "starting" || status == "waiting" {
                nextRunning.insert(sid)
            }
        }
        let finished = runningSessionIds.subtracting(nextRunning)
        for sid in finished where sid != selectedSessionId && sid != activeRuntimeSessionId {
            unreadSessionIds.insert(sid)
            locallyReadSessionAt.removeValue(forKey: sid)
        }
        if isStreaming {
            if let sel = selectedSessionId { nextRunning.insert(sel) }
            if let rt = activeRuntimeSessionId { nextRunning.insert(rt) }
        }
        if runningSessionIds != nextRunning {
            runningSessionIds = nextRunning
        }
    }

    // MARK: - App Lifecycle & Network Monitoring

    func handleScenePhase(_ phase: ScenePhase) {
        guard !isDemoMode else { return }
        switch phase {
        case .active:
            isInBackground = false
            ws.setPausedForBackground(false)
            guard shouldAutoReconnect, let server = activeServer else { return }
            if !ws.isConnected || !connectionState.isConnected {
                reconnectAttempt = 0
                Task { await connect(to: server, userInitiated: false, silentToast: true) }
            } else {
                // Verify socket didn't silently die while suspended in background
                let connectedBefore = self.lastConnectedAt
                Task {
                    do {
                        let ms = try await ws.sendProtocolPing(timeoutSeconds: 3)
                        telemetry.recordSuccess(ms)
                        AppLogger.shared.net("App", "foreground resume ping ok (\(ms) ms)")
                    } catch {
                        // Ignore failure from a socket that was already replaced by NWPath/auto-reconnect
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
            ws.setPausedForBackground(true)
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
            // Ignore noisy local-only interfaces (awdl/llw/lo) so AirDrop churn never tears down healthy WS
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

                // Debounce rapid wake-from-sleep flaps (e.g. wifi -> cellular -> wifi within 200ms)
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

                    guard !self.isInBackground, self.shouldAutoReconnect, let server = self.activeServer, satisfied else { return }
                    let justConnected = self.lastConnectedAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false
                    if !self.ws.isConnected || (primaryChanged && !justConnected) {
                        self.reconnectAttempt = 0
                        await self.connect(to: server, userInitiated: false, silentToast: true)
                    } else if routeChanged || primaryChanged {
                        // e.g. WireGuard utun added/removed or socket just opened during wake: probe before dropping
                        do {
                            let ms = try await self.ws.sendProtocolPing(timeoutSeconds: 1.5)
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
        if !secret.isEmpty || profile.authMode == .none {
            if secret.isEmpty {
                KeychainStore.delete(forKey: profile.keychainSecretKey)
            } else {
                KeychainStore.save(secret, forKey: profile.keychainSecretKey)
            }
        }
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        activeServerId = profile.id
        saveServers()
        if connectImmediately && !isDemoMode {
            Task { await connect(to: profile, overrideSecret: secret.isEmpty ? nil : secret, userInitiated: true) }
        }
    }

    func deleteServer(_ profile: ServerProfile) {
        KeychainStore.delete(forKey: profile.keychainSecretKey)
        servers.removeAll(where: { $0.id == profile.id })
        if activeServerId == profile.id {
            activeServerId = servers.first?.id
            disconnect()
        }
        saveServers()
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        guard let url = profile.normalizedBaseURL else {
            throw HermesHTTPError.invalidURL
        }
        let tempClient = HermesHTTPClient()
        tempClient.configure(baseURL: url, authMode: profile.authMode, secret: secret, profileName: profile.profileName)
        let (health, ms) = try await tempClient.checkHealth(overrideBaseURL: url)
        let authRequired = health.authRequired ?? false
        if authRequired {
            switch profile.authMode {
            case .password:
                let providers = (try? await tempClient.fetchAuthProviders()) ?? []
                let pwProvider = providers.first(where: { $0.supportsPassword == true })?.name ?? "basic"
                try await tempClient.loginWithPassword(provider: pwProvider, username: profile.username, password: secret)
                _ = try await tempClient.checkMe()
            case .bearerToken:
                _ = try await tempClient.checkMe()
            case .none:
                throw HermesHTTPError.unauthorized
            }
        }
        return (health.displayVersion ?? health.version ?? "ok", ms, authRequired)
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
        ws.disconnect(notify: false)
        activeRuntimeSessionId = nil

        guard let baseURL = profile.normalizedBaseURL else {
            shouldAutoReconnect = false
            connectionState = .error("服务器地址无效")
            return
        }

        let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        let serverChanged = (activeServerId != profile.id)
        activeServerId = profile.id
        if serverChanged {
            clearSessionCache()
            hasLoadedArchivedOnce = false
            hasExistingAuthCookie = false
            runningSessionIds.removeAll()
            unreadSessionIds.removeAll()
            http.clearCookies()
        }
        if overrideSecret != nil {
            hasExistingAuthCookie = false
        }
        saveServers()
        connectionState = reconnectAttempt > 0 ? .reconnecting(attempt: reconnectAttempt) : .connecting
        http.configure(baseURL: baseURL, authMode: profile.authMode, secret: secret, profileName: profile.profileName)
        AppLogger.shared.net("Conn", "connect attempt=\(reconnectAttempt) userInitiated=\(userInitiated) server=\(profile.name) auth=\(profile.authMode.rawValue)")

        do {
            let (health, ms) = try await http.checkHealth(timeout: 6)
            telemetry.latencyMs = ms
            serverVersion = health.displayVersion ?? health.version ?? ""
            serverCommit = String((health.commit ?? "").prefix(7))

            let authRequired = health.authRequired ?? false
            var wsTicket: String? = nil

            if authRequired {
                if profile.authMode == .password {
                    if !userInitiated && hasExistingAuthCookie && overrideSecret == nil {
                        if let reused = try? await http.mintWSTicket() {
                            wsTicket = reused
                            AppLogger.shared.net("Conn", "reused existing session cookie for ws-ticket")
                        }
                    }
                    if wsTicket == nil {
                        let providers = (try? await http.fetchAuthProviders()) ?? []
                        let pwProvider = providers.first(where: { $0.supportsPassword == true })?.name ?? "basic"
                        try await http.loginWithPassword(provider: pwProvider, username: profile.username, password: secret)
                        hasExistingAuthCookie = true
                        if let me = try? await http.checkMe() {
                            currentUserDisplay = me.displayName ?? me.userId ?? profile.username
                        }
                        wsTicket = try await http.mintWSTicket()
                    }
                } else if profile.authMode == .bearerToken {
                    if let me = try? await http.checkMe() {
                        currentUserDisplay = me.displayName ?? me.userId ?? "Token"
                    }
                    wsTicket = try? await http.mintWSTicket()
                }
            }

            try ws.connect(
                baseURL: baseURL,
                ticket: wsTicket,
                bearerToken: (profile.authMode == .bearerToken) ? secret : nil
            )
            ws.setPausedForBackground(isInBackground)
            if reconnectAttempt > 0 {
                telemetry.reconnectCount += 1
            }
            reconnectAttempt = 0
            lastConnectedAt = Date()
            connectionState = .connected(version: serverVersion)
            isServerSetupPresented = false
            AppLogger.shared.net("Conn", "connected Hermes v\(serverVersion) (\(serverCommit))")

            // Refresh metadata in background so slow /api/model/options never blocks reconnect or session.resume
            let needArchived = !hasLoadedArchivedOnce || sidebarTab == .archived
            Task { await refreshSessions(includeArchived: needArchived) }
            Task { await refreshWorkspaces() }
            Task { await refreshModels() }
            Task { await refreshActiveSessionStatuses() }

            if let existing = selectedSessionId {
                Task { await attachRuntimeSession(storedId: existing, showError: false) }
            }
        } catch let httpErr as HermesHTTPError {
            telemetry.lastErrorSummary = httpErr.localizedDescription
            AppLogger.shared.error("Conn", "connect HTTP error: \(httpErr.localizedDescription)")
            if case .unauthorized = httpErr {
                shouldAutoReconnect = false
                telemetry.latencyMs = nil
                connectionState = .error(httpErr.localizedDescription)
                showToast(httpErr.localizedDescription)
            } else {
                telemetry.latencyMs = nil
                connectionState = .error(httpErr.localizedDescription)
                if !silentToast { showToast(httpErr.localizedDescription) }
                scheduleReconnect()
            }
        } catch {
            telemetry.lastErrorSummary = error.localizedDescription
            AppLogger.shared.error("Conn", "connect error: \(error.localizedDescription)")
            telemetry.latencyMs = nil
            connectionState = .error(error.localizedDescription)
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
        cancelInFlightAttachTasks()
        reconnectAttempt = 0
        hasExistingAuthCookie = false
        hasLoadedArchivedOnce = false
        pendingSessionsRefresh = false
        pendingIncludeArchived = false
        http.clearCookies()
        ws.disconnect(notify: false)
        connectionState = .disconnected
        telemetry.latencyMs = nil
        activeRuntimeSessionId = nil
        activeSessionRevision = 0
        activeExecutionGeneration = 0
        runningSessionIds.removeAll()
        unreadSessionIds.removeAll()
        turnStartTimes.removeAll()
        activeTurnStartedAt = nil
        lastConnectedAt = nil
        clearSessionCache()
    }

    private func cancelInFlightAttachTasks() {
        for (_, task) in inFlightAttachTasks {
            task.cancel()
        }
        inFlightAttachTasks.removeAll()
    }

    private func scheduleReconnect() {
        guard !isDemoMode, shouldAutoReconnect, !isInBackground, let server = activeServer else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        let delays: [Double] = [1, 2, 3, 5, 8, 12, 15]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        connectionState = .reconnecting(attempt: reconnectAttempt)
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

        AppLogger.shared.net("Diag", "starting 4-way live network probe (channel=\(telemetry.channel.rawValue) vpn=\(telemetry.isVPNActive))")

        var wsSpaced: [Int] = []
        var wsSpacedErr: String? = nil
        var wsBurst: [Int] = []
        var wsBurstErr: String? = nil
        var rpcSpaced: [Int] = []
        var rpcSpacedErr: String? = nil

        if ws.isConnected {
            do {
                wsSpaced = try await ws.measureWSPing(samples: 5, spacingMs: 120, timeoutSeconds: 3.0)
                if let last = wsSpaced.last { telemetry.recordSuccess(last) }
            } catch {
                wsSpacedErr = error.localizedDescription
            }

            do {
                wsBurst = try await ws.measureWSPing(samples: 5, spacingMs: 0, timeoutSeconds: 3.0)
            } catch {
                wsBurstErr = error.localizedDescription
            }

            do {
                rpcSpaced = try await ws.measureRPCPing(samples: 5, spacingMs: 120, timeoutSeconds: 4.0)
                if let last = rpcSpaced.last { telemetry.lastRpcPingMs = last }
            } catch {
                rpcSpacedErr = error.localizedDescription
            }
        } else {
            wsSpacedErr = "未连接"
            wsBurstErr = "未连接"
            rpcSpacedErr = "未连接"
        }

        var tcpDirect: [Int] = []
        var tcpDirectErr: String? = nil
        if let url = activeServer?.normalizedBaseURL, let host = url.host, !host.isEmpty {
            let port = UInt16(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
            do {
                tcpDirect = try await HermesWebSocketClient.measureDirectTCP(host: host, port: port, samples: 5, spacingMs: 120, timeoutSeconds: 3.0)
            } catch {
                tcpDirectErr = error.localizedDescription
            }
        } else {
            tcpDirectErr = "地址无效"
        }

        let res = LiveDiagnosticResult(
            measuredAt: Date(),
            wsSpacedSamples: wsSpaced,
            wsSpacedError: wsSpacedErr,
            wsBurstSamples: wsBurst,
            wsBurstError: wsBurstErr,
            rpcSpacedSamples: rpcSpaced,
            rpcSpacedError: rpcSpacedErr,
            tcpDirectSamples: tcpDirect,
            tcpDirectError: tcpDirectErr
        )
        telemetry.lastDiagnostic = res
        AppLogger.shared.net("Diag", "done ws120=\(wsSpaced) ws0=\(wsBurst) rpc120=\(rpcSpaced) tcp120=\(tcpDirect)")
        if let e = wsSpacedErr ?? wsBurstErr ?? rpcSpacedErr ?? tcpDirectErr {
            AppLogger.shared.warn("Diag", "probe error: \(e)")
        }
        return res
    }

    // MARK: - Workspaces & Sessions

    func refreshWorkspaces() async {
        guard !isDemoMode else { return }
        do {
            let (fetched, defCwd) = try await http.fetchWorkspaces()
            defaultWorkspaceCwd = defCwd
            mergeWorkspaces(fetched: fetched)
            if selectedWorkspaceCwd.isEmpty && !defCwd.isEmpty {
                selectedWorkspaceCwd = defCwd
            }
        } catch {
            mergeWorkspaces(fetched: [])
        }
    }

    private func mergeWorkspaces(fetched: [WorkspaceOption]) {
        var seen = Set<String>()
        var combined: [WorkspaceOption] = []
        for item in fetched {
            if !seen.contains(item.path) {
                seen.insert(item.path)
                combined.append(item)
            }
        }
        for s in sessions {
            guard let cwd = s.cwd, !cwd.isEmpty, !seen.contains(cwd) else { continue }
            seen.insert(cwd)
            combined.append(WorkspaceOption(path: cwd, name: s.workspaceName, isDefault: cwd == defaultWorkspaceCwd))
        }
        workspaces = combined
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
        if isLoadingSessions {
            pendingSessionsRefresh = true
            pendingIncludeArchived = pendingIncludeArchived || includeArchived
            return
        }
        isLoadingSessions = true
        defer {
            isLoadingSessions = false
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
                async let active = http.fetchSessions(archived: "exclude", limit: 100)
                async let archived = http.fetchSessions(archived: "only", limit: 50)
                sessions = try await active
                archivedSessions = (try? await archived) ?? []
                hasLoadedArchivedOnce = true
            } else {
                sessions = try await http.fetchSessions(archived: "exclude", limit: 100)
            }
            mergeWorkspaces(fetched: workspaces)
            if expandedWorkspaces.isEmpty, let first = groupedWorkspaces.first {
                expandedWorkspaces.insert(first.name)
            }
            if ws.isConnected {
                Task { await refreshActiveSessionStatuses() }
            }
        } catch {
            showToast("加载会话失败: \(error.localizedDescription)")
        }
    }

    private func cacheMessages(_ msgs: [ChatMessage], for sessionId: String) {
        sessionMessagesCache[sessionId] = msgs
        sessionCacheOrder.removeAll(where: { $0 == sessionId })
        sessionCacheOrder.append(sessionId)
        while sessionCacheOrder.count > maxCachedSessions {
            let evicted = sessionCacheOrder.removeFirst()
            sessionMessagesCache.removeValue(forKey: evicted)
        }
    }

    private func clearSessionCache() {
        sessionMessagesCache.removeAll()
        sessionCacheOrder.removeAll()
    }

    func requestScrollToBottom(animated: Bool = false) {
        scrollToBottomAnimated = animated
        scrollToBottomToken &+= 1
    }

    private func resolveActiveTurnStart(for sessionId: String?) -> Date {
        if let sid = sessionId, let tracked = turnStartTimes[sid] {
            return tracked
        }
        if let lastUser = messages.last(where: { $0.role == .user }) {
            let diff = Date().timeIntervalSince(lastUser.timestamp)
            if diff >= 0 && diff <= 7200 {
                return lastUser.timestamp
            }
        }
        return Date()
    }

    func startNewSession(cwd: String? = nil) {
        sessionOpenToken &+= 1
        activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            isDrawerOpen = false
        }
        selectedSessionId = nil
        activeRuntimeSessionId = nil
        activeSessionRevision = 0
        activeExecutionGeneration = 0
        messages = []
        isStreaming = false
        activeTurnStartedAt = nil
        statusLine = nil
        pendingApprovals = []
        pendingClarifies = []
        lastStreamMessageId = nil
        usage = SessionUsage(model: currentModel, provider: currentProvider)
        if let cwd = cwd, !cwd.isEmpty {
            selectedWorkspaceCwd = cwd
        } else if selectedWorkspaceCwd.isEmpty && !defaultWorkspaceCwd.isEmpty {
            selectedWorkspaceCwd = defaultWorkspaceCwd
        }
    }

    func openSession(id: String) async {
        let isSameSession = (selectedSessionId == id && !messages.isEmpty)
        sessionOpenToken &+= 1
        let myToken = sessionOpenToken

        activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            isDrawerOpen = false
        }
        selectedSessionId = id
        markSessionRead(id)
        if !isSameSession {
            activeRuntimeSessionId = nil
            activeSessionRevision = 0
            activeExecutionGeneration = 0
            pendingApprovals = []
            pendingClarifies = []
            statusLine = nil
            lastStreamMessageId = nil
            isStreaming = runningSessionIds.contains(id)
            activeTurnStartedAt = isStreaming ? resolveActiveTurnStart(for: id) : nil
            usage = SessionUsage()
        }

        if let summary = selectedSession {
            if let cwd = summary.cwd, !cwd.isEmpty { selectedWorkspaceCwd = cwd }
            let inp = summary.inputTokens ?? 0
            let out = summary.outputTokens ?? 0
            if inp + out > 0 {
                usage.inputTokens = inp
                usage.outputTokens = out
                usage.totalTokens = inp + out
            }
            if let tc = summary.toolCallCount, tc > 0 {
                usage.calls = tc
            }
        }

        if isDemoMode {
            loadDemoMessages(for: id)
            requestScrollToBottom()
            return
        }

        // Show cached transcript immediately (zero blank flash) and refresh in the background
        let cached = sessionMessagesCache[id]
        if let cached = cached {
            if !isSameSession {
                messages = cached
                updateTurnCount()
            }
            isLoadingMessages = false
            requestScrollToBottom()
        } else if !isSameSession {
            messages = []
            isLoadingMessages = true
        }

        // Attach runtime session concurrently so 2-3s gateway warmup never delays showing history
        if ws.isConnected && activeRuntimeSessionId == nil {
            Task { [weak self] in
                await self?.attachRuntimeSession(storedId: id, showError: false)
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let loaded = try await http.fetchSessionMessages(sessionId: id)
            guard sessionOpenToken == myToken, selectedSessionId == id, lastStreamMessageId == nil else { return }
            let elapsed = max(1, Int((Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0).rounded()))
            cacheMessages(loaded, for: id)
            let changed = (loaded.count != messages.count)
                || (loaded.last?.id != messages.last?.id)
                || (loaded.last?.text != messages.last?.text)
                || (loaded.last?.reasoning != messages.last?.reasoning)
                || (loaded.last?.toolCalls.count != messages.last?.toolCalls.count)
                || (loaded.last?.durationSeconds != messages.last?.durationSeconds)
            if cached == nil || changed {
                messages = loaded
                updateTurnCount()
                requestScrollToBottom()
            }
            isLoadingMessages = false
            AppLogger.shared.info("Session", "opened sid=\(id.prefix(16)) msgs=\(loaded.count) cached=\(cached != nil) (\(elapsed) ms)")
        } catch {
            guard sessionOpenToken == myToken else { return }
            isLoadingMessages = false
            AppLogger.shared.error("Session", "fetch messages failed sid=\(id.prefix(16)): \(error.localizedDescription)")
            if cached == nil {
                showToast("加载历史消息失败: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    private func attachRuntimeSession(storedId: String, showError: Bool) async -> String? {
        guard ws.isConnected else { return nil }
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
                var params: [String: Any] = [
                    "session_id": storedId,
                    "omit_messages": true
                ]
                if let profile = self.activeServer?.profileName, !profile.isEmpty {
                    params["profile"] = profile
                }
                let res = try await self.ws.request(method: "session.resume", params: params, timeoutSeconds: 30)
                guard !Task.isCancelled, self.selectedSessionId == storedId || self.selectedSessionId == nil else { return nil }
                let runtimeId = (res["session_id"] as? String) ?? storedId
                self.activeRuntimeSessionId = runtimeId
                if let rev = res["revision"] as? Int {
                    self.activeSessionRevision = rev
                }
                if let gen = res["execution_generation"] as? Int {
                    self.activeExecutionGeneration = gen
                }
                if let running = res["running"] as? Bool {
                    self.isStreaming = running
                    if running {
                        self.runningSessionIds.insert(storedId)
                        self.runningSessionIds.insert(runtimeId)
                        if self.activeTurnStartedAt == nil {
                            self.activeTurnStartedAt = self.resolveActiveTurnStart(for: storedId)
                        }
                    } else {
                        self.runningSessionIds.remove(storedId)
                        self.runningSessionIds.remove(runtimeId)
                        self.activeTurnStartedAt = nil
                    }
                }
                if let info = res["info"] as? [String: Any] {
                    self.applySessionLiveInfo(info)
                }
                if let prompts = res["prompts"] as? [[String: Any]] {
                    for p in prompts { self.ingestCanonicalPendingPrompt(p, sessionId: runtimeId) }
                }
                return runtimeId
            } catch {
                self.activeRuntimeSessionId = nil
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
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx].title = trimmed
            }
            return
        }
        do {
            try await http.renameSession(sessionId: session.id, title: trimmed)
            await refreshSessions()
        } catch {
            showToast("重命名失败: \(error.localizedDescription)")
        }
    }

    func deleteSession(_ session: SessionSummary) async {
        if isDemoMode {
            sessions.removeAll(where: { $0.id == session.id })
            if selectedSessionId == session.id { startNewSession() }
            return
        }
        do {
            try await http.deleteSession(sessionId: session.id)
            if selectedSessionId == session.id {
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
            if archived, let item = sessions.first(where: { $0.id == session.id }) {
                sessions.removeAll(where: { $0.id == session.id })
                var copy = item
                copy.archived = true
                archivedSessions.insert(copy, at: 0)
            }
            return
        }
        guard ws.isConnected else {
            showToast("请先连接服务器")
            return
        }
        do {
            _ = try await ws.request(method: "session.archive", params: [
                "session_id": session.id,
                "archived": archived
            ])
            await refreshSessions(includeArchived: true)
            showToast(archived ? "已归档" : "已取消归档")
        } catch {
            showToast("操作失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Sending Messages & Slash Commands

    func sendCurrentMessage() async {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isUploadingAnyImage else {
            showToast("图片仍在上传中，请稍候")
            return
        }
        guard !trimmed.isEmpty || hasReadyStagedImages else { return }
        activeOverlay = .none

        let outgoingText = trimmed
        let readyImages = stagedImages.filter { $0.serverPath != nil }
        composerText = ""
        stagedImages = []

        if outgoingText.hasPrefix("/") && readyImages.isEmpty {
            await executeSlashCommand(outgoingText)
            return
        }

        if isDemoMode {
            let chatImgs = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
            simulateDemoReply(for: outgoingText, images: chatImgs)
            return
        }

        // Auto-reconnect if currently disconnected when user taps Send
        if !ws.isConnected, let server = activeServer {
            await connect(to: server, userInitiated: true, silentToast: true)
        }

        guard ws.isConnected else {
            showToast("当前未连接到 Hermes")
            composerText = outgoingText
            stagedImages = readyImages
            return
        }

        // Invalidate any in-flight history fetch so it cannot overwrite the newly appended optimistic message
        sessionOpenToken &+= 1
        isLoadingMessages = false

        let localImages = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
        let nowDate = Date()
        let userMsg = ChatMessage(
            role: .user,
            text: outgoingText,
            timestamp: nowDate,
            images: localImages,
            sendStatus: .sending
        )
        let wasAlreadyStreaming = isStreaming
        var addedAssistantId: String? = nil
        var batch: [ChatMessage] = [userMsg]
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            batch.append(assistantMsg)
            isStreaming = true
            activeTurnStartedAt = nowDate
            statusLine = nil
        }
        messages.append(contentsOf: batch)
        updateTurnCount()
        requestScrollToBottom(animated: false)

        guard let runtimeId = await ensureLiveSession() else {
            messages.removeAll { $0.id == userMsg.id || (addedAssistantId != nil && $0.id == addedAssistantId) }
            if !wasAlreadyStreaming {
                isStreaming = false
                activeTurnStartedAt = nil
                statusLine = nil
                lastStreamMessageId = nil
            }
            updateTurnCount()
            composerText = outgoingText
            stagedImages = readyImages
            return
        }

        if !wasAlreadyStreaming {
            if activeTurnStartedAt == nil { activeTurnStartedAt = Date() }
            turnStartTimes[runtimeId] = activeTurnStartedAt
        }
        runningSessionIds.insert(runtimeId)
        if let sid = selectedSessionId {
            runningSessionIds.insert(sid)
            cacheMessages(messages, for: sid)
        }

        do {
            // Canonical AuthorityConnection.submission() requires a non-empty submission_id (or input_id)
            var params: [String: Any] = [
                "session_id": runtimeId,
                "submission_id": UUID().uuidString.lowercased(),
                "text": outgoingText.isEmpty ? "请查看我发送的图片" : outgoingText
            ]
            if !readyImages.isEmpty {
                params["attachments"] = readyImages.compactMap { item -> [String: String]? in
                    guard let path = item.serverPath else { return nil }
                    return ["path": path, "mime": item.mimeType]
                }
            }
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "prompt.submit", params: params, timeoutSeconds: 30)
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let rev = res["revision"] as? Int {
                activeSessionRevision = rev
            }
            let isQueued = (res["status"] as? String) == "queued"
            if let uIdx = messages.lastIndex(where: { $0.id == userMsg.id }) {
                messages[uIdx].sendStatus = isQueued ? .queued : nil
                messages[uIdx].sendStatusDetail = nil
            }
            scheduleRefreshSessions()
        } catch {
            if let uIdx = messages.lastIndex(where: { $0.id == userMsg.id }) {
                messages[uIdx].sendStatus = .failed
                messages[uIdx].sendStatusDetail = error.localizedDescription
            }
            if !wasAlreadyStreaming {
                isStreaming = false
                statusLine = nil
                activeTurnStartedAt = nil
                runningSessionIds.remove(runtimeId)
                if let sid = selectedSessionId { runningSessionIds.remove(sid) }
                if let aId = addedAssistantId,
                   let aIdx = messages.lastIndex(where: { $0.id == aId }),
                   messages[aIdx].text.isEmpty && !messages[aIdx].hasProcess {
                    messages.remove(at: aIdx)
                    lastStreamMessageId = nil
                } else {
                    appendErrorToCurrentAssistant(error.localizedDescription)
                }
            }
            if let sid = selectedSessionId {
                cacheMessages(messages, for: sid)
            }
        }
    }

    func executeSlashCommand(_ command: String) async {
        activeOverlay = .none
        if command == "/new" || command == "/clear" {
            startNewSession(cwd: selectedWorkspaceCwd)
            showToast("已新建空白对话")
            return
        }
        if command == "/cron" {
            isCronSheetPresented = true
            return
        }
        if isDemoMode {
            messages.append(ChatMessage(role: .user, text: command))
            messages.append(ChatMessage(role: .assistant, text: "已执行指令 `\(command)`（演示模式）。"))
            return
        }
        guard ws.isConnected, let runtimeId = await ensureLiveSession() else {
            showToast("未连接到 Hermes")
            return
        }
        messages.append(ChatMessage(role: .user, text: command))
        do {
            var params: [String: Any] = [
                "session_id": runtimeId,
                "command": command
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "slash.exec", params: params, timeoutSeconds: 30)
            let output = (res["output"] as? String)
                ?? (res["message"] as? String)
                ?? (res["notice"] as? String)
                ?? "指令已执行"
            messages.append(ChatMessage(role: .assistant, text: output))
            requestScrollToBottom()
            scheduleRefreshSessions()
        } catch {
            messages.append(ChatMessage(role: .assistant, text: "", errorMessage: error.localizedDescription))
        }
    }

    func stopStreaming() async {
        if isDemoMode {
            isStreaming = false
            statusLine = nil
            if let idx = currentStreamingMessageIndex() {
                messages[idx].isStreaming = false
            }
            return
        }
        guard let runtimeId = activeRuntimeSessionId, ws.isConnected else {
            isStreaming = false
            return
        }
        do {
            var params: [String: Any] = [
                "session_id": runtimeId,
                "execution_generation": activeExecutionGeneration
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "session.interrupt", params: params, timeoutSeconds: 10)
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            statusLine = "正在中断..."
        } catch {
            showToast("中断失败: \(error.localizedDescription)")
        }
    }

    private func ensureLiveSession() async -> String? {
        if let existing = activeRuntimeSessionId {
            return existing
        }
        // If user is inside an existing stored session, resume it instead of creating a new one!
        if let storedId = selectedSessionId {
            return await attachRuntimeSession(storedId: storedId, showError: true)
        }
        // Create a brand new canonical session (source MUST be one of cli/tui/gui/acp/tool/oneshot)
        do {
            var params: [String: Any] = [
                "request_id": UUID().uuidString.lowercased(),
                "source": "gui"
            ]
            if !selectedWorkspaceCwd.isEmpty {
                params["cwd"] = selectedWorkspaceCwd
                params["cwd_explicit"] = true
            }
            if !currentModel.isEmpty {
                params["model"] = currentModel
            }
            if !currentProvider.isEmpty {
                params["provider"] = currentProvider
            }
            if currentModelSupportsReasoning {
                params["reasoning"] = reasoningEffort.rawValue
            }
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "session.create", params: params, timeoutSeconds: 30)
            guard let runtimeId = res["session_id"] as? String else { return nil }
            let storedId = (res["stored_session_id"] as? String) ?? runtimeId
            activeRuntimeSessionId = runtimeId
            selectedSessionId = storedId
            if let rev = res["revision"] as? Int {
                activeSessionRevision = rev
            }
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let info = res["info"] as? [String: Any] {
                applySessionLiveInfo(info)
            }
            return runtimeId
        } catch {
            showToast("创建会话失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Image Upload (Immediate Thumbnail Preview)

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        let item = StagedImageAttachment(image: image, isUploading: true)
        stagedImages.append(item)

        if isDemoMode {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let idx = stagedImages.firstIndex(where: { $0.id == item.id }) {
                stagedImages[idx].isUploading = false
                stagedImages[idx].serverPath = "/tmp/demo_\(item.id.uuidString.prefix(6)).jpg"
            }
            return
        }

        let quality: CGFloat = compress ? 0.72 : 0.94
        guard let data = image.jpegData(compressionQuality: quality) else {
            stagedImages.removeAll(where: { $0.id == item.id })
            showToast("图片编码失败")
            return
        }
        do {
            let filename = "ios_\(Int(Date().timeIntervalSince1970)).jpg"
            let path = try await http.uploadChatImage(data: data, filename: filename, mimeType: "image/jpeg")
            if let idx = stagedImages.firstIndex(where: { $0.id == item.id }) {
                stagedImages[idx].serverPath = path
                stagedImages[idx].isUploading = false
            }
        } catch {
            stagedImages.removeAll(where: { $0.id == item.id })
            showToast("图片上传失败: \(error.localizedDescription)")
        }
    }

    func removeStagedImage(_ item: StagedImageAttachment) {
        stagedImages.removeAll(where: { $0.id == item.id })
    }

    // MARK: - Models, Visibility & Reasoning Effort

    func refreshModels(refresh: Bool = false) async {
        guard !isDemoMode else { return }
        isLoadingModels = true
        defer { isLoadingModels = false }
        async let optionsTask = http.fetchModelOptions(refresh: refresh)
        async let prefsTask = http.fetchUIPreferences()

        if let prefs = try? await prefsTask {
            visibleModelKeys = prefs.visibleModelKeys
            modelEffortPresets = prefs.modelEffortPresets
        }
        do {
            let res = try await optionsTask
            modelProviders = res.providers.filter { !$0.models.isEmpty }
            if currentModel.isEmpty, let m = res.model, !m.isEmpty {
                currentModel = m
                if let p = res.provider, !p.isEmpty {
                    currentProvider = p
                }
            } else if currentProvider.isEmpty && !currentModel.isEmpty {
                if let match = modelProviders.first(where: { $0.models.contains(currentModel) }) {
                    currentProvider = match.slug
                }
            }
            clampReasoningEffortToCurrentModel()
        } catch {
            // Non-fatal
        }
    }

    func selectModel(provider: String, model: String) async {
        currentProvider = provider
        currentModel = model
        usage.model = model
        usage.provider = provider

        // Load saved effort preset for this exact provider::model if present
        if let presetRaw = modelEffortPresets["\(provider)::\(model)"],
           let preset = ReasoningEffortLevel.parse(presetRaw) {
            reasoningEffort = preset
        }
        clampReasoningEffortToCurrentModel()

        if isDemoMode {
            showToast("已切换: \(Self.shortModelName(model))")
            return
        }

        if let runtimeId = activeRuntimeSessionId, ws.isConnected {
            // Canonical gateway requires session.mutate (operation=model); config.set model raises use_session_mutation_model
            var payload: [String: Any] = ["model": model]
            if !provider.isEmpty { payload["provider"] = provider }
            if currentModelSupportsReasoning { payload["reasoning"] = reasoningEffort.rawValue }
            do {
                try await mutateLiveSession(runtimeId: runtimeId, operation: "model", payload: payload)
                showToast("已切换为 \(currentModelShortName)")
            } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
                // Fallback for older standalone serve backends
                var value = model
                if !provider.isEmpty { value += " --provider \(provider)" }
                if currentModelSupportsReasoning { value += " --reasoning \(reasoningEffort.rawValue)" }
                var params: [String: Any] = [
                    "key": "model",
                    "value": value,
                    "session_id": runtimeId,
                    "confirm_expensive_model": true
                ]
                if let profile = activeServer?.profileName, !profile.isEmpty {
                    params["profile"] = profile
                }
                do {
                    _ = try await ws.request(method: "config.set", params: params, timeoutSeconds: 20)
                    showToast("已切换为 \(currentModelShortName)")
                } catch {
                    showToast("切换模型失败: \(error.localizedDescription)")
                }
            } catch {
                showToast("切换模型失败: \(error.localizedDescription)")
            }
        } else {
            do {
                try await http.setDefaultModel(provider: provider, model: model)
                showToast("默认模型已设为 \(currentModelShortName)")
            } catch {
                showToast("保存模型失败: \(error.localizedDescription)")
            }
        }
    }

    private func mutateLiveSession(runtimeId: String, operation: String, payload: [String: Any]) async throws {
        var attempt = 0
        var rev = activeSessionRevision
        var gen = activeExecutionGeneration
        while true {
            var params: [String: Any] = [
                "session_id": runtimeId,
                "request_id": UUID().uuidString.lowercased(),
                "expected_revision": rev,
                "expected_generation": gen,
                "operation": operation,
                "payload": payload
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            do {
                let res = try await ws.request(method: "session.mutate", params: params, timeoutSeconds: 20)
                if let newRev = res["revision"] as? Int { activeSessionRevision = newRev }
                else { activeSessionRevision = rev + 1 }
                if let newGen = res["execution_generation"] as? Int { activeExecutionGeneration = newGen }
                return
            } catch let wsErr as HermesWSError where attempt == 0 {
                let reason = wsErr.rpcMeta?.reason ?? ""
                if (reason == "revision_conflict" || reason == "stale_generation"),
                   let freshRev = wsErr.rpcMeta?.revision {
                    attempt += 1
                    rev = freshRev
                    if let freshGen = wsErr.rpcMeta?.executionGeneration { gen = freshGen }
                    activeSessionRevision = rev
                    activeExecutionGeneration = gen
                    continue
                }
                throw wsErr
            }
        }
    }

    func setReasoningEffort(_ level: ReasoningEffortLevel) async {
        guard level != reasoningEffort else { return }
        reasoningEffort = level
        if isDemoMode { return }
        // Canonical config.set key=reasoning requires a live session_id; on empty home, keep locally for session.create
        guard ws.isConnected, let runtimeId = activeRuntimeSessionId else { return }
        var params: [String: Any] = [
            "key": "reasoning",
            "value": level.rawValue,
            "session_id": runtimeId
        ]
        if let profile = activeServer?.profileName, !profile.isEmpty {
            params["profile"] = profile
        }
        do {
            _ = try await ws.request(method: "config.set", params: params, timeoutSeconds: 10)
        } catch {
            showToast("设置推理等级失败: \(error.localizedDescription)")
        }
    }

    private func clampReasoningEffortToCurrentModel() {
        let supported = supportedEffortsForCurrentModel
        guard !supported.contains(reasoningEffort) else { return }
        if let med = supported.first(where: { $0 == .medium }) {
            reasoningEffort = med
        } else if let first = supported.first {
            reasoningEffort = first
        }
    }

    func applyApprovalMode(_ mode: ApprovalModeOption) async {
        approvalMode = mode
        activeOverlay = .none
        if isDemoMode {
            showToast("审批模式: \(mode.title)")
            return
        }
        guard ws.isConnected else {
            showToast("请先连接服务器")
            return
        }
        do {
            var params: [String: Any] = [
                "key": "approvals.mode",
                "value": mode.rawValue
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            _ = try await ws.request(method: "config.set", params: params, timeoutSeconds: 10)
            showToast("已切换为 \(mode.title)")
        } catch {
            showToast("设置审批模式失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Approvals & Clarify Responses (Canonical + Legacy)

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        pendingApprovals.removeAll(where: { $0.id == request.id })
        if isDemoMode {
            showToast("审批已提交: \(choice)")
            return
        }
        if let promptId = request.promptId {
            var params: [String: Any] = [
                "session_id": request.sessionId,
                "execution_generation": request.executionGeneration ?? activeExecutionGeneration,
                "prompt_id": promptId,
                "choice": choice
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            _ = try? await ws.request(method: "approval.respond", params: params, timeoutSeconds: 15)
        } else if let rpcId = request.rpcId {
            await ws.respondToServerRequest(rpcId: rpcId, result: ["choice": choice])
        }
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        pendingClarifies.removeAll(where: { $0.id == request.id })
        if isDemoMode {
            showToast("已提交回答")
            return
        }
        if let promptId = request.promptId {
            let singleAnswer = answers.values.first ?? ""
            var params: [String: Any] = [
                "session_id": request.sessionId,
                "execution_generation": request.executionGeneration ?? activeExecutionGeneration,
                "prompt_id": promptId,
                "answer": singleAnswer
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            _ = try? await ws.request(method: "clarify.respond", params: params, timeoutSeconds: 15)
        } else if let rpcId = request.rpcId {
            await ws.respondToServerRequest(rpcId: rpcId, result: [
                "answers": answers,
                "outcome": "submitted"
            ])
        }
    }

    // MARK: - Cron

    func refreshCronJobs() async {
        if isDemoMode { return }
        isLoadingCron = true
        defer { isLoadingCron = false }
        do {
            cronJobs = try await http.fetchCronJobs()
        } catch {
            showToast("加载定时任务失败: \(error.localizedDescription)")
        }
    }

    func toggleCronJob(_ job: CronJobItem) async {
        let nextPaused = !job.paused
        if isDemoMode {
            if let idx = cronJobs.firstIndex(where: { $0.id == job.id }) {
                cronJobs[idx].paused = nextPaused
                cronJobs[idx].enabled = !nextPaused
                cronJobs[idx].state = nextPaused ? "paused" : "scheduled"
            }
            return
        }
        do {
            try await http.setCronPaused(jobId: job.id, paused: nextPaused)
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
            try await http.triggerCronJob(jobId: job.id)
            showToast("已触发立即执行: \(job.name)")
        } catch {
            showToast("触发失败: \(error.localizedDescription)")
        }
    }

    // MARK: - WebSocket Event Dispatch

    private func setupWebSocketCallbacks() {
        ws.onLatencyMeasured = { [weak self] ms in
            Task { @MainActor in
                self?.telemetry.recordSuccess(ms)
            }
        }
        ws.onPingSample = { [weak self] ok, rttMs, isAppLayer in
            Task { @MainActor in
                guard let self = self else { return }
                if isAppLayer {
                    if ok, let ms = rttMs { self.telemetry.lastRpcPingMs = ms }
                    return
                }
                NetworkMetricsStore.shared.record(ok: ok, rttMs: rttMs, channel: self.telemetry.channel)
            }
        }
        ws.onDisconnect = { [weak self] _, reason in
            Task { @MainActor in
                guard let self = self else { return }
                self.activeRuntimeSessionId = nil
                self.telemetry.latencyMs = nil
                self.telemetry.lastDisconnectReason = reason
                if self.shouldAutoReconnect && !self.isInBackground {
                    self.scheduleReconnect()
                } else {
                    self.connectionState = .disconnected
                }
            }
        }
        ws.onEvent = { [weak self] type, sessionId, execGen, payload in
            Task { @MainActor in
                self?.handleWSEvent(type: type, sessionId: sessionId, executionGeneration: execGen, payload: payload)
            }
        }
        ws.onServerRequest = { [weak self] rpcId, method, params in
            Task { @MainActor in
                await self?.handleWSServerRequest(rpcId: rpcId, method: method, params: params)
            }
        }
    }

    private func isEventForCurrentSession(_ sessionId: String?) -> Bool {
        guard let sid = sessionId, !sid.isEmpty else { return true }
        return sid == activeRuntimeSessionId || sid == selectedSessionId
    }

    private func handleWSEvent(type: String, sessionId: String?, executionGeneration: Int?, payload: [String: Any]) {
        if let gen = executionGeneration, isEventForCurrentSession(sessionId) {
            activeExecutionGeneration = gen
        }

        if type == "sessions.changed" {
            scheduleRefreshSessions()
            return
        }
        if type == "gateway.ready" {
            reconnectAttempt = 0
            lastConnectedAt = Date()
            connectionState = .connected(version: serverVersion)
            // Advertise capabilities & call runtime.describe so canonical explicit-attachments contract is negotiated
            Task {
                _ = try? await ws.request(method: "client.capabilities", params: [
                    "server_requests": true,
                    "client": [
                        "name": "hermesgo",
                        "version": "0.1.4",
                        "kind": "mobile"
                    ]
                ], timeoutSeconds: 8)
                _ = try? await ws.request(method: "runtime.describe", params: [:], timeoutSeconds: 8)
            }
            return
        }

        // Track running / unread badges across ALL sessions before filtering to the active view
        if let sid = sessionId, !sid.isEmpty {
            let isCurrent = (sid == activeRuntimeSessionId || sid == selectedSessionId)
            if type == "message.start" {
                runningSessionIds.insert(sid)
                if isCurrent, let sel = selectedSessionId { runningSessionIds.insert(sel) }
                turnStartTimes[sid] = Date()
            } else if type == "message.complete" || type == "error" {
                runningSessionIds.remove(sid)
                if isCurrent, let sel = selectedSessionId { runningSessionIds.remove(sel) }
                if !isCurrent {
                    turnStartTimes.removeValue(forKey: sid)
                    if type == "message.complete" {
                        unreadSessionIds.insert(sid)
                        locallyReadSessionAt.removeValue(forKey: sid)
                    }
                }
            }
        }

        guard isEventForCurrentSession(sessionId) else { return }

        switch type {
        case "message.start":
            isStreaming = true
            let startNow = activeTurnStartedAt ?? Date()
            activeTurnStartedAt = startNow
            for i in messages.indices where messages[i].role == .user && (messages[i].sendStatus == .queued || messages[i].sendStatus == .sending) {
                messages[i].sendStatus = nil
                messages[i].sendStatusDetail = nil
            }
            let idx = ensureStreamingAssistantMessage()
            if messages[idx].startedAt == nil {
                messages[idx].startedAt = startNow
            }
            statusLine = nil

        case "message.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                let idx = ensureStreamingAssistantMessage()
                messages[idx].text += text
                statusLine = nil
            }

        case "message.interim":
            if let text = payload["text"] as? String, !text.isEmpty {
                let already = (payload["already_streamed"] as? Bool) ?? false
                let idx = ensureStreamingAssistantMessage()
                if !already {
                    if !messages[idx].text.isEmpty { messages[idx].text += "\n\n" }
                    messages[idx].text += text
                }
            }

        case "reasoning.delta", "thinking.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                let idx = ensureStreamingAssistantMessage()
                messages[idx].reasoning += text
            }

        case "reasoning.available":
            if let text = payload["text"] as? String, !text.isEmpty {
                let idx = ensureStreamingAssistantMessage()
                if messages[idx].reasoning.isEmpty {
                    messages[idx].reasoning = text
                }
            }

        case "tool.start":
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
            let idx = ensureStreamingAssistantMessage()
            if !messages[idx].toolCalls.contains(where: { $0.id == toolId }) {
                messages[idx].toolCalls.append(ToolCallItem(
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
               let mIdx = currentStreamingMessageIndex(),
               let tIdx = messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
                messages[mIdx].toolCalls[tIdx].progressPercent = payload["percent"] as? Int
                messages[mIdx].toolCalls[tIdx].progressMessage = payload["message"] as? String
            }

        case "tool.complete":
            let toolId = (payload["tool_id"] as? String) ?? ""
            if let mIdx = currentStreamingMessageIndex(),
               let tIdx = messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
                messages[mIdx].toolCalls[tIdx].status = .completed
                messages[mIdx].toolCalls[tIdx].durationSeconds = payload["duration_s"] as? Double
                messages[mIdx].toolCalls[tIdx].summary = payload["summary"] as? String
                messages[mIdx].toolCalls[tIdx].resultText = payload["result_text"] as? String
                messages[mIdx].toolCalls[tIdx].inlineDiff = payload["inline_diff"] as? String
            }

        case "message.complete":
            isStreaming = false
            statusLine = nil
            if let sel = selectedSessionId { runningSessionIds.remove(sel) }
            if let rt = activeRuntimeSessionId { runningSessionIds.remove(rt) }
            let idx = ensureStreamingAssistantMessage()
            messages[idx].isStreaming = false
            let reused = (payload["response_reused"] as? Bool) ?? false
            if !reused, let finalText = payload["text"] as? String, !finalText.isEmpty {
                if messages[idx].text.isEmpty || (payload["response_transformed"] as? Bool) == true {
                    messages[idx].text = finalText
                }
            }
            if let reasoning = payload["reasoning"] as? String, !reasoning.isEmpty, messages[idx].reasoning.isEmpty {
                messages[idx].reasoning = reasoning
            }
            if let err = payload["error"] as? String, !err.isEmpty {
                messages[idx].errorMessage = err
            }
            let usageDict = payload["usage"] as? [String: Any]
            if let usageDict = usageDict {
                applyUsage(usageDict)
                if let total = usage.totalTokens, total > 0 {
                    messages[idx].tokenCount = total
                }
            }
            let startedAt = sessionId.flatMap { turnStartTimes.removeValue(forKey: $0) } ?? activeTurnStartedAt
            activeTurnStartedAt = nil
            if let explicit = (payload["duration_s"] as? Double) ?? (usageDict?["duration_s"] as? Double), explicit >= 0 {
                messages[idx].durationSeconds = explicit
            } else if let s = startedAt {
                messages[idx].durationSeconds = max(0, Date().timeIntervalSince(s))
            }
            for i in messages[idx].toolCalls.indices where messages[idx].toolCalls[i].status == .running {
                messages[idx].toolCalls[i].status = .completed
            }
            lastStreamMessageId = nil
            updateTurnCount()
            requestScrollToBottom(animated: true)
            if let sid = selectedSessionId {
                cacheMessages(messages, for: sid)
            }
            scheduleRefreshSessions()

        case "session.usage":
            if let usageDict = payload["usage"] as? [String: Any] {
                applyUsage(usageDict)
            } else {
                applyUsage(payload)
            }

        case "session.info":
            applySessionLiveInfo(payload)

        case "session.updated":
            if let rev = payload["revision"] as? Int { activeSessionRevision = rev }
            if let gen = payload["execution_generation"] as? Int { activeExecutionGeneration = gen }

        case "approval.request":
            ingestCanonicalPendingPrompt(payload.merging(["kind": "approval"]) { cur, _ in cur }, sessionId: sessionId ?? activeRuntimeSessionId ?? "")

        case "clarify.request":
            ingestCanonicalPendingPrompt(payload.merging(["kind": "clarify"]) { cur, _ in cur }, sessionId: sessionId ?? activeRuntimeSessionId ?? "")

        case "approval.cancelled", "request.cancel":
            if let pid = (payload["prompt_id"] as? String) ?? (payload["request_id"] as? String) {
                pendingApprovals.removeAll(where: { $0.promptId == pid || $0.id == pid })
                pendingClarifies.removeAll(where: { $0.promptId == pid || $0.id == pid })
            }

        case "status.update":
            if let text = payload["text"] as? String, !text.isEmpty {
                statusLine = text
            }

        case "error":
            isStreaming = false
            statusLine = nil
            activeTurnStartedAt = nil
            if let sid = sessionId { turnStartTimes.removeValue(forKey: sid) }
            if let sel = selectedSessionId { runningSessionIds.remove(sel) }
            if let rt = activeRuntimeSessionId { runningSessionIds.remove(rt) }
            let msg = (payload["message"] as? String) ?? (payload["error"] as? String) ?? "发生未知错误"
            appendErrorToCurrentAssistant(msg)

        case "notice":
            if let msg = payload["message"] as? String, !msg.isEmpty {
                showToast(msg)
            }

        default:
            break
        }
    }

    private func ingestCanonicalPendingPrompt(_ p: [String: Any], sessionId: String) {
        let kind = (p["kind"] as? String) ?? "approval"
        let promptId = (p["prompt_id"] as? String) ?? (p["request_id"] as? String) ?? UUID().uuidString
        let gen = (p["execution_generation"] as? Int) ?? activeExecutionGeneration
        if kind == "clarify" {
            let question = (p["question"] as? String) ?? ""
            guard !question.isEmpty else { return }
            let item = ClarifyQuestionItem(
                qid: promptId,
                question: question,
                choices: (p["choices"] as? [String]) ?? [],
                multiSelect: (p["multi_select"] as? Bool) ?? false
            )
            let req = PendingClarifyRequest(
                id: promptId,
                rpcId: nil,
                promptId: promptId,
                executionGeneration: gen,
                sessionId: sessionId,
                questions: [item]
            )
            if !pendingClarifies.contains(where: { $0.id == req.id }) {
                pendingClarifies.append(req)
            }
        } else {
            let req = PendingApprovalRequest(
                id: promptId,
                rpcId: nil,
                promptId: promptId,
                executionGeneration: gen,
                sessionId: sessionId,
                kind: "command",
                command: (p["command"] as? String) ?? "",
                description: (p["description"] as? String) ?? "请求执行操作",
                path: p["path"] as? String,
                host: p["host"] as? String,
                risk: p["risk"] as? String,
                choices: (p["choices"] as? [String]) ?? ["once", "session", "deny"]
            )
            if !pendingApprovals.contains(where: { $0.id == req.id }) {
                pendingApprovals.append(req)
            }
        }
    }

    private func handleWSServerRequest(rpcId: AnyCodableValue, method: String, params: [String: Any]) async {
        let sessionId = (params["session_id"] as? String) ?? activeRuntimeSessionId ?? ""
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
            if !pendingApprovals.contains(where: { $0.id == req.id }) {
                pendingApprovals.append(req)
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
                pendingClarifies.append(req)
            }

        default:
            await ws.respondErrorToServerRequest(rpcId: rpcId, code: -32601, message: "Method not supported by HermesGo")
        }
    }

    private func currentStreamingMessageIndex() -> Int? {
        if let id = lastStreamMessageId, let idx = messages.lastIndex(where: { $0.id == id }) {
            return idx
        }
        if let idx = messages.indices.last, messages[idx].role == .assistant, messages[idx].isStreaming {
            return idx
        }
        return nil
    }

    @discardableResult
    private func ensureStreamingAssistantMessage() -> Int {
        if let idx = currentStreamingMessageIndex() {
            return idx
        }
        let msg = ChatMessage(role: .assistant, text: "", isStreaming: true, startedAt: activeTurnStartedAt ?? Date())
        lastStreamMessageId = msg.id
        messages.append(msg)
        return messages.count - 1
    }

    private func appendErrorToCurrentAssistant(_ errorText: String) {
        if let idx = currentStreamingMessageIndex() {
            messages[idx].isStreaming = false
            messages[idx].errorMessage = errorText
        } else {
            messages.append(ChatMessage(role: .assistant, text: "", errorMessage: errorText))
        }
        lastStreamMessageId = nil
    }

    private func applyUsage(_ dict: [String: Any]) {
        if let m = dict["model"] as? String, !m.isEmpty { usage.model = m }
        if let calls = dict["calls"] as? Int ?? dict["api_calls"] as? Int, calls > 0 { usage.calls = calls }
        if let inp = dict["input"] as? Int ?? dict["input_tokens"] as? Int { usage.inputTokens = inp }
        if let out = dict["output"] as? Int ?? dict["output_tokens"] as? Int { usage.outputTokens = out }
        if let total = dict["total"] as? Int ?? dict["total_tokens"] as? Int, total > 0 { usage.totalTokens = total }
        if let pct = dict["context_percent"] as? Int { usage.contextPercent = pct }
        if let cache = dict["cache_hit_pct"] as? Int { usage.cacheHitPct = cache }
        if let tps = dict["avg_tps"] as? Double, tps > 0 { usage.avgTPS = tps }
    }

    private func applySessionLiveInfo(_ info: [String: Any]) {
        if let m = info["model"] as? String, !m.isEmpty { currentModel = m }
        if let p = info["provider"] as? String, !p.isEmpty { currentProvider = p }
        if let cwd = info["cwd"] as? String, !cwd.isEmpty { selectedWorkspaceCwd = cwd }
        if let running = info["running"] as? Bool {
            isStreaming = running
            if running {
                if let sel = selectedSessionId { runningSessionIds.insert(sel) }
                if let rt = activeRuntimeSessionId { runningSessionIds.insert(rt) }
            } else {
                if let sel = selectedSessionId { runningSessionIds.remove(sel) }
                if let rt = activeRuntimeSessionId { runningSessionIds.remove(rt) }
            }
        }
        if let rev = info["revision"] as? Int { activeSessionRevision = rev }
        if let gen = info["execution_generation"] as? Int { activeExecutionGeneration = gen }
        if let modeStr = info["approval_mode"] as? String, let mode = ApprovalModeOption(rawValue: modeStr.lowercased()) {
            approvalMode = mode
        }
        if let effRaw = info["reasoning_effort"] as? String, let eff = ReasoningEffortLevel.parse(effRaw) {
            reasoningEffort = eff
        }
        if let u = info["usage"] as? [String: Any] {
            applyUsage(u)
        }
    }

    private func updateTurnCount() {
        usage.turns = messages.filter { $0.role == .user }.count
    }

    // MARK: - Demo Mode (For Automated Cloud UI Screenshot Verification)

    private func seedDemoData() {
        let now = Date().timeIntervalSince1970
        let demoServer = ServerProfile(
            name: "HomeNAS",
            baseURLString: "http://192.168.1.10:9120",
            authMode: .password,
            username: "admin"
        )
        servers = [demoServer]
        activeServerId = demoServer.id
        connectionState = .connected(version: "1.0.6")
        serverVersion = "1.0.6"
        serverCommit = "bfc3c81"
        telemetry.latencyMs = 3
        telemetry.channel = .wifi
        telemetry.isVPNActive = true
        telemetry.reconnectCount = 0
        telemetry.lastRpcPingMs = 4
        telemetry.recentSamples = [2, 3, 3, 4, 2, 3, 5, 3, 2, 3]
        telemetry.lastDiagnostic = LiveDiagnosticResult(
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
        AppLogger.shared.seedDemoLines()
        NetworkMetricsStore.shared.seedDemoSamples()
        if ProcessInfo.processInfo.arguments.contains("--uitest-light") {
            colorSchemePreference = .light
        } else {
            colorSchemePreference = .dark
        }
        currentProvider = "provider-a"
        currentModel = "gpt-6.2-sol"
        reasoningEffort = .high
        currentUserDisplay = "admin"
        defaultWorkspaceCwd = "/home/user"
        selectedWorkspaceCwd = "/srv/workspace/ops"

        workspaces = [
            WorkspaceOption(path: "/home/user", name: "user (默认)", isDefault: true),
            WorkspaceOption(path: "/srv/workspace/ops", name: "ops", isDefault: false),
            WorkspaceOption(path: "/srv/workspace/HermesGo", name: "HermesGo", isDefault: false)
        ]

        let fullCap = ModelCapabilities(fast: false, reasoning: true, canDisableReasoning: true, reasoningEfforts: ["none", "low", "medium", "high", "max"], contextWindow: 200000)
        modelProviders = [
            ModelProviderGroup(
                slug: "nous",
                name: "Nous Portal",
                models: ["anthropic/claude-sonnet-5.5", "anthropic/claude-opus-5.5"],
                isCurrent: false,
                isUserDefined: false,
                source: "hermes",
                authenticated: true,
                freeTier: true,
                featuredModels: nil,
                capabilities: nil
            ),
            ModelProviderGroup(
                slug: "provider-a",
                name: "Primary Relay",
                models: ["gpt-6.2-sol", "DeepSeek-V4.1-Flash"],
                isCurrent: true,
                isUserDefined: true,
                source: "user-config",
                authenticated: true,
                freeTier: false,
                featuredModels: nil,
                capabilities: ["gpt-6.2-sol": fullCap, "DeepSeek-V4.1-Flash": fullCap]
            ),
            ModelProviderGroup(
                slug: "provider-b",
                name: "Backup Relay",
                models: ["gpt-6.2-sol", "gemini-4-carbon"],
                isCurrent: false,
                isUserDefined: true,
                source: "user-config",
                authenticated: true,
                freeTier: false,
                featuredModels: nil,
                capabilities: ["gpt-6.2-sol": fullCap, "gemini-4-carbon": fullCap]
            )
        ]
        // Hide Nous Portal by sentinel, keep duplicate gpt-6.2-sol on both providers to verify single checkmark!
        visibleModelKeys = ["nous::", "provider-a::gpt-6.2-sol", "provider-a::DeepSeek-V4.1-Flash", "provider-b::gpt-6.2-sol", "provider-b::gemini-4-carbon"]
        showAllModels = false

        // 7 sessions in ops to test 5-item cap + expand button
        sessions = [
            SessionSummary(id: "demo-1", title: "让路由器的 wg 放行 UDP", preview: "已完成核查", model: "gpt-6.2-sol", startedAt: now - 3600, lastActive: now - 120, messageCount: 6, toolCallCount: 11, inputTokens: 120000, outputTokens: 25000, isActive: false, cwd: "/srv/workspace/ops", pinned: true, unread: false, archived: false),
            SessionSummary(id: "demo-2", title: "巡检 | 每日 NAS 内存与磁盘水位", preview: "正在检查...", model: "DeepSeek-V4.1-Flash", startedAt: now - 7200, lastActive: now - 60, messageCount: 4, toolCallCount: 2, isActive: true, cwd: "/srv/workspace/ops", unread: false, running: true),
            SessionSummary(id: "demo-3", title: "配置 Nginx 反代与 WireGuard 路由", preview: "已更新", startedAt: now - 18000, lastActive: now - 18000, messageCount: 8, cwd: "/srv/workspace/ops", unread: true),
            SessionSummary(id: "demo-4", title: "检查 Docker 备份脚本执行结果", preview: "正常", startedAt: now - 36000, lastActive: now - 36000, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-5", title: "优化 SSD 缓存与定时清理任务", preview: "完成", startedAt: now - 54000, lastActive: now - 54000, messageCount: 5, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-6", title: "第六条会话（默认折叠）", preview: "折叠测试", startedAt: now - 86400, lastActive: now - 86400, messageCount: 3, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-7", title: "第七条会话（默认折叠）", preview: "折叠测试", startedAt: now - 172800, lastActive: now - 172800, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-8", title: "功能 | HermesGo iOS 15.4 适配", preview: "v0.1.1", startedAt: now - 40000, lastActive: now - 40000, messageCount: 10, cwd: "/srv/workspace/HermesGo")
        ]
        expandedWorkspaces = ["ops"]
        pinnedSessionIds = ["demo-1"]
        runningSessionIds = ["demo-2"]
        unreadSessionIds = ["demo-3"]

        cronJobs = [
            CronJobItem(
                id: "cron-1",
                name: "每日账单与流量日报",
                schedule: "0 9 * * *",
                prompt: "",
                script: "daily_report.py",
                enabled: true,
                paused: false,
                state: "scheduled",
                nextRunText: "12-18 09:00",
                lastRunText: "12-17 09:00",
                lastStatus: "success",
                repeatInfo: "3/65 次"
            ),
            CronJobItem(
                id: "cron-2",
                name: "磁盘健康 SMART 摘要",
                schedule: "0 9 * * 0",
                prompt: "汇总主存储阵列的 SMART 状态",
                script: nil,
                enabled: false,
                paused: true,
                state: "paused",
                nextRunText: nil,
                lastRunText: "12-13 09:00",
                lastStatus: "success",
                repeatInfo: nil
            )
        ]

        if ProcessInfo.processInfo.arguments.contains("--uitest-chat") {
            selectedSessionId = "demo-1"
            loadDemoMessages(for: "demo-1")
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-streaming") {
            let started = Date().addingTimeInterval(-65)
            isStreaming = true
            activeTurnStartedAt = started
            messages.append(contentsOf: [
                ChatMessage(
                    id: "m-3",
                    role: .user,
                    text: "顺便帮我检查一下 WireGuard 隧道握手时间。",
                    timestamp: started
                ),
                ChatMessage(
                    id: "m-4",
                    role: .assistant,
                    text: "",
                    reasoning: "正在读取 wg0 接口最新握手时间与流量计数。",
                    toolCalls: [
                        ToolCallItem(id: "tc-live-1", name: "execute_code", argsSummary: "wg show wg0 latest-handshakes", rawArgs: "{}", status: .running)
                    ],
                    timestamp: started,
                    isStreaming: true,
                    startedAt: started
                ),
                ChatMessage(
                    id: "m-5",
                    role: .user,
                    text: "查完之后帮我把结果发一份摘要。",
                    timestamp: Date(),
                    sendStatus: .queued
                )
            ])
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-staged-image") {
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 180))
            let img = renderer.image { ctx in
                UIColor(red: 0.10, green: 0.12, blue: 0.18, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 180, height: 180))
                UIColor(red: 0.36, green: 0.55, blue: 0.95, alpha: 1).setFill()
                UIBezierPath(roundedRect: CGRect(x: 45, y: 45, width: 90, height: 90), cornerRadius: 20).fill()
            }
            stagedImages = [StagedImageAttachment(image: img, serverPath: "/tmp/demo.jpg", isUploading: false)]
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-long-draft") {
            composerText = "这是一段用于验证 iOS 15 输入框自动换行与高度自适应的较长中文测试文本，请确认文字会在右边界正常折行而不会横向溢出。"
        }
    }

    private func loadDemoMessages(for id: String) {
        let baseDate = Date().addingTimeInterval(-300)
        if id == "demo-2" {
            messages = [
                ChatMessage(id: "d2-1", role: .user, text: "检查一下今日 NAS 内存和磁盘水位。", timestamp: baseDate),
                ChatMessage(id: "d2-2", role: .assistant, text: "正在巡检存储池与容器内存占用，稍后汇总详细报告。", timestamp: baseDate.addingTimeInterval(5))
            ]
            usage = SessionUsage(model: currentModel, provider: currentProvider, turns: 1, calls: 2, totalTokens: 4200)
            return
        }
        usage = SessionUsage(
            model: currentModel,
            provider: currentProvider,
            turns: 2,
            calls: 14,
            inputTokens: 110_000,
            outputTokens: 35_000,
            totalTokens: 145_000,
            contextPercent: 18,
            cacheHitPct: 72,
            avgTPS: 128
        )

        var tools: [ToolCallItem] = []
        let samples: [(String, String)] = [
            ("execute_code", "from hermes_tools import check_wg_status"),
            ("vision_analyze", "请完整读出这张路由器配置截图中的端口规则"),
            ("vision_analyze", "请完整转录第二张防火墙规则列表"),
            ("read_file", "/srv/workspace/ops/README.md"),
            ("search_files", "wg0 udp 51820 firewall"),
            ("execute_code", "ssh router 'uci show firewall | grep wg'"),
            ("web_fetch", "https://example.com/docs/wireguard-udp"),
            ("edit_file", "/srv/workspace/ops/router.md"),
            ("execute_code", "ping -c 3 192.168.1.10"),
            ("read_file", "/etc/wireguard/wg0.conf"),
            ("tool_search", "queries=(network diagnostics)")
        ]
        for (i, pair) in samples.enumerated() {
            tools.append(ToolCallItem(
                id: "tc-\(i)",
                name: pair.0,
                argsSummary: pair.1,
                rawArgs: "{\"input\": \"\(pair.1)\"}",
                status: .completed,
                durationSeconds: 0.35 + Double(i) * 0.1,
                summary: "执行完成",
                resultText: "OK: step \(i + 1) succeeded with clean output.",
                inlineDiff: nil,
                progressPercent: nil,
                progressMessage: nil
            ))
        }

        messages = [
            ChatMessage(
                id: "m-1",
                role: .user,
                text: "让路由器的 wg 放行 UDP，并整理成对比表。",
                timestamp: baseDate
            ),
            ChatMessage(
                id: "m-2",
                role: .assistant,
                text: """
                你抓得很准——如果任何一环指向你的桌面主机（`192.168.1.20`），主机一关机当然跑不了！

                是我上一条把**两种独立的玩法**挨着写，外加 `--host` 参数和**「NAS 本机」**的叫法容易让人看串。把这两个概念拆开一下就彻底清楚了：

                ## 1. 误会点一：`--host 192.168.1.10` 不是「指向台式机」，而是「绑定 NAS 自己的网卡」

                - **OpenClaw**：和 Hermes 同赛道（7×24 IM 个人助理），但 Hermes 原生内置了 `hermes import-agent openclaw`，且在工程完成度上更新、更省心，**新装直接选 Hermes 即可**。
                - **过程折叠**：11 步排查已统一收拢到上方固定高度滚动容器中，默认折叠不刷屏。

                ## 2. 规则对比

                | 区域 | 协议 | 状态 |
                | --- | --- | --- |
                | WAN → wg0 | UDP | 已放行 |
                | wg0 → LAN | ALL | 已放行 |
                | LAN → WAN | ALL | 默认允许 |
                """,
                reasoning: "先检查路由器防火墙配置与 WireGuard 接口状态，确认 UDP 入站规则是否生效，再汇总结果。",
                toolCalls: tools,
                timestamp: baseDate.addingTimeInterval(84),
                tokenCount: 145_000,
                durationSeconds: 84
            )
        ]
    }

    private func simulateDemoReply(for text: String, images: [ChatImageItem] = []) {
        if selectedSessionId == nil { selectedSessionId = "demo-1" }
        messages.append(ChatMessage(role: .user, text: text, images: images))
        messages.append(ChatMessage(
            role: .assistant,
            text: "收到：「\(text.isEmpty ? "图片" : text)」（演示模式）。",
            tokenCount: 820
        ))
        updateTurnCount()
    }
}

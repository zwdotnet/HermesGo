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
    }

    // MARK: - Services
    let http = HermesHTTPClient()
    let ws = HermesWebSocketClient()
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSignature: String = ""

    // MARK: - Mode
    let isDemoMode: Bool

    // MARK: - Servers & Connection
    @Published var servers: [ServerProfile] = []
    @Published var activeServerId: UUID?
    @Published var connectionState: ConnectionState = .disconnected
    @Published var latencyMs: Int?
    @Published var serverVersion: String = ""
    @Published var serverCommit: String = ""
    @Published var currentUserDisplay: String = ""

    // MARK: - Navigation & Overlays
    @Published var isDrawerOpen: Bool = false
    @Published var sidebarTab: SidebarTab = .active
    @Published var isSettingsPresented: Bool = false
    @Published var isServerSetupPresented: Bool = false
    @Published var isCronSheetPresented: Bool = false
    @Published var activeOverlay: ComposerOverlay = .none
    @Published var toastMessage: String?

    // MARK: - Sessions & Workspaces
    @Published var sessions: [SessionSummary] = []
    @Published var archivedSessions: [SessionSummary] = []
    @Published var workspaces: [WorkspaceOption] = []
    @Published var defaultWorkspaceCwd: String = ""
    @Published var selectedSessionId: String?
    @Published var activeRuntimeSessionId: String?
    @Published var activeExecutionGeneration: Int = 0
    @Published var isLoadingSessions: Bool = false
    @Published var isLoadingMessages: Bool = false
    @Published var sessionSearchText: String = ""
    @Published var pinnedSessionIds: Set<String> = []
    @Published var expandedWorkspaces: Set<String> = []
    @Published var fullyExpandedWorkspaceFolders: Set<String> = []

    // MARK: - Chat State
    @Published var messages: [ChatMessage] = []
    @Published var composerText: String = ""
    @Published var isStreaming: Bool = false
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
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var toastTask: Task<Void, Never>?
    private var lastStreamMessageId: String?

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
                Task {
                    let start = CFAbsoluteTimeGetCurrent()
                    do {
                        _ = try await ws.request(method: "gateway.ping", params: [:], timeoutSeconds: 3)
                        latencyMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded()))
                    } catch {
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
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)-\(interfaces)"
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let changed = !self.lastNetworkSignature.isEmpty && self.lastNetworkSignature != sig
                self.lastNetworkSignature = sig
                guard changed, !self.isInBackground, self.shouldAutoReconnect, let server = self.activeServer else { return }
                if path.status == .satisfied {
                    self.reconnectAttempt = 0
                    await self.connect(to: server, userInitiated: false, silentToast: true)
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
        silentToast: Bool = false
    ) async {
        if isConnectInFlight && !userInitiated { return }
        isConnectInFlight = true
        defer { isConnectInFlight = false }

        reconnectTask?.cancel()
        if userInitiated {
            reconnectAttempt = 0
        }
        shouldAutoReconnect = true
        ws.disconnect(notify: false)
        activeRuntimeSessionId = nil

        guard let baseURL = profile.normalizedBaseURL else {
            shouldAutoReconnect = false
            connectionState = .error("服务器地址无效")
            return
        }

        let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        activeServerId = profile.id
        saveServers()
        connectionState = reconnectAttempt > 0 ? .reconnecting(attempt: reconnectAttempt) : .connecting
        http.configure(baseURL: baseURL, authMode: profile.authMode, secret: secret, profileName: profile.profileName)

        do {
            let (health, ms) = try await http.checkHealth(timeout: 6)
            latencyMs = ms
            serverVersion = health.displayVersion ?? health.version ?? ""
            serverCommit = String((health.commit ?? "").prefix(7))

            let authRequired = health.authRequired ?? false
            var wsTicket: String? = nil

            if authRequired {
                if profile.authMode == .password {
                    let providers = (try? await http.fetchAuthProviders()) ?? []
                    let pwProvider = providers.first(where: { $0.supportsPassword == true })?.name ?? "basic"
                    try await http.loginWithPassword(provider: pwProvider, username: profile.username, password: secret)
                    if let me = try? await http.checkMe() {
                        currentUserDisplay = me.displayName ?? me.userId ?? profile.username
                    }
                    wsTicket = try await http.mintWSTicket()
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
            reconnectAttempt = 0
            connectionState = .connected(version: serverVersion)
            isServerSetupPresented = false

            async let sTask: Void = refreshSessions()
            async let wTask: Void = refreshWorkspaces()
            async let mTask: Void = refreshModels()
            _ = await (sTask, wTask, mTask)

            if let existing = selectedSessionId {
                await attachRuntimeSession(storedId: existing, showError: false)
            }
        } catch let httpErr as HermesHTTPError {
            if case .unauthorized = httpErr {
                shouldAutoReconnect = false
                latencyMs = nil
                connectionState = .error(httpErr.localizedDescription)
                showToast(httpErr.localizedDescription)
            } else {
                latencyMs = nil
                connectionState = .error(httpErr.localizedDescription)
                if !silentToast { showToast(httpErr.localizedDescription) }
                scheduleReconnect()
            }
        } catch {
            latencyMs = nil
            connectionState = .error(error.localizedDescription)
            if !silentToast { showToast(error.localizedDescription) }
            scheduleReconnect()
        }
    }

    func disconnect() {
        shouldAutoReconnect = false
        reconnectTask?.cancel()
        reconnectAttempt = 0
        ws.disconnect(notify: false)
        connectionState = .disconnected
        latencyMs = nil
        activeRuntimeSessionId = nil
    }

    private func scheduleReconnect() {
        guard !isDemoMode, shouldAutoReconnect, !isInBackground, let server = activeServer else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        let delays: [Double] = [1, 2, 3, 5, 8, 12, 15]
        let delay = delays[min(reconnectAttempt - 1, delays.count - 1)]
        connectionState = .reconnecting(attempt: reconnectAttempt)
        latencyMs = nil
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.shouldAutoReconnect, !self.isInBackground else { return }
            await self.connect(to: server, userInitiated: false, silentToast: true)
        }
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

    func refreshSessions() async {
        guard !isDemoMode else { return }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            async let active = http.fetchSessions(archived: "exclude", limit: 100)
            async let archived = http.fetchSessions(archived: "only", limit: 50)
            sessions = try await active
            archivedSessions = (try? await archived) ?? []
            mergeWorkspaces(fetched: workspaces)
            if expandedWorkspaces.isEmpty, let first = groupedWorkspaces.first {
                expandedWorkspaces.insert(first.name)
            }
        } catch {
            showToast("加载会话失败: \(error.localizedDescription)")
        }
    }

    func startNewSession(cwd: String? = nil) {
        activeOverlay = .none
        isDrawerOpen = false
        selectedSessionId = nil
        activeRuntimeSessionId = nil
        activeExecutionGeneration = 0
        messages = []
        isStreaming = false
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
        activeOverlay = .none
        isDrawerOpen = false
        selectedSessionId = id
        activeRuntimeSessionId = nil
        activeExecutionGeneration = 0
        pendingApprovals = []
        pendingClarifies = []
        statusLine = nil
        lastStreamMessageId = nil
        isStreaming = false
        usage = SessionUsage()

        if isDemoMode {
            loadDemoMessages(for: id)
            return
        }

        isLoadingMessages = true
        defer { isLoadingMessages = false }

        do {
            let loaded = try await http.fetchSessionMessages(sessionId: id)
            messages = loaded
            updateTurnCount()
        } catch {
            showToast("加载历史消息失败: \(error.localizedDescription)")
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

        if ws.isConnected {
            await attachRuntimeSession(storedId: id, showError: false)
        }
    }

    @discardableResult
    private func attachRuntimeSession(storedId: String, showError: Bool) async -> String? {
        guard ws.isConnected else { return nil }
        do {
            var params: [String: Any] = [
                "session_id": storedId,
                "omit_messages": true
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "session.resume", params: params, timeoutSeconds: 25)
            guard selectedSessionId == storedId || selectedSessionId == nil else { return nil }
            let runtimeId = (res["session_id"] as? String) ?? storedId
            activeRuntimeSessionId = runtimeId
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let running = res["running"] as? Bool {
                isStreaming = running
            }
            if let info = res["info"] as? [String: Any] {
                applySessionLiveInfo(info)
            }
            if let prompts = res["prompts"] as? [[String: Any]] {
                for p in prompts { ingestCanonicalPendingPrompt(p, sessionId: runtimeId) }
            }
            return runtimeId
        } catch {
            activeRuntimeSessionId = nil
            if showError {
                showToast("恢复会话失败: \(error.localizedDescription)")
            }
            return nil
        }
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
            await refreshSessions()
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

        guard let runtimeId = await ensureLiveSession() else {
            composerText = outgoingText
            stagedImages = readyImages
            return
        }

        let localImages = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
        messages.append(ChatMessage(
            role: .user,
            text: outgoingText,
            images: localImages
        ))
        updateTurnCount()

        if !isStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", isStreaming: true)
            lastStreamMessageId = assistantMsg.id
            messages.append(assistantMsg)
            isStreaming = true
            statusLine = "正在思考..."
        }

        do {
            var params: [String: Any] = [
                "session_id": runtimeId,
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
            let res = try await ws.request(method: "prompt.submit", params: params, timeoutSeconds: 25)
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let status = res["status"] as? String, status == "queued" {
                showToast("已加入队列，当前步骤结束后自动执行")
            }
            Task { await refreshSessions() }
        } catch {
            isStreaming = false
            statusLine = nil
            appendErrorToCurrentAssistant(error.localizedDescription)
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
            Task { await refreshSessions() }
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
            let res = try await ws.request(method: "session.create", params: params, timeoutSeconds: 25)
            guard let runtimeId = res["session_id"] as? String else { return nil }
            let storedId = (res["stored_session_id"] as? String) ?? runtimeId
            activeRuntimeSessionId = runtimeId
            selectedSessionId = storedId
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
        } else {
            do {
                try await http.setDefaultModel(provider: provider, model: model)
                showToast("默认模型已设为 \(currentModelShortName)")
            } catch {
                showToast("保存模型失败: \(error.localizedDescription)")
            }
        }
    }

    func setReasoningEffort(_ level: ReasoningEffortLevel) async {
        guard level != reasoningEffort else { return }
        reasoningEffort = level
        if isDemoMode { return }
        guard ws.isConnected else { return }
        var params: [String: Any] = [
            "key": "reasoning",
            "value": level.rawValue
        ]
        if let runtimeId = activeRuntimeSessionId {
            params["session_id"] = runtimeId
        } else {
            params["scope"] = "global"
        }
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
                self?.latencyMs = ms
            }
        }
        ws.onDisconnect = { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.activeRuntimeSessionId = nil
                self.latencyMs = nil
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
            Task { await refreshSessions() }
            return
        }
        if type == "gateway.ready" {
            reconnectAttempt = 0
            connectionState = .connected(version: serverVersion)
            // Advertise capabilities so gateway delivers server requests & recognizes mobile client
            Task {
                _ = try? await ws.request(method: "client.capabilities", params: [
                    "server_requests": true,
                    "client": [
                        "name": "hermesgo",
                        "version": "0.1.1",
                        "kind": "mobile"
                    ]
                ], timeoutSeconds: 8)
            }
            return
        }

        guard isEventForCurrentSession(sessionId) else { return }

        switch type {
        case "message.start":
            isStreaming = true
            _ = ensureStreamingAssistantMessage()
            statusLine = "正在生成..."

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
                statusLine = "正在思考..."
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
            statusLine = "正在调用 \(name)..."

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
            statusLine = "正在整理结果..."

        case "message.complete":
            isStreaming = false
            statusLine = nil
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
            if let usageDict = payload["usage"] as? [String: Any] {
                applyUsage(usageDict)
                if let total = usage.totalTokens, total > 0 {
                    messages[idx].tokenCount = total
                }
            }
            for i in messages[idx].toolCalls.indices where messages[idx].toolCalls[i].status == .running {
                messages[idx].toolCalls[i].status = .completed
            }
            lastStreamMessageId = nil
            updateTurnCount()
            Task { await refreshSessions() }

        case "session.usage":
            if let usageDict = payload["usage"] as? [String: Any] {
                applyUsage(usageDict)
            } else {
                applyUsage(payload)
            }

        case "session.info":
            applySessionLiveInfo(payload)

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
        let msg = ChatMessage(role: .assistant, text: "", isStreaming: true)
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
        if let running = info["running"] as? Bool { isStreaming = running }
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
        latencyMs = 3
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
            SessionSummary(id: "demo-2", title: "巡检 | 每日 NAS 内存与磁盘水位", preview: "全部正常", model: "DeepSeek-V4.1-Flash", startedAt: now - 7200, lastActive: now - 7200, messageCount: 4, toolCallCount: 2, isActive: true, cwd: "/srv/workspace/ops", unread: true),
            SessionSummary(id: "demo-3", title: "配置 Nginx 反代与 WireGuard 路由", preview: "已更新", startedAt: now - 18000, lastActive: now - 18000, messageCount: 8, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-4", title: "检查 Docker 备份脚本执行结果", preview: "正常", startedAt: now - 36000, lastActive: now - 36000, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-5", title: "优化 SSD 缓存与定时清理任务", preview: "完成", startedAt: now - 54000, lastActive: now - 54000, messageCount: 5, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-6", title: "第六条会话（默认折叠）", preview: "折叠测试", startedAt: now - 86400, lastActive: now - 86400, messageCount: 3, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-7", title: "第七条会话（默认折叠）", preview: "折叠测试", startedAt: now - 172800, lastActive: now - 172800, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-8", title: "功能 | HermesGo iOS 15.4 适配", preview: "v0.1.1", startedAt: now - 40000, lastActive: now - 40000, messageCount: 10, cwd: "/srv/workspace/HermesGo")
        ]
        expandedWorkspaces = ["ops"]
        pinnedSessionIds = ["demo-1"]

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
    }

    private func loadDemoMessages(for id: String) {
        let baseDate = Date().addingTimeInterval(-300)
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
                已完成 11 步排查并核实 `wg0` 防火墙规则：

                - 已确认路由器 WAN 侧 UDP 转发规则处于开启状态。
                - 过程条目已统一收拢到上方固定高度滚动容器中，默认折叠不刷屏。

                ## 规则对比

                | 区域 | 协议 | 状态 |
                | --- | --- | --- |
                | WAN → wg0 | UDP | 已放行 |
                | wg0 → LAN | ALL | 已放行 |
                | LAN → WAN | ALL | 默认允许 |
                """,
                reasoning: "先检查路由器防火墙配置与 WireGuard 接口状态，确认 UDP 入站规则是否生效，再汇总结果。",
                toolCalls: tools,
                timestamp: baseDate.addingTimeInterval(24),
                tokenCount: 145_000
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

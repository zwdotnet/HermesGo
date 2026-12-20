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
        static let fontScaleLevel = "hermesgo.fontScaleLevel.v1"
        static let fontStyle = "hermesgo.fontStyle.v1"
        static let oledWeightStepDown = "hermesgo.oledWeightStepDown.v1"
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
    @Published var activeBrowserRequest: BrowserLaunchRequest? = nil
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
    var scrollToBottomOnlyIfPinned: Bool = false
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
    @Published var composerText: String = "" {
        didSet {
            guard !isDemoMode, !isRestoringDraft else { return }
            LocalDraftOutboxStore.shared.saveDraft(composerText, for: currentDraftKey)
        }
    }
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
    @Published var fontScaleLevel: FontScaleLevel = .standard {
        didSet { UserDefaults.standard.set(fontScaleLevel.rawValue, forKey: Keys.fontScaleLevel) }
    }
    @Published var fontStyle: AppFontStyle = .system {
        didSet { UserDefaults.standard.set(fontStyle.rawValue, forKey: Keys.fontStyle) }
    }
    @Published var oledWeightStepDown: Bool = true {
        didSet { UserDefaults.standard.set(oledWeightStepDown, forKey: Keys.oledWeightStepDown) }
    }

    var typography: TypographySettings {
        TypographySettings(
            scaleLevel: fontScaleLevel,
            fontStyle: fontStyle,
            oledDarkWeightStepDown: oledWeightStepDown
        )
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

    // MARK: - Streaming Coalescer, Draft Restoration & Watchdog
    private var isRestoringDraft: Bool = false
    private var pendingDeltaText: String = ""
    private var pendingDeltaReasoning: String = ""
    private var deltaFlushTask: Task<Void, Never>?
    private var isReadingScrollFrozen: Bool = false
    private let streamFlushIntervalNs: UInt64 = 33_000_000 // ~30fps (aligned with AI-HUB 32ms cadence)

    private var lastStreamEventAt: Date?
    private var lastWatchdogReconcileAt: Date = .distantPast
    private var streamWatchdogTask: Task<Void, Never>?
    private var isReconcilingSession: Bool = false
    private var enteredBackgroundAt: Date?
    private let streamWatchdogTickNs: UInt64 = 5_000_000_000 // 5s (AI-HUB STREAM_WATCHDOG_TICK_MS)
    private let streamStalledThreshold: TimeInterval = 18.0   // 18s (AI-HUB STREAM_STALLED_MS)
    private let streamSilentThreshold: TimeInterval = 35.0    // 35s (AI-HUB STREAM_SILENT_MS)
    private let streamReconcileInterval: TimeInterval = 15.0  // 15s (AI-HUB STREAM_CONNECTED_FALLBACK_POLL_MS)

    var currentDraftKey: String {
        LocalDraftOutboxStore.draftKey(serverId: activeServerId, sessionId: selectedSessionId)
    }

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

    var hasFailedStagedImages: Bool {
        stagedImages.contains(where: { $0.errorMessage != nil && !$0.isUploading })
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
            LocalDraftOutboxStore.shared.isDemoMode = true
            seedDemoData()
        } else {
            AppLogger.shared.info("App", "HermesGo \(AppVersion.fullDisplayString) launched")
            restoreDraft(for: currentDraftKey)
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
        if let rawScale = defaults.string(forKey: Keys.fontScaleLevel),
           let scale = FontScaleLevel(rawValue: rawScale) {
            fontScaleLevel = scale
        }
        if let rawFont = defaults.string(forKey: Keys.fontStyle),
           let style = AppFontStyle(rawValue: rawFont) {
            fontStyle = style
        }
        if defaults.object(forKey: Keys.oledWeightStepDown) != nil {
            oledWeightStepDown = defaults.bool(forKey: Keys.oledWeightStepDown)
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

    var browserAuthCookies: [HTTPCookie] {
        http.session.configuration.httpCookieStorage?.cookies ?? []
    }

    var browserAuthBearerToken: String? {
        http.bearerToken.isEmpty ? nil : http.bearerToken
    }

    var currentLinkContext: LinkContext {
        LinkContext(
            baseURL: activeServer?.normalizedBaseURL,
            profileName: activeServer?.profileName ?? "default",
            sessionId: selectedSessionId ?? activeRuntimeSessionId
        )
    }

    /// Routes all chat/markdown URLs (MEDIA: Hermes files, external HTTPS, intranet HTTP/LAN IPs, relative paths)
    /// into the built-in WebKit browser so intranet links work reliably without triggering iOS background Jetsam.
    func openLink(_ rawURL: URL) {
        openLinkString(rawURL.absoluteString)
    }

    func openLinkString(_ raw: String) {
        guard let resolved = LinkResolver.resolve(raw, context: currentLinkContext) else {
            showToast("无法识别链接地址")
            return
        }
        if LinkResolver.isWebURL(resolved) {
            activeOverlay = .none
            activeBrowserRequest = BrowserLaunchRequest(url: resolved)
        } else {
            UIApplication.shared.open(resolved)
        }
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
            let backgroundDuration = enteredBackgroundAt.map { Date().timeIntervalSince($0) } ?? 0
            enteredBackgroundAt = nil
            ws.setPausedForBackground(false)
            if isStreaming {
                startStreamWatchdogIfNeeded()
            }
            guard shouldAutoReconnect, let server = activeServer else { return }
            if !ws.isConnected || !connectionState.isConnected {
                reconnectAttempt = 0
                Task { await connect(to: server, userInitiated: false, silentToast: true) }
            } else {
                // Verify socket didn't silently die while suspended in background
                let connectedBefore = self.lastConnectedAt
                let needsReconcile = self.isStreaming || (self.selectedSessionId != nil && backgroundDuration >= 10)
                Task {
                    do {
                        let ms = try await ws.sendProtocolPing(timeoutSeconds: 3)
                        telemetry.recordSuccess(ms)
                        AppLogger.shared.net("App", "foreground resume ping ok (\(ms) ms)")
                        if needsReconcile {
                            await reconcileActiveSession(forceReconnectIfUnhealthy: false)
                            await refreshActiveSessionStatuses()
                        }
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
            enteredBackgroundAt = Date()
            ws.setPausedForBackground(true)
            stopStreamWatchdog()
            flushCurrentDraftImmediately()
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
        LocalDraftOutboxStore.shared.removeAllDrafts(forServer: profile.id)
        LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: profile.id)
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
        if serverChanged {
            flushCurrentDraftImmediately()
        }
        activeServerId = profile.id
        if serverChanged {
            clearSessionCache()
            RemoteImageMemoryCache.shared.clear()
            hasLoadedArchivedOnce = false
            hasExistingAuthCookie = false
            runningSessionIds.removeAll()
            unreadSessionIds.removeAll()
            http.clearCookies()
            restoreDraft(for: currentDraftKey)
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
                Task { await reconcileAfterReconnect(sessionId: existing) }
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
        discardPendingStreamDeltas()
        stopStreamWatchdog()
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

    func requestScrollToBottom(animated: Bool = false, onlyIfPinned: Bool = false) {
        scrollToBottomAnimated = animated
        scrollToBottomOnlyIfPinned = onlyIfPinned
        scrollToBottomToken &+= 1
    }

    // MARK: - Streaming Delta Coalescer & Reading-Scroll Freeze (P0-1)

    func setReadingScrollActive(_ active: Bool) {
        isReadingScrollFrozen = active
        if !active && (!pendingDeltaText.isEmpty || !pendingDeltaReasoning.isEmpty) {
            flushPendingStreamDeltas()
        }
    }

    private func enqueueStreamDelta(text: String? = nil, reasoning: String? = nil) {
        if let text = text, !text.isEmpty {
            pendingDeltaText += text
        }
        if let reasoning = reasoning, !reasoning.isEmpty {
            pendingDeltaReasoning += reasoning
        }
        guard !isReadingScrollFrozen else { return }
        guard deltaFlushTask == nil else { return }
        let interval = streamFlushIntervalNs
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: interval)
            guard !Task.isCancelled else { return }
            self?.flushPendingStreamDeltas()
        }
    }

    private func flushPendingStreamDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard !pendingDeltaText.isEmpty || !pendingDeltaReasoning.isEmpty else { return }
        let textChunk = pendingDeltaText
        let reasoningChunk = pendingDeltaReasoning
        pendingDeltaText = ""
        pendingDeltaReasoning = ""

        let idx = ensureStreamingAssistantMessage()
        if !textChunk.isEmpty {
            messages[idx].text += textChunk
            statusLine = nil
        }
        if !reasoningChunk.isEmpty {
            messages[idx].reasoning += reasoningChunk
        }
    }

    private func discardPendingStreamDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        pendingDeltaText = ""
        pendingDeltaReasoning = ""
        isReadingScrollFrozen = false
    }

    // MARK: - Persistent Draft Helpers (P0-2)

    private func flushCurrentDraftImmediately() {
        guard !isDemoMode else { return }
        LocalDraftOutboxStore.shared.saveDraft(composerText, for: currentDraftKey, immediate: true)
    }

    private func restoreDraft(for key: String) {
        guard !isDemoMode else { return }
        let saved = LocalDraftOutboxStore.shared.loadDraft(for: key)
        if composerText != saved {
            isRestoringDraft = true
            composerText = saved
            isRestoringDraft = false
        }
    }

    // MARK: - Streaming Watchdog & Reconciliation (P0-3)

    private func startStreamWatchdogIfNeeded() {
        guard !isDemoMode, !isInBackground, isStreaming else { return }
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
        guard !isDemoMode, !isInBackground, isStreaming else {
            stopStreamWatchdog()
            return
        }
        // Waiting on human approval or clarify is not a stalled stream.
        guard pendingApprovals.isEmpty, pendingClarifies.isEmpty else { return }
        guard !isReconcilingSession else { return }

        let now = Date()
        let referenceTime = lastStreamEventAt ?? activeTurnStartedAt ?? now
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
        guard selectedSessionId == sessionId else { return }
        if !isStreaming {
            await refreshTranscriptForCurrentSession(sessionId: sessionId, onlyIfPinned: true)
        }
    }

    func reconcileActiveSession(forceReconnectIfUnhealthy: Bool) async {
        guard !isDemoMode, !isReconcilingSession, let sid = selectedSessionId else { return }
        isReconcilingSession = true
        lastWatchdogReconcileAt = Date()
        defer { isReconcilingSession = false }

        if !ws.isConnected {
            if let server = activeServer, shouldAutoReconnect {
                await connect(to: server, userInitiated: false, silentToast: true)
            }
            return
        }

        if forceReconnectIfUnhealthy {
            do {
                let ms = try await ws.sendProtocolPing(timeoutSeconds: 2.5)
                telemetry.recordSuccess(ms)
            } catch {
                AppLogger.shared.warn("Watchdog", "WS ping failed during silent stream: \(error.localizedDescription), reconnecting")
                if let server = activeServer, shouldAutoReconnect {
                    reconnectAttempt = 0
                    await connect(to: server, userInitiated: false, silentToast: true)
                }
                return
            }
        }

        let wasStreaming = isStreaming
        var params: [String: Any] = [
            "session_id": sid,
            "omit_messages": true
        ]
        if let profile = activeServer?.profileName, !profile.isEmpty {
            params["profile"] = profile
        }
        do {
            let res = try await ws.request(method: "session.resume", params: params, timeoutSeconds: 12, quietLog: true)
            guard selectedSessionId == sid else { return }
            let runtimeId = (res["session_id"] as? String) ?? sid
            activeRuntimeSessionId = runtimeId
            if let rev = res["revision"] as? Int {
                activeSessionRevision = rev
            }
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let info = res["info"] as? [String: Any] {
                applySessionLiveInfo(info)
            }
            if let prompts = res["prompts"] as? [[String: Any]] {
                for p in prompts { ingestCanonicalPendingPrompt(p, sessionId: runtimeId) }
            }
            let serverRunning = (res["running"] as? Bool) ?? false
            if serverRunning {
                isStreaming = true
                runningSessionIds.insert(sid)
                runningSessionIds.insert(runtimeId)
                startStreamWatchdogIfNeeded()
            } else {
                flushPendingStreamDeltas()
                if let idx = currentStreamingMessageIndex() {
                    messages[idx].isStreaming = false
                }
                isStreaming = false
                statusLine = nil
                activeTurnStartedAt = nil
                lastStreamMessageId = nil
                runningSessionIds.remove(sid)
                runningSessionIds.remove(runtimeId)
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
            let loaded = try await http.fetchSessionMessages(sessionId: sessionId)
            guard selectedSessionId == sessionId, lastStreamMessageId == nil else { return }
            let merged = mergeOutboxEntries(into: loaded, sessionId: sessionId)
            cacheMessages(merged, for: sessionId)
            let changed = (merged.count != messages.count)
                || (merged.last?.id != messages.last?.id)
                || (merged.last?.text != messages.last?.text)
                || (merged.last?.reasoning != messages.last?.reasoning)
                || (merged.last?.toolCalls.count != messages.last?.toolCalls.count)
                || (merged.last?.durationSeconds != messages.last?.durationSeconds)
            if changed {
                messages = merged
                updateTurnCount()
                requestScrollToBottom(animated: false, onlyIfPinned: onlyIfPinned)
            }
        } catch {
            AppLogger.shared.warn("Session", "background transcript sync failed sid=\(sessionId.prefix(16)): \(error.localizedDescription)")
        }
    }

    private func mergeOutboxEntries(into serverMessages: [ChatMessage], sessionId: String) -> [ChatMessage] {
        let pending = LocalDraftOutboxStore.shared.entries(forServer: activeServerId, sessionId: sessionId)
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
        if let lastUser = messages.last(where: { $0.role == .user }) {
            let diff = Date().timeIntervalSince(lastUser.timestamp)
            if diff >= 0 && diff <= 7200 {
                return lastUser.timestamp
            }
        }
        return Date()
    }

    func startNewSession(cwd: String? = nil) {
        flushCurrentDraftImmediately()
        discardPendingStreamDeltas()
        stopStreamWatchdog()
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
        restoreDraft(for: currentDraftKey)
    }

    func openSession(id: String) async {
        let isSameSession = (selectedSessionId == id && !messages.isEmpty)
        if !isSameSession {
            flushCurrentDraftImmediately()
            discardPendingStreamDeltas()
            stopStreamWatchdog()
        }
        sessionOpenToken &+= 1
        let myToken = sessionOpenToken

        activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            isDrawerOpen = false
        }
        selectedSessionId = id
        if !isSameSession {
            restoreDraft(for: currentDraftKey)
        }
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
            if isStreaming {
                startStreamWatchdogIfNeeded()
            }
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
            let rawLoaded = try await http.fetchSessionMessages(sessionId: id)
            guard sessionOpenToken == myToken, selectedSessionId == id, lastStreamMessageId == nil else { return }
            let loaded = mergeOutboxEntries(into: rawLoaded, sessionId: id)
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
                        self.startStreamWatchdogIfNeeded()
                    } else {
                        self.flushPendingStreamDeltas()
                        if let idx = self.currentStreamingMessageIndex() {
                            self.messages[idx].isStreaming = false
                        }
                        self.lastStreamMessageId = nil
                        self.runningSessionIds.remove(storedId)
                        self.runningSessionIds.remove(runtimeId)
                        self.activeTurnStartedAt = nil
                        self.stopStreamWatchdog()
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
            LocalDraftOutboxStore.shared.clearDraft(for: LocalDraftOutboxStore.draftKey(serverId: activeServerId, sessionId: session.id))
            for entry in LocalDraftOutboxStore.shared.entries(forServer: activeServerId, sessionId: session.id) {
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: entry.id)
            }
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
        guard !hasFailedStagedImages else {
            showToast("有图片上传失败，请点击缩略图重试或移除")
            return
        }
        guard !trimmed.isEmpty || hasReadyStagedImages else { return }
        activeOverlay = .none

        let outgoingText = trimmed
        let readyImages = stagedImages.filter { $0.serverPath != nil }
        let draftKey = currentDraftKey
        isRestoringDraft = true
        composerText = ""
        isRestoringDraft = false
        LocalDraftOutboxStore.shared.clearDraft(for: draftKey)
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

        let submissionId = UUID().uuidString.lowercased()
        let attachmentRefs = readyImages.compactMap { item -> OutboxAttachmentRef? in
            guard let path = item.serverPath else { return nil }
            return OutboxAttachmentRef(path: path, mime: item.mimeType)
        }
        let localImages = readyImages.map { ChatImageItem(imageData: $0.image.jpegData(compressionQuality: 0.7)) }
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
            lastStreamEventAt = nowDate
            statusLine = nil
            startStreamWatchdogIfNeeded()
        }
        messages.append(contentsOf: batch)
        updateTurnCount()
        requestScrollToBottom(animated: false)

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: userMsg.id,
            submissionId: submissionId,
            serverId: activeServerId?.uuidString ?? "default",
            sessionId: selectedSessionId ?? "__new__",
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
            if let idx = messages.lastIndex(where: { $0.id == message.id }) {
                messages[idx].sendStatus = nil
                messages[idx].sendStatusDetail = nil
            }
            messages.append(ChatMessage(
                role: .assistant,
                text: "已重发并收到：「\(message.text.isEmpty ? "图片" : message.text)」（演示模式）。",
                tokenCount: 640
            ))
            updateTurnCount()
            requestScrollToBottom(animated: true)
            showToast("重试发送成功")
            return
        }

        if !ws.isConnected, let server = activeServer {
            await connect(to: server, userInitiated: true, silentToast: true)
        }
        guard ws.isConnected else {
            if let idx = messages.lastIndex(where: { $0.id == message.id }) {
                messages[idx].sendStatusDetail = "当前未连接到 Hermes"
            }
            showToast("当前未连接到 Hermes")
            return
        }

        let submissionId = message.submissionId ?? UUID().uuidString.lowercased()
        let nowDate = Date()
        if let idx = messages.lastIndex(where: { $0.id == message.id }) {
            messages[idx].sendStatus = .sending
            messages[idx].sendStatusDetail = nil
            messages[idx].submissionId = submissionId
        }
        let wasAlreadyStreaming = isStreaming
        var addedAssistantId: String? = nil
        if !wasAlreadyStreaming {
            let assistantMsg = ChatMessage(role: .assistant, text: "", timestamp: nowDate, isStreaming: true, startedAt: nowDate)
            lastStreamMessageId = assistantMsg.id
            addedAssistantId = assistantMsg.id
            messages.append(assistantMsg)
            isStreaming = true
            activeTurnStartedAt = nowDate
            lastStreamEventAt = nowDate
            statusLine = nil
            startStreamWatchdogIfNeeded()
            requestScrollToBottom(animated: true)
        }

        LocalDraftOutboxStore.shared.recordSending(OutboxEntry(
            id: message.id,
            submissionId: submissionId,
            serverId: activeServerId?.uuidString ?? "default",
            sessionId: selectedSessionId ?? "__new__",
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
        messages.removeAll { $0.id == message.id }
        LocalDraftOutboxStore.shared.removeOutboxEntry(id: message.id)
        updateTurnCount()
        if let sid = selectedSessionId {
            cacheMessages(messages, for: sid)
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
        guard let runtimeId = await ensureLiveSession() else {
            let errText = "无法建立会话，请检查连接后重试"
            markUserMessageFailed(
                msgId: msgId,
                errorText: errText,
                runtimeId: nil,
                addedAssistantId: addedAssistantId,
                wasAlreadyStreaming: wasAlreadyStreaming
            )
            return
        }

        if let sid = selectedSessionId {
            LocalDraftOutboxStore.shared.updateSessionId(entryId: msgId, sessionId: sid)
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
            // Canonical AuthorityConnection.submission() requires a non-empty submission_id (reused on retry for idempotency)
            var params: [String: Any] = [
                "session_id": runtimeId,
                "submission_id": submissionId,
                "text": outgoingText.isEmpty ? "请查看我发送的图片" : outgoingText
            ]
            if !attachmentRefs.isEmpty {
                params["attachments"] = attachmentRefs.map { ["path": $0.path, "mime": $0.mime] }
            }
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "prompt.submit", params: params, timeoutSeconds: 30)
            lastStreamEventAt = Date()
            if let gen = res["execution_generation"] as? Int {
                activeExecutionGeneration = gen
            }
            if let rev = res["revision"] as? Int {
                activeSessionRevision = rev
            }
            let isQueued = (res["status"] as? String) == "queued"
            if let uIdx = messages.lastIndex(where: { $0.id == msgId }) {
                messages[uIdx].sendStatus = isQueued ? .queued : nil
                messages[uIdx].sendStatusDetail = nil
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
        if let uIdx = messages.lastIndex(where: { $0.id == msgId }) {
            messages[uIdx].sendStatus = .failed
            messages[uIdx].sendStatusDetail = errorText
        }
        LocalDraftOutboxStore.shared.markFailed(id: msgId, error: errorText)
        if !wasAlreadyStreaming {
            flushPendingStreamDeltas()
            isStreaming = false
            statusLine = nil
            activeTurnStartedAt = nil
            stopStreamWatchdog()
            if let rt = runtimeId { runningSessionIds.remove(rt) }
            if let sid = selectedSessionId { runningSessionIds.remove(sid) }
            if let aId = addedAssistantId,
               let aIdx = messages.lastIndex(where: { $0.id == aId }),
               messages[aIdx].text.isEmpty && !messages[aIdx].hasProcess {
                messages.remove(at: aIdx)
                lastStreamMessageId = nil
            } else {
                appendErrorToCurrentAssistant(errorText)
            }
        }
        if let sid = selectedSessionId {
            cacheMessages(messages, for: sid)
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
        flushPendingStreamDeltas()
        if isDemoMode {
            isStreaming = false
            statusLine = nil
            stopStreamWatchdog()
            if let idx = currentStreamingMessageIndex() {
                messages[idx].isStreaming = false
            }
            return
        }
        guard let runtimeId = activeRuntimeSessionId, ws.isConnected else {
            isStreaming = false
            stopStreamWatchdog()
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

    // MARK: - Image Upload (Immediate Thumbnail Preview + Failure Retry)

    func uploadImages(_ images: [UIImage], compress: Bool = true) async {
        for image in images {
            await uploadImage(image, compress: compress)
        }
    }

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        let item = StagedImageAttachment(image: image, compress: compress, isUploading: true)
        stagedImages.append(item)
        await performImageUpload(id: item.id, image: image, compress: compress)
    }

    func retryUploadStagedImage(_ item: StagedImageAttachment) async {
        guard let idx = stagedImages.firstIndex(where: { $0.id == item.id }),
              !stagedImages[idx].isUploading else { return }
        stagedImages[idx].isUploading = true
        stagedImages[idx].errorMessage = nil
        await performImageUpload(id: item.id, image: item.image, compress: item.compress)
    }

    private func performImageUpload(id: UUID, image: UIImage, compress: Bool) async {
        if isDemoMode {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let idx = stagedImages.firstIndex(where: { $0.id == id }) {
                stagedImages[idx].isUploading = false
                stagedImages[idx].errorMessage = nil
                stagedImages[idx].serverPath = "/tmp/demo_\(id.uuidString.prefix(6)).jpg"
            }
            return
        }

        guard let data = await ImagePreparer.prepareJPEGData(from: image, compress: compress) else {
            if let idx = stagedImages.firstIndex(where: { $0.id == id }) {
                stagedImages[idx].isUploading = false
                stagedImages[idx].errorMessage = "图片编码失败"
            }
            showToast("图片编码失败")
            return
        }
        do {
            let filename = "ios_\(Int(Date().timeIntervalSince1970))_\(id.uuidString.prefix(4)).jpg"
            let path = try await http.uploadChatImage(data: data, filename: filename, mimeType: "image/jpeg")
            if let idx = stagedImages.firstIndex(where: { $0.id == id }) {
                stagedImages[idx].serverPath = path
                stagedImages[idx].errorMessage = nil
                stagedImages[idx].isUploading = false
            }
        } catch {
            if let idx = stagedImages.firstIndex(where: { $0.id == id }) {
                stagedImages[idx].isUploading = false
                stagedImages[idx].errorMessage = error.localizedDescription
            }
            showToast("图片上传失败，点击缩略图可重试")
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
        let prevProvider = currentProvider
        let prevModel = currentModel
        let prevEffort = reasoningEffort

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

        func rollbackModel() {
            currentProvider = prevProvider
            currentModel = prevModel
            usage.provider = prevProvider
            usage.model = prevModel
            reasoningEffort = prevEffort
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
                    rollbackModel()
                    showToast("切换模型失败: \(error.localizedDescription)")
                }
            } catch {
                rollbackModel()
                showToast("切换模型失败: \(error.localizedDescription)")
            }
        } else {
            do {
                try await http.setDefaultModel(provider: provider, model: model)
                showToast("默认模型已设为 \(currentModelShortName)")
            } catch {
                rollbackModel()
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
        let previous = reasoningEffort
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
            reasoningEffort = previous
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
        let previous = approvalMode
        activeOverlay = .none
        if isDemoMode {
            approvalMode = mode
            showToast("审批模式: \(mode.title)")
            return
        }
        guard ws.isConnected else {
            showToast("请先连接服务器")
            return
        }
        approvalMode = mode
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
            approvalMode = previous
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
            let combinedAnswer: String
            if request.questions.count <= 1 {
                let firstQid = request.questions.first?.qid ?? ""
                combinedAnswer = answers[firstQid] ?? answers.values.first ?? ""
            } else {
                combinedAnswer = request.questions.compactMap { q -> String? in
                    guard let val = answers[q.qid]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { return nil }
                    return "\(q.question): \(val)"
                }.joined(separator: "\n")
            }
            var params: [String: Any] = [
                "session_id": request.sessionId,
                "execution_generation": request.executionGeneration ?? activeExecutionGeneration,
                "prompt_id": promptId,
                "answer": combinedAnswer
            ]
            if request.questions.count > 1 || answers.count > 1 {
                params["answers"] = answers
            }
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
                        "version": AppVersion.shortVersion,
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
        lastStreamEventAt = Date()

        switch type {
        case "message.start":
            isStreaming = true
            let startNow = activeTurnStartedAt ?? Date()
            activeTurnStartedAt = startNow
            startStreamWatchdogIfNeeded()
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
                enqueueStreamDelta(text: text)
            }

        case "message.interim":
            if let text = payload["text"] as? String, !text.isEmpty {
                flushPendingStreamDeltas()
                let already = (payload["already_streamed"] as? Bool) ?? false
                let idx = ensureStreamingAssistantMessage()
                if !already {
                    if !messages[idx].text.isEmpty { messages[idx].text += "\n\n" }
                    messages[idx].text += text
                }
            }

        case "reasoning.delta", "thinking.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                enqueueStreamDelta(reasoning: text)
            }

        case "reasoning.available":
            if let text = payload["text"] as? String, !text.isEmpty {
                flushPendingStreamDeltas()
                let idx = ensureStreamingAssistantMessage()
                if messages[idx].reasoning.isEmpty {
                    messages[idx].reasoning = text
                }
            }

        case "tool.start":
            flushPendingStreamDeltas()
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
            flushPendingStreamDeltas()
            let toolId = (payload["tool_id"] as? String) ?? ""
            if let mIdx = currentStreamingMessageIndex(),
               let tIdx = messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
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
                messages[mIdx].toolCalls[tIdx].status = didFail ? .failed : .completed
                messages[mIdx].toolCalls[tIdx].durationSeconds = payload["duration_s"] as? Double
                let rawSummary = payload["summary"] as? String
                messages[mIdx].toolCalls[tIdx].summary = (rawSummary?.isEmpty == false) ? rawSummary : (errorStr.isEmpty ? nil : errorStr)
                let rawResult = payload["result_text"] as? String
                messages[mIdx].toolCalls[tIdx].resultText = (rawResult?.isEmpty == false) ? rawResult : (errorStr.isEmpty ? nil : errorStr)
                messages[mIdx].toolCalls[tIdx].inlineDiff = payload["inline_diff"] as? String
            }

        case "message.complete":
            flushPendingStreamDeltas()
            isStreaming = false
            statusLine = nil
            stopStreamWatchdog()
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
            // Only auto-scroll on completion if user is already pinned at bottom (never hijack upward history reading)
            requestScrollToBottom(animated: true, onlyIfPinned: true)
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
            ingestCanonicalPendingPrompt(payload, sessionId: sessionId ?? activeRuntimeSessionId ?? "", forcedPromptType: "approval")

        case "clarify.request":
            ingestCanonicalPendingPrompt(payload, sessionId: sessionId ?? activeRuntimeSessionId ?? "", forcedPromptType: "clarify")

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
            flushPendingStreamDeltas()
            isStreaming = false
            statusLine = nil
            activeTurnStartedAt = nil
            stopStreamWatchdog()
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

    private func ingestCanonicalPendingPrompt(_ p: [String: Any], sessionId: String, forcedPromptType: String? = nil) {
        let rawPromptType = forcedPromptType
            ?? (p["prompt_type"] as? String)
            ?? (p["type"] as? String)
            ?? (p["kind"] as? String)
            ?? "approval"
        let promptId = (p["prompt_id"] as? String) ?? (p["request_id"] as? String) ?? UUID().uuidString
        let gen = (p["execution_generation"] as? Int) ?? activeExecutionGeneration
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
            if !pendingClarifies.contains(where: { $0.id == req.id }) {
                pendingClarifies.append(req)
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
                startStreamWatchdogIfNeeded()
            } else {
                if let sel = selectedSessionId { runningSessionIds.remove(sel) }
                if let rt = activeRuntimeSessionId { runningSessionIds.remove(rt) }
                stopStreamWatchdog()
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
            composerText = """
            第一行：这是一段用于验证 iOS 15 输入框最大高度严格限制在 132pt 且不溢出上下边界的超长多行测试文本。
            第二行：当内容超过五六行后，输入框必须自动锁定在最大高度并在内部顺滑滚动。
            第三行：检查顶部圆角与底部工具栏按钮之间是否保留清晰间距，绝不能让文字画到输入框外侧。
            第四行：继续追加测试内容以模拟粘贴整段错误堆栈或长 Prompt 的真实场景。
            第五行：确认右侧自动折行且不会出现横向越界。
            第六行：最后一行验证滚动条与边界裁剪表现。
            """
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-failed-send") {
            messages.append(ChatMessage(
                id: "m-failed-demo",
                role: .user,
                text: "请帮我拉取昨天的 nginx 错误日志并做统计。",
                timestamp: Date(),
                sendStatus: .failed,
                sendStatusDetail: "请求超时: prompt.submit",
                submissionId: "demo-sub-retry-1"
            ))
            pendingClarifies = [
                PendingClarifyRequest(
                    id: "clarify-demo-multi",
                    rpcId: nil,
                    promptId: "clarify-demo-multi",
                    executionGeneration: 1,
                    sessionId: "demo-1",
                    questions: [
                        ClarifyQuestionItem(
                            qid: "q-targets",
                            question: "需要检查哪些日志源？（可多选）",
                            choices: ["nginx error.log", "wireguard journal", "docker logs"],
                            multiSelect: true
                        )
                    ]
                )
            ]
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
            let sampleDiff: String? = (pair.0 == "edit_file") ? """
            --- a/srv/workspace/ops/router.md
            +++ b/srv/workspace/ops/router.md
            @@ -12,4 +12,5 @@
             # WireGuard Firewall Rules
            -option proto 'tcp'
            +option proto 'udp'
            +option dest_port '51820'
             option target 'ACCEPT'
            """ : nil
            tools.append(ToolCallItem(
                id: "tc-\(i)",
                name: pair.0,
                argsSummary: pair.1,
                rawArgs: "{\"input\": \"\(pair.1)\"}",
                status: .completed,
                durationSeconds: 0.35 + Double(i) * 0.1,
                summary: "执行完成",
                resultText: "OK: step \(i + 1) succeeded with clean output.",
                inlineDiff: sampleDiff,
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

                - [x] 已放行 `wg0` 入站 UDP `51820` 端口并验证握手
                - [ ] 后续可在 NAS 侧追加定时健康检查脚本

                > 链路验证：4G 抖动 → 路由变化 → 应用重连，完整快照见 [wg-rules.conf](MEDIA:/home/zhangwei/.hermes/cache/scratch/wg-rules.conf)

                ```bash
                # 验证 WireGuard 隧道与路由表
                wg show wg0 latest-handshakes
                ip route get 192.168.1.10 --brief
                ```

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

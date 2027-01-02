import AgentAppCore
import Foundation
import SwiftUI
import UIKit

/// Thin zero-`@Published` application coordinator that composes the 7 redraw-isolated domain stores,
/// the pluggable `AgentBackendRegistry`, and the 5 focused runtime engines:
/// - `ConnectionCoordinator` (lifecycle, NWPathMonitor, connect/reconnect, diagnostics)
/// - `StreamEventEngine` (backend events, server requests, stream watchdog & reconciliation)
/// - `SessionSyncCoordinator` (workspaces, sessions, upward pagination, branching, bookmarks)
/// - `PromptExecutionPipeline` (sending, idempotent outbox retries, queued prompt edits, uploads)
/// - `AgentControlCoordinator` (models, reasoning effort, approvals, clarify, background notifications, cron)
///
/// Strictly backend-agnostic: holds zero direct references to Hermes-specific protocol types.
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

    // MARK: - Backend Routing & Telemetry

    let backendRegistry: AgentBackendRegistry
    private(set) var backend: AgentBackend
    var telemetry: NetworkTelemetry { connection.telemetry }
    let isDemoMode: Bool

    // MARK: - Focused Runtime Engines

    let connectionCoordinator = ConnectionCoordinator()
    let streamEngine = StreamEventEngine()
    let sessionCoordinator = SessionSyncCoordinator()
    let promptPipeline = PromptExecutionPipeline()
    let controlCoordinator = AgentControlCoordinator()

    // MARK: - Cross-Engine Convenience Accessors (Non-Published)

    var browserAuthCookies: [HTTPCookie] { backend.authCookies }
    var browserAuthBearerToken: String? { backend.authBearerToken }
    var browserAuthHeaders: [String: String] { backend.sameOriginAuthHeaders }
    var isInBackground: Bool { connectionCoordinator.isInBackground }
    var shouldAutoReconnect: Bool { connectionCoordinator.shouldAutoReconnect }

    var currentLinkContext: LinkContext {
        let scope = connection.activeServer.map {
            "\($0.id.uuidString)|\($0.credentialScopeIdentity ?? $0.baseURLString)|\($0.profileName)"
        } ?? ""
        return LinkContext(
            baseURL: connection.activeServer?.normalizedBaseURL,
            profileName: connection.activeServer?.profileName ?? "default",
            sessionId: sessionList.selectedSessionId ?? timeline.activeRuntimeSessionId,
            cacheScope: scope
        )
    }

    // MARK: - Init

    init(
        demoMode: Bool = false,
        backendRegistry: AgentBackendRegistry,
        initialBackend: AgentBackend? = nil,
        autoConnectOnInit: Bool = (Bundle.main.bundleURL.pathExtension == "app")
    ) {
        self.isDemoMode = demoMode
        self.backendRegistry = backendRegistry

        let initialKind = connection.activeServer?.backendKind ?? .hermes
        guard let resolvedBackend = initialBackend
            ?? backendRegistry.makeBackend(for: initialKind)
            ?? backendRegistry.makeDefaultBackend() else {
            fatalError("AgentBackendRegistry must register at least one AgentBackend before creating AppStore.")
        }
        self.backend = resolvedBackend

        sessionList.isDemoMode = demoMode
        timeline.isDemoMode = demoMode
        composer.isDemoMode = demoMode
        LocalDraftOutboxStore.shared.isDemoMode = demoMode
        LocalCacheDatabase.shared.isDemoMode = demoMode
        NotificationActionManager.shared.configure(isDemoMode: demoMode)

        // Attach focused engines to this coordinator
        connectionCoordinator.attach(to: self)
        streamEngine.attach(to: self)
        sessionCoordinator.attach(to: self)
        promptPipeline.attach(to: self)
        controlCoordinator.attach(to: self)

        NotificationActionManager.shared.onApprovalAction = { [weak self] context, choice in
            guard let self = self else { return }
            await self.controlCoordinator.handleBackgroundNotificationApproval(
                context: context,
                choice: choice
            )
        }
        NotificationActionManager.shared.onOpenSession = { [weak self] serverId, sessionId in
            guard let self = self else { return }
            await self.sessionCoordinator.openSessionFromNotification(serverId: serverId, sessionId: sessionId)
        }

        timeline.onStreamingChanged = { [weak self] streaming in
            guard let self = self else { return }
            self.composer.isTurnStreaming = streaming
            self.sessionList.isCurrentSessionStreaming = streaming
            self.syncRealtimePingPreference()
        }

        navigation.onRealtimeTriggerChanged = { [weak self] in
            self?.syncRealtimePingPreference()
        }

        streamEngine.bindBackendCallbacks()

        if demoMode {
            DemoDataSeeder.seed(store: self)
        } else {
            AppLogger.shared.info("App", "\(AgentAppIdentity.current.appName) \(AppVersion.fullDisplayString) launched")
            if let server = connection.activeServer {
                connectionCoordinator.recordInitialServerContext(server)
                sessionList.activeServerKey = server.id.uuidString
                sessionCoordinator.hydrateOfflineSnapshot(for: server)
                if autoConnectOnInit {
                    connectionCoordinator.startNetworkMonitor()
                    Task { await connect(to: server, userInitiated: true) }
                }
            } else {
                composer.updateDraftContext(serverId: nil, sessionId: nil, restoreSaved: true)
                if autoConnectOnInit {
                    connectionCoordinator.startNetworkMonitor()
                }
                navigation.isServerSetupPresented = true
            }
        }
        syncRealtimePingPreference()
    }

    func syncRealtimePingPreference() {
        let prefersRealtime = timeline.isStreaming
            || navigation.isDrawerOpen
            || (navigation.isSplitLayoutActive && navigation.isSplitSidebarVisible)
            || navigation.isNetworkReportPresented
        backend.setRealtimePingPreferred(prefersRealtime)
    }

    /// Switches the active `AgentBackend` adapter when connecting to a profile with a different `backendKind`.
    /// Returns `false` if the requested `kind` is not registered (never silently falling back to a wrong protocol).
    @discardableResult
    func ensureBackend(for kind: AgentBackendKind) -> Bool {
        if backend.backendKind == kind { return true }
        guard let nextBackend = backendRegistry.makeBackend(for: kind) else { return false }
        backend.onEvent = nil
        backend.onServerRequest = nil
        backend.onDisconnect = nil
        backend.onLatencyMeasured = nil
        backend.onPingSample = nil
        backend.disconnect(notify: false, clearCookies: true)
        backend = nextBackend
        streamEngine.bindBackendCallbacks()
        syncRealtimePingPreference()
        AppLogger.shared.info("Backend", "switched adapter to \(kind.rawValue)")
        return true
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
        let lowerRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let resolved = LinkResolver.resolve(raw, context: currentLinkContext) else {
            showToast("无法识别链接地址")
            return
        }
        guard LinkResolver.isWebURL(resolved) else {
            UIApplication.shared.open(resolved)
            return
        }

        let isDirectFileDownload: Bool = {
            if lowerRaw.hasPrefix("media:") || lowerRaw.hasPrefix("@file:") || lowerRaw.hasPrefix("file://") {
                return true
            }
            if LinkResolver.isSameOrigin(resolved, as: connection.activeServer?.normalizedBaseURL) {
                let p = resolved.path.lowercased()
                if p.hasSuffix("/api/fs/download") || p.hasSuffix("/api/files/download") {
                    return true
                }
            }
            return false
        }()

        navigation.activeOverlay = .none
        if isDirectFileDownload {
            downloadAndPreviewFile(from: resolved)
        } else {
            navigation.activeBrowserRequest = BrowserLaunchRequest(url: resolved)
        }
    }

    private func downloadAndPreviewFile(from url: URL) {
        let displayName: String = {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let p = comps.queryItems?.first(where: { $0.name == "path" })?.value,
               !p.isEmpty {
                return URL(fileURLWithPath: p).lastPathComponent
            }
            let last = url.lastPathComponent
            return last.isEmpty ? "文件" : last
        }()
        showToast("正在下载 \(displayName)…", duration: 15)

        let baseURL = connection.activeServer?.normalizedBaseURL
        let cookies = browserAuthCookies
        let headers = browserAuthHeaders

        Task { [weak self] in
            guard let self = self else { return }
            do {
                let payload = try await InAppBrowserController.downloadFileDirectly(
                    from: url,
                    authServerBaseURL: baseURL,
                    authCookies: cookies,
                    authHeaders: headers
                )
                Haptic.success()
                self.navigation.toastMessage = nil
                self.navigation.activeDownloadedFile = payload
            } catch {
                self.showToast("下载失败：\(error.localizedDescription)", duration: 3.5)
            }
        }
    }

    func fetchAuthenticatedImageData(from urlString: String) async throws -> Data {
        try await backend.fetchImageData(from: urlString, sessionId: sessionList.selectedSessionId)
    }

    // MARK: - Connection & Lifecycle Facade

    func handleScenePhase(_ phase: ScenePhase) {
        connectionCoordinator.handleScenePhase(phase)
    }

    func saveServer(_ profile: ServerProfile, secret: String, connectImmediately: Bool = true) {
        connectionCoordinator.saveServer(profile, secret: secret, connectImmediately: connectImmediately)
    }

    func deleteServer(_ profile: ServerProfile) {
        connectionCoordinator.deleteServer(profile)
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        try await connectionCoordinator.testConnection(profile: profile, secret: secret)
    }

    func connect(
        to profile: ServerProfile,
        overrideSecret: String? = nil,
        userInitiated: Bool = true,
        silentToast: Bool = false,
        cancelPendingReconnect: Bool = true
    ) async {
        await connectionCoordinator.connect(
            to: profile,
            overrideSecret: overrideSecret,
            userInitiated: userInitiated,
            silentToast: silentToast,
            cancelPendingReconnect: cancelPendingReconnect
        )
    }

    func disconnect() {
        connectionCoordinator.disconnect()
    }

    func runLiveNetworkDiagnostics() async -> LiveDiagnosticResult {
        await connectionCoordinator.runLiveNetworkDiagnostics()
    }

    // MARK: - Session & Sync Facade

    func refreshWorkspaces() async {
        await sessionCoordinator.refreshWorkspaces()
    }

    func scheduleRefreshSessions(delayMs: UInt64 = 800, includeArchived: Bool = false) {
        sessionCoordinator.scheduleRefreshSessions(delayMs: delayMs, includeArchived: includeArchived)
    }

    func refreshSessions(includeArchived: Bool = false) async {
        await sessionCoordinator.refreshSessions(includeArchived: includeArchived)
    }

    func loadMoreSessions(archived: Bool? = nil) async {
        await sessionCoordinator.loadMoreSessions(archived: archived)
    }

    func refreshActiveSessionStatuses() async {
        await sessionCoordinator.refreshActiveSessionStatuses()
    }

    func reconcileActiveSession(forceReconnectIfUnhealthy: Bool) async {
        await streamEngine.reconcileActiveSession(forceReconnectIfUnhealthy: forceReconnectIfUnhealthy)
    }

    func startNewSession(cwd: String? = nil) {
        sessionCoordinator.startNewSession(cwd: cwd)
    }

    func openSession(id: String) async {
        await sessionCoordinator.openSession(id: id)
    }

    func loadOlderMessages(beforePrepend: @escaping () -> Void) async {
        await sessionCoordinator.loadOlderMessages(beforePrepend: beforePrepend)
    }

    func renameSession(_ session: SessionSummary, to newTitle: String) async {
        await sessionCoordinator.renameSession(session, to: newTitle)
    }

    func deleteSession(_ session: SessionSummary) async {
        await sessionCoordinator.deleteSession(session)
    }

    func archiveSession(_ session: SessionSummary, archived: Bool) async {
        await sessionCoordinator.archiveSession(session, archived: archived)
    }

    func forkSession(_ session: SessionSummary) async {
        await sessionCoordinator.forkSession(session)
    }

    func branchSession(at message: ChatMessage) async {
        await sessionCoordinator.branchSession(at: message)
    }

    func toggleBookmark(for message: ChatMessage) {
        sessionCoordinator.toggleBookmark(for: message)
    }

    func openBookmarkedSession(_ record: BookmarkedMessageRecord) async {
        await sessionCoordinator.openBookmarkedSession(record)
    }

    @discardableResult
    func toggleFollowSession(_ session: SessionSummary, showToast: Bool = false) -> Bool {
        let nowFollowed = sessionList.togglePin(session)
        if showToast {
            self.showToast(nowFollowed ? "已关注会话" : "已取消关注", duration: 1.8)
        }
        return nowFollowed
    }

    func updateReadingPosition(isPinnedToBottom: Bool, anchorMessageId: String?) {
        sessionCoordinator.updateReadingPosition(isPinnedToBottom: isPinnedToBottom, anchorMessageId: anchorMessageId)
    }

    func clearLocalCache() {
        sessionCoordinator.clearLocalCache()
    }

    // MARK: - Prompt & Media Pipeline Facade

    func sendCurrentMessage() async {
        await promptPipeline.sendCurrentMessage()
    }

    func retryFailedMessage(_ message: ChatMessage) async {
        await promptPipeline.retryFailedMessage(message)
    }

    func dismissFailedMessage(_ message: ChatMessage) {
        promptPipeline.dismissFailedMessage(message)
    }

    func cancelQueuedMessage(_ message: ChatMessage) async {
        await promptPipeline.cancelQueuedMessage(message)
    }

    func editQueuedMessage(_ message: ChatMessage, newText: String) async {
        await promptPipeline.editQueuedMessage(message, newText: newText)
    }

    func executeSlashCommand(_ command: String) async {
        await promptPipeline.executeSlashCommand(command)
    }

    func stopStreaming() async {
        await promptPipeline.stopStreaming()
    }

    func uploadImages(_ images: [UIImage], compress: Bool = true) async {
        await promptPipeline.uploadImages(images, compress: compress)
    }

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        await promptPipeline.uploadImage(image, compress: compress)
    }

    func retryUploadStagedImage(_ item: StagedImageAttachment) async {
        await promptPipeline.retryUploadStagedImage(item)
    }

    func uploadFiles(from urls: [URL], compressImages: Bool = true) async {
        await promptPipeline.uploadFiles(from: urls, compressImages: compressImages)
    }

    func retryUploadStagedFile(_ item: StagedFileAttachment) async {
        await promptPipeline.retryUploadStagedFile(item)
    }

    // MARK: - Agent Controls, Approvals, Notifications & Cron Facade

    func setBackgroundNotificationsEnabled(_ enabled: Bool) async {
        await controlCoordinator.setBackgroundNotificationsEnabled(enabled)
    }

    func refreshModels(refresh: Bool = false) async {
        await controlCoordinator.refreshModels(refresh: refresh)
    }

    func selectModel(
        provider: String,
        model: String,
        setAsGlobalDefault: Bool = false,
        confirmExpensive: Bool = false
    ) async {
        await controlCoordinator.selectModel(
            provider: provider,
            model: model,
            setAsGlobalDefault: setAsGlobalDefault,
            confirmExpensive: confirmExpensive
        )
    }

    func setReasoningEffort(_ level: ReasoningEffortLevel) async {
        await controlCoordinator.setReasoningEffort(level)
    }

    func applyApprovalMode(_ mode: ApprovalModeOption) async {
        await controlCoordinator.applyApprovalMode(mode)
    }

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        await controlCoordinator.respondApproval(request, choice: choice)
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        await controlCoordinator.respondClarify(request, answers: answers)
    }

    func refreshCronJobs() async {
        await controlCoordinator.refreshCronJobs()
    }

    func toggleCronJob(_ job: CronJobItem) async {
        await controlCoordinator.toggleCronJob(job)
    }

    func triggerCronJob(_ job: CronJobItem) async {
        await controlCoordinator.triggerCronJob(job)
    }
}

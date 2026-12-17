import Foundation
import SwiftUI
import UIKit

enum ComposerOverlay: Equatable {
    case none
    case modelPicker
    case actions
    case permissions
}

enum SidebarTab: String, CaseIterable {
    case active = "工作区"
    case archived = "已归档"
}

enum HomeMode: String, CaseIterable {
    case work = "工作"
    case chat = "对话"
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
        static let approvalMode = "hermesgo.approvalMode.v1"
    }

    // MARK: - Services
    let http = HermesHTTPClient()
    let ws = HermesWebSocketClient()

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
    @Published var homeMode: HomeMode = .work
    @Published var isSettingsPresented: Bool = false
    @Published var isServerSetupPresented: Bool = false
    @Published var isCronSheetPresented: Bool = false
    @Published var activeOverlay: ComposerOverlay = .none
    @Published var toastMessage: String?

    // MARK: - Sessions
    @Published var sessions: [SessionSummary] = []
    @Published var archivedSessions: [SessionSummary] = []
    @Published var selectedSessionId: String? // stored id
    @Published var activeRuntimeSessionId: String? // runtime ws session id
    @Published var isLoadingSessions: Bool = false
    @Published var isLoadingMessages: Bool = false
    @Published var sessionSearchText: String = ""
    @Published var pinnedSessionIds: Set<String> = []
    @Published var expandedWorkspaces: Set<String> = ["默认工作区"]

    // MARK: - Chat State
    @Published var messages: [ChatMessage] = []
    @Published var composerText: String = ""
    @Published var isStreaming: Bool = false
    @Published var statusLine: String?
    @Published var usage: SessionUsage = SessionUsage()
    @Published var pendingApprovals: [PendingApprovalRequest] = []
    @Published var pendingClarifies: [PendingClarifyRequest] = []
    @Published var isUploadingAttachment: Bool = false
    @Published var stagedImagePaths: [String] = []
    @Published var selectedWorkspaceCwd: String = ""

    // MARK: - Models
    @Published var modelProviders: [ModelProviderGroup] = []
    @Published var currentModel: String = ""
    @Published var currentProvider: String = ""
    @Published var isLoadingModels: Bool = false
    @Published var modelSearchText: String = ""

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

    // Internal timers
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
        if let slash = currentModel.lastIndex(of: "/") {
            return String(currentModel[currentModel.index(after: slash)...])
        }
        return currentModel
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
        } else if let server = activeServer {
            Task { await connect(to: server) }
        } else {
            isServerSetupPresented = true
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
        if let rawApproval = defaults.string(forKey: Keys.approvalMode),
           let mode = ApprovalModeOption(rawValue: rawApproval) {
            approvalMode = mode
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

    func showToast(_ message: String, duration: Double = 2.6) {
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
            Task { await connect(to: profile, overrideSecret: secret.isEmpty ? nil : secret) }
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

    func connect(to profile: ServerProfile, overrideSecret: String? = nil) async {
        reconnectTask?.cancel()
        reconnectAttempt = 0
        ws.disconnect(notify: false)

        guard let baseURL = profile.normalizedBaseURL else {
            connectionState = .error("服务器地址无效")
            return
        }

        let secret = overrideSecret ?? KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        activeServerId = profile.id
        saveServers()
        connectionState = .connecting
        http.configure(baseURL: baseURL, authMode: profile.authMode, secret: secret, profileName: profile.profileName)

        do {
            let (health, ms) = try await http.checkHealth()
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
            connectionState = .connected(version: serverVersion)
            isServerSetupPresented = false

            await refreshSessions()
            await refreshModels()
            if let existing = selectedSessionId {
                await openSession(id: existing)
            }
        } catch {
            connectionState = .error(error.localizedDescription)
            showToast(error.localizedDescription)
        }
    }

    func disconnect() {
        reconnectTask?.cancel()
        ws.disconnect(notify: false)
        connectionState = .disconnected
        latencyMs = nil
        activeRuntimeSessionId = nil
    }

    private func scheduleReconnect() {
        guard !isDemoMode, let server = activeServer else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        let delay = min(30.0, pow(1.8, Double(min(reconnectAttempt, 6))))
        connectionState = .connecting
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            await self.connect(to: server)
        }
    }

    // MARK: - Sessions & Messages

    func refreshSessions() async {
        guard !isDemoMode else { return }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            async let active = http.fetchSessions(archived: "exclude", limit: 100)
            async let archived = http.fetchSessions(archived: "only", limit: 50)
            sessions = try await active
            archivedSessions = (try? await archived) ?? []
            if expandedWorkspaces.isEmpty || expandedWorkspaces == ["默认工作区"] {
                if let first = groupedWorkspaces.first {
                    expandedWorkspaces.insert(first.name)
                }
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
        messages = []
        isStreaming = false
        statusLine = nil
        pendingApprovals = []
        pendingClarifies = []
        lastStreamMessageId = nil
        usage = SessionUsage(model: currentModel, provider: currentProvider)
        if let cwd = cwd {
            selectedWorkspaceCwd = cwd
        }
    }

    func openSession(id: String) async {
        activeOverlay = .none
        isDrawerOpen = false
        selectedSessionId = id
        pendingApprovals = []
        pendingClarifies = []
        statusLine = nil
        lastStreamMessageId = nil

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
            if let m = summary.model, !m.isEmpty { currentModel = m }
            if let cwd = summary.cwd { selectedWorkspaceCwd = cwd }
            usage.inputTokens = summary.inputTokens ?? 0
            usage.outputTokens = summary.outputTokens ?? 0
            usage.totalTokens = (summary.inputTokens ?? 0) + (summary.outputTokens ?? 0)
            usage.calls = summary.toolCallCount ?? 0
        }

        // Resume on WebSocket so live turns & follow-ups work seamlessly
        guard ws.isConnected else { return }
        do {
            var params: [String: Any] = [
                "session_id": id,
                "inline_images": false,
                "omit_messages": true
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "session.resume", params: params, timeoutSeconds: 20)
            if let runtimeId = res["session_id"] as? String {
                activeRuntimeSessionId = runtimeId
            }
            if let info = res["info"] as? [String: Any] {
                applySessionLiveInfo(info)
            }
        } catch {
            // Keep read-only history visible if resume fails transiently
            activeRuntimeSessionId = nil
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
            if archived {
                if let item = sessions.first(where: { $0.id == session.id }) {
                    sessions.removeAll(where: { $0.id == session.id })
                    var copy = item
                    copy.archived = true
                    archivedSessions.insert(copy, at: 0)
                }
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
        guard !trimmed.isEmpty || !stagedImagePaths.isEmpty else { return }
        activeOverlay = .none

        let outgoingText = trimmed
        let attached = stagedImagePaths
        composerText = ""
        stagedImagePaths = []

        // Handle slash commands via slash.exec
        if outgoingText.hasPrefix("/") && attached.isEmpty {
            await executeSlashCommand(outgoingText)
            return
        }

        if isDemoMode {
            simulateDemoReply(for: outgoingText)
            return
        }

        guard ws.isConnected else {
            showToast("当前未连接到 Hermes")
            composerText = outgoingText
            return
        }

        // Ensure we have a live runtime session
        guard let runtimeId = await ensureLiveSession() else {
            composerText = outgoingText
            return
        }

        // Attach staged images via /image before prompt.submit
        for path in attached {
            _ = try? await ws.request(method: "slash.exec", params: [
                "session_id": runtimeId,
                "command": "/image \(path)"
            ], timeoutSeconds: 10)
        }

        // Optimistic user bubble
        messages.append(ChatMessage(
            role: .user,
            text: outgoingText.isEmpty ? "[已发送 \(attached.count) 张图片]" : outgoingText,
            attachments: attached.map { ($0 as NSString).lastPathComponent }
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
                "text": outgoingText
            ]
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "prompt.submit", params: params, timeoutSeconds: 20)
            if let status = res["status"] as? String, status == "queued" {
                showToast("已加入队列，当前步骤结束后自动执行")
            }
            await refreshSessions()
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
            await refreshSessions()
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
            _ = try await ws.request(method: "session.interrupt", params: ["session_id": runtimeId], timeoutSeconds: 10)
            statusLine = "正在中断..."
        } catch {
            showToast("中断失败: \(error.localizedDescription)")
        }
    }

    private func ensureLiveSession() async -> String? {
        if let existing = activeRuntimeSessionId {
            return existing
        }
        do {
            var params: [String: Any] = [
                "source": "hermes-go"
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
            if let profile = activeServer?.profileName, !profile.isEmpty {
                params["profile"] = profile
            }
            let res = try await ws.request(method: "session.create", params: params, timeoutSeconds: 20)
            guard let runtimeId = res["session_id"] as? String else { return nil }
            let storedId = (res["stored_session_id"] as? String) ?? runtimeId
            activeRuntimeSessionId = runtimeId
            selectedSessionId = storedId
            if let info = res["info"] as? [String: Any] {
                applySessionLiveInfo(info)
            }
            return runtimeId
        } catch {
            showToast("创建会话失败: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Image Upload

    func uploadImage(_ image: UIImage, compress: Bool = true) async {
        let quality: CGFloat = compress ? 0.72 : 0.95
        guard let data = image.jpegData(compressionQuality: quality) else { return }
        if isDemoMode {
            stagedImagePaths.append("photo_\(stagedImagePaths.count + 1).jpg")
            showToast("已添加图片附件（演示）")
            return
        }
        isUploadingAttachment = true
        defer { isUploadingAttachment = false }
        do {
            let filename = "ios_\(Int(Date().timeIntervalSince1970)).jpg"
            let path = try await http.uploadChatImage(data: data, filename: filename, mimeType: "image/jpeg")
            stagedImagePaths.append(path)
            showToast("图片已上传，发送消息时附带")
        } catch {
            showToast("图片上传失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Models

    func refreshModels(refresh: Bool = false) async {
        guard !isDemoMode else { return }
        isLoadingModels = true
        defer { isLoadingModels = false }
        do {
            let res = try await http.fetchModelOptions(refresh: refresh)
            modelProviders = res.providers.filter { !$0.models.isEmpty }
            if let m = res.model, !m.isEmpty, currentModel.isEmpty {
                currentModel = m
            }
            if let p = res.provider, !p.isEmpty, currentProvider.isEmpty {
                currentProvider = p
            }
        } catch {
            // Non-fatal
        }
    }

    func selectModel(provider: String, model: String) async {
        currentProvider = provider
        currentModel = model
        usage.model = model
        usage.provider = provider
        activeOverlay = .none

        if isDemoMode {
            showToast("已切换模型: \(model)")
            return
        }

        // Update default for new sessions + hot-swap active session if running
        Task {
            try? await http.setDefaultModel(provider: provider, model: model)
        }
        if let runtimeId = activeRuntimeSessionId, ws.isConnected {
            let target = provider.isEmpty ? model : "\(provider):\(model)"
            _ = try? await ws.request(method: "slash.exec", params: [
                "session_id": runtimeId,
                "command": "/model \(target)"
            ], timeoutSeconds: 15)
        }
        showToast("已切换为 \(currentModelShortName)")
    }

    func applyApprovalMode(_ mode: ApprovalModeOption) async {
        approvalMode = mode
        activeOverlay = .none
        if isDemoMode {
            showToast("权限模式: \(mode.shortLabel)")
            return
        }
        if let runtimeId = activeRuntimeSessionId, ws.isConnected {
            let cmd = (mode == .yolo) ? "/yolo on" : "/yolo off"
            _ = try? await ws.request(method: "slash.exec", params: [
                "session_id": runtimeId,
                "command": cmd
            ], timeoutSeconds: 10)
        }
        showToast("已切换为 \(mode.shortLabel)")
    }

    // MARK: - Approvals & Clarify Responses

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        pendingApprovals.removeAll(where: { $0.id == request.id })
        if isDemoMode {
            showToast("审批已提交: \(choice)")
            return
        }
        await ws.respondToServerRequest(rpcId: request.rpcId, result: ["choice": choice])
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        pendingClarifies.removeAll(where: { $0.id == request.id })
        if isDemoMode {
            showToast("已提交回答")
            return
        }
        await ws.respondToServerRequest(rpcId: request.rpcId, result: [
            "answers": answers,
            "outcome": "submitted"
        ])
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
                if self.connectionState.isConnected {
                    self.scheduleReconnect()
                }
            }
        }
        ws.onEvent = { [weak self] type, sessionId, payload in
            Task { @MainActor in
                self?.handleWSEvent(type: type, sessionId: sessionId, payload: payload)
            }
        }
        ws.onServerRequest = { [weak self] rpcId, method, params in
            Task { @MainActor in
                self?.handleWSServerRequest(rpcId: rpcId, method: method, params: params)
            }
        }
    }

    private func isEventForCurrentSession(_ sessionId: String?) -> Bool {
        guard let sid = sessionId, !sid.isEmpty else { return true }
        return sid == activeRuntimeSessionId || sid == selectedSessionId
    }

    private func handleWSEvent(type: String, sessionId: String?, payload: [String: Any]) {
        if type == "sessions.changed" {
            Task { await refreshSessions() }
            return
        }
        if type == "gateway.ready" {
            reconnectAttempt = 0
            connectionState = .connected(version: serverVersion)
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
                statusLine = "正在深度思考..."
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
                messages[idx].tokenCount = usage.totalTokens > 0 ? usage.totalTokens : nil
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

    private func handleWSServerRequest(rpcId: AnyCodableValue, method: String, params: [String: Any]) {
        let sessionId = (params["session_id"] as? String) ?? activeRuntimeSessionId ?? ""
        let idStr = rpcId.stringValue ?? UUID().uuidString

        switch method {
        case "approval":
            let req = PendingApprovalRequest(
                id: idStr,
                rpcId: rpcId,
                sessionId: sessionId,
                requestId: (params["request_id"] as? String) ?? idStr,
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
                let req = PendingClarifyRequest(id: idStr, rpcId: rpcId, sessionId: sessionId, questions: questions)
                pendingClarifies.append(req)
            }

        default:
            break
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
        if let calls = dict["calls"] as? Int ?? dict["api_calls"] as? Int { usage.calls = calls }
        if let inp = dict["input"] as? Int ?? dict["input_tokens"] as? Int { usage.inputTokens = inp }
        if let out = dict["output"] as? Int ?? dict["output_tokens"] as? Int { usage.outputTokens = out }
        if let total = dict["total"] as? Int ?? dict["total_tokens"] as? Int { usage.totalTokens = total }
        if let used = dict["context_used"] as? Int ?? dict["context_tokens"] as? Int { usage.contextUsed = used }
        if let max = dict["context_max"] as? Int { usage.contextMax = max }
        if let pct = dict["context_percent"] as? Int { usage.contextPercent = pct }
        if let cache = dict["cache_hit_pct"] as? Int { usage.cacheHitPct = cache }
        if let tps = dict["avg_tps"] as? Double { usage.avgTPS = tps }
        if let cost = dict["cost_usd"] as? Double { usage.costUSD = cost }
    }

    private func applySessionLiveInfo(_ info: [String: Any]) {
        if let m = info["model"] as? String, !m.isEmpty { currentModel = m }
        if let p = info["provider"] as? String, !p.isEmpty { currentProvider = p }
        if let cwd = info["cwd"] as? String, !cwd.isEmpty { selectedWorkspaceCwd = cwd }
        if let running = info["running"] as? Bool { isStreaming = running }
        if let yolo = info["yolo"] as? Bool {
            approvalMode = yolo ? .yolo : .smart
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
        currentModel = "gemini-4-carbon"
        currentProvider = "vertex"
        currentUserDisplay = "admin"
        selectedWorkspaceCwd = "/srv/workspace/ops"

        modelProviders = [
            ModelProviderGroup(
                slug: "nous",
                name: "Nous Research",
                models: ["hermes-4-405b", "hermes-4-70b"],
                isCurrent: false,
                authenticated: true,
                featuredModels: ["hermes-4-405b"]
            ),
            ModelProviderGroup(
                slug: "deepseek",
                name: "DeepSeek",
                models: ["DeepSeek-V4.1-Flash", "DeepSeek-V4-Pro"],
                isCurrent: false,
                authenticated: true,
                featuredModels: ["DeepSeek-V4.1-Flash"]
            ),
            ModelProviderGroup(
                slug: "vertex",
                name: "Google Vertex AI",
                models: ["gemini-4-carbon", "gemini-3.8-flash", "gemini-4-neon"],
                isCurrent: true,
                authenticated: true,
                featuredModels: ["gemini-4-carbon"]
            )
        ]

        sessions = [
            SessionSummary(
                id: "demo-1",
                title: "研究 | 家庭 NAS 上 Hermes 与 dsh 代理架构",
                preview: "把它们列在一张表里看就不会混了",
                source: "hermes-go",
                model: "gemini-4-carbon",
                startedAt: now - 7200,
                lastActive: now - 120,
                messageCount: 6,
                toolCallCount: 4,
                inputTokens: 98000,
                outputTokens: 27000,
                isActive: false,
                cwd: "/srv/workspace/ops",
                pinned: true,
                unread: false,
                archived: false
            ),
            SessionSummary(
                id: "demo-2",
                title: "巡检 | 每日 NAS 容器内存与磁盘水位",
                preview: "内存占用 3.3 GiB，全部容器正常",
                source: "cron",
                model: "gemini-3.8-flash",
                startedAt: now - 14400,
                lastActive: now - 7200,
                messageCount: 4,
                toolCallCount: 2,
                inputTokens: 12000,
                outputTokens: 3200,
                isActive: true,
                cwd: "/srv/workspace/ops",
                pinned: false,
                unread: true,
                archived: false
            ),
            SessionSummary(
                id: "demo-3",
                title: "功能 | HermesGo iOS 15.4 原生客户端适配",
                preview: "已完成纯 SwiftUI iOS 15 底座搭建",
                source: "hermes-go",
                model: "gemini-4-carbon",
                startedAt: now - 54000,
                lastActive: now - 54000,
                messageCount: 12,
                toolCallCount: 9,
                inputTokens: 210000,
                outputTokens: 42000,
                isActive: false,
                cwd: "/srv/workspace/HermesGo",
                pinned: false,
                unread: false,
                archived: false
            ),
            SessionSummary(
                id: "demo-4",
                title: "Docker | 配置 Nginx 反代与 WireGuard 路由",
                preview: "已保留 DOMAIN-SUFFIX 直连规则",
                source: "webapp",
                model: "DeepSeek-V4-Pro",
                startedAt: now - 64800,
                lastActive: now - 64800,
                messageCount: 8,
                toolCallCount: 5,
                inputTokens: 45000,
                outputTokens: 11000,
                isActive: false,
                cwd: "/srv/docker",
                pinned: false,
                unread: false,
                archived: false
            )
        ]

        archivedSessions = [
            SessionSummary(
                id: "demo-arch-1",
                title: "历史 | Vaultwarden 证书续期脚本",
                preview: "已归档",
                source: "cli",
                model: "DeepSeek-V4-Pro",
                startedAt: now - 864000,
                lastActive: now - 864000,
                messageCount: 6,
                cwd: "/srv/docker",
                archived: true
            )
        ]

        expandedWorkspaces = ["ops", "HermesGo"]
        pinnedSessionIds = ["demo-1"]

        cronJobs = [
            CronJobItem(
                id: "cron-1",
                name: "夜间 Hermes 内存巡检",
                schedule: "每天 04:00",
                prompt: "检查 hermes-gateway 与 Docker 容器内存占用",
                enabled: true,
                paused: false,
                lastRunAt: now - 36000,
                nextRunAt: now + 50400,
                lastStatus: "success"
            ),
            CronJobItem(
                id: "cron-2",
                name: "磁盘健康 SMART 摘要",
                schedule: "每周日 09:00",
                prompt: "汇总主存储阵列的 SMART 状态",
                enabled: true,
                paused: true,
                lastRunAt: now - 259200,
                nextRunAt: now + 345600,
                lastStatus: "success"
            )
        ]

        // Start on the empty home view or active chat depending on launch arg
        if ProcessInfo.processInfo.arguments.contains("--uitest-chat") {
            selectedSessionId = "demo-1"
            loadDemoMessages(for: "demo-1")
        }
    }

    private func loadDemoMessages(for id: String) {
        let baseDate = Date().addingTimeInterval(-300)
        usage = SessionUsage(
            model: "gemini-4-carbon",
            provider: "vertex",
            turns: 3,
            calls: 14,
            inputTokens: 980_000,
            outputTokens: 220_000,
            totalTokens: 1_200_000,
            contextUsed: 24_000,
            contextMax: 200_000,
            contextPercent: 12,
            cacheHitPct: 70,
            avgTPS: 126
        )

        messages = [
            ChatMessage(
                id: "m-1",
                role: .user,
                text: "帮我检查一下 NAS 上 Hermes Gateway 的运行状态，并整理一下手机端直连方案对比。",
                timestamp: baseDate
            ),
            ChatMessage(
                id: "m-2",
                role: .assistant,
                text: """
                已完成 NAS 实时核查，服务运行正常：

                - `hermes-gateway.service` 监听在 `0.0.0.0:9120`，版本为 `1.0.6`，延迟仅 `3 ms`。
                - 在外地通过 WireGuard 回家后直接访问内网地址即可，无需公网转发或中转打洞。

                ## 1. 手机端接入方案对比

                把三种方案列在一张表里看就不会混了：

                | 方案 | 最低系统 | 说明 |
                | --- | --- | --- |
                | 方案 A：桌面端套壳 | iOS 15.0 | WKWebView 打包前端，触控一般 |
                | 方案 B：社区原生降级 | iOS 18.0 | 强依赖新 API，改造成本高 |
                | 方案 C：HermesGo 原生 | iOS 15.0 | 纯 SwiftUI 底座，巨魔直装（推荐） |

                ```bash
                curl -s http://192.168.1.10:9120/api/health
                # {"ok":true,"version":"1.0.6","auth_required":true}
                ```

                接下来只需要在 **HermesGo** 里填入你的 NAS 内网地址和账号密码，就能通过 `/api/ws` 享受原生级流式对话体验。
                """,
                reasoning: "用户已打通 WireGuard 内网互通，优先验证 9120 端口健康状态与鉴权方式，避免引入不必要的公网中转层。",
                toolCalls: [
                    ToolCallItem(
                        id: "tc-1",
                        name: "terminal",
                        argsSummary: "systemctl --user status hermes-gateway --no-pager",
                        rawArgs: "{\"command\": \"systemctl --user status hermes-gateway --no-pager\"}",
                        status: .completed,
                        durationSeconds: 0.42,
                        summary: "active (running) · 184.2M memory",
                        resultText: "● hermes-gateway.service - Hermes Agent Gateway\n   Active: active (running) since Thu 2026-12-17 04:00:02 CST\n   Memory: 184.2M",
                        inlineDiff: nil,
                        progressPercent: nil,
                        progressMessage: nil
                    )
                ],
                timestamp: baseDate.addingTimeInterval(24),
                tokenCount: 125_000
            )
        ]

        if ProcessInfo.processInfo.arguments.contains("--uitest-approval") {
            pendingApprovals = [
                PendingApprovalRequest(
                    id: "req-1",
                    rpcId: .int(99),
                    sessionId: id,
                    requestId: "apr-1",
                    kind: "command",
                    command: "systemctl --user restart hermes-gateway.service",
                    description: "重启 NAS 上的 Hermes Gateway 服务以应用新配置",
                    path: nil,
                    host: nil,
                    risk: "将短暂中断正在进行的会话约 2 秒",
                    choices: ["once", "session", "deny"]
                )
            ]
        }
    }

    private func simulateDemoReply(for text: String) {
        if selectedSessionId == nil {
            selectedSessionId = "demo-1"
        }
        messages.append(ChatMessage(role: .user, text: text))
        let reply = ChatMessage(
            role: .assistant,
            text: "收到你的消息：「\(text)」。当前处于 UI 演示模式，连接真实 NAS 后将通过 `/api/ws` 实时流式返回结果。",
            tokenCount: 1240
        )
        messages.append(reply)
        updateTurnCount()
    }
}

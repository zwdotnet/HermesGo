import AgentAppCore
import Foundation

/// Owns model catalog/selection, reasoning effort & approval mode mutations,
/// approval/clarify responses, background notification quick-reply handling, and cron jobs.
@MainActor
final class AgentControlCoordinator {
    private weak var store: AppStore?
    private var modelSelectionToken: UInt64 = 0

    func attach(to store: AppStore) {
        self.store = store
    }

    // MARK: - Background Notifications & Quick Approval Reply

    func setBackgroundNotificationsEnabled(_ enabled: Bool) async {
        guard let store = store else { return }
        if !enabled {
            store.preferences.backgroundNotificationsEnabled = false
            return
        }
        if store.isDemoMode {
            store.preferences.backgroundNotificationsEnabled = true
            store.showToast("已开启后台通知与审批回包")
            return
        }
        let granted = await NotificationActionManager.shared.requestAuthorizationIfNeeded()
        if granted {
            store.preferences.backgroundNotificationsEnabled = true
            store.showToast("已开启后台通知与审批回包")
        } else {
            store.preferences.backgroundNotificationsEnabled = false
            store.showToast("请在系统设置中允许 \(AgentAppIdentity.current.appName) 通知权限")
        }
    }

    func handleBackgroundNotificationApproval(
        context: ApprovalNotificationContext,
        choice: String
    ) async {
        guard let store = store else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentApprovalReply")
        defer {
            if !store.timeline.isStreaming && store.sessionList.runningSessionIds.isEmpty && !store.timeline.isAwaitingInteractiveInput {
                NotificationActionManager.shared.endBackgroundGraceTask()
            }
        }

        // 1. Validate that the selected quick-action is explicitly permitted for this approval request
        if !context.choices.isEmpty && !context.choices.contains(choice) {
            await store.sessionCoordinator.openSessionFromNotification(
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            store.showToast("该审批仅支持 \(context.choices.joined(separator: "/"))，请在界面确认")
            return
        }

        // 2. Verify host identity matches; never send an approval reply to a different active server
        if !context.serverId.isEmpty && context.serverId != store.connection.activeServerKey {
            await store.sessionCoordinator.openSessionFromNotification(
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            store.showToast("已切换至对应主机，请重新确认审批请求")
            return
        }

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: false, silentToast: true)
        }
        guard store.backend.isConnected else {
            store.showToast("当前未连接到服务器，请打开会话重试审批")
            return
        }

        // 3. Match live pending record by server + session + approvalId
        if let existing = store.timeline.pendingApprovals.first(where: { req in
            let idMatches = (req.id == context.approvalId || req.promptId == context.approvalId)
            let serverMatches = (req.serverId == nil || context.serverId.isEmpty || req.serverId == context.serverId)
            let sessionMatches = (context.sessionId.isEmpty || req.sessionId == context.sessionId)
            return idMatches && serverMatches && sessionMatches
        }) {
            guard existing.choices.contains(choice) else {
                await store.sessionCoordinator.openSessionFromNotification(
                    serverId: context.serverId,
                    sessionId: context.sessionId
                )
                store.showToast("该审批不支持此选项，请在会话中确认")
                return
            }
            await respondApproval(existing, choice: choice)
            return
        }

        // 4. In-memory record missing (e.g. process restarted or connection dropped):
        // Legacy JSON-RPC requests cannot be replayed across a new socket; open the session for re-confirmation.
        guard context.isCanonical,
              !context.sessionId.isEmpty,
              let expectedGen = context.executionGeneration else {
            NotificationActionManager.shared.clearPendingApprovalNotification(
                approvalId: context.approvalId,
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            await store.sessionCoordinator.openSessionFromNotification(
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            store.showToast("原审批连接上下文已失效，请在会话中确认最新状态")
            return
        }

        // Re-verify against authoritative `session.resume` before dispatching a canonical approval reply
        let effectiveProfile = context.profileName.isEmpty
            ? store.connection.activeServer?.profileName
            : context.profileName
        do {
            let resumed = try await store.backend.resumeSession(
                sessionId: context.sessionId,
                profileName: effectiveProfile,
                timeoutSeconds: 12
            )
            guard let matchedPrompt = resumed.prompts.first(where: { p in
                let pid = (p["prompt_id"] as? String) ?? (p["request_id"] as? String)
                return pid == context.approvalId
            }) else {
                NotificationActionManager.shared.clearPendingApprovalNotification(
                    approvalId: context.approvalId,
                    serverId: context.serverId,
                    sessionId: context.sessionId
                )
                await store.sessionCoordinator.openSessionFromNotification(
                    serverId: context.serverId,
                    sessionId: context.sessionId
                )
                store.showToast("该审批请求已过期或已处理")
                return
            }
            let promptChoices = (matchedPrompt["choices"] as? [String]) ?? context.choices
            let promptGen = (matchedPrompt["execution_generation"] as? Int) ?? resumed.executionGeneration ?? expectedGen
            guard promptChoices.contains(choice), promptGen == expectedGen else {
                await store.sessionCoordinator.openSessionFromNotification(
                    serverId: context.serverId,
                    sessionId: context.sessionId
                )
                store.showToast("审批状态已更新，请在会话界面重新确认")
                return
            }
            let verified = PendingApprovalRequest(
                id: context.approvalId,
                rpcId: nil,
                promptId: context.approvalId,
                executionGeneration: promptGen,
                sessionId: resumed.runtimeSessionId,
                kind: "command",
                command: (matchedPrompt["command"] as? String) ?? "",
                description: (matchedPrompt["description"] as? String) ?? "",
                path: matchedPrompt["path"] as? String,
                host: matchedPrompt["host"] as? String,
                risk: matchedPrompt["risk"] as? String,
                choices: promptChoices,
                serverId: context.serverId,
                profileName: effectiveProfile
            )
            try await store.backend.respondApproval(
                request: verified,
                choice: choice,
                fallbackGeneration: promptGen,
                profileName: effectiveProfile
            )
            NotificationActionManager.shared.clearPendingApprovalNotification(
                approvalId: context.approvalId,
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            store.streamEngine.touchStreamActivity()
        } catch {
            await store.sessionCoordinator.openSessionFromNotification(
                serverId: context.serverId,
                sessionId: context.sessionId
            )
            store.showToast("快捷审批提交失败: \(error.localizedDescription)")
        }
    }

    func resolveNotificationSessionId(for sessionId: String) -> String {
        guard let store = store else { return sessionId }
        if !sessionId.isEmpty,
           sessionId == store.timeline.activeRuntimeSessionId,
           let selected = store.sessionList.selectedSessionId,
           !selected.isEmpty {
            return selected
        }
        if !sessionId.isEmpty {
            return sessionId
        }
        return store.sessionList.selectedSessionId ?? ""
    }

    static func formatClarifyNotificationSummary(_ questions: [ClarifyQuestionItem]) -> String {
        let cleaned = questions
            .map { $0.question.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = cleaned.first else { return "" }
        if cleaned.count == 1 {
            return first
        }
        return "(\(cleaned.count) 个问题) \(first)"
    }

    func postBackgroundClarifyIfNeeded(_ req: PendingClarifyRequest) {
        guard let store = store,
              store.isInBackground,
              store.preferences.backgroundNotificationsEnabled else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentClarifyWait")
        let targetSid = resolveNotificationSessionId(for: req.sessionId)
        let title = store.sessionList.sessions.first(where: { $0.id == targetSid || $0.id == req.sessionId })?.displayTitle
            ?? store.sessionList.selectedSession?.displayTitle
            ?? AgentAppIdentity.current.appName
        let summary = Self.formatClarifyNotificationSummary(req.questions)
        NotificationActionManager.shared.postClarifyNotification(
            serverId: req.serverId ?? store.connection.activeServerKey,
            sessionId: targetSid,
            clarifyId: req.promptId ?? req.id,
            sessionTitle: title,
            questionSummary: summary
        )
    }

    func postBackgroundApprovalIfNeeded(_ req: PendingApprovalRequest) {
        guard let store = store,
              store.isInBackground,
              store.preferences.backgroundNotificationsEnabled else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentApprovalWait")
        let title = store.sessionList.sessions.first(where: { $0.id == req.sessionId })?.displayTitle
            ?? store.sessionList.selectedSession?.displayTitle
            ?? AgentAppIdentity.current.appName
        let detail = !req.command.isEmpty ? req.command : (req.path ?? req.host ?? req.description)
        let ctx = ApprovalNotificationContext(
            serverId: req.serverId ?? store.connection.activeServerKey,
            profileName: req.profileName ?? (store.connection.activeServer?.profileName ?? ""),
            sessionId: req.sessionId,
            approvalId: req.promptId ?? req.id,
            executionGeneration: req.executionGeneration,
            choices: req.choices,
            isCanonical: req.promptId != nil
        )
        NotificationActionManager.shared.postApprovalNotification(
            context: ctx,
            sessionTitle: title,
            commandSummary: detail
        )
    }

    // MARK: - Models, Reasoning Effort & Approval Mode

    func refreshModels(refresh: Bool = false) async {
        guard let store = store, !store.isDemoMode else { return }
        let targetServerKey = store.connection.activeServerKey
        store.modelConfig.isLoadingModels = true
        defer { store.modelConfig.isLoadingModels = false }
        async let optionsTask = store.backend.fetchModelOptions(refresh: refresh)
        async let prefsTask = store.backend.fetchUIPreferences()

        if let prefs = try? await prefsTask, store.connection.activeServerKey == targetServerKey {
            store.modelConfig.visibleModelKeys = prefs.visibleModelKeys
            store.modelConfig.modelEffortPresets = prefs.modelEffortPresets
        }
        do {
            let res = try await optionsTask
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.modelConfig.modelProviders = res.providers.filter { !$0.models.isEmpty }
            if store.modelConfig.currentModel.isEmpty, let m = res.model, !m.isEmpty {
                store.modelConfig.currentModel = m
                if let p = res.provider, !p.isEmpty {
                    store.modelConfig.currentProvider = p
                }
            } else if store.modelConfig.currentProvider.isEmpty && !store.modelConfig.currentModel.isEmpty {
                if let match = store.modelConfig.modelProviders.first(where: { $0.models.contains(store.modelConfig.currentModel) }) {
                    store.modelConfig.currentProvider = match.slug
                }
            }
            store.modelConfig.clampReasoningEffortToCurrentModel()
        } catch {
            // Non-fatal
        }
    }

    func selectModel(
        provider: String,
        model: String,
        setAsGlobalDefault: Bool = false,
        confirmExpensive: Bool = false
    ) async {
        guard let store = store else { return }
        let prevProvider = store.modelConfig.currentProvider
        let prevModel = store.modelConfig.currentModel
        let prevEffort = store.modelConfig.reasoningEffort

        modelSelectionToken &+= 1
        let myToken = modelSelectionToken
        let targetServerKey = store.connection.activeServerKey
        let targetContextId = store.sessionCoordinator.activeConversationContextId
        let capturedSelectedSessionId = store.sessionList.selectedSessionId

        store.modelConfig.currentProvider = provider
        store.modelConfig.currentModel = model
        store.timeline.usage.model = model
        store.timeline.usage.provider = provider

        if let presetRaw = store.modelConfig.modelEffortPresets["\(provider)::\(model)"],
           let preset = ReasoningEffortLevel.parse(presetRaw) {
            store.modelConfig.reasoningEffort = preset
        }
        store.modelConfig.clampReasoningEffortToCurrentModel()
        let selectedEffort = store.modelConfig.currentModelSupportsReasoning
            ? store.modelConfig.reasoningEffort.rawValue
            : nil

        if store.isDemoMode {
            store.showToast(setAsGlobalDefault
                ? "默认模型已设为 \(ModelConfigStore.shortModelName(model))"
                : "已切换: \(ModelConfigStore.shortModelName(model))")
            return
        }

        func rollbackIfCurrent() {
            guard self.modelSelectionToken == myToken,
                  store.connection.activeServerKey == targetServerKey,
                  store.sessionCoordinator.activeConversationContextId == targetContextId else {
                return
            }
            store.modelConfig.currentProvider = prevProvider
            store.modelConfig.currentModel = prevModel
            store.timeline.usage.provider = prevProvider
            store.timeline.usage.model = prevModel
            store.modelConfig.reasoningEffort = prevEffort
        }

        // 1. Explicit global default mutation ONLY when user explicitly chose "设为默认"
        if setAsGlobalDefault {
            do {
                try await store.backend.setDefaultModel(
                    provider: provider,
                    model: model,
                    confirmExpensive: confirmExpensive
                )
                guard modelSelectionToken == myToken, store.connection.activeServerKey == targetServerKey else { return }
                store.showToast("服务器默认模型已设为 \(ModelConfigStore.shortModelName(model))")
            } catch {
                rollbackIfCurrent()
                let desc = error.localizedDescription
                if !confirmExpensive && (desc.lowercased().contains("expensive") || desc.contains("confirm_expensive")) {
                    store.showToast("该模型为高费用模型，请再次点击确认设为默认")
                } else {
                    store.showToast("保存默认模型失败: \(desc)")
                }
            }
            return
        }

        // 2. Saved session selected: wait for runtime attachment if still resuming; NEVER silently overwrite global default
        if let selectedSid = capturedSelectedSessionId {
            guard store.backend.isConnected else {
                rollbackIfCurrent()
                store.showToast("当前未连接到服务器，无法切换会话模型")
                return
            }
            var runtimeId = store.timeline.activeRuntimeSessionId
            if runtimeId == nil {
                runtimeId = await store.sessionCoordinator.attachRuntimeSession(storedId: selectedSid, showError: false)
            }
            guard modelSelectionToken == myToken,
                  store.connection.activeServerKey == targetServerKey,
                  store.sessionCoordinator.activeConversationContextId == targetContextId else {
                return
            }
            guard let liveRuntimeId = runtimeId, store.backend.isConnected else {
                rollbackIfCurrent()
                store.showToast("会话尚未恢复就绪，请稍后重试切换模型")
                return
            }
            do {
                let updated = try await store.backend.mutateSessionModel(
                    runtimeSessionId: liveRuntimeId,
                    provider: provider,
                    model: model,
                    reasoning: selectedEffort,
                    expectedRevision: store.timeline.activeSessionRevision,
                    expectedGeneration: store.timeline.activeExecutionGeneration,
                    profileName: store.connection.activeServer?.profileName
                )
                guard modelSelectionToken == myToken,
                      store.connection.activeServerKey == targetServerKey,
                      store.sessionCoordinator.activeConversationContextId == targetContextId else {
                    return
                }
                store.timeline.activeSessionRevision = updated.revision
                store.timeline.activeExecutionGeneration = updated.generation
                store.showToast("本会话已切换为 \(ModelConfigStore.shortModelName(model))")
            } catch {
                rollbackIfCurrent()
                store.showToast("切换会话模型失败: \(error.localizedDescription)")
            }
            return
        }

        // 3. Unsaved new conversation: keep selected model locally for `session.create` without mutating gateway global default
        store.showToast("新对话将使用 \(ModelConfigStore.shortModelName(model))")
    }

    func setReasoningEffort(_ level: ReasoningEffortLevel) async {
        guard let store = store, level != store.modelConfig.reasoningEffort else { return }
        let previous = store.modelConfig.reasoningEffort
        store.modelConfig.reasoningEffort = level
        if store.isDemoMode { return }
        guard store.backend.isConnected, let runtimeId = store.timeline.activeRuntimeSessionId else { return }
        do {
            try await store.backend.setReasoningEffort(
                runtimeSessionId: runtimeId,
                effort: level.rawValue,
                profileName: store.connection.activeServer?.profileName
            )
        } catch {
            store.modelConfig.reasoningEffort = previous
            store.showToast("设置推理等级失败: \(error.localizedDescription)")
        }
    }

    func applyApprovalMode(_ mode: ApprovalModeOption) async {
        guard let store = store else { return }
        let previous = store.modelConfig.approvalMode
        store.navigation.activeOverlay = .none
        if store.isDemoMode {
            store.modelConfig.approvalMode = mode
            store.showToast("审批模式: \(mode.title)")
            return
        }
        guard store.backend.isConnected else {
            store.showToast("请先连接服务器")
            return
        }
        store.modelConfig.approvalMode = mode
        do {
            try await store.backend.setApprovalMode(mode: mode.rawValue, profileName: store.connection.activeServer?.profileName)
            store.showToast("已切换为 \(mode.title)")
        } catch {
            store.modelConfig.approvalMode = previous
            store.showToast("设置审批模式失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Approvals, Clarify & Cron

    private static func isAlreadyResolvedPromptError(_ error: Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        return lower.contains("already_resolved")
            || lower.contains("no_pending")
            || lower.contains("not_found")
            || lower.contains("expired")
            || lower.contains("unknown prompt")
    }

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        guard let store = store else { return }
        guard !store.timeline.submittingApprovalIds.contains(request.id) else { return }

        if store.isDemoMode {
            store.timeline.pendingApprovals.removeAll(where: { $0.id == request.id })
            store.timeline.approvalErrors.removeValue(forKey: request.id)
            store.showToast("审批已提交: \(choice)")
            return
        }

        store.timeline.submittingApprovalIds.insert(request.id)
        store.timeline.approvalErrors.removeValue(forKey: request.id)
        defer { store.timeline.submittingApprovalIds.remove(request.id) }

        do {
            try await store.backend.respondApproval(
                request: request,
                choice: choice,
                fallbackGeneration: store.timeline.activeExecutionGeneration,
                profileName: request.profileName ?? store.connection.activeServer?.profileName
            )
            store.timeline.pendingApprovals.removeAll(where: { $0.id == request.id })
            store.timeline.approvalErrors.removeValue(forKey: request.id)
            NotificationActionManager.shared.clearPendingApprovalNotification(
                approvalId: request.promptId ?? request.id,
                serverId: request.serverId ?? store.connection.activeServerKey,
                sessionId: request.sessionId
            )
            store.streamEngine.touchStreamActivity()
        } catch {
            if Self.isAlreadyResolvedPromptError(error) {
                store.timeline.pendingApprovals.removeAll(where: { $0.id == request.id })
                store.timeline.approvalErrors.removeValue(forKey: request.id)
                NotificationActionManager.shared.clearPendingApprovalNotification(
                    approvalId: request.promptId ?? request.id,
                    serverId: request.serverId ?? store.connection.activeServerKey,
                    sessionId: request.sessionId
                )
                store.showToast("该审批请求已处理或已取消")
                return
            }
            let desc = error.localizedDescription
            let isTimeout = desc.lowercased().contains("timeout") || desc.contains("超时")
            let errText = isTimeout
                ? "审批回包超时，状态待核对，可点击重试"
                : "提交失败：\(desc)"
            store.timeline.approvalErrors[request.id] = errText
            store.showToast(errText)
        }
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        guard let store = store else { return }
        guard !store.timeline.submittingClarifyIds.contains(request.id) else { return }

        if store.isDemoMode {
            store.timeline.pendingClarifies.removeAll(where: { $0.id == request.id })
            store.timeline.clarifyErrors.removeValue(forKey: request.id)
            store.showToast("已提交回答")
            return
        }

        store.timeline.submittingClarifyIds.insert(request.id)
        store.timeline.clarifyErrors.removeValue(forKey: request.id)
        defer { store.timeline.submittingClarifyIds.remove(request.id) }

        do {
            try await store.backend.respondClarify(
                request: request,
                answers: answers,
                fallbackGeneration: store.timeline.activeExecutionGeneration,
                profileName: store.connection.activeServer?.profileName
            )
            store.timeline.pendingClarifies.removeAll(where: { $0.id == request.id })
            store.timeline.clarifyErrors.removeValue(forKey: request.id)
            NotificationActionManager.shared.clearPendingClarifyNotification(
                clarifyId: request.promptId ?? request.id,
                serverId: request.serverId ?? store.connection.activeServerKey,
                sessionId: resolveNotificationSessionId(for: request.sessionId),
                alternateSessionIds: [request.sessionId, store.sessionList.selectedSessionId].compactMap { $0 }
            )
            store.streamEngine.touchStreamActivity()
        } catch {
            if Self.isAlreadyResolvedPromptError(error) {
                store.timeline.pendingClarifies.removeAll(where: { $0.id == request.id })
                store.timeline.clarifyErrors.removeValue(forKey: request.id)
                NotificationActionManager.shared.clearPendingClarifyNotification(
                    clarifyId: request.promptId ?? request.id,
                    serverId: request.serverId ?? store.connection.activeServerKey,
                    sessionId: resolveNotificationSessionId(for: request.sessionId),
                    alternateSessionIds: [request.sessionId, store.sessionList.selectedSessionId].compactMap { $0 }
                )
                store.showToast("该提问已结束或已取消")
                return
            }
            let desc = error.localizedDescription
            let isTimeout = desc.lowercased().contains("timeout") || desc.contains("超时")
            let errText = isTimeout
                ? "回答提交超时，状态待核对，已保留所选内容可重试"
                : "提交失败：\(desc)"
            store.timeline.clarifyErrors[request.id] = errText
            store.showToast(errText)
        }
    }

    func refreshCronJobs() async {
        guard let store = store, !store.isDemoMode else { return }
        let targetServerKey = store.connection.activeServerKey
        store.modelConfig.isLoadingCron = true
        defer { store.modelConfig.isLoadingCron = false }
        do {
            let fetched = try await store.backend.fetchCronJobs()
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.modelConfig.cronJobs = fetched
        } catch {
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.showToast("加载定时任务失败: \(error.localizedDescription)")
        }
    }

    func toggleCronJob(_ job: CronJobItem) async {
        guard let store = store else { return }
        let nextPaused = !job.paused
        if store.isDemoMode {
            if let idx = store.modelConfig.cronJobs.firstIndex(where: { $0.id == job.id }) {
                store.modelConfig.cronJobs[idx].paused = nextPaused
                store.modelConfig.cronJobs[idx].enabled = !nextPaused
                store.modelConfig.cronJobs[idx].state = nextPaused ? "paused" : "scheduled"
            }
            return
        }
        do {
            try await store.backend.setCronPaused(jobId: job.id, paused: nextPaused)
            await refreshCronJobs()
        } catch {
            store.showToast("切换状态失败: \(error.localizedDescription)")
        }
    }

    func triggerCronJob(_ job: CronJobItem) async {
        guard let store = store else { return }
        if store.isDemoMode {
            store.showToast("已触发任务: \(job.name)")
            return
        }
        do {
            try await store.backend.triggerCronJob(jobId: job.id)
            store.showToast("已触发立即执行: \(job.name)")
        } catch {
            store.showToast("触发失败: \(error.localizedDescription)")
        }
    }
}

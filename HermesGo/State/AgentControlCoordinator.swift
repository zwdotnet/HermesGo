import AgentAppCore
import Foundation

/// Owns model catalog/selection, reasoning effort & approval mode mutations,
/// approval/clarify responses, background notification quick-reply handling, and cron jobs.
@MainActor
final class AgentControlCoordinator {
    private weak var store: AppStore?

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

    func handleBackgroundNotificationApproval(approvalId: String, sessionId: String, choice: String) async {
        guard let store = store else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentApprovalReply")
        defer {
            if !store.timeline.isStreaming && store.sessionList.runningSessionIds.isEmpty {
                NotificationActionManager.shared.endBackgroundGraceTask()
            }
        }
        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: false, silentToast: true)
        }
        if let existing = store.timeline.pendingApprovals.first(where: { $0.id == approvalId || $0.promptId == approvalId }) {
            await respondApproval(existing, choice: choice)
            return
        }
        let synthetic = PendingApprovalRequest(
            id: approvalId,
            rpcId: nil,
            promptId: approvalId,
            executionGeneration: store.timeline.activeExecutionGeneration,
            sessionId: sessionId.isEmpty ? (store.timeline.activeRuntimeSessionId ?? store.sessionList.selectedSessionId ?? "") : sessionId,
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

    func postBackgroundApprovalIfNeeded(_ req: PendingApprovalRequest) {
        guard let store = store,
              store.isInBackground,
              store.preferences.backgroundNotificationsEnabled else { return }
        NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentApprovalWait")
        let title = store.sessionList.sessions.first(where: { $0.id == req.sessionId })?.displayTitle
            ?? store.sessionList.selectedSession?.displayTitle
            ?? AgentAppIdentity.current.appName
        let detail = !req.command.isEmpty ? req.command : (req.path ?? req.host ?? req.description)
        NotificationActionManager.shared.postApprovalNotification(
            approvalId: req.promptId ?? req.id,
            sessionId: req.sessionId,
            sessionTitle: title,
            commandSummary: detail
        )
    }

    // MARK: - Models, Reasoning Effort & Approval Mode

    func refreshModels(refresh: Bool = false) async {
        guard let store = store, !store.isDemoMode else { return }
        store.modelConfig.isLoadingModels = true
        defer { store.modelConfig.isLoadingModels = false }
        async let optionsTask = store.backend.fetchModelOptions(refresh: refresh)
        async let prefsTask = store.backend.fetchUIPreferences()

        if let prefs = try? await prefsTask {
            store.modelConfig.visibleModelKeys = prefs.visibleModelKeys
            store.modelConfig.modelEffortPresets = prefs.modelEffortPresets
        }
        do {
            let res = try await optionsTask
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

    func selectModel(provider: String, model: String) async {
        guard let store = store else { return }
        let prevProvider = store.modelConfig.currentProvider
        let prevModel = store.modelConfig.currentModel
        let prevEffort = store.modelConfig.reasoningEffort

        store.modelConfig.currentProvider = provider
        store.modelConfig.currentModel = model
        store.timeline.usage.model = model
        store.timeline.usage.provider = provider

        if let presetRaw = store.modelConfig.modelEffortPresets["\(provider)::\(model)"],
           let preset = ReasoningEffortLevel.parse(presetRaw) {
            store.modelConfig.reasoningEffort = preset
        }
        store.modelConfig.clampReasoningEffortToCurrentModel()

        if store.isDemoMode {
            store.showToast("已切换: \(ModelConfigStore.shortModelName(model))")
            return
        }

        func rollbackModel() {
            store.modelConfig.currentProvider = prevProvider
            store.modelConfig.currentModel = prevModel
            store.timeline.usage.provider = prevProvider
            store.timeline.usage.model = prevModel
            store.modelConfig.reasoningEffort = prevEffort
        }

        if let runtimeId = store.timeline.activeRuntimeSessionId, store.backend.isConnected {
            do {
                let updated = try await store.backend.mutateSessionModel(
                    runtimeSessionId: runtimeId,
                    provider: provider,
                    model: model,
                    reasoning: store.modelConfig.currentModelSupportsReasoning ? store.modelConfig.reasoningEffort.rawValue : nil,
                    expectedRevision: store.timeline.activeSessionRevision,
                    expectedGeneration: store.timeline.activeExecutionGeneration,
                    profileName: store.connection.activeServer?.profileName
                )
                store.timeline.activeSessionRevision = updated.revision
                store.timeline.activeExecutionGeneration = updated.generation
                store.showToast("已切换为 \(store.modelConfig.currentModelShortName)")
            } catch {
                rollbackModel()
                store.showToast("切换模型失败: \(error.localizedDescription)")
            }
        } else {
            do {
                try await store.backend.setDefaultModel(provider: provider, model: model)
                store.showToast("默认模型已设为 \(store.modelConfig.currentModelShortName)")
            } catch {
                rollbackModel()
                store.showToast("保存模型失败: \(error.localizedDescription)")
            }
        }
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

    func respondApproval(_ request: PendingApprovalRequest, choice: String) async {
        guard let store = store else { return }
        store.timeline.pendingApprovals.removeAll(where: { $0.id == request.id })
        NotificationActionManager.shared.clearPendingApprovalNotification(approvalId: request.promptId ?? request.id)
        if store.isDemoMode {
            store.showToast("审批已提交: \(choice)")
            return
        }
        await store.backend.respondApproval(
            request: request,
            choice: choice,
            fallbackGeneration: store.timeline.activeExecutionGeneration,
            profileName: store.connection.activeServer?.profileName
        )
    }

    func respondClarify(_ request: PendingClarifyRequest, answers: [String: String]) async {
        guard let store = store else { return }
        store.timeline.pendingClarifies.removeAll(where: { $0.id == request.id })
        if store.isDemoMode {
            store.showToast("已提交回答")
            return
        }
        await store.backend.respondClarify(
            request: request,
            answers: answers,
            fallbackGeneration: store.timeline.activeExecutionGeneration,
            profileName: store.connection.activeServer?.profileName
        )
    }

    func refreshCronJobs() async {
        guard let store = store, !store.isDemoMode else { return }
        store.modelConfig.isLoadingCron = true
        defer { store.modelConfig.isLoadingCron = false }
        do {
            store.modelConfig.cronJobs = try await store.backend.fetchCronJobs()
        } catch {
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

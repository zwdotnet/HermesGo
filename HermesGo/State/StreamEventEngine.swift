import AgentAppCore
import Foundation

/// Owns backend streaming event ingestion, server-initiated approval/clarify requests,
/// active-turn timing, 18s/35s silent-stream watchdog, and post-reconnect reconciliation.
@MainActor
final class StreamEventEngine {
    private weak var store: AppStore?

    private var turnStartTimes: [String: Date] = [:]
    private var startedSubmissionIds: Set<String> = []
    private var startedAdmissionIds: Set<String> = []
    private var lastStreamEventAt: Date?
    private var lastWatchdogReconcileAt: Date = .distantPast
    private var streamWatchdogTask: Task<Void, Never>?
    private var isReconcilingSession: Bool = false

    private let streamWatchdogTickNs: UInt64 = 5_000_000_000
    private let streamStalledThreshold: TimeInterval = 18.0
    private let streamSilentThreshold: TimeInterval = 35.0
    private let streamReconcileInterval: TimeInterval = 15.0

    func attach(to store: AppStore) {
        self.store = store
    }

    func clearTurnStartTimes() {
        turnStartTimes.removeAll()
        startedSubmissionIds.removeAll()
        startedAdmissionIds.removeAll()
    }

    func hasPromptStarted(submissionId: String?, admissionId: String?) -> Bool {
        if let sid = submissionId, !sid.isEmpty, startedSubmissionIds.contains(sid) {
            return true
        }
        if let aid = admissionId, !aid.isEmpty, startedAdmissionIds.contains(aid) {
            return true
        }
        return false
    }

    private func markPromptStarted(submissionId: String?, admissionId: String?) {
        if let sid = submissionId, !sid.isEmpty {
            if startedSubmissionIds.count >= 256 { startedSubmissionIds.removeAll(keepingCapacity: true) }
            startedSubmissionIds.insert(sid)
        }
        if let aid = admissionId, !aid.isEmpty {
            if startedAdmissionIds.count >= 256 { startedAdmissionIds.removeAll(keepingCapacity: true) }
            startedAdmissionIds.insert(aid)
        }
    }

    func recordTurnStart(runtimeSessionId: String, startedAt: Date) {
        turnStartTimes[runtimeSessionId] = startedAt
    }

    func touchStreamActivity(_ date: Date = Date()) {
        lastStreamEventAt = date
    }

    func resolveActiveTurnStart(for sessionId: String?) -> Date {
        if let sid = sessionId, let tracked = turnStartTimes[sid] {
            return tracked
        }
        if let lastUser = store?.timeline.messages.last(where: { $0.role == .user }) {
            let diff = Date().timeIntervalSince(lastUser.timestamp)
            if diff >= 0 && diff <= 7200 {
                return lastUser.timestamp
            }
        }
        return Date()
    }

    // MARK: - Backend Callback Binding

    func bindBackendCallbacks() {
        guard let store = store else { return }
        let backend = store.backend
        backend.onLatencyMeasured = { [weak self] ms in
            Task { @MainActor in
                self?.store?.telemetry.recordSuccess(ms)
            }
        }
        backend.onPingSample = { [weak self] ok, rttMs, isAppLayer in
            Task { @MainActor in
                guard let store = self?.store else { return }
                if isAppLayer {
                    if ok, let ms = rttMs { store.telemetry.lastRpcPingMs = ms }
                    return
                }
                NetworkMetricsStore.shared.record(ok: ok, rttMs: rttMs, channel: store.telemetry.channel)
            }
        }
        backend.onDisconnect = { [weak self] _, reason in
            Task { @MainActor in
                guard let store = self?.store else { return }
                store.timeline.activeRuntimeSessionId = nil
                store.telemetry.latencyMs = nil
                store.telemetry.lastDisconnectReason = reason
                if store.shouldAutoReconnect && !store.isInBackground {
                    store.connectionCoordinator.scheduleReconnect()
                } else {
                    store.connection.connectionState = .disconnected
                }
            }
        }
        backend.onEvent = { [weak self] type, sessionId, execGen, payload in
            Task { @MainActor in
                self?.handleBackendEvent(type: type, sessionId: sessionId, executionGeneration: execGen, payload: payload)
            }
        }
        backend.onServerRequest = { [weak self] rpcId, method, params in
            Task { @MainActor in
                await self?.handleServerRequest(rpcId: rpcId, method: method, params: params)
            }
        }
    }

    // MARK: - Streaming Watchdog & Reconciliation

    func startStreamWatchdogIfNeeded() {
        guard let store = store, !store.isDemoMode, !store.isInBackground, store.timeline.isStreaming else { return }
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

    func stopStreamWatchdog() {
        streamWatchdogTask?.cancel()
        streamWatchdogTask = nil
        lastStreamEventAt = nil
    }

    private func runStreamWatchdogTick() async {
        guard let store = store, !store.isDemoMode, !store.isInBackground, store.timeline.isStreaming else {
            stopStreamWatchdog()
            return
        }
        // Pause watchdog while waiting on human approval or clarify answer.
        guard store.timeline.pendingApprovals.isEmpty, store.timeline.pendingClarifies.isEmpty else { return }
        guard !isReconcilingSession else { return }

        let now = Date()
        let referenceTime = lastStreamEventAt ?? store.timeline.activeTurnStartedAt ?? now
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

    func reconcileAfterReconnect(sessionId: String) async {
        guard let store = store else { return }
        _ = await store.sessionCoordinator.attachRuntimeSession(storedId: sessionId, showError: false)
        guard store.sessionList.selectedSessionId == sessionId else { return }
        if !store.timeline.isStreaming && !store.timeline.isAwaitingInteractiveInput {
            await store.sessionCoordinator.refreshTranscriptForCurrentSession(sessionId: sessionId, onlyIfPinned: true)
        }
    }

    func reconcileActiveSession(forceReconnectIfUnhealthy: Bool) async {
        guard let store = store,
              !store.isDemoMode,
              !isReconcilingSession,
              !store.timeline.isAwaitingInteractiveInput,
              let sid = store.sessionList.selectedSessionId else { return }
        let expectedServerKey = store.connection.activeServerKey
        let expectedContextId = store.sessionCoordinator.activeConversationContextId
        isReconcilingSession = true
        lastWatchdogReconcileAt = Date()
        defer { isReconcilingSession = false }

        if !store.backend.isConnected {
            if let server = store.connection.activeServer, store.shouldAutoReconnect {
                await store.connect(to: server, userInitiated: false, silentToast: true)
            }
            return
        }

        if forceReconnectIfUnhealthy {
            do {
                let ms = try await store.backend.sendProtocolPing(timeoutSeconds: 2.5)
                store.telemetry.recordSuccess(ms)
            } catch {
                AppLogger.shared.warn("Watchdog", "WS ping failed during silent stream: \(error.localizedDescription), reconnecting")
                if let server = store.connection.activeServer, store.shouldAutoReconnect {
                    store.connectionCoordinator.resetReconnectBackoff()
                    await store.connect(to: server, userInitiated: false, silentToast: true)
                }
                return
            }
        }

        let wasStreaming = store.timeline.isStreaming
        do {
            let res = try await store.backend.resumeSession(
                sessionId: sid,
                profileName: store.connection.activeServer?.profileName,
                timeoutSeconds: 12
            )
            guard store.connection.activeServerKey == expectedServerKey,
                  store.sessionCoordinator.activeConversationContextId == expectedContextId,
                  store.sessionList.selectedSessionId == sid else { return }
            store.timeline.activeRuntimeSessionId = res.runtimeSessionId
            if let rev = res.revision { store.timeline.activeSessionRevision = rev }
            if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
            if let info = res.info { applySessionLiveInfo(info) }
            for p in res.prompts { ingestCanonicalPendingPrompt(p, sessionId: res.runtimeSessionId) }

            // If an interactive approval/clarify prompt arrived in flight, preserve waiting state without clobbering
            guard !store.timeline.isAwaitingInteractiveInput else { return }

            let serverRunning = res.running ?? false
            if serverRunning {
                store.timeline.isStreaming = true
                store.sessionList.runningSessionIds.insert(sid)
                store.sessionList.runningSessionIds.insert(res.runtimeSessionId)
                startStreamWatchdogIfNeeded()
            } else {
                store.timeline.flushPendingStreamDeltas()
                if let idx = store.timeline.currentStreamingMessageIndex() {
                    store.timeline.messages[idx].isStreaming = false
                }
                store.timeline.isStreaming = false
                store.timeline.statusLine = nil
                store.timeline.activeTurnStartedAt = nil
                store.timeline.lastStreamMessageId = nil
                store.sessionList.runningSessionIds.remove(sid)
                store.sessionList.runningSessionIds.remove(res.runtimeSessionId)
                stopStreamWatchdog()
                if wasStreaming {
                    AppLogger.shared.info("Watchdog", "session completed while silent/backgrounded, syncing transcript sid=\(sid.prefix(16))")
                }
                await store.sessionCoordinator.refreshTranscriptForCurrentSession(sessionId: sid, onlyIfPinned: true)
                store.scheduleRefreshSessions()
            }
        } catch {
            AppLogger.shared.warn("Watchdog", "reconcile session.resume failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Event Dispatch

    private func isEventForCurrentSession(_ sessionId: String?) -> Bool {
        guard let store = store else { return false }
        guard let sid = sessionId, !sid.isEmpty else { return true }
        return sid == store.timeline.activeRuntimeSessionId || sid == store.sessionList.selectedSessionId
    }

    private func handleBackendEvent(type: String, sessionId: String?, executionGeneration: Int?, payload: [String: Any]) {
        guard let store = store else { return }
        if !store.isDemoMode && !store.backend.isConnected {
            return
        }

        if type == "sessions.changed" {
            store.scheduleRefreshSessions()
            return
        }
        if type == "gateway.ready" {
            store.connectionCoordinator.markGatewayReady()
            Task {
                await store.backend.advertiseClientCapabilities(appVersion: AppVersion.shortVersion)
            }
            return
        }

        if let gen = executionGeneration, isEventForCurrentSession(sessionId) {
            if type == "session.updated" || type == "session.info" {
                store.timeline.activeExecutionGeneration = max(store.timeline.activeExecutionGeneration, gen)
            } else if gen < store.timeline.activeExecutionGeneration {
                // Drop late events from a superseded execution generation so stale completions never overwrite current turn state
                return
            } else if gen > store.timeline.activeExecutionGeneration {
                store.timeline.activeExecutionGeneration = gen
            }
        }

        if let sid = sessionId, !sid.isEmpty {
            let isCurrent = (sid == store.timeline.activeRuntimeSessionId || sid == store.sessionList.selectedSessionId)
            if type == "message.start" {
                store.sessionList.runningSessionIds.insert(sid)
                if isCurrent, let sel = store.sessionList.selectedSessionId {
                    store.sessionList.runningSessionIds.insert(sel)
                }
                turnStartTimes[sid] = Date()
            } else if type == "message.complete" || type == "error" {
                store.sessionList.runningSessionIds.remove(sid)
                if isCurrent, let sel = store.sessionList.selectedSessionId {
                    store.sessionList.runningSessionIds.remove(sel)
                }
                if !isCurrent {
                    turnStartTimes.removeValue(forKey: sid)
                    if type == "message.complete" {
                        store.sessionList.markSessionUnread(sid)
                        if store.isInBackground && store.preferences.backgroundNotificationsEnabled {
                            let title = store.sessionList.sessions.first(where: { $0.id == sid })?.displayTitle ?? "后台会话"
                            let preview = (payload["text"] as? String) ?? ""
                            NotificationActionManager.shared.postCompletionNotification(
                                serverId: store.connection.activeServerKey,
                                sessionId: sid,
                                sessionTitle: title,
                                preview: preview
                            )
                            if store.sessionList.runningSessionIds.isEmpty && !store.timeline.isAwaitingInteractiveInput {
                                NotificationActionManager.shared.endBackgroundGraceTask()
                            }
                        }
                    }
                }
            } else if !isCurrent && type == "clarify.request" {
                let promptId = (payload["prompt_id"] as? String) ?? (payload["request_id"] as? String) ?? UUID().uuidString
                let questions = Self.parseCanonicalClarifyQuestions(from: payload, promptId: promptId)
                if !questions.isEmpty {
                    let req = PendingClarifyRequest(
                        id: promptId,
                        rpcId: nil,
                        promptId: promptId,
                        executionGeneration: executionGeneration,
                        sessionId: sid,
                        questions: questions,
                        serverId: store.connection.activeServerKey,
                        connectionEpoch: store.backend.connectionEpoch
                    )
                    store.controlCoordinator.postBackgroundClarifyIfNeeded(req)
                }
            } else if !isCurrent && (type == "approval.cancelled" || type == "clarify.cancelled" || type == "request.cancel") {
                if let pid = (payload["prompt_id"] as? String) ?? (payload["request_id"] as? String) {
                    NotificationActionManager.shared.clearPendingApprovalNotification(
                        approvalId: pid,
                        serverId: store.connection.activeServerKey,
                        sessionId: sid
                    )
                    NotificationActionManager.shared.clearPendingClarifyNotification(
                        clarifyId: pid,
                        serverId: store.connection.activeServerKey,
                        sessionId: sid
                    )
                }
            }
        }

        guard isEventForCurrentSession(sessionId) else { return }
        lastStreamEventAt = Date()

        switch type {
        case "message.start":
            store.timeline.isStreaming = true
            let startNow = store.timeline.activeTurnStartedAt ?? Date()
            store.timeline.activeTurnStartedAt = startNow
            startStreamWatchdogIfNeeded()
            clearStartedQueuedPrompt(from: payload)
            let idx = store.timeline.ensureStreamingAssistantMessage()
            if store.timeline.messages[idx].startedAt == nil {
                store.timeline.messages[idx].startedAt = startNow
            }
            store.timeline.statusLine = nil

        case "message.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                store.timeline.enqueueStreamDelta(text: text)
            }

        case "message.interim":
            if let text = payload["text"] as? String, !text.isEmpty {
                store.timeline.flushPendingStreamDeltas()
                let already = (payload["already_streamed"] as? Bool) ?? false
                let idx = store.timeline.ensureStreamingAssistantMessage()
                if !already {
                    if !store.timeline.messages[idx].text.isEmpty { store.timeline.messages[idx].text += "\n\n" }
                    store.timeline.messages[idx].text += text
                }
            }

        case "reasoning.delta", "thinking.delta":
            if let text = payload["text"] as? String, !text.isEmpty {
                store.timeline.enqueueStreamDelta(reasoning: text)
            }

        case "reasoning.available":
            if let text = payload["text"] as? String, !text.isEmpty {
                store.timeline.flushPendingStreamDeltas()
                let idx = store.timeline.ensureStreamingAssistantMessage()
                if store.timeline.messages[idx].reasoning.isEmpty {
                    store.timeline.messages[idx].reasoning = text
                }
            }

        case "tool.start":
            store.timeline.flushPendingStreamDeltas()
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
                ?? ToolPayloadFormatter.compactArgsSummary(rawArgs)
            let idx = store.timeline.ensureStreamingAssistantMessage()
            if !store.timeline.messages[idx].toolCalls.contains(where: { $0.id == toolId }) {
                store.timeline.messages[idx].toolCalls.append(ToolCallItem(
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
               let mIdx = store.timeline.currentStreamingMessageIndex(),
               let tIdx = store.timeline.messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
                store.timeline.messages[mIdx].toolCalls[tIdx].progressPercent = payload["percent"] as? Int
                store.timeline.messages[mIdx].toolCalls[tIdx].progressMessage = payload["message"] as? String
            }

        case "tool.complete":
            store.timeline.flushPendingStreamDeltas()
            let toolId = (payload["tool_id"] as? String) ?? ""
            if let mIdx = store.timeline.currentStreamingMessageIndex(),
               let tIdx = store.timeline.messages[mIdx].toolCalls.firstIndex(where: { $0.id == toolId }) {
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
                store.timeline.messages[mIdx].toolCalls[tIdx].status = didFail ? .failed : .completed
                store.timeline.messages[mIdx].toolCalls[tIdx].durationSeconds = payload["duration_s"] as? Double
                let rawSummary = payload["summary"] as? String
                store.timeline.messages[mIdx].toolCalls[tIdx].summary = (rawSummary?.isEmpty == false) ? rawSummary : (errorStr.isEmpty ? nil : errorStr)
                let rawResult = payload["result_text"] as? String
                let rawDiff = payload["inline_diff"] as? String
                if let d = rawDiff, !d.isEmpty {
                    store.timeline.messages[mIdx].toolCalls[tIdx].inlineDiff = d
                    store.timeline.messages[mIdx].toolCalls[tIdx].resultText = (rawResult?.isEmpty == false) ? rawResult : (errorStr.isEmpty ? nil : errorStr)
                } else if let r = rawResult, ToolPayloadFormatter.looksLikeUnifiedDiff(r) {
                    store.timeline.messages[mIdx].toolCalls[tIdx].inlineDiff = r
                } else {
                    store.timeline.messages[mIdx].toolCalls[tIdx].resultText = (rawResult?.isEmpty == false) ? rawResult : (errorStr.isEmpty ? nil : errorStr)
                }
            }

        case "message.complete":
            store.timeline.flushPendingStreamDeltas()
            store.timeline.isStreaming = false
            store.timeline.statusLine = nil
            stopStreamWatchdog()
            if let sel = store.sessionList.selectedSessionId { store.sessionList.runningSessionIds.remove(sel) }
            if let rt = store.timeline.activeRuntimeSessionId { store.sessionList.runningSessionIds.remove(rt) }
            let idx = store.timeline.ensureStreamingAssistantMessage()
            store.timeline.messages[idx].isStreaming = false
            let reused = (payload["response_reused"] as? Bool) ?? false
            if !reused, let finalText = payload["text"] as? String, !finalText.isEmpty {
                if store.timeline.messages[idx].text.isEmpty || (payload["response_transformed"] as? Bool) == true {
                    store.timeline.messages[idx].text = finalText
                }
            }
            if let reasoning = payload["reasoning"] as? String, !reasoning.isEmpty, store.timeline.messages[idx].reasoning.isEmpty {
                store.timeline.messages[idx].reasoning = reasoning
            }
            if let err = payload["error"] as? String, !err.isEmpty {
                store.timeline.messages[idx].errorMessage = err
            }
            if let rowId = (payload["message_id"] as? Int) ?? (payload["row_id"] as? Int), rowId > 0 {
                store.timeline.messages[idx].historyRowId = rowId
                store.timeline.bindCompletedMessageRowId(messageId: store.timeline.messages[idx].id, rowId: rowId)
            }
            let usageDict = payload["usage"] as? [String: Any]
            if let usageDict = usageDict {
                store.timeline.applyUsage(usageDict)
                if let total = store.timeline.usage.totalTokens, total > 0 {
                    store.timeline.messages[idx].tokenCount = total
                }
            }
            let startedAt = sessionId.flatMap { turnStartTimes.removeValue(forKey: $0) } ?? store.timeline.activeTurnStartedAt
            store.timeline.activeTurnStartedAt = nil
            if let explicit = (payload["duration_s"] as? Double) ?? (usageDict?["duration_s"] as? Double), explicit >= 0 {
                store.timeline.messages[idx].durationSeconds = explicit
            } else if let s = startedAt {
                store.timeline.messages[idx].durationSeconds = max(0, Date().timeIntervalSince(s))
            }
            for i in store.timeline.messages[idx].toolCalls.indices
                where store.timeline.messages[idx].toolCalls[i].status == .running {
                store.timeline.messages[idx].toolCalls[i].status = .completed
            }
            store.timeline.lastStreamMessageId = nil
            clearCompletedTurnPromptStatus(from: payload, completedAssistantIndex: idx)
            store.timeline.recordTailMessagesAppended(confirmedDelta: 2)
            store.timeline.updateTurnCount()
            store.timeline.requestScrollToBottom(animated: true, onlyIfPinned: true)
            if let sid = store.sessionList.selectedSessionId {
                store.timeline.persistMessagesAndUIState(
                    store.timeline.messages,
                    serverId: store.connection.activeServerKey,
                    sessionId: sid,
                    isPinnedToBottom: store.timeline.currentIsPinnedToBottom,
                    anchorMessageId: store.timeline.currentAnchorMessageId
                )
            }
            if store.isInBackground && store.preferences.backgroundNotificationsEnabled {
                let targetSid = store.sessionList.selectedSessionId ?? sessionId ?? ""
                let title = store.sessionList.selectedSession?.displayTitle ?? AgentAppIdentity.current.appName
                NotificationActionManager.shared.postCompletionNotification(
                    serverId: store.connection.activeServerKey,
                    sessionId: targetSid,
                    sessionTitle: title,
                    preview: store.timeline.messages[idx].text
                )
                if store.sessionList.runningSessionIds.isEmpty && !store.timeline.isAwaitingInteractiveInput {
                    NotificationActionManager.shared.endBackgroundGraceTask()
                }
            }
            store.scheduleRefreshSessions()

        case "session.usage":
            if let usageDict = payload["usage"] as? [String: Any] {
                store.timeline.applyUsage(usageDict)
            } else {
                store.timeline.applyUsage(payload)
            }

        case "session.info":
            applySessionLiveInfo(payload)

        case "session.updated":
            if let rev = payload["revision"] as? Int { store.timeline.activeSessionRevision = rev }
            if let gen = payload["execution_generation"] as? Int { store.timeline.activeExecutionGeneration = gen }

        case "approval.request":
            ingestCanonicalPendingPrompt(
                payload,
                sessionId: sessionId ?? store.timeline.activeRuntimeSessionId ?? "",
                forcedPromptType: "approval"
            )

        case "clarify.request":
            ingestCanonicalPendingPrompt(
                payload,
                sessionId: sessionId ?? store.timeline.activeRuntimeSessionId ?? "",
                forcedPromptType: "clarify"
            )

        case "approval.cancelled", "clarify.cancelled", "request.cancel":
            if let pid = (payload["prompt_id"] as? String) ?? (payload["request_id"] as? String) {
                store.timeline.pendingApprovals.removeAll(where: { $0.promptId == pid || $0.id == pid })
                store.timeline.pendingClarifies.removeAll(where: { $0.promptId == pid || $0.id == pid })
                store.timeline.submittingApprovalIds.remove(pid)
                store.timeline.submittingClarifyIds.remove(pid)
                store.timeline.approvalErrors.removeValue(forKey: pid)
                store.timeline.clarifyErrors.removeValue(forKey: pid)
                let fallbackSid = sessionId ?? store.sessionList.selectedSessionId
                NotificationActionManager.shared.clearPendingApprovalNotification(
                    approvalId: pid,
                    serverId: store.connection.activeServerKey,
                    sessionId: fallbackSid
                )
                NotificationActionManager.shared.clearPendingClarifyNotification(
                    clarifyId: pid,
                    serverId: store.connection.activeServerKey,
                    sessionId: store.controlCoordinator.resolveNotificationSessionId(for: fallbackSid ?? ""),
                    alternateSessionIds: [sessionId, store.sessionList.selectedSessionId].compactMap { $0 }
                )
            }

        case "status.update":
            if let text = payload["text"] as? String, !text.isEmpty {
                store.timeline.statusLine = text
            }

        case "error":
            store.timeline.flushPendingStreamDeltas()
            store.timeline.isStreaming = false
            store.timeline.statusLine = nil
            store.timeline.activeTurnStartedAt = nil
            stopStreamWatchdog()
            if let sid = sessionId { turnStartTimes.removeValue(forKey: sid) }
            if let sel = store.sessionList.selectedSessionId { store.sessionList.runningSessionIds.remove(sel) }
            if let rt = store.timeline.activeRuntimeSessionId { store.sessionList.runningSessionIds.remove(rt) }
            let msg = (payload["message"] as? String) ?? (payload["error"] as? String) ?? "发生未知错误"
            store.timeline.appendErrorToCurrentAssistant(msg)

        case "notice":
            if let msg = payload["message"] as? String, !msg.isEmpty {
                store.showToast(msg)
            }

        default:
            break
        }
    }

    // MARK: - Canonical Pending Prompts & Legacy Server Requests

    static func parseCanonicalClarifyQuestions(from p: [String: Any], promptId: String) -> [ClarifyQuestionItem] {
        if let rawQs = p["questions"] as? [[String: Any]], !rawQs.isEmpty {
            return rawQs.enumerated().compactMap { idx, q -> ClarifyQuestionItem? in
                guard let text = q["question"] as? String, !text.isEmpty else { return nil }
                let qid = (q["qid"] as? String) ?? "\(promptId)-q\(idx)"
                return ClarifyQuestionItem(
                    qid: qid,
                    question: text,
                    choices: (q["choices"] as? [String]) ?? [],
                    multiSelect: (q["multi_select"] as? Bool) ?? false
                )
            }
        }
        if let question = p["question"] as? String, !question.isEmpty {
            return [
                ClarifyQuestionItem(
                    qid: promptId,
                    question: question,
                    choices: (p["choices"] as? [String]) ?? [],
                    multiSelect: (p["multi_select"] as? Bool) ?? false
                )
            ]
        }
        return []
    }

    func ingestCanonicalPendingPrompt(_ p: [String: Any], sessionId: String, forcedPromptType: String? = nil) {
        guard let store = store else { return }
        let rawPromptType = forcedPromptType
            ?? (p["prompt_type"] as? String)
            ?? (p["type"] as? String)
            ?? (p["kind"] as? String)
            ?? "approval"
        let promptId = (p["prompt_id"] as? String) ?? (p["request_id"] as? String) ?? UUID().uuidString
        let gen = (p["execution_generation"] as? Int) ?? store.timeline.activeExecutionGeneration
        if rawPromptType.lowercased() == "clarify" {
            let questions = Self.parseCanonicalClarifyQuestions(from: p, promptId: promptId)
            guard !questions.isEmpty else { return }
            let req = PendingClarifyRequest(
                id: promptId,
                rpcId: nil,
                promptId: promptId,
                executionGeneration: gen,
                sessionId: sessionId,
                questions: questions,
                serverId: store.connection.activeServerKey,
                connectionEpoch: store.backend.connectionEpoch
            )
            if !store.timeline.pendingClarifies.contains(where: { $0.id == req.id }) {
                store.timeline.pendingClarifies.append(req)
                store.controlCoordinator.postBackgroundClarifyIfNeeded(req)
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
                choices: (p["choices"] as? [String]) ?? ["once", "session", "deny"],
                serverId: store.connection.activeServerKey,
                profileName: store.connection.activeServer?.profileName,
                connectionEpoch: store.backend.connectionEpoch
            )
            if !store.timeline.pendingApprovals.contains(where: { $0.id == req.id }) {
                store.timeline.pendingApprovals.append(req)
                store.controlCoordinator.postBackgroundApprovalIfNeeded(req)
            }
        }
    }

    private func handleServerRequest(rpcId: AnyCodableValue, method: String, params: [String: Any]) async {
        guard let store = store else { return }
        let sessionId = (params["session_id"] as? String) ?? store.timeline.activeRuntimeSessionId ?? ""
        let idStr = rpcId.stringValue ?? UUID().uuidString
        let epoch = store.backend.connectionEpoch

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
                choices: (params["choices"] as? [String]) ?? ["once", "session", "deny"],
                serverId: store.connection.activeServerKey,
                profileName: store.connection.activeServer?.profileName,
                connectionEpoch: epoch
            )
            if !store.timeline.pendingApprovals.contains(where: { $0.id == req.id }) {
                store.timeline.pendingApprovals.append(req)
                store.controlCoordinator.postBackgroundApprovalIfNeeded(req)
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
                    questions: questions,
                    serverId: store.connection.activeServerKey,
                    connectionEpoch: epoch
                )
                if !store.timeline.pendingClarifies.contains(where: { $0.id == req.id }) {
                    store.timeline.pendingClarifies.append(req)
                    store.controlCoordinator.postBackgroundClarifyIfNeeded(req)
                }
            }

        default:
            await store.backend.respondErrorToServerRequest(
                rpcId: rpcId,
                code: -32601,
                message: "Method not supported by \(AgentAppIdentity.current.appName)"
            )
        }
    }

    func applySessionLiveInfo(_ info: [String: Any]) {
        guard let store = store else { return }
        if let m = info["model"] as? String, !m.isEmpty { store.modelConfig.currentModel = m }
        if let p = info["provider"] as? String, !p.isEmpty { store.modelConfig.currentProvider = p }
        if let cwd = info["cwd"] as? String, !cwd.isEmpty { store.composer.selectedWorkspaceCwd = cwd }
        let queueHeld = (info["queue_held"] as? Bool) ?? false
        let pendingArr = info["pending"] as? [[String: Any]]
        let hasUnheldQueuedHead = !queueHeld && (pendingArr?.contains {
            (($0["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "queued")
        } ?? false)
        if let running = info["running"] as? Bool {
            if running {
                store.timeline.isStreaming = true
                if let sel = store.sessionList.selectedSessionId { store.sessionList.runningSessionIds.insert(sel) }
                if let rt = store.timeline.activeRuntimeSessionId { store.sessionList.runningSessionIds.insert(rt) }
                startStreamWatchdogIfNeeded()
            } else if !(hasUnheldQueuedHead && store.timeline.isStreaming && store.timeline.activeTurnStartedAt != nil) {
                // Keep optimistic streaming state during the brief ~1-10ms gap between `admit()`
                // and `_stamp_claim()` when an unheld queued head is about to start immediately.
                store.timeline.isStreaming = false
                if let sel = store.sessionList.selectedSessionId { store.sessionList.runningSessionIds.remove(sel) }
                if let rt = store.timeline.activeRuntimeSessionId { store.sessionList.runningSessionIds.remove(rt) }
                stopStreamWatchdog()
            }
        }
        if let rev = info["revision"] as? Int { store.timeline.activeSessionRevision = rev }
        if let gen = info["execution_generation"] as? Int { store.timeline.activeExecutionGeneration = gen }
        if let modeStr = info["approval_mode"] as? String,
           let mode = ApprovalModeOption(rawValue: modeStr.lowercased()) {
            store.modelConfig.approvalMode = mode
        }
        if let effRaw = info["reasoning_effort"] as? String,
           let eff = ReasoningEffortLevel.parse(effRaw) {
            store.modelConfig.reasoningEffort = eff
        }
        if let u = info["usage"] as? [String: Any] {
            store.timeline.applyUsage(u)
        }
        syncAuthoritativePendingQueue(from: info)
    }

    private func nonEmptyCorrelationString(_ raw: Any?) -> String? {
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func extractPromptCorrelation(from payload: [String: Any]) -> (submissionId: String?, admissionId: String?) {
        let promptDict = payload["prompt"] as? [String: Any]
        let subId = nonEmptyCorrelationString(payload["user_submission_id"])
            ?? nonEmptyCorrelationString(payload["submission_id"])
            ?? nonEmptyCorrelationString(payload["input_id"])
            ?? nonEmptyCorrelationString(promptDict?["user_submission_id"])
            ?? nonEmptyCorrelationString(promptDict?["submission_id"])
            ?? nonEmptyCorrelationString(promptDict?["input_id"])
        let admId = nonEmptyCorrelationString(payload["admission_id"])
            ?? nonEmptyCorrelationString(promptDict?["admission_id"])
        return (subId, admId)
    }

    /// Clears ONLY the specific user prompt that actually started execution on `message.start`,
    /// preserving `.queued` edit/cancel controls on subsequent items still waiting in the queue.
    private func clearStartedQueuedPrompt(from payload: [String: Any]) {
        guard let store = store else { return }
        let (subId, admId) = extractPromptCorrelation(from: payload)
        markPromptStarted(submissionId: subId, admissionId: admId)

        if let subId = subId,
           let idx = store.timeline.messages.firstIndex(where: { $0.role == .user && $0.submissionId == subId }) {
            if let admId = admId, store.timeline.messages[idx].admissionId == nil {
                store.timeline.messages[idx].admissionId = admId
                store.timeline.messages[idx].admissionIdKind = .admission
            }
            markPromptStarted(
                submissionId: store.timeline.messages[idx].submissionId,
                admissionId: store.timeline.messages[idx].admissionId
            )
            store.timeline.messages[idx].sendStatus = nil
            store.timeline.messages[idx].sendStatusDetail = nil
            store.timeline.messages[idx].canEditQueued = nil
            store.timeline.messages[idx].canCancelQueued = nil
            LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[idx].id)
            return
        }
        if let admId = admId,
           let idx = store.timeline.messages.firstIndex(where: { $0.role == .user && $0.admissionId == admId }) {
            markPromptStarted(
                submissionId: store.timeline.messages[idx].submissionId,
                admissionId: store.timeline.messages[idx].admissionId
            )
            store.timeline.messages[idx].sendStatus = nil
            store.timeline.messages[idx].sendStatusDetail = nil
            store.timeline.messages[idx].canEditQueued = nil
            store.timeline.messages[idx].canCancelQueued = nil
            LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[idx].id)
            return
        }
        // Fallback when event omits prompt correlation: promote at most the single earliest `.sending`/`.queued` user turn
        if let earliestIdx = store.timeline.messages.firstIndex(where: {
            $0.role == .user && ($0.sendStatus == .sending || $0.sendStatus == .queued)
        }) {
            markPromptStarted(
                submissionId: store.timeline.messages[earliestIdx].submissionId,
                admissionId: store.timeline.messages[earliestIdx].admissionId
            )
            store.timeline.messages[earliestIdx].sendStatus = nil
            store.timeline.messages[earliestIdx].sendStatusDetail = nil
            store.timeline.messages[earliestIdx].canEditQueued = nil
            store.timeline.messages[earliestIdx].canCancelQueued = nil
            LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[earliestIdx].id)
        }
    }

    private func clearCompletedTurnPromptStatus(from payload: [String: Any], completedAssistantIndex: Int) {
        guard let store = store else { return }
        let (subId, admId) = extractPromptCorrelation(from: payload)
        if subId != nil || admId != nil {
            markPromptStarted(submissionId: subId, admissionId: admId)
            if let idx = store.timeline.messages.firstIndex(where: { msg in
                guard msg.role == .user, (msg.sendStatus == .sending || msg.sendStatus == .queued) else { return false }
                if let subId = subId, msg.submissionId == subId { return true }
                if let admId = admId, msg.admissionId == admId { return true }
                return false
            }) {
                store.timeline.messages[idx].sendStatus = nil
                store.timeline.messages[idx].sendStatusDetail = nil
                store.timeline.messages[idx].canEditQueued = nil
                store.timeline.messages[idx].canCancelQueued = nil
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[idx].id)
            }
            return
        }
        if completedAssistantIndex > 0, completedAssistantIndex < store.timeline.messages.count {
            let prevIdx = completedAssistantIndex - 1
            if store.timeline.messages[prevIdx].role == .user,
               store.timeline.messages[prevIdx].sendStatus == .sending {
                store.timeline.messages[prevIdx].sendStatus = nil
                store.timeline.messages[prevIdx].sendStatusDetail = nil
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[prevIdx].id)
            }
        }
    }

    /// Reconciles local `.queued` messages and per-item `controls` (`can_edit` / `can_cancel`) against
    /// authoritative `pending` snapshots carried in `session.info` or `session.resume`.
    /// Canonical `pending` arrays include BOTH currently executing (`status == "started"`) and genuinely
    /// queued (`status == "queued"`) admissions — only truly queued items may display `.queued`.
    private func syncAuthoritativePendingQueue(from info: [String: Any]) {
        guard let store = store else { return }
        let rawItems: [[String: Any]]?
        let isLegacyQueuedOnlyList: Bool
        if let arr = info["pending"] as? [[String: Any]] {
            rawItems = arr
            isLegacyQueuedOnlyList = false
        } else if let pendingDict = info["pending"] as? [String: Any] {
            let q1 = (pendingDict["queued"] as? [[String: Any]]) ?? []
            let q2 = (pendingDict["inputs"] as? [[String: Any]]) ?? []
            let q3 = (pendingDict["items"] as? [[String: Any]]) ?? []
            rawItems = q1 + q2 + q3
            isLegacyQueuedOnlyList = false
        } else if let arr = (info["queued_prompts"] as? [[String: Any]]) ?? (info["pending_inputs"] as? [[String: Any]]) {
            rawItems = arr
            isLegacyQueuedOnlyList = true
        } else {
            rawItems = nil
            isLegacyQueuedOnlyList = false
        }
        guard let items = rawItems else { return }

        let infoRunning = (info["running"] as? Bool) ?? false
        let queueHeld = (info["queue_held"] as? Bool) ?? false
        let hasExecutingPendingItem = items.contains { item in
            let st = (nonEmptyCorrelationString(item["status"]) ?? "").lowercased()
            let steering = (item["steering"] as? Bool) ?? false
            return st == "started" || st == "running" || st == "executing" || steering
        }

        var queuedMessageIndices = Set<Int>()
        var claimedLocalIndices = Set<Int>()
        let nowTs = Date().timeIntervalSince1970

        for (itemOffset, item) in items.enumerated() {
            let rawAdmissionId = nonEmptyCorrelationString(item["admission_id"])
            let rawInputId = nonEmptyCorrelationString(item["input_id"])
            let rawQueueId = nonEmptyCorrelationString(item["queue_id"])
            let rawSubmissionId = nonEmptyCorrelationString(item["submission_id"])
                ?? nonEmptyCorrelationString(item["user_submission_id"])
                ?? nonEmptyCorrelationString(item["request_id"])
                ?? rawInputId

            let aid: String?
            let kind: QueuedPromptIdKind?
            if let a = rawAdmissionId {
                aid = a
                kind = .admission
            } else if let i = rawInputId {
                aid = i
                kind = .input
            } else if let q = rawQueueId {
                aid = q
                kind = .queue
            } else {
                aid = nil
                kind = nil
            }

            let status = (nonEmptyCorrelationString(item["status"]) ?? "").lowercased()
            let isSteering = (item["steering"] as? Bool) ?? false
            let text = (item["text"] as? String) ?? (item["content"] as? String) ?? ""
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isHiddenOrAutomation = ((item["display_kind"] as? String)?.lowercased() == "hidden")
                || ((item["automation"] as? Bool) == true)

            let directMatchIdx = store.timeline.messages.indices.first(where: { idx in
                guard !claimedLocalIndices.contains(idx) else { return false }
                let msg = store.timeline.messages[idx]
                guard msg.role == .user else { return false }
                if let a = rawAdmissionId, let ma = msg.admissionId, ma.caseInsensitiveCompare(a) == .orderedSame { return true }
                if let i = rawInputId, let ma = msg.admissionId, ma.caseInsensitiveCompare(i) == .orderedSame { return true }
                if let q = rawQueueId, let ma = msg.admissionId, ma.caseInsensitiveCompare(q) == .orderedSame { return true }
                if let s = rawSubmissionId, let ms = msg.submissionId, ms.caseInsensitiveCompare(s) == .orderedSame { return true }
                if let i = rawInputId, let ms = msg.submissionId, ms.caseInsensitiveCompare(i) == .orderedSame { return true }
                return false
            })

            // Fallback match against an unclaimed local in-flight / just-sent user bubble with identical text
            // when a pending snapshot omits `input_id`/`submission_id` or arrives before `prompt.submit` returns `admission_id`.
            let matchIdx: Int? = directMatchIdx ?? {
                guard !trimmedText.isEmpty else { return nil }
                if let inFlight = store.timeline.messages.indices.first(where: { idx in
                    guard !claimedLocalIndices.contains(idx) else { return false }
                    let msg = store.timeline.messages[idx]
                    guard msg.role == .user,
                          msg.admissionId == nil,
                          (msg.sendStatus == .sending || msg.sendStatus == .queued) else { return false }
                    return msg.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedText
                }) {
                    return inFlight
                }
                return store.timeline.messages.indices.last(where: { idx in
                    guard !claimedLocalIndices.contains(idx) else { return false }
                    let msg = store.timeline.messages[idx]
                    guard msg.role == .user,
                          msg.admissionId == nil,
                          msg.sendStatus == nil,
                          abs(nowTs - msg.timestamp.timeIntervalSince1970) <= 60 else { return false }
                    return msg.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedText
                })
            }()
            if let idx = matchIdx {
                claimedLocalIndices.insert(idx)
            }

            // 1. Currently executing / steering admissions are NEVER queued.
            if status == "started" || status == "running" || status == "executing" || isSteering {
                markPromptStarted(submissionId: rawSubmissionId, admissionId: aid)
                if let idx = matchIdx {
                    if let aid = aid { store.timeline.messages[idx].admissionId = aid }
                    if let kind = kind { store.timeline.messages[idx].admissionIdKind = kind }
                    if let sid = rawSubmissionId, store.timeline.messages[idx].submissionId == nil {
                        store.timeline.messages[idx].submissionId = sid
                    }
                    if store.timeline.messages[idx].sendStatus == .queued || store.timeline.messages[idx].sendStatus == .sending {
                        store.timeline.messages[idx].sendStatus = nil
                        store.timeline.messages[idx].sendStatusDetail = nil
                    }
                    store.timeline.messages[idx].canEditQueued = nil
                    store.timeline.messages[idx].canCancelQueued = nil
                    LocalDraftOutboxStore.shared.removeOutboxEntry(id: store.timeline.messages[idx].id)
                }
                continue
            }

            // 2. Terminal / settled admissions are no longer queued.
            if status == "terminal" || status == "completed" || status == "cancelled" || status == "canceled" || status == "failed" || status == "rejected" {
                markPromptStarted(submissionId: rawSubmissionId, admissionId: aid)
                if let idx = matchIdx,
                   (store.timeline.messages[idx].sendStatus == .queued || store.timeline.messages[idx].sendStatus == .sending) {
                    store.timeline.messages[idx].sendStatus = nil
                    store.timeline.messages[idx].sendStatusDetail = nil
                    store.timeline.messages[idx].canEditQueued = nil
                    store.timeline.messages[idx].canCancelQueued = nil
                }
                continue
            }

            // 3. Unknown admissions (e.g. lost across owner restart) must not be labeled as queued.
            if status == "unknown" {
                if let idx = matchIdx,
                   (store.timeline.messages[idx].sendStatus == .queued || store.timeline.messages[idx].sendStatus == .sending) {
                    store.timeline.messages[idx].sendStatus = .unconfirmed
                    store.timeline.messages[idx].sendStatusDetail = "提交状态待核对，请刷新会话确认"
                    store.timeline.messages[idx].canEditQueued = nil
                    store.timeline.messages[idx].canCancelQueued = nil
                }
                continue
            }

            // 4. Only `status == "queued"` (or legacy queued-only arrays omitting `status`) can be queued.
            guard status == "queued" || (status.isEmpty && isLegacyQueuedOnlyList) else {
                continue
            }

            var canEdit: Bool? = nil
            var canCancel: Bool? = nil
            if let controlsDict = item["controls"] as? [String: Any] {
                canEdit = (controlsDict["can_edit"] as? Bool)
                    ?? (controlsDict["replace"] as? Bool)
                    ?? (controlsDict["editable"] as? Bool)
                canCancel = (controlsDict["can_cancel"] as? Bool)
                    ?? (controlsDict["cancel"] as? Bool)
                    ?? (controlsDict["cancellable"] as? Bool)
            } else if let controlsArr = item["controls"] as? [String] {
                let lowerSet = Set(controlsArr.map { $0.lowercased() })
                canEdit = lowerSet.contains("replace") || lowerSet.contains("replace_queued") || lowerSet.contains("edit")
                // Canonical `queued_controls()` only lists optional `steer`/`replace`; `prompt.cancel`
                // remains valid on every genuinely queued admission.
                canCancel = true
            }

            let isWaitingBehindWork = isLegacyQueuedOnlyList
                || queueHeld
                || infoRunning
                || hasExecutingPendingItem
                || itemOffset > 0
                || (matchIdx.map { store.timeline.messages[$0].sendStatus == .queued } ?? false)

            if let idx = matchIdx {
                if let aid = aid { store.timeline.messages[idx].admissionId = aid }
                if let kind = kind { store.timeline.messages[idx].admissionIdKind = kind }
                if let sid = rawSubmissionId, !sid.isEmpty { store.timeline.messages[idx].submissionId = sid }
                store.timeline.messages[idx].canEditQueued = canEdit
                store.timeline.messages[idx].canCancelQueued = canCancel
                if isWaitingBehindWork && !hasPromptStarted(submissionId: rawSubmissionId, admissionId: aid) {
                    queuedMessageIndices.insert(idx)
                    store.timeline.messages[idx].sendStatus = .queued
                    if !text.isEmpty { store.timeline.messages[idx].text = text }
                }
            } else if isWaitingBehindWork && !isHiddenOrAutomation && !text.isEmpty && (aid != nil || rawSubmissionId != nil) {
                let restoredMsg = ChatMessage(
                    id: aid ?? rawSubmissionId ?? UUID().uuidString,
                    role: .user,
                    text: text,
                    sendStatus: .queued,
                    submissionId: rawSubmissionId,
                    admissionId: aid,
                    admissionIdKind: kind,
                    canEditQueued: canEdit,
                    canCancelQueued: canCancel
                )
                store.timeline.messages.append(restoredMsg)
                queuedMessageIndices.insert(store.timeline.messages.count - 1)
            }
        }

        // Any local `.queued` message absent from an explicit authoritative `pending` snapshot has left the queue
        for idx in store.timeline.messages.indices
            where store.timeline.messages[idx].role == .user
            && store.timeline.messages[idx].sendStatus == .queued
            && !queuedMessageIndices.contains(idx) {
            store.timeline.messages[idx].sendStatus = nil
            store.timeline.messages[idx].sendStatusDetail = nil
            store.timeline.messages[idx].canEditQueued = nil
            store.timeline.messages[idx].canCancelQueued = nil
        }
    }
}

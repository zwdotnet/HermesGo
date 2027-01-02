import AgentAppCore
import Foundation
import SwiftUI

/// Owns workspace/session synchronization, cold-start SQLite hydration, session navigation,
/// cursor/offset upward pagination, runtime session attachment, node/session branching,
/// CRUD actions, bookmarks, and local cache maintenance.
@MainActor
final class SessionSyncCoordinator {
    private weak var store: AppStore?

    private(set) var hasLoadedArchivedOnce: Bool = false
    private(set) var activeConversationContextId: UUID = UUID()
    private var pendingSessionsRefresh: Bool = false
    private var pendingIncludeArchived: Bool = false
    private var activeSessionsRefreshTask: Task<Void, Never>?
    private var sessionsRefreshDebounceTask: Task<Void, Never>?
    private var anchorPersistDebounceTask: Task<Void, Never>?
    private var inFlightAttachTasks: [String: Task<String?, Never>] = [:]
    private var sessionOpenToken: Int = 0
    private var olderPaginationToken: UInt64 = 0

    private let activeSessionsPageSize = 100
    private let archivedSessionsPageSize = 50
    private var nextActiveSessionsOffset: Int = 0
    private var nextArchivedSessionsOffset: Int = 0

    func attach(to store: AppStore) {
        self.store = store
    }

    func bumpSessionOpenToken() {
        sessionOpenToken &+= 1
    }

    private func cancelInFlightPagination() {
        olderPaginationToken &+= 1
        store?.timeline.isLoadingOlderMessages = false
    }

    func resetOnServerSwitch() {
        activeSessionsRefreshTask?.cancel()
        activeSessionsRefreshTask = nil
        pendingSessionsRefresh = false
        pendingIncludeArchived = false
        hasLoadedArchivedOnce = false
        activeConversationContextId = UUID()
        nextActiveSessionsOffset = 0
        nextArchivedSessionsOffset = 0
        store?.sessionList.hasMoreActiveSessions = false
        store?.sessionList.hasMoreArchivedSessions = false
        store?.sessionList.archivedLoadError = nil
        cancelInFlightPagination()
    }

    func resetOnDisconnect() {
        activeSessionsRefreshTask?.cancel()
        activeSessionsRefreshTask = nil
        sessionsRefreshDebounceTask?.cancel()
        sessionsRefreshDebounceTask = nil
        flushPendingReadingPositionImmediately()
        cancelInFlightAttachTasks()
        cancelInFlightPagination()
        store?.promptPipeline.resetInFlightSessionCreation()
        hasLoadedArchivedOnce = false
        pendingSessionsRefresh = false
        pendingIncludeArchived = false
    }

    func cancelInFlightAttachTasks() {
        for (_, task) in inFlightAttachTasks {
            task.cancel()
        }
        inFlightAttachTasks.removeAll()
    }

    // MARK: - Cold-Start Offline Hydration

    func hydrateOfflineSnapshot(for server: ServerProfile) {
        guard let store = store else { return }
        let serverId = server.id.uuidString
        store.sessionList.activeServerKey = serverId
        store.sessionList.hydrateFromCache(serverId: serverId)
        store.timeline.hydrateBookmarks(serverId: serverId, currentSessionId: nil)

        if let lastSessionId = LocalCacheDatabase.shared.lastOpenedSessionIdSync(serverId: serverId) {
            let cachedMsgs = store.timeline.cachedMessages(serverId: serverId, sessionId: lastSessionId)
            let hasSummary = store.sessionList.sessions.contains(where: { $0.id == lastSessionId })
                || store.sessionList.archivedSessions.contains(where: { $0.id == lastSessionId })
            if hasSummary || (cachedMsgs?.isEmpty == false) {
                store.sessionList.selectedSessionId = lastSessionId
                let uiState = LocalCacheDatabase.shared.loadSessionUIStateSync(serverId: serverId, sessionId: lastSessionId)
                if let msgs = cachedMsgs {
                    applyHydratedCachedTranscript(
                        cached: msgs,
                        savedUIState: uiState,
                        sessionId: lastSessionId
                    )
                } else {
                    store.timeline.oldestCursor = nil
                    store.timeline.hasMoreHistory = false
                    store.timeline.loadedRemoteRowCount = 0
                    store.timeline.paginationCheckpoints = []
                }
                store.timeline.currentIsPinnedToBottom = uiState?.isPinnedToBottom ?? true
                store.timeline.currentAnchorMessageId = uiState?.anchorMessageId
                store.timeline.refreshBookmarkIdSet(forSessionId: lastSessionId)
                if let summary = store.sessionList.selectedSession {
                    if let cwd = summary.cwd, !cwd.isEmpty {
                        store.composer.selectedWorkspaceCwd = cwd
                    }
                    applySummaryUsage(summary)
                }
                store.composer.updateDraftContext(serverId: server.id, sessionId: lastSessionId, restoreSaved: true)
                if let ui = uiState,
                   !ui.isPinnedToBottom,
                   let anchorId = ui.anchorMessageId,
                   store.timeline.messages.contains(where: { $0.id == anchorId }) {
                    store.timeline.requestScrollToMessage(id: anchorId, animated: false, highlight: false)
                } else {
                    store.timeline.requestScrollToBottom(animated: false)
                }
                return
            }
        }

        // Recover any unconfirmed/failed first-turn prompts sent on an unsaved new session (`"__new__"`)
        let orphanNewSessionOutbox = mergeOutboxEntries(into: [], sessionId: "__new__", allowDeliveryPurge: false)
        if !orphanNewSessionOutbox.isEmpty {
            store.timeline.messages = orphanNewSessionOutbox
            store.timeline.updateTurnCount()
        }
        store.composer.updateDraftContext(serverId: server.id, sessionId: nil, restoreSaved: true)
    }

    // MARK: - Workspaces & Sessions Refresh

    func refreshWorkspaces() async {
        guard let store = store, !store.isDemoMode else { return }
        let targetServerKey = store.connection.activeServerKey
        do {
            let (fetched, defCwd) = try await store.backend.fetchWorkspaces()
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.sessionList.defaultWorkspaceCwd = defCwd
            store.sessionList.mergeWorkspaces(fetched: fetched)
            if store.composer.selectedWorkspaceCwd.isEmpty && !defCwd.isEmpty {
                store.composer.selectedWorkspaceCwd = defCwd
            }
        } catch {
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.sessionList.mergeWorkspaces(fetched: [])
        }
    }

    func scheduleRefreshSessions(delayMs: UInt64 = 800, includeArchived: Bool = false) {
        guard let store = store, !store.isDemoMode else { return }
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
        guard let store = store, !store.isDemoMode else { return }
        if let inFlight = activeSessionsRefreshTask {
            pendingSessionsRefresh = true
            pendingIncludeArchived = pendingIncludeArchived || includeArchived
            await inFlight.value
            return
        }

        let initialArchivedFlag = includeArchived
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self = self, let store = self.store, !store.isDemoMode else { return }
            var nextArchivedFlag = initialArchivedFlag
            store.sessionList.isLoadingSessions = true
            defer {
                store.sessionList.isLoadingSessions = false
                self.activeSessionsRefreshTask = nil
            }
            while !Task.isCancelled {
                await self.performSingleSessionsRefreshPass(includeArchived: nextArchivedFlag)
                guard self.pendingSessionsRefresh, !Task.isCancelled else { break }
                self.pendingSessionsRefresh = false
                let queuedArchived = self.pendingIncludeArchived
                self.pendingIncludeArchived = false
                nextArchivedFlag = queuedArchived
            }
        }
        activeSessionsRefreshTask = task
        await task.value
    }

    private func performSingleSessionsRefreshPass(includeArchived: Bool) async {
        guard let store = store, !store.isDemoMode else { return }
        let targetServerKey = store.connection.activeServerKey
        let targetBackend = store.backend
        do {
            let activeLimit = activeSessionsPageSize
            let archivedLimit = archivedSessionsPageSize
            if includeArchived {
                async let active = targetBackend.fetchSessions(archived: "exclude", limit: activeLimit, offset: 0)
                async let archivedTask = targetBackend.fetchSessions(archived: "only", limit: archivedLimit, offset: 0)
                let firstActiveRaw = try await active
                var activeOffset = firstActiveRaw.count
                var activeHasMore = firstActiveRaw.count >= activeLimit
                var fetchedActive = firstActiveRaw.filter { !$0.isSubagentSession }
                if activeHasMore,
                   let secondPage = try? await targetBackend.fetchSessions(archived: "exclude", limit: activeLimit, offset: activeOffset) {
                    activeOffset += secondPage.count
                    activeHasMore = secondPage.count >= activeLimit
                    fetchedActive = Self.dedupSessions(fetchedActive + secondPage.filter { !$0.isSubagentSession })
                }

                var fetchedArchived: [SessionSummary]? = nil
                var archOffset = 0
                var archHasMore = false
                var archError: String? = nil
                do {
                    let firstArchRaw = try await archivedTask
                    archOffset = firstArchRaw.count
                    archHasMore = firstArchRaw.count >= archivedLimit
                    var firstArch = firstArchRaw.filter { !$0.isSubagentSession }
                    if archHasMore,
                       let secondArch = try? await targetBackend.fetchSessions(archived: "only", limit: archivedLimit, offset: archOffset) {
                        archOffset += secondArch.count
                        archHasMore = secondArch.count >= archivedLimit
                        firstArch = Self.dedupSessions(firstArch + secondArch.filter { !$0.isSubagentSession })
                    }
                    fetchedArchived = firstArch
                } catch {
                    archError = error.localizedDescription
                }

                guard store.connection.activeServerKey == targetServerKey else { return }
                store.sessionList.sessions = fetchedActive
                nextActiveSessionsOffset = activeOffset
                store.sessionList.hasMoreActiveSessions = activeHasMore

                if let fetchedArchived = fetchedArchived {
                    store.sessionList.archivedSessions = fetchedArchived
                    nextArchivedSessionsOffset = archOffset
                    store.sessionList.hasMoreArchivedSessions = archHasMore
                    store.sessionList.archivedLoadError = nil
                    hasLoadedArchivedOnce = true
                } else {
                    store.sessionList.archivedLoadError = archError ?? "归档读取失败"
                }
                store.sessionList.mergeWorkspaces(fetched: store.sessionList.workspaces)
                if store.sessionList.expandedWorkspaces.isEmpty, let first = store.sessionList.groupedWorkspaces.first {
                    store.sessionList.expandedWorkspaces.insert(first.groupKey)
                }
                store.sessionList.persistSessionsToCache(
                    serverId: targetServerKey,
                    includeArchived: fetchedArchived != nil
                )
            } else {
                let firstActiveRaw = try await targetBackend.fetchSessions(archived: "exclude", limit: activeLimit, offset: 0)
                var activeOffset = firstActiveRaw.count
                var activeHasMore = firstActiveRaw.count >= activeLimit
                var fetchedActive = firstActiveRaw.filter { !$0.isSubagentSession }
                if activeHasMore,
                   let secondPage = try? await targetBackend.fetchSessions(archived: "exclude", limit: activeLimit, offset: activeOffset) {
                    activeOffset += secondPage.count
                    activeHasMore = secondPage.count >= activeLimit
                    fetchedActive = Self.dedupSessions(fetchedActive + secondPage.filter { !$0.isSubagentSession })
                }
                guard store.connection.activeServerKey == targetServerKey else { return }
                store.sessionList.sessions = fetchedActive
                nextActiveSessionsOffset = activeOffset
                store.sessionList.hasMoreActiveSessions = activeHasMore
                store.sessionList.mergeWorkspaces(fetched: store.sessionList.workspaces)
                if store.sessionList.expandedWorkspaces.isEmpty, let first = store.sessionList.groupedWorkspaces.first {
                    store.sessionList.expandedWorkspaces.insert(first.groupKey)
                }
                store.sessionList.persistSessionsToCache(serverId: targetServerKey, includeArchived: false)
            }
            if store.backend.isConnected {
                Task { await refreshActiveSessionStatuses() }
            }
        } catch {
            guard store.connection.activeServerKey == targetServerKey else { return }
            if store.sessionList.sessions.isEmpty {
                store.showToast("加载会话失败: \(error.localizedDescription)")
            }
        }
    }

    func loadMoreSessions(archived explicitArchived: Bool? = nil) async {
        guard let store = store, !store.isDemoMode, !store.sessionList.isLoadingMoreSessions else { return }
        let isArchived = explicitArchived ?? (store.navigation.sidebarTab == .archived)
        let hasMore = isArchived ? store.sessionList.hasMoreArchivedSessions : store.sessionList.hasMoreActiveSessions
        guard hasMore else { return }

        let targetServerKey = store.connection.activeServerKey
        let targetBackend = store.backend
        let limit = isArchived ? archivedSessionsPageSize : activeSessionsPageSize
        let offset = isArchived ? nextArchivedSessionsOffset : nextActiveSessionsOffset

        store.sessionList.isLoadingMoreSessions = true
        defer { store.sessionList.isLoadingMoreSessions = false }

        do {
            let nextBatch = try await targetBackend.fetchSessions(
                archived: isArchived ? "only" : "exclude",
                limit: limit,
                offset: offset
            )
            guard store.connection.activeServerKey == targetServerKey else { return }
            let visibleBatch = nextBatch.filter { !$0.isSubagentSession }
            if isArchived {
                nextArchivedSessionsOffset += nextBatch.count
                store.sessionList.hasMoreArchivedSessions = nextBatch.count >= limit
                store.sessionList.archivedLoadError = nil
                store.sessionList.archivedSessions = Self.dedupSessions(store.sessionList.archivedSessions + visibleBatch)
                store.sessionList.persistSessionsToCache(serverId: targetServerKey, includeArchived: true)
            } else {
                nextActiveSessionsOffset += nextBatch.count
                store.sessionList.hasMoreActiveSessions = nextBatch.count >= limit
                store.sessionList.sessions = Self.dedupSessions(store.sessionList.sessions + visibleBatch)
                store.sessionList.mergeWorkspaces(fetched: store.sessionList.workspaces)
                store.sessionList.persistSessionsToCache(serverId: targetServerKey, includeArchived: false)
            }
        } catch {
            guard store.connection.activeServerKey == targetServerKey else { return }
            store.showToast("加载更多会话失败: \(error.localizedDescription)")
        }
    }

    private static func dedupSessions(_ list: [SessionSummary]) -> [SessionSummary] {
        var seen = Set<String>()
        var out: [SessionSummary] = []
        out.reserveCapacity(list.count)
        for item in list where seen.insert(item.id).inserted {
            out.append(item)
        }
        return out
    }

    func refreshActiveSessionStatuses() async {
        guard let store = store, !store.isDemoMode, store.backend.isConnected else { return }
        let targetServerKey = store.connection.activeServerKey
        guard let rows = await store.backend.fetchActiveSessionStatuses(
            profileName: store.connection.activeServer?.profileName,
            currentSessionId: store.sessionList.selectedSessionId
        ) else { return }
        guard store.connection.activeServerKey == targetServerKey else { return }

        var nextRunning = Set<String>()
        for row in rows {
            guard let sid = (row["id"] as? String) ?? (row["session_key"] as? String), !sid.isEmpty else { continue }
            let status = (row["status"] as? String ?? "").lowercased()
            if status == "working" || status == "starting" || status == "waiting" {
                nextRunning.insert(sid)
            }
        }
        let finished = store.sessionList.runningSessionIds.subtracting(nextRunning)
        for sid in finished where sid != store.sessionList.selectedSessionId && sid != store.timeline.activeRuntimeSessionId {
            store.sessionList.markSessionUnread(sid)
        }
        if store.timeline.isStreaming {
            if let sel = store.sessionList.selectedSessionId { nextRunning.insert(sel) }
            if let rt = store.timeline.activeRuntimeSessionId { nextRunning.insert(rt) }
        }
        if store.sessionList.runningSessionIds != nextRunning {
            store.sessionList.runningSessionIds = nextRunning
        }
    }

    // MARK: - Transcript Sync, Page-Aligned Checkpoints & Persistence Helpers

    private func applyHydratedCachedTranscript(
        cached: [ChatMessage],
        savedUIState: SessionUIStateRecord?,
        sessionId: String
    ) {
        guard let store = store else { return }
        let confirmedCached = cached.filter { $0.sendStatus == nil }
        let isVerifiedBoundary: Bool = {
            guard let ui = savedUIState else { return false }
            if ui.isBoundaryVerified {
                return ui.boundaryFirstMessageId == nil || ui.boundaryFirstMessageId == confirmedCached.first?.id
            }
            // Pre-v2 cache records below the 200-row cap were never truncated and remain safe
            return confirmedCached.count < LocalCacheDatabase.maxCachedMessagesPerSession
        }()

        store.timeline.messages = mergeOutboxEntries(into: confirmedCached, sessionId: sessionId, allowDeliveryPurge: false)
        store.timeline.updateTurnCount()

        if isVerifiedBoundary, let ui = savedUIState, !confirmedCached.isEmpty {
            store.timeline.oldestCursor = ui.oldestCursor
            store.timeline.hasMoreHistory = ui.hasMoreRemote
            store.timeline.loadedRemoteRowCount = ui.loadedRemoteRowCount
            store.timeline.paginationCheckpoints = [
                PaginationPageCheckpoint(
                    retainedMessageCount: confirmedCached.count,
                    boundaryFirstMessageId: confirmedCached.first?.id,
                    oldestCursor: ui.oldestCursor,
                    hasMoreRemote: ui.hasMoreRemote,
                    loadedRemoteRowCount: ui.loadedRemoteRowCount
                )
            ]
        } else {
            // Unverified/legacy truncated cache: display cached tail offline, then re-establish a clean contiguous window on sync
            store.timeline.oldestCursor = nil
            store.timeline.hasMoreHistory = true
            store.timeline.loadedRemoteRowCount = 0
            store.timeline.paginationCheckpoints = []
        }
    }

    private func integrateFreshLatestPage(
        _ page: MessagePageResult,
        sessionId: String
    ) -> [ChatMessage] {
        guard let store = store else { return page.messages }
        let existingConfirmed = store.timeline.messages.filter { $0.sendStatus == nil }
        let baseCP = PaginationPageCheckpoint(
            retainedMessageCount: page.messages.count,
            boundaryFirstMessageId: page.messages.first?.id,
            oldestCursor: page.nextBeforeCursor,
            hasMoreRemote: page.hasMore,
            loadedRemoteRowCount: page.rawRowCount
        )

        if !store.timeline.paginationCheckpoints.isEmpty,
           !existingConfirmed.isEmpty,
           let firstFreshId = page.messages.first?.id,
           let splitIndex = existingConfirmed.firstIndex(where: { $0.id == firstFreshId }),
           splitIndex > 0 {
            let olderPrefix = Array(existingConfirmed.prefix(splitIndex))
            let freshIds = Set(page.messages.map { $0.id })
            let dedupedPrefix = olderPrefix.filter { !freshIds.contains($0.id) }
            let combinedConfirmed = dedupedPrefix + page.messages
            let tailAdded = max(0, combinedConfirmed.count - existingConfirmed.count)

            if tailAdded > 0 {
                store.timeline.recordTailMessagesAppended(confirmedDelta: tailAdded)
            }
            if !store.timeline.paginationCheckpoints.contains(where: { $0.retainedMessageCount == baseCP.retainedMessageCount }) {
                store.timeline.paginationCheckpoints.insert(baseCP, at: 0)
            } else if let idx = store.timeline.paginationCheckpoints.firstIndex(where: { $0.retainedMessageCount == baseCP.retainedMessageCount }) {
                store.timeline.paginationCheckpoints[idx] = baseCP
            }
            return mergeOutboxEntries(into: combinedConfirmed, sessionId: sessionId, allowDeliveryPurge: true)
        }

        // Fresh contiguous baseline from the latest remote page (zero gaps)
        store.timeline.oldestCursor = page.nextBeforeCursor
        store.timeline.hasMoreHistory = page.hasMore
        store.timeline.loadedRemoteRowCount = page.rawRowCount
        store.timeline.paginationCheckpoints = page.messages.isEmpty ? [] : [baseCP]
        return mergeOutboxEntries(into: page.messages, sessionId: sessionId, allowDeliveryPurge: true)
    }

    func refreshTranscriptForCurrentSession(sessionId: String, onlyIfPinned: Bool) async {
        guard let store = store else { return }
        let expectedServerKey = store.connection.activeServerKey
        let expectedContextId = activeConversationContextId
        do {
            let page = try await store.backend.fetchMessagesPage(sessionId: sessionId, limit: 60, beforeCursor: nil, offset: 0)
            guard store.connection.activeServerKey == expectedServerKey,
                  activeConversationContextId == expectedContextId,
                  store.sessionList.selectedSessionId == sessionId,
                  store.timeline.lastStreamMessageId == nil else { return }

            let combined = integrateFreshLatestPage(page, sessionId: sessionId)
            store.timeline.hasSyncedCurrentSession = true

            if hasTranscriptChanged(old: store.timeline.messages, new: combined) {
                store.timeline.messages = combined
                store.timeline.updateTurnCount()
                store.timeline.requestScrollToBottom(animated: false, onlyIfPinned: onlyIfPinned)
            }

            store.timeline.persistMessagesAndUIState(
                combined,
                serverId: expectedServerKey,
                sessionId: sessionId,
                isPinnedToBottom: store.timeline.currentIsPinnedToBottom,
                anchorMessageId: store.timeline.currentAnchorMessageId
            )
        } catch {
            AppLogger.shared.warn("Session", "background transcript sync failed sid=\(sessionId.prefix(16)): \(error.localizedDescription)")
        }
    }

    private func hasTranscriptChanged(old: [ChatMessage], new: [ChatMessage]) -> Bool {
        old != new
    }

    /// Authoritatively confirms delivery ONLY when a confirmed server message carries the exact `submission_id`.
    /// Prevents local cached failed copies or ambiguous same-text messages from silently purging persistent outbox records.
    static func isOutboxEntryDelivered(_ entry: OutboxEntry, in serverMessages: [ChatMessage]) -> Bool {
        serverMessages.contains { msg in
            msg.sendStatus == nil
                && msg.submissionId != nil
                && msg.submissionId == entry.submissionId
        }
    }

    /// Detects whether the server transcript contains a recent confirmed user message with identical text and
    /// attachment count within `[entry.createdAt - 3s, entry.createdAt + 45s]` when `submission_id` is absent.
    /// Such entries are surfaced as `.unconfirmed` ("待核对") rather than silently deleted.
    static func hasAmbiguousSameTextMatch(_ entry: OutboxEntry, in serverMessages: [ChatMessage]) -> Bool {
        let trimmedEntry = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedTexts: Set<String> = trimmedEntry.isEmpty
            ? ["", "请查看我发送的图片"]
            : [trimmedEntry]
        let minAllowedTimestamp = entry.createdAt - 3.0
        let maxAllowedTimestamp = entry.createdAt + 45.0

        return serverMessages.suffix(16).contains { msg in
            guard msg.role == .user,
                  msg.sendStatus == nil,
                  msg.hasAuthoritativeTimestamp else { return false }
            let ts = msg.timestamp.timeIntervalSince1970
            guard ts >= minAllowedTimestamp && ts <= maxAllowedTimestamp else { return false }
            let msgText = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard expectedTexts.contains(msgText) else { return false }
            if !entry.attachments.isEmpty && msg.images.count != entry.attachments.count {
                return false
            }
            return true
        }
    }

    func mergeOutboxEntries(
        into serverMessages: [ChatMessage],
        sessionId: String,
        allowDeliveryPurge: Bool = true
    ) -> [ChatMessage] {
        guard let store = store else { return serverMessages }
        let pending = LocalDraftOutboxStore.shared.entries(forServer: store.connection.activeServerId, sessionId: sessionId)
        guard !pending.isEmpty else { return serverMessages }
        var combined = serverMessages
        for entry in pending {
            if allowDeliveryPurge && Self.isOutboxEntryDelivered(entry, in: serverMessages) {
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: entry.id)
                continue
            }
            if combined.contains(where: { $0.id == entry.id || ($0.submissionId != nil && $0.submissionId == entry.submissionId) }) {
                continue
            }
            let ambiguousMatch = allowDeliveryPurge && Self.hasAmbiguousSameTextMatch(entry, in: serverMessages)
            let resolvedStatus: MessageSendStatus
            let resolvedDetail: String?
            if ambiguousMatch {
                resolvedStatus = .unconfirmed
                resolvedDetail = "服务端已有同文消息，请核对是否已送达（点移除可忽略，点重试幂等重发）"
                LocalDraftOutboxStore.shared.markUnconfirmed(id: entry.id, detail: resolvedDetail)
            } else {
                switch entry.state {
                case .sending:
                    resolvedStatus = .sending
                    resolvedDetail = entry.lastError
                case .unconfirmed:
                    resolvedStatus = .unconfirmed
                    resolvedDetail = entry.lastError ?? "发送结果待核对，可点击重试幂等重发"
                case .failed:
                    resolvedStatus = .failed
                    resolvedDetail = entry.lastError
                }
            }
            combined.append(ChatMessage(
                id: entry.id,
                role: .user,
                text: entry.text,
                timestamp: Date(timeIntervalSince1970: entry.createdAt),
                sendStatus: resolvedStatus,
                sendStatusDetail: resolvedDetail,
                submissionId: entry.submissionId,
                attachmentRefs: entry.attachments
            ))
        }
        return combined
    }

    private func applySummaryUsage(_ summary: SessionSummary) {
        guard let store = store else { return }
        let inp = summary.inputTokens ?? 0
        let out = summary.outputTokens ?? 0
        if inp + out > 0 {
            store.timeline.usage.inputTokens = inp
            store.timeline.usage.outputTokens = out
            store.timeline.usage.totalTokens = inp + out
        }
        if let tc = summary.toolCallCount, tc > 0 {
            store.timeline.usage.calls = tc
        }
    }

    func updateReadingPosition(isPinnedToBottom: Bool, anchorMessageId: String?) {
        guard let store = store else { return }
        store.timeline.currentIsPinnedToBottom = isPinnedToBottom
        if let anchor = anchorMessageId, !anchor.isEmpty {
            store.timeline.currentAnchorMessageId = anchor
        } else if isPinnedToBottom {
            store.timeline.currentAnchorMessageId = store.timeline.messages.last?.id
        }
        guard !store.isDemoMode, let sid = store.sessionList.selectedSessionId else { return }
        anchorPersistDebounceTask?.cancel()
        anchorPersistDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self = self, let store = self.store else { return }
            self.anchorPersistDebounceTask = nil
            guard store.sessionList.selectedSessionId == sid else { return }
            self.persistSessionUIState(
                sessionId: sid,
                isPinnedToBottom: store.timeline.currentIsPinnedToBottom,
                anchorMessageId: store.timeline.currentAnchorMessageId
            )
        }
    }

    func flushPendingReadingPositionImmediately() {
        guard anchorPersistDebounceTask != nil else { return }
        anchorPersistDebounceTask?.cancel()
        anchorPersistDebounceTask = nil
        guard let store = store, !store.isDemoMode, let sid = store.sessionList.selectedSessionId else { return }
        persistSessionUIState(
            sessionId: sid,
            isPinnedToBottom: store.timeline.currentIsPinnedToBottom,
            anchorMessageId: store.timeline.currentAnchorMessageId
        )
    }

    func persistSessionUIState(sessionId: String, isPinnedToBottom: Bool, anchorMessageId: String? = nil) {
        guard let store = store, !store.isDemoMode else { return }
        let snapshot = store.timeline.buildAlignedDiskSnapshot(
            from: store.timeline.messages,
            serverId: store.connection.activeServerKey,
            sessionId: sessionId,
            isPinnedToBottom: isPinnedToBottom,
            anchorMessageId: anchorMessageId
        )
        LocalCacheDatabase.shared.saveSessionUIState(snapshot.uiState)
    }

    // MARK: - Session Navigation, Pagination & Runtime Attachment

    func startNewSession(cwd: String? = nil) {
        guard let store = store else { return }
        flushPendingReadingPositionImmediately()
        store.composer.flushCurrentDraftImmediately()
        store.composer.speechInput.stopRecording()
        store.streamEngine.stopStreamWatchdog()
        cancelInFlightAttachTasks()
        cancelInFlightPagination()
        store.promptPipeline.resetInFlightSessionCreation()
        activeConversationContextId = UUID()
        sessionOpenToken &+= 1
        store.navigation.activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            store.navigation.isDrawerOpen = false
        }
        store.sessionList.selectedSessionId = nil
        store.timeline.resetForNewSession(
            model: store.modelConfig.currentModel,
            provider: store.modelConfig.currentProvider
        )
        let orphanNewOutbox = mergeOutboxEntries(into: [], sessionId: "__new__", allowDeliveryPurge: false)
        if !orphanNewOutbox.isEmpty {
            store.timeline.messages = orphanNewOutbox
            store.timeline.updateTurnCount()
        }
        if let cwd = cwd, !cwd.isEmpty {
            store.composer.selectedWorkspaceCwd = cwd
        } else if store.composer.selectedWorkspaceCwd.isEmpty && !store.sessionList.defaultWorkspaceCwd.isEmpty {
            store.composer.selectedWorkspaceCwd = store.sessionList.defaultWorkspaceCwd
        }
        store.composer.updateDraftContext(serverId: store.connection.activeServerId, sessionId: nil, restoreSaved: true)
    }

    func openSessionFromNotification(serverId: String?, sessionId: String) async {
        guard let store = store else { return }
        store.navigation.dismissSheetIfMatching { _ in true }
        if let serverId = serverId,
           !serverId.isEmpty,
           serverId != store.connection.activeServerKey,
           let targetServer = store.connection.servers.first(where: { $0.id.uuidString == serverId }),
           !store.isDemoMode {
            await store.connect(to: targetServer, userInitiated: true, silentToast: true)
        }
        await openSession(id: sessionId)
    }

    func openSession(id: String) async {
        guard let store = store else { return }
        let isSameSession = (store.sessionList.selectedSessionId == id && !store.timeline.messages.isEmpty)
        if !isSameSession {
            flushPendingReadingPositionImmediately()
            store.composer.flushCurrentDraftImmediately()
            store.composer.speechInput.stopRecording()
            store.timeline.discardPendingStreamDeltas()
            store.streamEngine.stopStreamWatchdog()
            cancelInFlightAttachTasks()
            cancelInFlightPagination()
            store.promptPipeline.resetInFlightSessionCreation()
            activeConversationContextId = UUID()
        }
        sessionOpenToken &+= 1
        let myToken = sessionOpenToken
        let myContextId = activeConversationContextId

        store.navigation.activeOverlay = .none
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            store.navigation.isDrawerOpen = false
        }
        store.sessionList.selectedSessionId = id
        store.timeline.refreshBookmarkIdSet(forSessionId: id)
        if !isSameSession {
            store.composer.updateDraftContext(serverId: store.connection.activeServerId, sessionId: id, restoreSaved: true)
        }
        store.sessionList.markSessionRead(id)

        if !isSameSession {
            store.timeline.activeRuntimeSessionId = nil
            store.timeline.activeSessionRevision = 0
            store.timeline.activeExecutionGeneration = 0
            store.timeline.pendingApprovals = []
            store.timeline.pendingClarifies = []
            store.timeline.submittingApprovalIds = []
            store.timeline.submittingClarifyIds = []
            store.timeline.approvalErrors = [:]
            store.timeline.clarifyErrors = [:]
            store.timeline.statusLine = nil
            store.timeline.lastStreamMessageId = nil
            store.timeline.hasMoreHistory = false
            store.timeline.isLoadingOlderMessages = false
            store.timeline.olderHistoryError = nil
            store.timeline.oldestCursor = nil
            store.timeline.loadedRemoteRowCount = 0
            store.timeline.paginationCheckpoints = []
            store.timeline.hasSyncedCurrentSession = false
            store.timeline.isStreaming = store.sessionList.runningSessionIds.contains(id)
            store.timeline.activeTurnStartedAt = store.timeline.isStreaming ? store.streamEngine.resolveActiveTurnStart(for: id) : nil
            if store.timeline.isStreaming {
                store.streamEngine.startStreamWatchdogIfNeeded()
            }
            store.timeline.usage = SessionUsage()
        }

        if let summary = store.sessionList.selectedSession {
            if let cwd = summary.cwd, !cwd.isEmpty { store.composer.selectedWorkspaceCwd = cwd }
            applySummaryUsage(summary)
        }

        if store.isDemoMode {
            DemoDataSeeder.loadDemoMessages(into: store, for: id)
            store.timeline.refreshBookmarkIdSet(forSessionId: id)
            store.timeline.requestScrollToBottom()
            return
        }

        let serverId = store.connection.activeServerKey
        let cached = store.timeline.cachedMessages(serverId: serverId, sessionId: id)
        let savedUIState = LocalCacheDatabase.shared.loadSessionUIStateSync(serverId: serverId, sessionId: id)
        let restoredPinned = isSameSession ? store.timeline.currentIsPinnedToBottom : (savedUIState?.isPinnedToBottom ?? true)
        let restoredAnchor = isSameSession ? store.timeline.currentAnchorMessageId : savedUIState?.anchorMessageId
        store.timeline.currentIsPinnedToBottom = restoredPinned
        store.timeline.currentAnchorMessageId = restoredAnchor

        if let cached = cached {
            if !isSameSession {
                applyHydratedCachedTranscript(
                    cached: cached,
                    savedUIState: savedUIState,
                    sessionId: id
                )
            }
            store.timeline.isLoadingMessages = false
            if !restoredPinned,
               let anchorId = restoredAnchor,
               store.timeline.messages.contains(where: { $0.id == anchorId }) {
                store.timeline.requestScrollToMessage(id: anchorId, animated: false, highlight: false)
            } else {
                store.timeline.requestScrollToBottom()
            }
        } else if !isSameSession {
            store.timeline.messages = []
            store.timeline.isLoadingMessages = true
        }
        persistSessionUIState(sessionId: id, isPinnedToBottom: restoredPinned, anchorMessageId: restoredAnchor)

        if store.backend.isConnected && store.timeline.activeRuntimeSessionId == nil {
            Task { [weak self] in
                await self?.attachRuntimeSession(storedId: id, showError: false)
            }
        }

        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let page = try await store.backend.fetchMessagesPage(sessionId: id, limit: 60, beforeCursor: nil, offset: 0)
            guard sessionOpenToken == myToken,
                  activeConversationContextId == myContextId,
                  store.connection.activeServerKey == serverId,
                  store.sessionList.selectedSessionId == id,
                  store.timeline.lastStreamMessageId == nil else { return }

            let combined = integrateFreshLatestPage(page, sessionId: id)
            let elapsed = max(1, Int((Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0).rounded()))
            store.timeline.hasSyncedCurrentSession = true

            if cached == nil || hasTranscriptChanged(old: store.timeline.messages, new: combined) {
                store.timeline.messages = combined
                store.timeline.updateTurnCount()
                if !store.timeline.currentIsPinnedToBottom,
                   let anchorId = store.timeline.currentAnchorMessageId,
                   combined.contains(where: { $0.id == anchorId }) {
                    store.timeline.requestScrollToMessage(id: anchorId, animated: false, highlight: false)
                } else {
                    store.timeline.requestScrollToBottom(onlyIfPinned: cached != nil)
                }
            }

            store.timeline.persistMessagesAndUIState(
                combined,
                serverId: serverId,
                sessionId: id,
                isPinnedToBottom: store.timeline.currentIsPinnedToBottom,
                anchorMessageId: store.timeline.currentAnchorMessageId
            )
            store.timeline.isLoadingMessages = false
            AppLogger.shared.info("Session", "opened sid=\(id.prefix(16)) msgs=\(page.messages.count) hasMore=\(page.hasMore) cached=\(cached != nil) (\(elapsed) ms)")
        } catch {
            guard sessionOpenToken == myToken else { return }
            store.timeline.isLoadingMessages = false
            AppLogger.shared.error("Session", "fetch messages failed sid=\(id.prefix(16)): \(error.localizedDescription)")
            if cached == nil {
                store.showToast("加载历史消息失败: \(error.localizedDescription)")
            }
        }
    }

    func loadOlderMessages(beforePrepend: @escaping () -> Void) async {
        guard let store = store,
              !store.isDemoMode,
              let sid = store.sessionList.selectedSessionId,
              store.timeline.hasMoreHistory,
              !store.timeline.isLoadingOlderMessages else { return }

        olderPaginationToken &+= 1
        let myPaginationToken = olderPaginationToken
        let expectedServerKey = store.connection.activeServerKey
        let expectedContextId = activeConversationContextId

        store.timeline.isLoadingOlderMessages = true
        store.timeline.olderHistoryError = nil
        defer {
            // Dedicated pagination token: outgoing message sends in the same conversation NEVER strand `isLoadingOlderMessages`
            if olderPaginationToken == myPaginationToken {
                store.timeline.isLoadingOlderMessages = false
            }
        }

        do {
            var accumulatedOlder: [ChatMessage] = []
            var existingIds = Set(store.timeline.messages.map { $0.id })
            var hops = 0

            // Walk across up to 3 consecutive empty-visible pages (e.g. hidden/tool-only batches) as long as cursor/rows advance
            while hops < 3 {
                hops += 1
                let cursor = store.timeline.oldestCursor
                let confirmedRemoteMsgsCount = store.timeline.messages.filter { $0.sendStatus == nil }.count + accumulatedOlder.count
                // Offset strictly counts contiguous consumed remote raw rows — never inflated by local unsent/failed outbox bubbles
                let fallbackOffset = (cursor == nil)
                    ? (store.timeline.loadedRemoteRowCount > 0 ? store.timeline.loadedRemoteRowCount : confirmedRemoteMsgsCount)
                    : 0

                let page: MessagePageResult
                do {
                    page = try await store.backend.fetchMessagesPage(
                        sessionId: sid,
                        limit: 60,
                        beforeCursor: cursor,
                        offset: fallbackOffset
                    )
                } catch {
                    // Recover cleanly if a saved `before_cursor` expired or was invalidated on the server (HTTP 400/404)
                    if cursor != nil,
                       case let AgentBackendError.httpStatus(code, _) = error,
                       (code == 400 || code == 404 || code == 422) {
                        guard olderPaginationToken == myPaginationToken,
                              store.connection.activeServerKey == expectedServerKey,
                              activeConversationContextId == expectedContextId,
                              store.sessionList.selectedSessionId == sid else { return }
                        store.timeline.oldestCursor = nil
                        store.timeline.paginationCheckpoints = []
                        await refreshTranscriptForCurrentSession(sessionId: sid, onlyIfPinned: false)
                        return
                    }
                    throw error
                }

                guard olderPaginationToken == myPaginationToken,
                      store.connection.activeServerKey == expectedServerKey,
                      activeConversationContextId == expectedContextId,
                      store.sessionList.selectedSessionId == sid else { return }

                let freshOlder = page.messages.filter { !existingIds.contains($0.id) }
                for m in freshOlder { existingIds.insert(m.id) }

                let cursorAdvanced: Bool = {
                    if let next = page.nextBeforeCursor, !next.isEmpty {
                        return next != cursor
                    }
                    return cursor == nil && page.rawRowCount > 0
                }()

                store.timeline.oldestCursor = page.nextBeforeCursor
                store.timeline.loadedRemoteRowCount += page.rawRowCount
                store.timeline.hasMoreHistory = page.hasMore && (!freshOlder.isEmpty || cursorAdvanced)

                if !freshOlder.isEmpty {
                    accumulatedOlder = freshOlder + accumulatedOlder
                    break
                }
                if !store.timeline.hasMoreHistory || !cursorAdvanced {
                    break
                }
            }

            if !accumulatedOlder.isEmpty {
                beforePrepend()
                store.timeline.messages.insert(contentsOf: accumulatedOlder, at: 0)
                store.timeline.updateTurnCount()

                let confirmedCount = store.timeline.messages.filter { $0.sendStatus == nil }.count
                let firstConfirmedId = store.timeline.messages.first(where: { $0.sendStatus == nil })?.id
                store.timeline.paginationCheckpoints.append(
                    PaginationPageCheckpoint(
                        retainedMessageCount: confirmedCount,
                        boundaryFirstMessageId: firstConfirmedId,
                        oldestCursor: store.timeline.oldestCursor,
                        hasMoreRemote: store.timeline.hasMoreHistory,
                        loadedRemoteRowCount: store.timeline.loadedRemoteRowCount
                    )
                )
            }

            store.timeline.persistMessagesAndUIState(
                store.timeline.messages,
                serverId: expectedServerKey,
                sessionId: sid,
                isPinnedToBottom: false,
                anchorMessageId: store.timeline.currentAnchorMessageId
            )
            AppLogger.shared.info("Session", "loaded older page sid=\(sid.prefix(16)) added=\(accumulatedOlder.count) hasMore=\(store.timeline.hasMoreHistory)")
        } catch {
            guard olderPaginationToken == myPaginationToken,
                  store.connection.activeServerKey == expectedServerKey,
                  activeConversationContextId == expectedContextId else { return }
            store.timeline.olderHistoryError = error.localizedDescription
            AppLogger.shared.warn("Session", "load older messages failed sid=\(sid.prefix(16)): \(error.localizedDescription)")
        }
    }

    @discardableResult
    func attachRuntimeSession(storedId: String, showError: Bool) async -> String? {
        guard let store = store, store.backend.isConnected else { return nil }
        let expectedServerKey = store.connection.activeServerKey
        let expectedContextId = activeConversationContextId
        let taskKey = "\(expectedServerKey)::\(storedId)"

        if let existingTask = inFlightAttachTasks[taskKey] {
            let result = await existingTask.value
            guard store.connection.activeServerKey == expectedServerKey,
                  activeConversationContextId == expectedContextId,
                  store.sessionList.selectedSessionId == storedId else {
                return nil
            }
            if result == nil && showError {
                store.showToast("恢复会话失败，请稍后重试")
            }
            return result
        }
        let targetBackend = store.backend
        let targetProfileName = store.connection.activeServer?.profileName
        let task = Task<String?, Never> { [weak self] in
            guard let self = self, let store = self.store else { return nil }
            defer { self.inFlightAttachTasks.removeValue(forKey: taskKey) }
            do {
                let res = try await targetBackend.resumeSession(
                    sessionId: storedId,
                    profileName: targetProfileName,
                    timeoutSeconds: 30
                )
                // Strictly verify the user is STILL viewing `storedId` (never hijack an unsaved new session where selectedSessionId == nil)
                guard !Task.isCancelled,
                      store.connection.activeServerKey == expectedServerKey,
                      self.activeConversationContextId == expectedContextId,
                      store.sessionList.selectedSessionId == storedId else {
                    return nil
                }
                store.timeline.activeRuntimeSessionId = res.runtimeSessionId
                if let rev = res.revision { store.timeline.activeSessionRevision = rev }
                if let gen = res.executionGeneration { store.timeline.activeExecutionGeneration = gen }
                if let running = res.running {
                    store.timeline.isStreaming = running
                    if running {
                        store.sessionList.runningSessionIds.insert(storedId)
                        store.sessionList.runningSessionIds.insert(res.runtimeSessionId)
                        if store.timeline.activeTurnStartedAt == nil {
                            store.timeline.activeTurnStartedAt = store.streamEngine.resolveActiveTurnStart(for: storedId)
                        }
                        store.streamEngine.startStreamWatchdogIfNeeded()
                    } else if !store.timeline.isAwaitingInteractiveInput {
                        store.timeline.flushPendingStreamDeltas()
                        if let idx = store.timeline.currentStreamingMessageIndex() {
                            store.timeline.messages[idx].isStreaming = false
                        }
                        store.timeline.lastStreamMessageId = nil
                        store.sessionList.runningSessionIds.remove(storedId)
                        store.sessionList.runningSessionIds.remove(res.runtimeSessionId)
                        store.timeline.activeTurnStartedAt = nil
                        store.streamEngine.stopStreamWatchdog()
                    }
                }
                if let info = res.info { store.streamEngine.applySessionLiveInfo(info) }
                for p in res.prompts { store.streamEngine.ingestCanonicalPendingPrompt(p, sessionId: res.runtimeSessionId) }
                return res.runtimeSessionId
            } catch {
                if store.connection.activeServerKey == expectedServerKey,
                   self.activeConversationContextId == expectedContextId,
                   store.sessionList.selectedSessionId == storedId {
                    store.timeline.activeRuntimeSessionId = nil
                    if showError {
                        store.showToast("恢复会话失败: \(error.localizedDescription)")
                    }
                }
                AppLogger.shared.error("Session", "attach/resume failed sid=\(storedId.prefix(16)): \(error.localizedDescription)")
                return nil
            }
        }
        inFlightAttachTasks[taskKey] = task
        return await task.value
    }

    // MARK: - Session CRUD & Branching

    func renameSession(_ session: SessionSummary, to newTitle: String) async {
        guard let store = store else { return }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.isDemoMode {
            if let idx = store.sessionList.sessions.firstIndex(where: { $0.id == session.id }) {
                store.sessionList.sessions[idx].title = trimmed
            }
            return
        }
        do {
            try await store.backend.renameSession(sessionId: session.id, title: trimmed)
            if let idx = store.sessionList.sessions.firstIndex(where: { $0.id == session.id }) {
                store.sessionList.sessions[idx].title = trimmed
            }
            await refreshSessions()
        } catch {
            store.showToast("重命名失败: \(error.localizedDescription)")
        }
    }

    func deleteSession(_ session: SessionSummary) async {
        guard let store = store else { return }
        let deletedDraftKey = LocalDraftOutboxStore.draftKey(
            serverId: store.connection.activeServerId,
            sessionId: session.id
        )
        if store.isDemoMode {
            store.composer.discardDraftAndAttachments(for: deletedDraftKey)
            store.sessionList.sessions.removeAll(where: { $0.id == session.id })
            store.sessionList.cleanupRemovedSession(id: session.id)
            if store.sessionList.selectedSessionId == session.id { startNewSession() }
            return
        }
        do {
            try await store.backend.deleteSession(sessionId: session.id)
            // Unbind and purge the deleted session's live draft BEFORE `startNewSession()` flushes the composer
            store.composer.discardDraftAndAttachments(for: deletedDraftKey)
            for entry in LocalDraftOutboxStore.shared.entries(forServer: store.connection.activeServerId, sessionId: session.id) {
                LocalDraftOutboxStore.shared.removeOutboxEntry(id: entry.id)
            }
            LocalCacheDatabase.shared.deleteSession(serverId: store.connection.activeServerKey, sessionId: session.id)
            store.sessionList.cleanupRemovedSession(id: session.id)
            store.timeline.bookmarks.removeAll(where: { $0.sessionId == session.id })
            if store.sessionList.selectedSessionId == session.id {
                startNewSession()
            }
            await refreshSessions()
            store.showToast("已删除会话")
        } catch {
            store.showToast("删除失败: \(error.localizedDescription)")
        }
    }

    func archiveSession(_ session: SessionSummary, archived: Bool) async {
        guard let store = store else { return }
        if store.isDemoMode {
            if archived, let item = store.sessionList.sessions.first(where: { $0.id == session.id }) {
                store.sessionList.sessions.removeAll(where: { $0.id == session.id })
                var copy = item
                copy.archived = true
                store.sessionList.archivedSessions.insert(copy, at: 0)
            }
            return
        }
        guard store.backend.isConnected else {
            store.showToast("请先连接服务器")
            return
        }
        do {
            try await store.backend.archiveSession(sessionId: session.id, archived: archived)
            await refreshSessions(includeArchived: true)
            store.showToast(archived ? "已归档" : "已取消归档")
        } catch {
            store.showToast("操作失败: \(error.localizedDescription)")
        }
    }

    func forkSession(_ session: SessionSummary) async {
        guard let store = store else { return }
        let suggestedTitle = "\(session.displayTitle) (分支)"
        if store.isDemoMode {
            let newId = "demo-fork-\(UUID().uuidString.prefix(6))"
            let forked = store.sessionList.insertOptimisticSession(
                id: newId,
                title: suggestedTitle,
                preview: session.preview,
                cwd: session.cwd,
                model: session.model ?? store.modelConfig.currentModel,
                parentSessionId: session.id,
                running: false,
                serverId: store.connection.activeServerKey
            )
            store.sessionList.selectedSessionId = forked.id
            if store.timeline.messages.isEmpty {
                DemoDataSeeder.loadDemoMessages(into: store, for: session.id)
            }
            store.timeline.refreshBookmarkIdSet(forSessionId: forked.id)
            withAnimation(MotionCurves.drawer) { store.navigation.isDrawerOpen = false }
            store.showToast("已创建分支会话")
            return
        }

        do {
            let isCurrent = (store.sessionList.selectedSessionId == session.id)
            let result = try await store.backend.branchSession(
                sessionId: session.id,
                runtimeSessionId: isCurrent ? store.timeline.activeRuntimeSessionId : nil,
                throughMessageId: nil,
                prefixMessageCount: nil,
                title: nil,
                cwd: session.cwd,
                expectedRevision: isCurrent ? store.timeline.activeSessionRevision : 0,
                expectedGeneration: isCurrent ? store.timeline.activeExecutionGeneration : 0,
                profileName: store.connection.activeServer?.profileName
            )
            if isCurrent, let rev = result.parentRevision {
                store.timeline.activeSessionRevision = rev
            }
            store.sessionList.insertOptimisticSession(
                id: result.sessionId,
                title: result.title ?? suggestedTitle,
                preview: session.preview,
                cwd: result.cwd ?? session.cwd,
                model: session.model ?? store.modelConfig.currentModel,
                parentSessionId: session.id,
                running: false,
                serverId: store.connection.activeServerKey
            )
            store.showToast("已创建分支会话")
            await openSession(id: result.sessionId)
            scheduleRefreshSessions(delayMs: 600)
        } catch {
            store.showToast("创建分支失败: \(error.localizedDescription)")
        }
    }

    func branchSession(at message: ChatMessage) async {
        guard let store = store else { return }
        guard !message.isStreaming else {
            store.showToast("请等待当前回复完成后再创建分支")
            return
        }
        guard let parentId = store.sessionList.selectedSessionId else {
            store.showToast("当前会话尚未保存，发送消息后可创建分支")
            return
        }
        let targetMessageId = message.id
        let expectedServerKey = store.connection.activeServerKey
        let expectedContextId = activeConversationContextId
        let parentSession = store.sessionList.selectedSession
        let parentTitle = parentSession?.displayTitle ?? "对话"

        guard let initialIndex = store.timeline.messages.firstIndex(where: { $0.id == targetMessageId }) else {
            store.showToast("未找到目标消息节点")
            return
        }

        if store.isDemoMode {
            let prefixSlice = Array(store.timeline.messages.prefix(initialIndex + 1))
            let newId = "demo-branch-\(UUID().uuidString.prefix(6))"
            let forked = store.sessionList.insertOptimisticSession(
                id: newId,
                title: "\(parentTitle) (分支)",
                preview: parentSession?.preview ?? message.text,
                cwd: parentSession?.cwd ?? store.composer.selectedWorkspaceCwd,
                model: parentSession?.model ?? store.modelConfig.currentModel,
                parentSessionId: parentId,
                running: false,
                serverId: store.connection.activeServerKey
            )
            activeConversationContextId = UUID()
            store.sessionList.selectedSessionId = forked.id
            store.timeline.messages = prefixSlice
            store.timeline.updateTurnCount()
            store.timeline.refreshBookmarkIdSet(forSessionId: forked.id)
            store.timeline.requestScrollToBottom(animated: false)
            store.showToast("已从该节点创建分支会话")
            return
        }

        if !store.backend.isConnected, let server = store.connection.activeServer {
            await store.connect(to: server, userInitiated: true, silentToast: true)
        }
        guard store.backend.isConnected else {
            store.showToast("当前未连接到服务器")
            return
        }

        // Re-verify parent context and re-locate the target node by stable ID after async reconnect
        guard store.connection.activeServerKey == expectedServerKey,
              activeConversationContextId == expectedContextId,
              store.sessionList.selectedSessionId == parentId,
              let postConnectIdx = store.timeline.messages.firstIndex(where: { $0.id == targetMessageId }) else {
            store.showToast("会话已切换或历史已更新，请重新选择分支节点")
            return
        }

        var throughRowId = store.timeline.messages[postConnectIdx].historyRowId
        if throughRowId == nil {
            if let page = try? await store.backend.fetchMessagesPage(sessionId: parentId, limit: 60, beforeCursor: nil, offset: 0) {
                guard store.connection.activeServerKey == expectedServerKey,
                      activeConversationContextId == expectedContextId,
                      store.sessionList.selectedSessionId == parentId,
                      let refreshedIdx = store.timeline.messages.firstIndex(where: { $0.id == targetMessageId }) else {
                    return
                }
                let currentTarget = store.timeline.messages[refreshedIdx]
                let targetText = currentTarget.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let exact = page.messages.first(where: {
                    $0.id == targetMessageId
                        || ($0.submissionId != nil && $0.submissionId == currentTarget.submissionId)
                }), let rid = exact.historyRowId {
                    throughRowId = rid
                } else if !targetText.isEmpty {
                    // Forbid guessing when identical replies (e.g. "已完成") appear multiple times locally or remotely
                    let remoteMatches = page.messages.filter {
                        $0.role == currentTarget.role
                            && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == targetText
                    }
                    let localMatches = store.timeline.messages.filter {
                        $0.role == currentTarget.role
                            && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == targetText
                    }
                    if remoteMatches.count == 1 && localMatches.count == 1,
                       let rid = remoteMatches.first?.historyRowId {
                        throughRowId = rid
                    }
                }
                if let resolved = throughRowId,
                   let idx = store.timeline.messages.firstIndex(where: { $0.id == targetMessageId }) {
                    store.timeline.messages[idx].historyRowId = resolved
                }
            }
        }

        guard store.connection.activeServerKey == expectedServerKey,
              activeConversationContextId == expectedContextId,
              store.sessionList.selectedSessionId == parentId,
              let finalIdx = store.timeline.messages.firstIndex(where: { $0.id == targetMessageId }) else {
            return
        }

        let lastConversationalId = store.timeline.messages.last(where: { $0.role == .user || $0.role == .assistant })?.id
        let isLatestNode = (lastConversationalId == targetMessageId)
        if throughRowId == nil && !isLatestNode {
            store.showToast("尚未取得该节点的唯一行号（请下拉同步或避免同文歧义后再试）")
            return
        }

        // Legacy `prefixMessageCount` is valid ONLY when the complete prefix from message #1 is loaded locally
        let legacyPrefixCount: Int? = {
            guard !isLatestNode, !store.timeline.hasMoreHistory else { return nil }
            let prefixSlice = store.timeline.messages.prefix(finalIdx + 1)
            let count = prefixSlice.filter {
                ($0.role == .user || $0.role == .assistant)
                    && (!$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.images.isEmpty)
            }.count
            return max(1, count)
        }()

        var runtimeId = store.timeline.activeRuntimeSessionId
        if runtimeId == nil || store.timeline.activeSessionRevision <= 0 {
            runtimeId = await attachRuntimeSession(storedId: parentId, showError: false)
            guard store.connection.activeServerKey == expectedServerKey,
                  activeConversationContextId == expectedContextId,
                  store.sessionList.selectedSessionId == parentId else {
                return
            }
        }

        do {
            let result = try await store.backend.branchSession(
                sessionId: parentId,
                runtimeSessionId: runtimeId,
                throughMessageId: throughRowId,
                prefixMessageCount: legacyPrefixCount,
                title: nil,
                cwd: parentSession?.cwd ?? store.composer.selectedWorkspaceCwd,
                expectedRevision: store.timeline.activeSessionRevision,
                expectedGeneration: store.timeline.activeExecutionGeneration,
                profileName: store.connection.activeServer?.profileName
            )
            guard store.connection.activeServerKey == expectedServerKey else { return }
            if store.sessionList.selectedSessionId == parentId, let rev = result.parentRevision {
                store.timeline.activeSessionRevision = rev
            }
            store.sessionList.insertOptimisticSession(
                id: result.sessionId,
                title: result.title ?? "\(parentTitle) (分支)",
                preview: parentSession?.preview ?? message.text,
                cwd: result.cwd ?? parentSession?.cwd ?? store.composer.selectedWorkspaceCwd,
                model: parentSession?.model ?? store.modelConfig.currentModel,
                parentSessionId: parentId,
                running: false,
                serverId: expectedServerKey
            )
            store.showToast("已从该节点创建分支会话")
            if activeConversationContextId == expectedContextId {
                await openSession(id: result.sessionId)
            }
            scheduleRefreshSessions(delayMs: 600)
        } catch {
            store.showToast("创建分支失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Bookmarks & Cache Maintenance

    func toggleBookmark(for message: ChatMessage) {
        guard let store = store else { return }
        guard let sid = store.sessionList.selectedSessionId else {
            store.showToast("新对话发送消息后可收藏")
            return
        }
        let title = store.sessionList.selectedSession?.displayTitle ?? "对话"
        let added = store.timeline.toggleBookmark(
            message: message,
            serverId: store.connection.activeServerKey,
            sessionId: sid,
            sessionTitle: title
        )
        store.showToast(added ? "已收藏到书签" : "已取消收藏", duration: 1.8)
    }

    func openBookmarkedSession(_ record: BookmarkedMessageRecord) async {
        guard let store = store else { return }
        store.navigation.isBookmarksPresented = false

        if record.serverId != store.connection.activeServerKey {
            if let matchingServer = store.connection.servers.first(where: { $0.id.uuidString == record.serverId }),
               !store.isDemoMode {
                await store.connect(to: matchingServer, userInitiated: true, silentToast: true)
            } else if !store.isDemoMode {
                store.showToast("该收藏所属主机已不存在")
                return
            }
        }

        await openSession(id: record.sessionId)

        func locateBookmarkedMessageId() -> String? {
            store.timeline.messages.first(where: {
                $0.matchesBookmark(targetMessageId: record.messageId, targetHistoryRowId: record.historyRowId)
            })?.id
        }

        // If the bookmarked message sits in an older history page, walk upward up to 4 pages to locate it
        if !store.isDemoMode && locateBookmarkedMessageId() == nil {
            for _ in 0..<4 {
                guard store.timeline.hasMoreHistory,
                      store.sessionList.selectedSessionId == record.sessionId else { break }
                await loadOlderMessages(beforePrepend: {})
                if locateBookmarkedMessageId() != nil {
                    break
                }
            }
        }

        if let targetId = locateBookmarkedMessageId() {
            store.timeline.requestScrollToMessage(id: targetId, animated: true, highlight: true)
        } else {
            store.showToast("已打开会话，可向上翻阅查找该收藏")
        }
    }

    func clearLocalCache() {
        guard let store = store else { return }
        store.timeline.clearMemoryCache()
        DiskImageCache.shared.clearAll()
        LocalCacheDatabase.shared.clearCacheKeepingBookmarks()
        store.showToast("已清理本地会话与图片缓存（已保留收藏）")
    }
}

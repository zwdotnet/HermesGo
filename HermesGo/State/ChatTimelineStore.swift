import AgentAppCore
import Foundation

struct ScrollToMessageRequest: Equatable {
    let token: Int
    let messageId: String
    let animated: Bool
}

/// Tracks a verified contiguous tail-page boundary so disk truncation at 200 messages always commits
/// a matching `(oldestCursor, hasMoreRemote, loadedRemoteRowCount)` tuple in the same SQLite transaction.
struct PaginationPageCheckpoint: Equatable, Codable {
    var retainedMessageCount: Int
    var boundaryFirstMessageId: String?
    var oldestCursor: String?
    var hasMoreRemote: Bool
    var loadedRemoteRowCount: Int
}

/// Isolated active-conversation timeline, streaming coalescer, upward pagination,
/// approvals/clarifies, usage telemetry, and local bookmark domain.
@MainActor
final class ChatTimelineStore: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var isStreaming: Bool = false {
        didSet {
            if oldValue != isStreaming {
                onStreamingChanged?(isStreaming)
            }
        }
    }
    @Published var activeTurnStartedAt: Date?
    @Published var statusLine: String?
    @Published var usage: SessionUsage = SessionUsage()
    @Published var pendingApprovals: [PendingApprovalRequest] = []
    @Published var pendingClarifies: [PendingClarifyRequest] = []
    @Published var submittingApprovalIds: Set<String> = []
    @Published var submittingClarifyIds: Set<String> = []
    @Published var approvalErrors: [String: String] = [:]
    @Published var clarifyErrors: [String: String] = [:]
    @Published var isLoadingMessages: Bool = false

    var isAwaitingInteractiveInput: Bool {
        !pendingApprovals.isEmpty || !pendingClarifies.isEmpty
    }

    // Upward pagination UI state
    @Published var hasMoreHistory: Bool = false
    @Published var isLoadingOlderMessages: Bool = false
    @Published var olderHistoryError: String? = nil

    // Bookmarks
    @Published var bookmarks: [BookmarkedMessageRecord] = []
    @Published var bookmarkedMessageIds: Set<String> = []
    @Published var bookmarkedHistoryRowIds: Set<Int> = []

    // Imperative scroll triggers
    @Published var scrollToBottomToken: Int = 0
    var scrollToBottomAnimated: Bool = false
    var scrollToBottomOnlyIfPinned: Bool = false
    @Published var scrollToMessageRequest: ScrollToMessageRequest? = nil
    @Published var highlightedMessageId: String? = nil
    private var nextMessageScrollToken: Int = 0
    private var highlightClearTask: Task<Void, Never>?

    // Runtime & pagination metadata (non-published to avoid needless redraws)
    var activeRuntimeSessionId: String?
    var activeSessionRevision: Int = 0
    var activeExecutionGeneration: Int = 0
    var oldestCursor: String? = nil
    var loadedRemoteRowCount: Int = 0
    var paginationCheckpoints: [PaginationPageCheckpoint] = []
    var hasSyncedCurrentSession: Bool = false
    var lastStreamMessageId: String? = nil
    var currentIsPinnedToBottom: Bool = true
    var currentAnchorMessageId: String? = nil
    var isDemoMode: Bool = false

    var onStreamingChanged: ((Bool) -> Void)?

    // Hot memory LRU layered over SQLite
    private var memoryMessagesCache: [String: [ChatMessage]] = [:]
    private var memoryCacheOrder: [String] = []
    private let maxMemoryCachedSessions = 16

    // Streaming delta coalescer (~30fps / 33ms) + 300ms reading-scroll freeze
    private var pendingDeltaText: String = ""
    private var pendingDeltaReasoning: String = ""
    private var deltaFlushTask: Task<Void, Never>?
    private var isReadingScrollFrozen: Bool = false
    private let streamFlushIntervalNs: UInt64 = 33_000_000

    // MARK: - Scroll Trigger

    func requestScrollToBottom(animated: Bool = false, onlyIfPinned: Bool = false) {
        scrollToBottomAnimated = animated
        scrollToBottomOnlyIfPinned = onlyIfPinned
        scrollToBottomToken &+= 1
    }

    func requestScrollToMessage(id: String, animated: Bool = true, highlight: Bool = false) {
        nextMessageScrollToken &+= 1
        scrollToMessageRequest = ScrollToMessageRequest(
            token: nextMessageScrollToken,
            messageId: id,
            animated: animated
        )
        if highlight {
            highlightClearTask?.cancel()
            highlightedMessageId = id
            highlightClearTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_200_000_000)
                guard !Task.isCancelled, let self = self else { return }
                if self.highlightedMessageId == id {
                    self.highlightedMessageId = nil
                }
            }
        }
    }

    // MARK: - Memory + SQLite Cache

    private static func memoryCacheKey(serverId: String, sessionId: String) -> String {
        "\(serverId)::\(sessionId)"
    }

    func cachedMessages(serverId: String, sessionId: String) -> [ChatMessage]? {
        let memKey = Self.memoryCacheKey(serverId: serverId, sessionId: sessionId)
        if let hit = memoryMessagesCache[memKey] {
            return hit
        }
        guard !isDemoMode else { return nil }
        let disk = LocalCacheDatabase.shared.loadMessagesSync(ChatMessage.self, serverId: serverId, sessionId: sessionId)
        guard !disk.isEmpty else { return nil }
        storeInMemoryCache(disk, forKey: memKey)
        return disk
    }

    func persistMessages(_ msgs: [ChatMessage], serverId: String, sessionId: String) {
        persistMessagesAndUIState(
            msgs,
            serverId: serverId,
            sessionId: sessionId,
            isPinnedToBottom: currentIsPinnedToBottom,
            anchorMessageId: currentAnchorMessageId,
            includeUIState: false
        )
    }

    /// Selects the largest verified full-page checkpoint fitting within `LocalCacheDatabase.maxCachedMessagesPerSession`
    /// and returns both the aligned message slice and its matching `SessionUIStateRecord`.
    func buildAlignedDiskSnapshot(
        from msgs: [ChatMessage],
        serverId: String,
        sessionId: String,
        isPinnedToBottom: Bool,
        anchorMessageId: String?
    ) -> (confirmedAll: [ChatMessage], diskSlice: [ChatMessage], uiState: SessionUIStateRecord) {
        let confirmedOnly = msgs.filter {
            $0.sendStatus != .sending && $0.sendStatus != .failed && $0.sendStatus != .unconfirmed
        }
        let maxCap = LocalCacheDatabase.maxCachedMessagesPerSession

        let diskSlice: [ChatMessage]
        let alignedCursor: String?
        let alignedHasMore: Bool
        let alignedRemoteRows: Int
        let boundaryFirstId: String?
        let boundaryVerified: Bool

        if confirmedOnly.count <= maxCap {
            diskSlice = confirmedOnly
            alignedCursor = oldestCursor
            alignedHasMore = hasMoreHistory
            alignedRemoteRows = loadedRemoteRowCount
            boundaryFirstId = confirmedOnly.first?.id
            boundaryVerified = hasSyncedCurrentSession || !paginationCheckpoints.isEmpty
        } else if let bestCP = paginationCheckpoints
            .filter({ cp in
                guard cp.retainedMessageCount > 0 && cp.retainedMessageCount <= maxCap && cp.retainedMessageCount <= confirmedOnly.count else {
                    return false
                }
                guard let expectedFirst = cp.boundaryFirstMessageId else { return true }
                let candidateFirst = confirmedOnly[confirmedOnly.count - cp.retainedMessageCount].id
                return candidateFirst == expectedFirst
            })
            .max(by: { $0.retainedMessageCount < $1.retainedMessageCount }) {
            diskSlice = Array(confirmedOnly.suffix(bestCP.retainedMessageCount))
            alignedCursor = bestCP.oldestCursor
            alignedHasMore = bestCP.hasMoreRemote
            alignedRemoteRows = bestCP.loadedRemoteRowCount
            boundaryFirstId = diskSlice.first?.id
            boundaryVerified = true
        } else {
            diskSlice = Array(confirmedOnly.suffix(maxCap))
            alignedCursor = nil
            alignedHasMore = true
            alignedRemoteRows = 0
            boundaryFirstId = nil
            boundaryVerified = false
        }

        let rawAnchor = isPinnedToBottom
            ? diskSlice.last?.id
            : (anchorMessageId ?? currentAnchorMessageId ?? diskSlice.last?.id)
        let clampedAnchor: String?
        if let rawAnchor = rawAnchor, diskSlice.contains(where: { $0.id == rawAnchor }) {
            clampedAnchor = rawAnchor
        } else {
            clampedAnchor = isPinnedToBottom ? diskSlice.last?.id : diskSlice.first?.id
        }

        let record = SessionUIStateRecord(
            serverId: serverId,
            sessionId: sessionId,
            lastOpenedAt: Date().timeIntervalSince1970,
            isPinnedToBottom: isPinnedToBottom,
            anchorMessageId: clampedAnchor,
            oldestCursor: alignedCursor,
            hasMoreRemote: alignedHasMore,
            loadedRemoteRowCount: alignedRemoteRows,
            lastSyncedAt: hasSyncedCurrentSession ? Date().timeIntervalSince1970 : 0,
            boundaryFirstMessageId: boundaryFirstId,
            isBoundaryVerified: boundaryVerified
        )
        return (confirmedOnly, diskSlice, record)
    }

    func persistMessagesAndUIState(
        _ msgs: [ChatMessage],
        serverId: String,
        sessionId: String,
        isPinnedToBottom: Bool,
        anchorMessageId: String?,
        includeUIState: Bool = true
    ) {
        let memKey = Self.memoryCacheKey(serverId: serverId, sessionId: sessionId)
        let snapshot = buildAlignedDiskSnapshot(
            from: msgs,
            serverId: serverId,
            sessionId: sessionId,
            isPinnedToBottom: isPinnedToBottom,
            anchorMessageId: anchorMessageId
        )
        storeInMemoryCache(snapshot.confirmedAll, forKey: memKey)
        guard !isDemoMode else { return }
        let rows = snapshot.diskSlice.map { (id: $0.id, value: $0) }
        LocalCacheDatabase.shared.saveMessagesAndUIState(
            rows,
            serverId: serverId,
            sessionId: sessionId,
            uiState: includeUIState ? snapshot.uiState : nil
        )
    }

    func recordTailMessagesAppended(confirmedDelta: Int, rawRowDelta: Int? = nil) {
        guard confirmedDelta > 0 else { return }
        let rowDelta = rawRowDelta ?? confirmedDelta
        loadedRemoteRowCount += rowDelta
        for i in paginationCheckpoints.indices {
            paginationCheckpoints[i].retainedMessageCount += confirmedDelta
            paginationCheckpoints[i].loadedRemoteRowCount += rowDelta
        }
    }

    func clearMemoryCache() {
        memoryMessagesCache.removeAll()
        memoryCacheOrder.removeAll()
    }

    private func storeInMemoryCache(_ msgs: [ChatMessage], forKey cacheKey: String) {
        memoryMessagesCache[cacheKey] = msgs
        memoryCacheOrder.removeAll(where: { $0 == cacheKey })
        memoryCacheOrder.append(cacheKey)
        while memoryCacheOrder.count > maxMemoryCachedSessions {
            let evicted = memoryCacheOrder.removeFirst()
            memoryMessagesCache.removeValue(forKey: evicted)
        }
    }

    // MARK: - Streaming Coalescer & Reading-Scroll Freeze

    func setReadingScrollActive(_ active: Bool) {
        isReadingScrollFrozen = active
        if !active && (!pendingDeltaText.isEmpty || !pendingDeltaReasoning.isEmpty) {
            flushPendingStreamDeltas()
        }
    }

    func enqueueStreamDelta(text: String? = nil, reasoning: String? = nil) {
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

    func flushPendingStreamDeltas() {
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

    func discardPendingStreamDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        pendingDeltaText = ""
        pendingDeltaReasoning = ""
        isReadingScrollFrozen = false
    }

    // MARK: - Streaming Message Helpers

    func currentStreamingMessageIndex() -> Int? {
        if let id = lastStreamMessageId, let idx = messages.lastIndex(where: { $0.id == id }) {
            return idx
        }
        if let idx = messages.indices.last, messages[idx].role == .assistant, messages[idx].isStreaming {
            return idx
        }
        return nil
    }

    @discardableResult
    func ensureStreamingAssistantMessage() -> Int {
        if let idx = currentStreamingMessageIndex() {
            return idx
        }
        let msg = ChatMessage(role: .assistant, text: "", isStreaming: true, startedAt: activeTurnStartedAt ?? Date())
        lastStreamMessageId = msg.id
        messages.append(msg)
        return messages.count - 1
    }

    func appendErrorToCurrentAssistant(_ errorText: String) {
        if let idx = currentStreamingMessageIndex() {
            messages[idx].isStreaming = false
            messages[idx].errorMessage = errorText
        } else {
            messages.append(ChatMessage(role: .assistant, text: "", errorMessage: errorText))
        }
        lastStreamMessageId = nil
    }

    func applyUsage(_ dict: [String: Any]) {
        if let m = dict["model"] as? String, !m.isEmpty { usage.model = m }
        if let calls = dict["calls"] as? Int ?? dict["api_calls"] as? Int, calls > 0 { usage.calls = calls }
        if let inp = dict["input"] as? Int ?? dict["input_tokens"] as? Int { usage.inputTokens = inp }
        if let out = dict["output"] as? Int ?? dict["output_tokens"] as? Int { usage.outputTokens = out }
        if let total = dict["total"] as? Int ?? dict["total_tokens"] as? Int, total > 0 { usage.totalTokens = total }
        if let pct = dict["context_percent"] as? Int { usage.contextPercent = pct }
        if let cache = dict["cache_hit_pct"] as? Int { usage.cacheHitPct = cache }
        if let tps = dict["avg_tps"] as? Double, tps > 0 { usage.avgTPS = tps }
    }

    func updateTurnCount() {
        usage.turns = messages.filter { $0.role == .user }.count
    }

    // MARK: - Message Bookmarks (SQLite Backed)

    func hydrateBookmarks(serverId: String, currentSessionId: String?) {
        guard !isDemoMode else {
            refreshBookmarkIdSet(forSessionId: currentSessionId)
            return
        }
        bookmarks = LocalCacheDatabase.shared.loadBookmarksSync(serverId: serverId)
        refreshBookmarkIdSet(forSessionId: currentSessionId)
    }

    func refreshBookmarkIdSet(forSessionId sessionId: String?) {
        guard let sid = sessionId else {
            bookmarkedMessageIds = []
            bookmarkedHistoryRowIds = []
            return
        }
        let matching = bookmarks.filter { $0.sessionId == sid }
        var ids = Set<String>()
        var rowIds = Set<Int>()
        for bm in matching {
            ids.insert(bm.messageId)
            if let rid = bm.historyRowId, rid > 0 {
                rowIds.insert(rid)
                ids.insert("row-\(rid)")
            } else if bm.messageId.hasPrefix("row-"), let parsed = Int(bm.messageId.dropFirst(4)), parsed > 0 {
                rowIds.insert(parsed)
            }
        }
        bookmarkedMessageIds = ids
        bookmarkedHistoryRowIds = rowIds
    }

    func isBookmarked(messageId: String) -> Bool {
        bookmarkedMessageIds.contains(messageId)
    }

    func isBookmarked(message: ChatMessage) -> Bool {
        if bookmarkedMessageIds.contains(message.id) { return true }
        if let rid = message.historyRowId, rid > 0, bookmarkedHistoryRowIds.contains(rid) {
            return true
        }
        for mrid in message.mergedRowIds where bookmarkedHistoryRowIds.contains(mrid) {
            return true
        }
        return false
    }

    func bindCompletedMessageRowId(messageId: String, rowId: Int) {
        guard rowId > 0 else { return }
        for idx in bookmarks.indices where bookmarks[idx].messageId == messageId {
            bookmarks[idx].historyRowId = rowId
            bookmarkedHistoryRowIds.insert(rowId)
            bookmarkedMessageIds.insert("row-\(rowId)")
            if !isDemoMode {
                LocalCacheDatabase.shared.saveBookmark(bookmarks[idx])
            }
        }
    }

    @discardableResult
    func toggleBookmark(
        message: ChatMessage,
        serverId: String,
        sessionId: String,
        sessionTitle: String
    ) -> Bool {
        let canonicalMessageId = message.historyRowId.flatMap { $0 > 0 ? "row-\($0)" : nil } ?? message.id
        let recordId = BookmarkedMessageRecord.makeId(
            serverId: serverId,
            sessionId: sessionId,
            messageId: canonicalMessageId,
            historyRowId: message.historyRowId
        )
        if let existingIdx = bookmarks.firstIndex(where: { rec in
            rec.serverId == serverId
                && rec.sessionId == sessionId
                && (rec.id == recordId || message.matchesBookmark(targetMessageId: rec.messageId, targetHistoryRowId: rec.historyRowId))
        }) {
            let removed = bookmarks.remove(at: existingIdx)
            refreshBookmarkIdSet(forSessionId: sessionId)
            if !isDemoMode {
                LocalCacheDatabase.shared.removeBookmark(id: removed.id)
            }
            return false
        }

        let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = trimmed.isEmpty ? message.reasoning : trimmed
        let snippet = String(fullText.replacingOccurrences(of: "\n", with: " ").prefix(140))
        let record = BookmarkedMessageRecord(
            id: recordId,
            serverId: serverId,
            sessionId: sessionId,
            sessionTitle: sessionTitle,
            messageId: canonicalMessageId,
            historyRowId: message.historyRowId,
            role: message.role.rawValue,
            snippet: snippet,
            fullText: fullText,
            createdAt: Date().timeIntervalSince1970
        )
        bookmarks.insert(record, at: 0)
        refreshBookmarkIdSet(forSessionId: sessionId)
        if !isDemoMode {
            LocalCacheDatabase.shared.saveBookmark(record)
        }
        return true
    }

    func removeBookmark(_ record: BookmarkedMessageRecord) {
        bookmarks.removeAll(where: { $0.id == record.id })
        bookmarkedMessageIds.remove(record.messageId)
        if let rid = record.historyRowId {
            bookmarkedHistoryRowIds.remove(rid)
            bookmarkedMessageIds.remove("row-\(rid)")
        }
        if !isDemoMode {
            LocalCacheDatabase.shared.removeBookmark(id: record.id)
        }
    }

    // MARK: - Reset Helpers

    func resetForNewSession(model: String, provider: String) {
        discardPendingStreamDeltas()
        activeRuntimeSessionId = nil
        activeSessionRevision = 0
        activeExecutionGeneration = 0
        messages = []
        isStreaming = false
        activeTurnStartedAt = nil
        statusLine = nil
        pendingApprovals = []
        pendingClarifies = []
        submittingApprovalIds = []
        submittingClarifyIds = []
        approvalErrors = [:]
        clarifyErrors = [:]
        lastStreamMessageId = nil
        isLoadingMessages = false
        hasMoreHistory = false
        isLoadingOlderMessages = false
        olderHistoryError = nil
        oldestCursor = nil
        loadedRemoteRowCount = 0
        paginationCheckpoints = []
        hasSyncedCurrentSession = false
        currentIsPinnedToBottom = true
        currentAnchorMessageId = nil
        scrollToMessageRequest = nil
        highlightClearTask?.cancel()
        highlightedMessageId = nil
        bookmarkedMessageIds = []
        bookmarkedHistoryRowIds = []
        usage = SessionUsage(model: model, provider: provider)
    }
}

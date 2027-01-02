import AgentAppCore
import Foundation

struct WorkspaceSessionGroup: Identifiable, Equatable {
    let groupKey: String
    let name: String
    let cwd: String
    let items: [SessionSummary]

    var id: String { groupKey }
}

struct FollowedSessionEntry: Identifiable, Equatable {
    let session: SessionSummary
    let workspaceName: String
    let isRunning: Bool
    let isUnread: Bool
    let isPinned: Bool

    var id: String { session.id }
}

struct SessionWorkspaceItem: Identifiable, Equatable {
    let session: SessionSummary
    let workspaceName: String

    var id: String { session.id }
}

/// Isolated sidebar session list, workspace grouping, search, pin/unread/running & followed sessions domain.
/// Precomputes `groupedWorkspaces` and `followedSessions` on mutation so SwiftUI view bodies never re-sort up to 100+ sessions per frame.
@MainActor
final class SessionListStore: ObservableObject {
    private enum Keys {
        static let pinnedIds = "hermesgo.pinnedIds.v1"
        static let unpinnedIds = "hermesgo.unpinnedIds.v1"
        static let readSessionTimestamps = "hermesgo.readSessionTs.v1"
        static let followedCollapsed = "hermesgo.followedCollapsed.v1"
        static let followRunningSessions = "hermesgo.followRunning.v1"
        static let followUnreadSessions = "hermesgo.followUnread.v1"
    }

    private var isHydrating = false

    @Published var sessions: [SessionSummary] = [] {
        didSet { rebuildDerivedGroups() }
    }
    @Published var archivedSessions: [SessionSummary] = [] {
        didSet { rebuildDerivedGroups() }
    }
    @Published var workspaces: [WorkspaceOption] = []
    @Published var defaultWorkspaceCwd: String = ""
    @Published var selectedSessionId: String? {
        didSet {
            if oldValue != selectedSessionId {
                rebuildFollowedSessions()
            }
        }
    }
    @Published var isLoadingSessions: Bool = false
    @Published var isLoadingMoreSessions: Bool = false
    @Published var hasMoreActiveSessions: Bool = false
    @Published var hasMoreArchivedSessions: Bool = false
    @Published var archivedLoadError: String? = nil
    @Published var sessionSearchText: String = "" {
        didSet { rebuildDerivedGroups() }
    }
    @Published var pinnedSessionIds: Set<String> = [] {
        didSet { rebuildDerivedGroups() }
    }
    @Published var runningSessionIds: Set<String> = [] {
        didSet {
            if oldValue != runningSessionIds {
                rebuildFollowedSessions()
            }
        }
    }
    @Published var unreadSessionIds: Set<String> = [] {
        didSet {
            if oldValue != unreadSessionIds {
                rebuildFollowedSessions()
            }
        }
    }
    @Published var expandedWorkspaces: Set<String> = []
    @Published var fullyExpandedWorkspaceFolders: Set<String> = []
    @Published var isFollowedSectionCollapsed: Bool = false {
        didSet {
            guard !isHydrating, !isDemoMode, oldValue != isFollowedSectionCollapsed else { return }
            UserDefaults.standard.set(isFollowedSectionCollapsed, forKey: Keys.followedCollapsed)
        }
    }
    @Published var followRunningSessions: Bool = true {
        didSet {
            if !isHydrating, !isDemoMode, oldValue != followRunningSessions {
                UserDefaults.standard.set(followRunningSessions, forKey: Keys.followRunningSessions)
            }
            if oldValue != followRunningSessions {
                rebuildFollowedSessions()
            }
        }
    }
    @Published var followUnreadSessions: Bool = true {
        didSet {
            if !isHydrating, !isDemoMode, oldValue != followUnreadSessions {
                UserDefaults.standard.set(followUnreadSessions, forKey: Keys.followUnreadSessions)
            }
            if oldValue != followUnreadSessions {
                rebuildFollowedSessions()
            }
        }
    }

    /// Active tab mirrored from `AppNavigationStore` so `groupedWorkspaces` stays memoized.
    var activeTab: SidebarTab = .active {
        didSet {
            if oldValue != activeTab {
                rebuildDerivedGroups()
            }
        }
    }

    /// Mirrored streaming state of the currently open session (flips only on turn start/end, never on 33ms deltas).
    var isCurrentSessionStreaming: Bool = false {
        didSet {
            if oldValue != isCurrentSessionStreaming {
                rebuildFollowedSessions()
            }
        }
    }

    @Published private(set) var groupedWorkspaces: [WorkspaceSessionGroup] = []
    @Published private(set) var followedSessions: [FollowedSessionEntry] = []

    var activeServerKey: String = "default" {
        didSet {
            if oldValue != activeServerKey {
                rebuildDerivedGroups()
            }
        }
    }
    var unpinnedSessionIds: Set<String> = []
    var locallyReadSessionAt: [String: Double] = [:]
    var isDemoMode: Bool = false

    private func scopedKey(for sessionId: String) -> String {
        "\(activeServerKey)::\(sessionId)"
    }

    var selectedSession: SessionSummary? {
        guard let id = selectedSessionId else { return nil }
        return sessions.first(where: { $0.id == id }) ?? archivedSessions.first(where: { $0.id == id })
    }

    var followedUnreadCount: Int {
        followedSessions.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
    }

    var followedRunningCount: Int {
        followedSessions.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
    }

    init() {
        isHydrating = true
        defer { isHydrating = false }
        let defaults = UserDefaults.standard
        if let pins = defaults.array(forKey: Keys.pinnedIds) as? [String] {
            pinnedSessionIds = Set(pins)
        }
        if let unpins = defaults.array(forKey: Keys.unpinnedIds) as? [String] {
            unpinnedSessionIds = Set(unpins)
        }
        if let readMap = defaults.dictionary(forKey: Keys.readSessionTimestamps) as? [String: Double] {
            locallyReadSessionAt = readMap
        }
        if defaults.object(forKey: Keys.followedCollapsed) != nil {
            isFollowedSectionCollapsed = defaults.bool(forKey: Keys.followedCollapsed)
        }
        if defaults.object(forKey: Keys.followRunningSessions) != nil {
            followRunningSessions = defaults.bool(forKey: Keys.followRunningSessions)
        }
        if defaults.object(forKey: Keys.followUnreadSessions) != nil {
            followUnreadSessions = defaults.bool(forKey: Keys.followUnreadSessions)
        }
    }

    static func normalizedWorkspaceGroupKey(for cwd: String?) -> String {
        let trimmed = (cwd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "__default__" }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Computes shortest disambiguating suffix labels when two distinct server workspace paths share
    /// the same leaf directory name (e.g. `/work/a/app` -> `a/app` vs `/work/b/app` -> `b/app`).
    static func disambiguatedWorkspaceNames(for groupKeys: [String], rawCwdsByKey: [String: String]) -> [String: String] {
        var segmentsByKey: [String: [String]] = [:]
        var baseNameCounts: [String: Int] = [:]

        for key in groupKeys {
            if key == "__default__" {
                segmentsByKey[key] = ["默认工作区"]
                baseNameCounts["默认工作区", default: 0] += 1
                continue
            }
            let raw = rawCwdsByKey[key] ?? key
            let parts = raw.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            let segs = parts.isEmpty ? [raw] : parts
            segmentsByKey[key] = segs
            let leaf = segs.last ?? raw
            baseNameCounts[leaf, default: 0] += 1
        }

        var result: [String: String] = [:]
        for key in groupKeys {
            guard let segs = segmentsByKey[key], let leaf = segs.last else {
                result[key] = "默认工作区"
                continue
            }
            if (baseNameCounts[leaf] ?? 0) <= 1 || segs.count <= 1 {
                result[key] = leaf
                continue
            }
            var chosen = segs.joined(separator: "/")
            for depth in 2...segs.count {
                let candidate = segs.suffix(depth).joined(separator: "/")
                let collides = groupKeys.contains { otherKey in
                    guard otherKey != key, let otherSegs = segmentsByKey[otherKey] else { return false }
                    return otherSegs.suffix(min(depth, otherSegs.count)).joined(separator: "/") == candidate
                }
                if !collides {
                    chosen = candidate
                    break
                }
            }
            result[key] = chosen
        }
        return result
    }

    func isWorkspaceExpanded(_ group: WorkspaceSessionGroup) -> Bool {
        expandedWorkspaces.contains(group.groupKey) || expandedWorkspaces.contains(group.name)
    }

    func toggleWorkspaceExpanded(_ group: WorkspaceSessionGroup) {
        if isWorkspaceExpanded(group) {
            expandedWorkspaces.remove(group.groupKey)
            expandedWorkspaces.remove(group.name)
        } else {
            expandedWorkspaces.insert(group.groupKey)
        }
    }

    func isWorkspaceFullyExpanded(_ group: WorkspaceSessionGroup) -> Bool {
        fullyExpandedWorkspaceFolders.contains(group.groupKey) || fullyExpandedWorkspaceFolders.contains(group.name)
    }

    func toggleWorkspaceFullyExpanded(_ group: WorkspaceSessionGroup) {
        if isWorkspaceFullyExpanded(group) {
            fullyExpandedWorkspaceFolders.remove(group.groupKey)
            fullyExpandedWorkspaceFolders.remove(group.name)
        } else {
            fullyExpandedWorkspaceFolders.insert(group.groupKey)
        }
    }

    func rebuildDerivedGroups() {
        let pool = ((activeTab == .active) ? sessions : archivedSessions).filter { !$0.isSubagentSession }
        let q = sessionSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [SessionSummary]
        if q.isEmpty {
            filtered = pool
        } else {
            filtered = pool.filter {
                $0.displayTitle.lowercased().contains(q)
                    || ($0.preview ?? "").lowercased().contains(q)
                    || $0.workspaceName.lowercased().contains(q)
                    || ($0.cwd ?? "").lowercased().contains(q)
            }
        }
        let sorted = filtered.sorted { a, b in
            let ap = isPinned(a)
            let bp = isPinned(b)
            if ap != bp { return ap }
            return a.sortTimestamp > b.sortTimestamp
        }
        var map: [String: (cwd: String, items: [SessionSummary])] = [:]
        var order: [String] = []
        var cwdsByKey: [String: String] = [:]
        for s in sorted {
            let key = Self.normalizedWorkspaceGroupKey(for: s.cwd)
            if map[key] == nil {
                order.append(key)
                let cleanCwd = (key == "__default__") ? "" : key
                map[key] = (cwd: cleanCwd, items: [])
                cwdsByKey[key] = cleanCwd
            }
            map[key]?.items.append(s)
        }
        let displayNames = Self.disambiguatedWorkspaceNames(for: order, rawCwdsByKey: cwdsByKey)
        let next = order.compactMap { key -> WorkspaceSessionGroup? in
            guard let entry = map[key] else { return nil }
            let dispName = displayNames[key] ?? "默认工作区"
            return WorkspaceSessionGroup(
                groupKey: key,
                name: dispName,
                cwd: entry.cwd,
                items: entry.items
            )
        }
        if groupedWorkspaces != next {
            groupedWorkspaces = next
        }
        rebuildFollowedSessions()
    }

    private func disambiguatedWorkspaceNamesForActiveSessions(_ activeSessions: [SessionSummary]) -> [String: String] {
        var order: [String] = []
        var cwdsByKey: [String: String] = [:]
        for s in activeSessions {
            let key = Self.normalizedWorkspaceGroupKey(for: s.cwd)
            if cwdsByKey[key] == nil {
                order.append(key)
                cwdsByKey[key] = (key == "__default__") ? "" : key
            }
        }
        return Self.disambiguatedWorkspaceNames(for: order, rawCwdsByKey: cwdsByKey)
    }

    func rebuildFollowedSessions() {
        let activePool = sessions.filter { !$0.isSubagentSession && $0.archived != true }
        guard !activePool.isEmpty else {
            if !followedSessions.isEmpty {
                followedSessions = []
            }
            return
        }
        let wsNames = disambiguatedWorkspaceNamesForActiveSessions(activePool)
        var entries: [FollowedSessionEntry] = []
        for s in activePool {
            let running = isSessionRunning(s, currentSessionStreaming: isCurrentSessionStreaming)
            let unread = isSessionUnread(s, currentSessionStreaming: isCurrentSessionStreaming)
            let pinned = isPinned(s)
            guard pinned || (followRunningSessions && running) || (followUnreadSessions && unread) else { continue }
            let key = Self.normalizedWorkspaceGroupKey(for: s.cwd)
            let wsName = wsNames[key] ?? s.workspaceName
            entries.append(FollowedSessionEntry(
                session: s,
                workspaceName: wsName,
                isRunning: running,
                isUnread: unread,
                isPinned: pinned
            ))
        }
        entries.sort { a, b in
            let rankA = a.isRunning ? 0 : (a.isUnread ? 1 : 2)
            let rankB = b.isRunning ? 0 : (b.isUnread ? 1 : 2)
            if rankA != rankB { return rankA < rankB }
            if a.session.sortTimestamp != b.session.sortTimestamp {
                return a.session.sortTimestamp > b.session.sortTimestamp
            }
            return a.session.id < b.session.id
        }
        if followedSessions != entries {
            followedSessions = entries
        }
    }

    /// Active non-subagent sessions not currently manually followed/pinned, sorted by recency for quick-add UI.
    func unpinnedActiveSessions(matching query: String = "") -> [SessionWorkspaceItem] {
        let activePool = sessions.filter { !$0.isSubagentSession && $0.archived != true }
        let wsNames = disambiguatedWorkspaceNamesForActiveSessions(activePool)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidates = activePool.filter { s in
            guard !isPinned(s) else { return false }
            if q.isEmpty { return true }
            let ws = wsNames[Self.normalizedWorkspaceGroupKey(for: s.cwd)] ?? s.workspaceName
            return s.displayTitle.lowercased().contains(q)
                || (s.preview ?? "").lowercased().contains(q)
                || ws.lowercased().contains(q)
        }
        return candidates
            .sorted { $0.sortTimestamp > $1.sortTimestamp }
            .map { s in
                let ws = wsNames[Self.normalizedWorkspaceGroupKey(for: s.cwd)] ?? s.workspaceName
                return SessionWorkspaceItem(session: s, workspaceName: ws)
            }
    }

    func toggleFollowedSectionCollapsed() {
        isFollowedSectionCollapsed.toggle()
    }

    func currentWorkspaceDisplayName(for selectedCwd: String) -> String {
        if let match = workspaces.first(where: { $0.path == selectedCwd }) {
            return match.name.replacingOccurrences(of: " (默认)", with: "")
        }
        if !selectedCwd.isEmpty {
            let last = (selectedCwd as NSString).lastPathComponent
            return last.isEmpty ? selectedCwd : last
        }
        if !defaultWorkspaceCwd.isEmpty {
            let last = (defaultWorkspaceCwd as NSString).lastPathComponent
            return last.isEmpty ? "默认工作区" : last
        }
        return "默认工作区"
    }

    func mergeWorkspaces(fetched: [WorkspaceOption]) {
        var seen = Set<String>()
        var combined: [WorkspaceOption] = []
        for item in fetched {
            if !seen.contains(item.path) {
                seen.insert(item.path)
                combined.append(item)
            }
        }
        for s in sessions where !s.isSubagentSession {
            guard let cwd = s.cwd, !cwd.isEmpty, !seen.contains(cwd) else { continue }
            seen.insert(cwd)
            combined.append(WorkspaceOption(path: cwd, name: s.workspaceName, isDefault: cwd == defaultWorkspaceCwd))
        }
        workspaces = combined
    }

    func isPinned(_ session: SessionSummary) -> Bool {
        let scoped = scopedKey(for: session.id)
        if pinnedSessionIds.contains(scoped) || pinnedSessionIds.contains(session.id) {
            return true
        }
        if unpinnedSessionIds.contains(scoped) {
            return false
        }
        return session.pinned == true
    }

    @discardableResult
    func togglePin(_ session: SessionSummary) -> Bool {
        let nextPinned = !isPinned(session)
        setPinned(nextPinned, for: session)
        return nextPinned
    }

    func setPinned(_ pinned: Bool, for session: SessionSummary) {
        let scoped = scopedKey(for: session.id)
        if pinned {
            unpinnedSessionIds.remove(scoped)
            pinnedSessionIds.insert(scoped)
        } else {
            pinnedSessionIds.remove(scoped)
            pinnedSessionIds.remove(session.id)
            let serverMarkedPinned = (session.pinned == true)
                || (sessions.first(where: { $0.id == session.id })?.pinned == true)
                || (archivedSessions.first(where: { $0.id == session.id })?.pinned == true)
            if serverMarkedPinned {
                unpinnedSessionIds.insert(scoped)
            }
            if let idx = sessions.firstIndex(where: { $0.id == session.id }), sessions[idx].pinned == true {
                sessions[idx].pinned = false
            }
            if let idx = archivedSessions.firstIndex(where: { $0.id == session.id }), archivedSessions[idx].pinned == true {
                archivedSessions[idx].pinned = false
            }
        }
        persistPinSets()
        rebuildDerivedGroups()
    }

    private func persistPinSets() {
        guard !isDemoMode else { return }
        let defaults = UserDefaults.standard
        defaults.set(Array(pinnedSessionIds), forKey: Keys.pinnedIds)
        defaults.set(Array(unpinnedSessionIds), forKey: Keys.unpinnedIds)
    }

    func isSessionRunning(_ session: SessionSummary, currentSessionStreaming: Bool) -> Bool {
        (session.id == selectedSessionId && currentSessionStreaming)
            || runningSessionIds.contains(session.id)
            || (session.running == true)
    }

    func isSessionUnread(_ session: SessionSummary, currentSessionStreaming: Bool) -> Bool {
        guard !isSessionRunning(session, currentSessionStreaming: currentSessionStreaming),
              session.id != selectedSessionId else { return false }
        if unreadSessionIds.contains(session.id) { return true }
        guard session.unread == true else { return false }
        let readAt = locallyReadSessionAt[scopedKey(for: session.id)] ?? locallyReadSessionAt[session.id]
        if let readAt = readAt, session.sortTimestamp <= readAt + 1.0 {
            return false
        }
        return true
    }

    func markSessionUnread(_ id: String) {
        locallyReadSessionAt.removeValue(forKey: scopedKey(for: id))
        locallyReadSessionAt.removeValue(forKey: id)
        persistReadTimestamps()
        unreadSessionIds.insert(id)
        rebuildFollowedSessions()
    }

    func markSessionRead(_ id: String) {
        unreadSessionIds.remove(id)
        let summaryTs = sessions.first(where: { $0.id == id })?.sortTimestamp
            ?? archivedSessions.first(where: { $0.id == id })?.sortTimestamp
            ?? 0
        locallyReadSessionAt[scopedKey(for: id)] = max(Date().timeIntervalSince1970, summaryTs)
        persistReadTimestamps()
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions[idx].unread = false
        }
        if let idx = archivedSessions.firstIndex(where: { $0.id == id }) {
            archivedSessions[idx].unread = false
        }
        rebuildFollowedSessions()
    }

    func markAllFollowedUnreadAsRead() {
        let unreadIds = followedSessions.filter(\.isUnread).map(\.id)
        guard !unreadIds.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        for id in unreadIds {
            unreadSessionIds.remove(id)
            let summaryTs = sessions.first(where: { $0.id == id })?.sortTimestamp ?? 0
            locallyReadSessionAt[scopedKey(for: id)] = max(now, summaryTs)
            if let idx = sessions.firstIndex(where: { $0.id == id }) {
                sessions[idx].unread = false
            }
        }
        persistReadTimestamps()
        rebuildFollowedSessions()
    }

    func cleanupRemovedSession(id: String) {
        let scoped = scopedKey(for: id)
        pinnedSessionIds.remove(scoped)
        pinnedSessionIds.remove(id)
        unpinnedSessionIds.remove(scoped)
        runningSessionIds.remove(id)
        unreadSessionIds.remove(id)
        locallyReadSessionAt.removeValue(forKey: scoped)
        locallyReadSessionAt.removeValue(forKey: id)
        persistPinSets()
        persistReadTimestamps()
        rebuildFollowedSessions()
    }

    private func persistReadTimestamps() {
        guard !isDemoMode else { return }
        if locallyReadSessionAt.count > 200 {
            let kept = locallyReadSessionAt.sorted { $0.value > $1.value }.prefix(200)
            locallyReadSessionAt = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(locallyReadSessionAt, forKey: Keys.readSessionTimestamps)
    }

    /// Optimistically inserts a newly created or forked session at the top of the sidebar immediately,
    /// eliminating the 800ms "新对话" wait before the next `/api/sessions` poll completes.
    @discardableResult
    func insertOptimisticSession(
        id: String,
        title: String?,
        preview: String?,
        cwd: String?,
        model: String?,
        parentSessionId: String? = nil,
        running: Bool = false,
        serverId: String
    ) -> SessionSummary {
        let now = Date().timeIntervalSince1970
        let effectiveCwd = (cwd?.isEmpty == false) ? cwd : (defaultWorkspaceCwd.isEmpty ? nil : defaultWorkspaceCwd)
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPreview = preview?.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = SessionSummary(
            id: id,
            title: (cleanTitle?.isEmpty == false) ? cleanTitle : nil,
            preview: (cleanPreview?.isEmpty == false) ? String(cleanPreview!.prefix(64)) : nil,
            source: "gui",
            model: (model?.isEmpty == false) ? model : nil,
            startedAt: now,
            lastActive: now,
            messageCount: 1,
            toolCallCount: 0,
            inputTokens: nil,
            outputTokens: nil,
            isActive: true,
            cwd: effectiveCwd,
            gitBranch: nil,
            pinned: false,
            unread: false,
            archived: false,
            running: running,
            parentSessionId: parentSessionId
        )

        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions[idx] = summary
        } else {
            sessions.insert(summary, at: 0)
        }
        expandedWorkspaces.insert(Self.normalizedWorkspaceGroupKey(for: summary.cwd))
        mergeWorkspaces(fetched: workspaces)

        if !isDemoMode {
            LocalCacheDatabase.shared.upsertSession(
                id: summary.id,
                sortTimestamp: summary.sortTimestamp,
                value: summary,
                serverId: serverId,
                archived: false
            )
        }
        return summary
    }

    func hydrateFromCache(serverId: String) {
        guard !isDemoMode else { return }
        let cachedActive = LocalCacheDatabase.shared
            .loadSessionsSync(SessionSummary.self, serverId: serverId, archived: false)
            .filter { !$0.isSubagentSession }
        let cachedArchived = LocalCacheDatabase.shared
            .loadSessionsSync(SessionSummary.self, serverId: serverId, archived: true)
            .filter { !$0.isSubagentSession }
        if !cachedActive.isEmpty {
            sessions = cachedActive
            mergeWorkspaces(fetched: workspaces)
            if expandedWorkspaces.isEmpty, let first = groupedWorkspaces.first {
                expandedWorkspaces.insert(first.groupKey)
            }
        }
        if !cachedArchived.isEmpty {
            archivedSessions = cachedArchived
        }
    }

    func persistSessionsToCache(serverId: String, includeArchived: Bool) {
        guard !isDemoMode else { return }
        let activeRows = sessions.map { (id: $0.id, sortTimestamp: $0.sortTimestamp, value: $0) }
        LocalCacheDatabase.shared.saveSessions(activeRows, serverId: serverId, archived: false, replaceScope: true)
        if includeArchived {
            let archRows = archivedSessions.map { (id: $0.id, sortTimestamp: $0.sortTimestamp, value: $0) }
            LocalCacheDatabase.shared.saveSessions(archRows, serverId: serverId, archived: true, replaceScope: true)
        }
    }
}

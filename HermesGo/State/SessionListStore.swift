import AgentAppCore
import Foundation

struct WorkspaceSessionGroup: Identifiable, Equatable {
    let groupKey: String
    let name: String
    let cwd: String
    let items: [SessionSummary]

    var id: String { groupKey }
}

/// Isolated sidebar session list, workspace grouping, search, pin/unread/running status domain.
/// Precomputes `groupedWorkspaces` on mutation so SwiftUI view bodies never re-sort up to 100+ sessions per frame.
@MainActor
final class SessionListStore: ObservableObject {
    private enum Keys {
        static let pinnedIds = "hermesgo.pinnedIds.v1"
        static let readSessionTimestamps = "hermesgo.readSessionTs.v1"
    }

    @Published var sessions: [SessionSummary] = [] {
        didSet { rebuildDerivedGroups() }
    }
    @Published var archivedSessions: [SessionSummary] = [] {
        didSet { rebuildDerivedGroups() }
    }
    @Published var workspaces: [WorkspaceOption] = []
    @Published var defaultWorkspaceCwd: String = ""
    @Published var selectedSessionId: String?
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
    @Published var runningSessionIds: Set<String> = []
    @Published var unreadSessionIds: Set<String> = []
    @Published var expandedWorkspaces: Set<String> = []
    @Published var fullyExpandedWorkspaceFolders: Set<String> = []

    /// Active tab mirrored from `AppNavigationStore` so `groupedWorkspaces` stays memoized.
    var activeTab: SidebarTab = .active {
        didSet {
            if oldValue != activeTab {
                rebuildDerivedGroups()
            }
        }
    }

    @Published private(set) var groupedWorkspaces: [WorkspaceSessionGroup] = []

    var activeServerKey: String = "default" {
        didSet {
            if oldValue != activeServerKey {
                rebuildDerivedGroups()
            }
        }
    }
    var locallyReadSessionAt: [String: Double] = [:]
    var isDemoMode: Bool = false

    private func scopedKey(for sessionId: String) -> String {
        "\(activeServerKey)::\(sessionId)"
    }

    var selectedSession: SessionSummary? {
        guard let id = selectedSessionId else { return nil }
        return sessions.first(where: { $0.id == id }) ?? archivedSessions.first(where: { $0.id == id })
    }

    init() {
        let defaults = UserDefaults.standard
        if let pins = defaults.array(forKey: Keys.pinnedIds) as? [String] {
            pinnedSessionIds = Set(pins)
        }
        if let readMap = defaults.dictionary(forKey: Keys.readSessionTimestamps) as? [String: Double] {
            locallyReadSessionAt = readMap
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
        pinnedSessionIds.contains(scopedKey(for: session.id))
            || pinnedSessionIds.contains(session.id)
            || (session.pinned == true)
    }

    func togglePin(_ session: SessionSummary) {
        let scoped = scopedKey(for: session.id)
        if pinnedSessionIds.contains(scoped) || pinnedSessionIds.contains(session.id) {
            pinnedSessionIds.remove(scoped)
            pinnedSessionIds.remove(session.id)
        } else {
            pinnedSessionIds.insert(scoped)
        }
        if !isDemoMode {
            UserDefaults.standard.set(Array(pinnedSessionIds), forKey: Keys.pinnedIds)
        }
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

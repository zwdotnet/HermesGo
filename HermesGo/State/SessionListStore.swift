import AgentAppCore
import Foundation

struct WorkspaceSessionGroup: Identifiable, Equatable {
    let name: String
    let cwd: String
    let items: [SessionSummary]

    var id: String { name }
}

/// Isolated sidebar session list, workspace grouping, search, pin/unread/running status domain.
/// Precomputes `groupedWorkspaces` on mutation so SwiftUI view bodies never re-sort up to 100 sessions per frame.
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

    func rebuildDerivedGroups() {
        let pool = (activeTab == .active) ? sessions : archivedSessions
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
        let sorted = filtered.sorted { a, b in
            let ap = isPinned(a)
            let bp = isPinned(b)
            if ap != bp { return ap }
            return a.sortTimestamp > b.sortTimestamp
        }
        var map: [String: (cwd: String, items: [SessionSummary])] = [:]
        var order: [String] = []
        for s in sorted {
            let name = s.workspaceName
            if map[name] == nil {
                order.append(name)
                map[name] = (cwd: s.cwd ?? "", items: [])
            }
            map[name]?.items.append(s)
        }
        let next = order.compactMap { name -> WorkspaceSessionGroup? in
            guard let entry = map[name] else { return nil }
            return WorkspaceSessionGroup(name: name, cwd: entry.cwd, items: entry.items)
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
        for s in sessions {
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
        expandedWorkspaces.insert(summary.workspaceName)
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
        let cachedActive = LocalCacheDatabase.shared.loadSessionsSync(SessionSummary.self, serverId: serverId, archived: false)
        let cachedArchived = LocalCacheDatabase.shared.loadSessionsSync(SessionSummary.self, serverId: serverId, archived: true)
        if !cachedActive.isEmpty {
            sessions = cachedActive
            mergeWorkspaces(fetched: workspaces)
            if expandedWorkspaces.isEmpty, let first = groupedWorkspaces.first {
                expandedWorkspaces.insert(first.name)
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

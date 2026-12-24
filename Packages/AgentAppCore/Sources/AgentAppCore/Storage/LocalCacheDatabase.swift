import Foundation
import SQLite3

// MARK: - Backend-Agnostic SQLite Persistence Models (Reusable AgentCore Foundation)

public struct SessionUIStateRecord: Codable, Equatable {
    public var serverId: String
    public var sessionId: String
    public var lastOpenedAt: TimeInterval
    public var isPinnedToBottom: Bool
    public var anchorMessageId: String?
    public var oldestCursor: String?
    public var hasMoreRemote: Bool
    public var loadedRemoteRowCount: Int
    public var lastSyncedAt: TimeInterval

    public init(
        serverId: String,
        sessionId: String,
        lastOpenedAt: TimeInterval,
        isPinnedToBottom: Bool,
        anchorMessageId: String?,
        oldestCursor: String?,
        hasMoreRemote: Bool,
        loadedRemoteRowCount: Int,
        lastSyncedAt: TimeInterval
    ) {
        self.serverId = serverId
        self.sessionId = sessionId
        self.lastOpenedAt = lastOpenedAt
        self.isPinnedToBottom = isPinnedToBottom
        self.anchorMessageId = anchorMessageId
        self.oldestCursor = oldestCursor
        self.hasMoreRemote = hasMoreRemote
        self.loadedRemoteRowCount = loadedRemoteRowCount
        self.lastSyncedAt = lastSyncedAt
    }
}

public struct BookmarkedMessageRecord: Identifiable, Codable, Equatable {
    public let id: String
    public let serverId: String
    public let sessionId: String
    public let sessionTitle: String
    public let messageId: String
    public let role: String
    public let snippet: String
    public let fullText: String
    public let createdAt: TimeInterval

    public init(
        id: String,
        serverId: String,
        sessionId: String,
        sessionTitle: String,
        messageId: String,
        role: String,
        snippet: String,
        fullText: String,
        createdAt: TimeInterval
    ) {
        self.id = id
        self.serverId = serverId
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.messageId = messageId
        self.role = role
        self.snippet = snippet
        self.fullText = fullText
        self.createdAt = createdAt
    }

    public static func makeId(serverId: String, sessionId: String, messageId: String) -> String {
        "\(serverId)::\(sessionId)::\(messageId)"
    }
}

/// Native `libsqlite3` WAL-mode local cache database for offline-readable sessions,
/// recent transcripts, reading anchors, pagination cursors, and local message bookmarks.
/// Strictly backend-agnostic (stores opaque JSON payloads for session/message records).
public final class LocalCacheDatabase {
    public static let shared = LocalCacheDatabase()

    public static let schemaVersion: Int32 = 1
    public static let maxCachedSessionsPerServer = 40
    public static let maxCachedMessagesPerSession = 200

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let queue = DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).core.sqlite", qos: .userInitiated)
    private let fileManager = FileManager.default
    private let dbURL: URL
    private var db: OpaquePointer?

    private let demoLock = NSLock()
    private var _isDemoMode: Bool = false
    public var isDemoMode: Bool {
        get {
            demoLock.lock()
            defer { demoLock.unlock() }
            return _isDemoMode
        }
        set {
            demoLock.lock()
            _isDemoMode = newValue
            demoLock.unlock()
        }
    }

    public init(databaseURL: URL? = nil) {
        if let customURL = databaseURL {
            try? fileManager.createDirectory(at: customURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            self.dbURL = customURL
        } else {
            AgentAppIdentity.markStorageInitialized()
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let dir = appSupport.appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            self.dbURL = dir.appendingPathComponent("cache.sqlite3")
        }

        queue.sync {
            self.openAndMigrateLocked()
        }
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    // MARK: - Open & Schema Migration

    private func openAndMigrateLocked() {
        if db != nil { return }
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &db, flags, nil) != SQLITE_OK {
            if let d = db {
                sqlite3_close(d)
                db = nil
            }
            return
        }

        execLocked("PRAGMA journal_mode = WAL;")
        execLocked("PRAGMA synchronous = NORMAL;")
        execLocked("PRAGMA foreign_keys = ON;")
        execLocked("PRAGMA temp_store = MEMORY;")
        execLocked("PRAGMA busy_timeout = 3000;")

        let currentVersion = queryUserVersionLocked()
        if currentVersion < 1 {
            execLocked("""
            CREATE TABLE IF NOT EXISTS cached_sessions (
                server_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                archived INTEGER NOT NULL DEFAULT 0,
                sort_ts REAL NOT NULL DEFAULT 0,
                payload_json TEXT NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (server_id, session_id)
            );
            """)
            execLocked("""
            CREATE INDEX IF NOT EXISTS idx_cached_sessions_lookup
            ON cached_sessions (server_id, archived, sort_ts DESC);
            """)
            execLocked("""
            CREATE TABLE IF NOT EXISTS cached_messages (
                server_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                seq_order INTEGER NOT NULL,
                message_id TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                PRIMARY KEY (server_id, session_id, message_id)
            );
            """)
            execLocked("""
            CREATE INDEX IF NOT EXISTS idx_cached_messages_order
            ON cached_messages (server_id, session_id, seq_order ASC);
            """)
            execLocked("""
            CREATE TABLE IF NOT EXISTS session_ui_state (
                server_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                last_opened_at REAL NOT NULL DEFAULT 0,
                is_pinned_to_bottom INTEGER NOT NULL DEFAULT 1,
                anchor_message_id TEXT,
                oldest_cursor TEXT,
                has_more_remote INTEGER NOT NULL DEFAULT 0,
                loaded_remote_rows INTEGER NOT NULL DEFAULT 0,
                last_synced_at REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (server_id, session_id)
            );
            """)
            execLocked("""
            CREATE INDEX IF NOT EXISTS idx_session_ui_state_recent
            ON session_ui_state (server_id, last_opened_at DESC);
            """)
            execLocked("""
            CREATE TABLE IF NOT EXISTS bookmarked_messages (
                id TEXT PRIMARY KEY,
                server_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                session_title TEXT NOT NULL,
                message_id TEXT NOT NULL,
                role TEXT NOT NULL,
                snippet TEXT NOT NULL,
                full_text TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            """)
            execLocked("""
            CREATE INDEX IF NOT EXISTS idx_bookmarks_server_ts
            ON bookmarked_messages (server_id, created_at DESC);
            """)
            execLocked("PRAGMA user_version = \(Self.schemaVersion);")
        }
    }

    private func queryUserVersionLocked() -> Int32 {
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return sqlite3_column_int(stmt, 0)
    }

    @discardableResult
    private func execLocked(_ sql: String) -> Bool {
        guard let db = db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value = value {
            sqlite3_bind_text(stmt, index, value, -1, Self.sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnString(_ stmt: OpaquePointer?, index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    // MARK: - Sessions Cache

    public func saveSessions<T: Encodable>(
        _ items: [(id: String, sortTimestamp: Double, value: T)],
        serverId: String,
        archived: Bool,
        replaceScope: Bool = true
    ) {
        guard !isDemoMode else { return }
        let encoder = JSONEncoder()
        let encoded: [(id: String, sortTs: Double, json: String)] = items.compactMap { item in
            guard let data = try? encoder.encode(item.value),
                  let json = String(data: data, encoding: .utf8) else { return nil }
            return (item.id, item.sortTimestamp, json)
        }
        let now = Date().timeIntervalSince1970
        let archInt: Int32 = archived ? 1 : 0

        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            self.execLocked("BEGIN IMMEDIATE TRANSACTION;")
            if replaceScope {
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM cached_sessions WHERE server_id = ? AND archived = ?;", -1, &delStmt, nil) == SQLITE_OK {
                    self.bindText(delStmt, index: 1, value: serverId)
                    sqlite3_bind_int(delStmt, 2, archInt)
                    sqlite3_step(delStmt)
                }
                sqlite3_finalize(delStmt)
            }
            var insStmt: OpaquePointer?
            let sql = """
            INSERT OR REPLACE INTO cached_sessions (server_id, session_id, archived, sort_ts, payload_json, updated_at)
            VALUES (?, ?, ?, ?, ?, ?);
            """
            if sqlite3_prepare_v2(db, sql, -1, &insStmt, nil) == SQLITE_OK {
                for row in encoded {
                    sqlite3_reset(insStmt)
                    sqlite3_clear_bindings(insStmt)
                    self.bindText(insStmt, index: 1, value: serverId)
                    self.bindText(insStmt, index: 2, value: row.id)
                    sqlite3_bind_int(insStmt, 3, archInt)
                    sqlite3_bind_double(insStmt, 4, row.sortTs)
                    self.bindText(insStmt, index: 5, value: row.json)
                    sqlite3_bind_double(insStmt, 6, now)
                    sqlite3_step(insStmt)
                }
            }
            sqlite3_finalize(insStmt)
            self.execLocked("COMMIT;")
        }
    }

    public func upsertSession<T: Encodable>(id: String, sortTimestamp: Double, value: T, serverId: String, archived: Bool) {
        saveSessions([(id: id, sortTimestamp: sortTimestamp, value: value)], serverId: serverId, archived: archived, replaceScope: false)
    }

    public func loadSessionsSync<T: Decodable>(_ type: T.Type, serverId: String, archived: Bool) -> [T] {
        guard !isDemoMode else { return [] }
        let archInt: Int32 = archived ? 1 : 0
        let rawPayloads: [String] = queue.sync {
            guard let db = self.db else { return [] }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT payload_json FROM cached_sessions
            WHERE server_id = ? AND archived = ?
            ORDER BY sort_ts DESC;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            self.bindText(stmt, index: 1, value: serverId)
            sqlite3_bind_int(stmt, 2, archInt)
            var out: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let json = self.columnString(stmt, index: 0) {
                    out.append(json)
                }
            }
            return out
        }
        let decoder = JSONDecoder()
        return rawPayloads.compactMap { json in
            guard let data = json.data(using: .utf8) else { return nil }
            return try? decoder.decode(T.self, from: data)
        }
    }

    // MARK: - Messages Cache

    public func saveMessages<T: Encodable>(
        _ items: [(id: String, value: T)],
        serverId: String,
        sessionId: String
    ) {
        guard !isDemoMode else { return }
        let trimmed = items.count > Self.maxCachedMessagesPerSession
            ? Array(items.suffix(Self.maxCachedMessagesPerSession))
            : items
        let encoder = JSONEncoder()
        let encoded: [(seq: Int32, id: String, json: String)] = trimmed.enumerated().compactMap { idx, item in
            guard let data = try? encoder.encode(item.value),
                  let json = String(data: data, encoding: .utf8) else { return nil }
            return (Int32(idx), item.id, json)
        }

        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            self.execLocked("BEGIN IMMEDIATE TRANSACTION;")
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM cached_messages WHERE server_id = ? AND session_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                self.bindText(delStmt, index: 1, value: serverId)
                self.bindText(delStmt, index: 2, value: sessionId)
                sqlite3_step(delStmt)
            }
            sqlite3_finalize(delStmt)

            var insStmt: OpaquePointer?
            let sql = """
            INSERT OR REPLACE INTO cached_messages (server_id, session_id, seq_order, message_id, payload_json)
            VALUES (?, ?, ?, ?, ?);
            """
            if sqlite3_prepare_v2(db, sql, -1, &insStmt, nil) == SQLITE_OK {
                for row in encoded {
                    sqlite3_reset(insStmt)
                    sqlite3_clear_bindings(insStmt)
                    self.bindText(insStmt, index: 1, value: serverId)
                    self.bindText(insStmt, index: 2, value: sessionId)
                    sqlite3_bind_int(insStmt, 3, row.seq)
                    self.bindText(insStmt, index: 4, value: row.id)
                    self.bindText(insStmt, index: 5, value: row.json)
                    sqlite3_step(insStmt)
                }
            }
            sqlite3_finalize(insStmt)
            self.pruneOldCachedMessageSessionsLocked(serverId: serverId)
            self.execLocked("COMMIT;")
        }
    }

    public func loadMessagesSync<T: Decodable>(_ type: T.Type, serverId: String, sessionId: String) -> [T] {
        guard !isDemoMode else { return [] }
        let rawPayloads: [String] = queue.sync {
            guard let db = self.db else { return [] }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT payload_json FROM cached_messages
            WHERE server_id = ? AND session_id = ?
            ORDER BY seq_order ASC;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            self.bindText(stmt, index: 1, value: serverId)
            self.bindText(stmt, index: 2, value: sessionId)
            var out: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let json = self.columnString(stmt, index: 0) {
                    out.append(json)
                }
            }
            return out
        }
        let decoder = JSONDecoder()
        return rawPayloads.compactMap { json in
            guard let data = json.data(using: .utf8) else { return nil }
            return try? decoder.decode(T.self, from: data)
        }
    }

    private func pruneOldCachedMessageSessionsLocked(serverId: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        let selectSql = """
        SELECT DISTINCT m.session_id
        FROM cached_messages m
        LEFT JOIN session_ui_state u
            ON m.server_id = u.server_id AND m.session_id = u.session_id
        WHERE m.server_id = ?
        ORDER BY COALESCE(u.last_opened_at, 0) DESC;
        """
        var sessionIds: [String] = []
        if sqlite3_prepare_v2(db, selectSql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, index: 1, value: serverId)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let sid = columnString(stmt, index: 0) {
                    sessionIds.append(sid)
                }
            }
        }
        sqlite3_finalize(stmt)

        guard sessionIds.count > Self.maxCachedSessionsPerServer else { return }
        let victims = sessionIds.dropFirst(Self.maxCachedSessionsPerServer)
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM cached_messages WHERE server_id = ? AND session_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            for sid in victims {
                sqlite3_reset(delStmt)
                sqlite3_clear_bindings(delStmt)
                bindText(delStmt, index: 1, value: serverId)
                bindText(delStmt, index: 2, value: sid)
                sqlite3_step(delStmt)
            }
        }
        sqlite3_finalize(delStmt)
    }

    // MARK: - Session UI State (Last Opened, Reading Anchor, Pagination Cursor)

    public func saveSessionUIState(_ state: SessionUIStateRecord) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            INSERT OR REPLACE INTO session_ui_state (
                server_id, session_id, last_opened_at, is_pinned_to_bottom,
                anchor_message_id, oldest_cursor, has_more_remote, loaded_remote_rows, last_synced_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            self.bindText(stmt, index: 1, value: state.serverId)
            self.bindText(stmt, index: 2, value: state.sessionId)
            sqlite3_bind_double(stmt, 3, state.lastOpenedAt)
            sqlite3_bind_int(stmt, 4, state.isPinnedToBottom ? 1 : 0)
            self.bindText(stmt, index: 5, value: state.anchorMessageId)
            self.bindText(stmt, index: 6, value: state.oldestCursor)
            sqlite3_bind_int(stmt, 7, state.hasMoreRemote ? 1 : 0)
            sqlite3_bind_int(stmt, 8, Int32(state.loadedRemoteRowCount))
            sqlite3_bind_double(stmt, 9, state.lastSyncedAt)
            sqlite3_step(stmt)
        }
    }

    public func loadSessionUIStateSync(serverId: String, sessionId: String) -> SessionUIStateRecord? {
        guard !isDemoMode else { return nil }
        return queue.sync {
            guard let db = self.db else { return nil }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT last_opened_at, is_pinned_to_bottom, anchor_message_id, oldest_cursor,
                   has_more_remote, loaded_remote_rows, last_synced_at
            FROM session_ui_state
            WHERE server_id = ? AND session_id = ?;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            self.bindText(stmt, index: 1, value: serverId)
            self.bindText(stmt, index: 2, value: sessionId)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return SessionUIStateRecord(
                serverId: serverId,
                sessionId: sessionId,
                lastOpenedAt: sqlite3_column_double(stmt, 0),
                isPinnedToBottom: sqlite3_column_int(stmt, 1) != 0,
                anchorMessageId: self.columnString(stmt, index: 2),
                oldestCursor: self.columnString(stmt, index: 3),
                hasMoreRemote: sqlite3_column_int(stmt, 4) != 0,
                loadedRemoteRowCount: Int(sqlite3_column_int(stmt, 5)),
                lastSyncedAt: sqlite3_column_double(stmt, 6)
            )
        }
    }

    public func lastOpenedSessionIdSync(serverId: String) -> String? {
        guard !isDemoMode else { return nil }
        return queue.sync {
            guard let db = self.db else { return nil }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT session_id FROM session_ui_state
            WHERE server_id = ? AND last_opened_at > 0
            ORDER BY last_opened_at DESC
            LIMIT 1;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            self.bindText(stmt, index: 1, value: serverId)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return self.columnString(stmt, index: 0)
        }
    }

    // MARK: - Message Bookmarks

    public func saveBookmark(_ record: BookmarkedMessageRecord) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            INSERT OR REPLACE INTO bookmarked_messages (
                id, server_id, session_id, session_title, message_id, role, snippet, full_text, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            self.bindText(stmt, index: 1, value: record.id)
            self.bindText(stmt, index: 2, value: record.serverId)
            self.bindText(stmt, index: 3, value: record.sessionId)
            self.bindText(stmt, index: 4, value: record.sessionTitle)
            self.bindText(stmt, index: 5, value: record.messageId)
            self.bindText(stmt, index: 6, value: record.role)
            self.bindText(stmt, index: 7, value: record.snippet)
            self.bindText(stmt, index: 8, value: record.fullText)
            sqlite3_bind_double(stmt, 9, record.createdAt)
            sqlite3_step(stmt)
        }
    }

    public func removeBookmark(id: String) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "DELETE FROM bookmarked_messages WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            self.bindText(stmt, index: 1, value: id)
            sqlite3_step(stmt)
        }
    }

    public func loadBookmarksSync(serverId: String) -> [BookmarkedMessageRecord] {
        guard !isDemoMode else { return [] }
        return queue.sync {
            guard let db = self.db else { return [] }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT id, server_id, session_id, session_title, message_id, role, snippet, full_text, created_at
            FROM bookmarked_messages
            WHERE server_id = ?
            ORDER BY created_at DESC;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            self.bindText(stmt, index: 1, value: serverId)
            var out: [BookmarkedMessageRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = self.columnString(stmt, index: 0),
                      let srv = self.columnString(stmt, index: 1),
                      let sid = self.columnString(stmt, index: 2),
                      let title = self.columnString(stmt, index: 3),
                      let mid = self.columnString(stmt, index: 4),
                      let role = self.columnString(stmt, index: 5),
                      let snippet = self.columnString(stmt, index: 6),
                      let full = self.columnString(stmt, index: 7) else { continue }
                let ts = sqlite3_column_double(stmt, 8)
                out.append(BookmarkedMessageRecord(
                    id: id,
                    serverId: srv,
                    sessionId: sid,
                    sessionTitle: title,
                    messageId: mid,
                    role: role,
                    snippet: snippet,
                    fullText: full,
                    createdAt: ts
                ))
            }
            return out
        }
    }

    // MARK: - Deletion & Maintenance

    public func deleteSession(serverId: String, sessionId: String) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            self.execLocked("BEGIN IMMEDIATE TRANSACTION;")
            for table in ["cached_sessions", "cached_messages", "session_ui_state", "bookmarked_messages"] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE server_id = ? AND session_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                    self.bindText(stmt, index: 1, value: serverId)
                    self.bindText(stmt, index: 2, value: sessionId)
                    sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
            }
            self.execLocked("COMMIT;")
        }
    }

    public func deleteServer(serverId: String) {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self, let db = self.db else { return }
            self.execLocked("BEGIN IMMEDIATE TRANSACTION;")
            for table in ["cached_sessions", "cached_messages", "session_ui_state", "bookmarked_messages"] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE server_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                    self.bindText(stmt, index: 1, value: serverId)
                    sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
            }
            self.execLocked("COMMIT;")
        }
    }

    public func clearCacheKeepingBookmarks() {
        guard !isDemoMode else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.execLocked("DELETE FROM cached_messages;")
            self.execLocked("DELETE FROM cached_sessions;")
            self.execLocked("DELETE FROM session_ui_state;")
            self.execLocked("VACUUM;")
        }
    }

    public func databaseFileSizeBytes() -> UInt64 {
        queue.sync {
            let paths = [dbURL.path, dbURL.path + "-wal", dbURL.path + "-shm"]
            var total: UInt64 = 0
            for p in paths {
                if let attrs = try? fileManager.attributesOfItem(atPath: p),
                   let sz = attrs[.size] as? UInt64 {
                    total += sz
                }
            }
            return total
        }
    }

    /// Synchronously drains pending async writes (useful in tests and graceful shutdown).
    public func flushSync() {
        queue.sync {}
    }
}

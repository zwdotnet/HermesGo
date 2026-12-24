import AgentAppCore
import Foundation
import XCTest

final class AgentAppCoreTests: XCTestCase {

    // MARK: - ServerProfile Backward Compatibility

    func testServerProfileDecodesLegacyJSONWithoutBackendKind() throws {
        let id = UUID()
        let legacyJSON = """
        {
            "id": "\(id.uuidString)",
            "name": "Home NAS",
            "baseURLString": "192.168.1.10:9120/",
            "authMode": "password",
            "username": "admin",
            "profileName": "default"
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let profile = try JSONDecoder().decode(ServerProfile.self, from: data)
        XCTAssertEqual(profile.id, id)
        XCTAssertEqual(profile.backendKind, .hermes)
        XCTAssertEqual(profile.normalizedBaseURL?.absoluteString, "http://192.168.1.10:9120")
    }

    func testServerProfileRoundTripsCustomBackendKind() throws {
        let original = ServerProfile(
            name: "OpenAI Compatible",
            baseURLString: "https://api.example.com/v1/",
            authMode: .bearerToken,
            username: "",
            profileName: "work",
            backendKind: .openAICompatible
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: encoded)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.backendKind, .openAICompatible)
        XCTAssertEqual(decoded.normalizedBaseURL?.absoluteString, "https://api.example.com/v1")
    }

    // MARK: - LinkResolver & Download URL Rewriting

    func testLinkResolverRewritesMediaAndAtImagePaths() {
        let ctx = LinkContext(
            baseURL: URL(string: "http://192.168.124.14:9120"),
            profileName: "default",
            sessionId: "sess-42"
        )
        let mediaURL = LinkResolver.resolve("MEDIA:/srv/data/中文 报告.png", context: ctx)
        XCTAssertNotNil(mediaURL)
        XCTAssertEqual(mediaURL?.path, "/api/fs/download")
        XCTAssertTrue(mediaURL?.query?.contains("profile=default") == true)
        XCTAssertTrue(mediaURL?.query?.contains("session_id=sess-42") == true)
        XCTAssertTrue(mediaURL?.query?.contains("%2Fsrv%2Fdata%2F") == true)

        let atImageURL = LinkResolver.resolve("@image:/tmp/shot.jpg", context: ctx)
        XCTAssertEqual(atImageURL?.path, "/api/fs/download")
        XCTAssertTrue(atImageURL?.query?.contains("path=%2Ftmp%2Fshot.jpg") == true)

        let bareLAN = LinkResolver.resolve("192.168.124.14:8080/logs", context: ctx)
        XCTAssertEqual(bareLAN?.absoluteString, "http://192.168.124.14:8080/logs")
        XCTAssertTrue(LinkResolver.isIntranetHost(bareLAN?.host))
    }

    // MARK: - ToolPayloadFormatter & SyntaxHighlighter

    func testUnifiedDiffDetectionAndArgsSummary() {
        let diff = """
        --- a/AppStore.swift
        +++ b/AppStore.swift
        @@ -1,2 +1,2 @@
        -old
        +new
        """
        XCTAssertTrue(ToolPayloadFormatter.looksLikeUnifiedDiff(diff))
        XCTAssertFalse(ToolPayloadFormatter.looksLikeUnifiedDiff("normal output"))

        let jsonArgs = #"{"command": "git status --short\n", "cwd": "/tmp"}"#
        XCTAssertEqual(ToolPayloadFormatter.compactArgsSummary(jsonArgs), "git status --short ")
        XCTAssertTrue(CodeSyntaxHighlighter.isDiffLanguage("diff"))
        XCTAssertTrue(CodeSyntaxHighlighter.isDiffLanguage("patch"))
        XCTAssertFalse(CodeSyntaxHighlighter.isDiffLanguage("swift"))
    }

    // MARK: - LocalCacheDatabase SQLite Round-Trip

    func testSQLiteCachePersistsSessionsMessagesUIStateAndBookmarks() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentAppCoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let db = LocalCacheDatabase(databaseURL: tmpDir.appendingPathComponent("test.sqlite3"))
        let serverId = "srv-1"
        let session = SessionSummary(
            id: "s-1",
            title: "架构抽离测试",
            preview: "验证 AgentAppCore",
            startedAt: 1000,
            lastActive: 2000,
            messageCount: 2,
            cwd: "/srv/workspace"
        )
        db.saveSessions([(id: session.id, sortTimestamp: session.sortTimestamp, value: session)], serverId: serverId, archived: false)

        let msg1 = ChatMessage(id: "m-1", role: .user, text: "Hello", historyRowId: 10)
        let msg2 = ChatMessage(id: "m-2", role: .assistant, text: "World", historyRowId: 11)
        db.saveMessages([(id: msg1.id, value: msg1), (id: msg2.id, value: msg2)], serverId: serverId, sessionId: "s-1")

        let uiState = SessionUIStateRecord(
            serverId: serverId,
            sessionId: "s-1",
            lastOpenedAt: 2500,
            isPinnedToBottom: true,
            anchorMessageId: "m-2",
            oldestCursor: "cur-9",
            hasMoreRemote: true,
            loadedRemoteRowCount: 60,
            lastSyncedAt: 2501
        )
        db.saveSessionUIState(uiState)

        let bookmark = BookmarkedMessageRecord(
            id: BookmarkedMessageRecord.makeId(serverId: serverId, sessionId: "s-1", messageId: "m-2"),
            serverId: serverId,
            sessionId: "s-1",
            sessionTitle: "架构抽离测试",
            messageId: "m-2",
            role: "assistant",
            snippet: "World",
            fullText: "World",
            createdAt: 2600
        )
        db.saveBookmark(bookmark)
        db.flushSync()

        let loadedSessions = db.loadSessionsSync(SessionSummary.self, serverId: serverId, archived: false)
        XCTAssertEqual(loadedSessions.count, 1)
        XCTAssertEqual(loadedSessions.first?.id, "s-1")

        let loadedMessages = db.loadMessagesSync(ChatMessage.self, serverId: serverId, sessionId: "s-1")
        XCTAssertEqual(loadedMessages.map(\.id), ["m-1", "m-2"])
        XCTAssertEqual(loadedMessages.last?.historyRowId, 11)

        XCTAssertEqual(db.lastOpenedSessionIdSync(serverId: serverId), "s-1")
        let loadedUI = db.loadSessionUIStateSync(serverId: serverId, sessionId: "s-1")
        XCTAssertEqual(loadedUI?.oldestCursor, "cur-9")
        XCTAssertEqual(loadedUI?.hasMoreRemote, true)

        // Clearing cache must preserve bookmarks
        db.clearCacheKeepingBookmarks()
        db.flushSync()
        XCTAssertTrue(db.loadMessagesSync(ChatMessage.self, serverId: serverId, sessionId: "s-1").isEmpty)
        let loadedBookmarks = db.loadBookmarksSync(serverId: serverId)
        XCTAssertEqual(loadedBookmarks.count, 1)
        XCTAssertEqual(loadedBookmarks.first?.messageId, "m-2")
    }

    // MARK: - LocalDraftOutboxStore

    func testDraftAndOutboxPersistenceAndFailureTransition() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentDraftTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let serverId = UUID()
        let store = LocalDraftOutboxStore(directoryURL: tmpDir)
        let key = LocalDraftOutboxStore.draftKey(serverId: serverId, sessionId: "s-1")
        store.saveDraft("未发送草稿", for: key, immediate: true)
        store.flushSync()
        XCTAssertEqual(store.loadDraft(for: key), "未发送草稿")

        let entry = OutboxEntry(
            id: "out-1",
            submissionId: "sub-1",
            serverId: serverId.uuidString,
            sessionId: "s-1",
            text: "测试消息",
            attachments: [],
            createdAt: Date().timeIntervalSince1970,
            state: .sending,
            lastError: nil
        )
        store.recordSending(entry)
        store.markFailed(id: "out-1", error: "网络断开")
        store.flushSync()

        let entries = store.entries(forServer: serverId, sessionId: "s-1")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.state, .failed)
        XCTAssertEqual(entries.first?.submissionId, "sub-1")
    }

    // MARK: - AgentBackendRegistry

    func testBackendRegistryResolvesRegisteredAndDefaultBackends() {
        let registry = AgentBackendRegistry()
        XCTAssertTrue(registry.supportedKinds().isEmpty)

        registry.register(.hermes, isDefault: true) { DummyBackend(kind: .hermes) }
        registry.register(.openAICompatible) { DummyBackend(kind: .openAICompatible) }

        XCTAssertEqual(registry.supportedKinds(), [.hermes, .openAICompatible])
        XCTAssertEqual(registry.makeBackend(for: .hermes)?.backendKind, .hermes)
        XCTAssertEqual(registry.makeBackend(for: .openAICompatible)?.backendKind, .openAICompatible)
        // Unregistered kind falls back to default
        XCTAssertEqual(registry.makeBackend(for: .custom)?.backendKind, .hermes)
    }

    // MARK: - Secret Redaction & Download Filename Sanitization

    func testRedactSecretsHandlesSpacesHeadersCookiesAndQueries() {
        let raw = """
        POST /auth/password-login?ticket=tk_live_9988&api_key=ak_123
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig
        X-Hermes-Session-Token: hst_secret_value_42
        Cookie: hermes_session=sess_cookie_abc; theme=dark
        {"password": "my complex pass with spaces! 123", "session_token": "tok 456", "safe": "hello"}
        """
        let redacted = AppLogger.redactSecrets(raw)
        XCTAssertFalse(redacted.contains("tk_live_9988"))
        XCTAssertFalse(redacted.contains("ak_123"))
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(redacted.contains("hst_secret_value_42"))
        XCTAssertFalse(redacted.contains("sess_cookie_abc"))
        XCTAssertFalse(redacted.contains("my complex pass with spaces! 123"))
        XCTAssertFalse(redacted.contains("spaces! 123"))
        XCTAssertFalse(redacted.contains("tok 456"))
        XCTAssertTrue(redacted.contains("\"safe\": \"hello\""))
    }

    func testDownloadFilenameSanitizationBlocksTraversal() {
        XCTAssertEqual(InAppBrowserController.sanitizeDownloadFilename("../../etc/passwd"), "passwd")
        XCTAssertEqual(InAppBrowserController.sanitizeDownloadFilename(".."), "download.bin")
        XCTAssertEqual(InAppBrowserController.sanitizeDownloadFilename("   "), "download.bin")
        XCTAssertEqual(InAppBrowserController.sanitizeDownloadFilename("/srv/logs/report 2026.pdf"), "report 2026.pdf")
    }
}

private final class DummyBackend: AgentBackend {
    let backendKind: AgentBackendKind
    let capabilities: BackendCapabilities = .minimalChat
    var isConnected: Bool { false }
    var authCookies: [HTTPCookie] { [] }
    var authBearerToken: String? { nil }

    var onEvent: ((String, String?, Int?, [String: Any]) -> Void)?
    var onServerRequest: ((AnyCodableValue, String, [String: Any]) -> Void)?
    var onDisconnect: ((Error?, String) -> Void)?
    var onLatencyMeasured: ((Int) -> Void)?
    var onPingSample: ((Bool, Int?, Bool) -> Void)?

    init(kind: AgentBackendKind) {
        self.backendKind = kind
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        ("test", 1, false)
    }
    func connect(profile: ServerProfile, baseURL: URL, secret: String, reuseAuthCookie: Bool, isInBackground: Bool) async throws -> BackendConnectionHandshake {
        BackendConnectionHandshake(version: "test", commit: "", latencyMs: 1, userDisplay: nil, hasAuthCookie: false)
    }
    func disconnect(notify: Bool, clearCookies: Bool) {}
    func setPausedForBackground(_ paused: Bool) {}
    func sendProtocolPing(timeoutSeconds: Double) async throws -> Int { 1 }
    func advertiseClientCapabilities(appVersion: String) async {}
    func measureDiagnostics(baseURL: URL?, channel: NetworkChannelKind, isVPNActive: Bool) async -> LiveDiagnosticResult {
        LiveDiagnosticResult(measuredAt: Date(), wsSpacedSamples: [], wsSpacedError: nil, wsBurstSamples: [], wsBurstError: nil, rpcSpacedSamples: [], rpcSpacedError: nil, tcpDirectSamples: [], tcpDirectError: nil)
    }
    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String) { ([], "") }
    func fetchSessions(archived: String, limit: Int, offset: Int) async throws -> [SessionSummary] { [] }
    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult {
        MessagePageResult(messages: [], hasMore: false, nextBeforeCursor: nil, rawRowCount: 0)
    }
    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]? { nil }
    func createSession(cwd: String?, model: String?, provider: String?, reasoning: String?, profileName: String?) async throws -> SessionCreateResult {
        throw AgentBackendError.unsupported("stub")
    }
    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult {
        throw AgentBackendError.unsupported("stub")
    }
    func renameSession(sessionId: String, title: String) async throws {}
    func deleteSession(sessionId: String) async throws {}
    func archiveSession(sessionId: String, archived: Bool) async throws {}
    func branchSession(sessionId: String, runtimeSessionId: String?, throughMessageId: Int?, prefixMessageCount: Int?, title: String?, cwd: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> SessionForkResult {
        throw AgentBackendError.unsupported("stub")
    }
    func submitPrompt(runtimeSessionId: String, submissionId: String, text: String, attachments: [OutboxAttachmentRef], profileName: String?) async throws -> PromptSubmitResult {
        throw AgentBackendError.unsupported("stub")
    }
    func cancelQueuedPrompt(runtimeSessionId: String, admissionId: String?, submissionId: String?, profileName: String?) async throws {}
    func replaceQueuedPrompt(runtimeSessionId: String, admissionId: String?, submissionId: String?, newText: String, profileName: String?) async throws -> QueuedPromptReplaceResult {
        throw AgentBackendError.unsupported("stub")
    }
    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int? { nil }
    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String { "" }
    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String { "" }
    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data { Data() }
    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse {
        ModelOptionsResponse(providers: [], model: nil, provider: nil)
    }
    func fetchUIPreferences() async throws -> UIPreferencesModelConfig {
        UIPreferencesModelConfig(visibleModelKeys: nil, knownModelKeys: nil, modelEffortPresets: [:])
    }
    func setDefaultModel(provider: String, model: String) async throws {}
    func mutateSessionModel(runtimeSessionId: String, provider: String, model: String, reasoning: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> (revision: Int, generation: Int) { (0, 0) }
    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws {}
    func setApprovalMode(mode: String, profileName: String?) async throws {}
    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async {}
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async {}
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {}
    func fetchCronJobs() async throws -> [CronJobItem] { [] }
    func setCronPaused(jobId: String, paused: Bool) async throws {}
    func triggerCronJob(jobId: String) async throws {}
}

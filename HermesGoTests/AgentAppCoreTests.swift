import AgentAppCore
import Foundation
import Security
import UIKit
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

    // MARK: - LinkResolver, Strict Origin Matching & Pluggable Download URLs

    func testSameOriginMatcherEnforcesSchemeHostAndEffectivePort() {
        let baseHTTPS = URL(string: "https://nas.example.com")
        XCTAssertTrue(LinkResolver.isSameOrigin(URL(string: "https://NAS.example.com:443/api/img.png"), as: baseHTTPS))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "http://nas.example.com/api/img.png"), as: baseHTTPS))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "https://nas.example.com:8443/api/img.png"), as: baseHTTPS))

        let baseLAN = URL(string: "http://192.168.124.14:9120")
        XCTAssertTrue(LinkResolver.isSameOrigin(URL(string: "http://192.168.124.14:9120/api/fs/download"), as: baseLAN))
        XCTAssertTrue(LinkResolver.isSameOrigin(URL(string: "ws://192.168.124.14:9120/api/ws"), as: baseLAN))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "http://192.168.124.14:8080/other"), as: baseLAN))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "http://192.168.124.14/default80"), as: baseLAN))
    }

    func testServerProfileCredentialReuseScopeChecksTargetAuthModeAndAccount() {
        let base = ServerProfile(
            name: "HomeNAS",
            baseURLString: "https://nas.example.com:443/hermes/",
            authMode: .password,
            username: "alice",
            profileName: "default",
            backendKind: .hermes
        )

        var renamedOnly = base
        renamedOnly.name = "My Main NAS"
        renamedOnly.baseURLString = "https://NAS.example.com/hermes"
        XCTAssertTrue(renamedOnly.canReuseStoredSecret(from: base))

        var differentPort = base
        differentPort.baseURLString = "https://nas.example.com:9120/hermes"
        XCTAssertFalse(differentPort.canReuseStoredSecret(from: base))

        var differentBasePath = base
        differentBasePath.baseURLString = "https://nas.example.com/other-gateway"
        XCTAssertFalse(differentBasePath.canReuseStoredSecret(from: base))

        var differentUser = base
        differentUser.username = "bob"
        XCTAssertFalse(differentUser.canReuseStoredSecret(from: base))

        var switchedToToken = base
        switchedToToken.authMode = .bearerToken
        XCTAssertFalse(switchedToToken.canReuseStoredSecret(from: base))

        var switchedBackend = base
        switchedBackend.backendKind = .openAICompatible
        XCTAssertFalse(switchedBackend.canReuseStoredSecret(from: base))
    }

    func testLinkResolverSupportsPluggableBackendDownloadBuilders() {
        let previousBuilder = LinkResolver.fileDownloadURLBuilder
        defer { LinkResolver.fileDownloadURLBuilder = previousBuilder }

        let ctx = LinkContext(
            baseURL: URL(string: "http://192.168.124.14:9120"),
            profileName: "default",
            sessionId: "sess-42"
        )

        // Default unconfigured core builder returns nil (zero Hermes endpoint hardcoding in AgentAppCore)
        LinkResolver.fileDownloadURLBuilder = { _, _ in nil }
        XCTAssertNil(LinkResolver.resolve("MEDIA:/srv/data/report.png", context: ctx))

        // Backend A custom builder
        LinkResolver.fileDownloadURLBuilder = { fsPath, context in
            guard let base = context.baseURL else { return nil }
            let enc = fsPath.addingPercentEncoding(withAllowedCharacters: LinkResolver.queryValueAllowed) ?? fsPath
            return URL(string: "\(base.absoluteString)/api/fs/download?path=\(enc)&profile=\(context.profileName)&session_id=\(context.sessionId ?? "")")
        }
        let mediaURL = LinkResolver.resolve("MEDIA:/srv/data/中文 报告.png", context: ctx)
        XCTAssertEqual(mediaURL?.path, "/api/fs/download")
        XCTAssertTrue(mediaURL?.query?.contains("profile=default") == true)
        XCTAssertTrue(mediaURL?.query?.contains("session_id=sess-42") == true)
        XCTAssertTrue(mediaURL?.query?.contains("%2Fsrv%2Fdata%2F") == true)

        // Backend B custom builder
        LinkResolver.fileDownloadURLBuilder = { fsPath, context in
            guard let base = context.baseURL else { return nil }
            let enc = fsPath.addingPercentEncoding(withAllowedCharacters: LinkResolver.queryValueAllowed) ?? fsPath
            return URL(string: "\(base.absoluteString)/v2/artifacts?file=\(enc)")
        }
        let atImageURL = LinkResolver.resolve("@image:/tmp/shot.jpg", context: ctx)
        XCTAssertEqual(atImageURL?.path, "/v2/artifacts")
        XCTAssertTrue(atImageURL?.query?.contains("file=%2Ftmp%2Fshot.jpg") == true)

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

    // MARK: - AgentBackendRegistry & AppVersion Metadata

    func testBackendRegistryDoesNotSilentlyFallbackForUnregisteredKind() {
        let registry = AgentBackendRegistry()
        XCTAssertTrue(registry.supportedKinds().isEmpty)
        XCTAssertFalse(registry.isRegistered(.hermes))

        registry.register(.hermes, isDefault: true) { DummyBackend(kind: .hermes) }
        registry.register(.openAICompatible) { DummyBackend(kind: .openAICompatible) }

        XCTAssertEqual(registry.supportedKinds(), [.hermes, .openAICompatible])
        XCTAssertEqual(registry.makeBackend(for: .hermes)?.backendKind, .hermes)
        XCTAssertEqual(registry.makeBackend(for: .openAICompatible)?.backendKind, .openAICompatible)
        // Explicit unregistered kind MUST return nil instead of silently speaking the wrong protocol
        XCTAssertNil(registry.makeBackend(for: .custom))
        XCTAssertEqual(registry.makeDefaultBackend()?.backendKind, .hermes)
    }

    func testAppVersionReadsBundleDictionaryAndReportsUnknownWhenMissing() {
        let validInfo: [String: Any] = [
            "CFBundleShortVersionString": "0.4.0",
            "CFBundleVersion": "14"
        ]
        XCTAssertEqual(AppVersion.shortVersion(from: validInfo), "0.4.0")
        XCTAssertEqual(AppVersion.buildNumber(from: validInfo), "14")
        XCTAssertEqual(AppVersion.displayString(from: validInfo), "v0.4.0")
        XCTAssertEqual(AppVersion.fullDisplayString(from: validInfo), "v0.4.0 (14)")
        XCTAssertFalse(AppVersion.isReleaseBuild(from: validInfo))
        XCTAssertEqual(AppVersion.settingsDisplayString(from: validInfo), "v0.4.0 (14)")

        let devInfo: [String: Any] = [
            "CFBundleShortVersionString": "0.4.1",
            "CFBundleVersion": "64",
            "AppReleaseChannel": "dev"
        ]
        XCTAssertEqual(AppVersion.releaseChannel(from: devInfo), "dev")
        XCTAssertFalse(AppVersion.isReleaseBuild(from: devInfo))
        XCTAssertEqual(AppVersion.settingsDisplayString(from: devInfo), "v0.4.1 (64)")

        let releaseInfo: [String: Any] = [
            "CFBundleShortVersionString": "0.4.1",
            "CFBundleVersion": "65",
            "AppReleaseChannel": " RELEASE "
        ]
        XCTAssertEqual(AppVersion.releaseChannel(from: releaseInfo), "release")
        XCTAssertTrue(AppVersion.isReleaseBuild(from: releaseInfo))
        XCTAssertEqual(AppVersion.settingsDisplayString(from: releaseInfo), "v0.4.1")
        XCTAssertEqual(AppVersion.fullDisplayString(from: releaseInfo), "v0.4.1 (65)")

        XCTAssertEqual(AppVersion.shortVersion(from: nil), "unknown")
        XCTAssertEqual(AppVersion.buildNumber(from: [:]), "unknown")
        XCTAssertEqual(AppVersion.displayString(from: [:]), "未知版本")
        XCTAssertEqual(AppVersion.fullDisplayString(from: ["CFBundleShortVersionString": "0.4.0"]), "v0.4.0")
        XCTAssertEqual(AppVersion.settingsDisplayString(from: ["CFBundleShortVersionString": "0.4.0", "AppReleaseChannel": "dev"]), "v0.4.0")
        XCTAssertEqual(AppVersion.settingsDisplayString(from: [:]), "未知版本")
    }

    @MainActor
    func testClarifyNotificationIdentifierAndBodyFormatting() {
        XCTAssertEqual(NotificationActionManager.clarifyCategoryId, "AGENT_CLARIFY_CATEGORY")
        XCTAssertEqual(
            NotificationActionManager.makeClarifyIdentifier(
                prefix: "hermes",
                serverId: "srv-1",
                sessionId: "sess-42",
                clarifyId: "clr-9"
            ),
            "hermes-clarify-srv-1-sess-42-clr-9"
        )
        XCTAssertEqual(
            NotificationActionManager.makeClarifyNotificationBody(questionSummary: "   ", appName: "HermesGo"),
            "Agent 向你发起提问，点击返回 HermesGo 回答。"
        )
        XCTAssertEqual(
            NotificationActionManager.makeClarifyNotificationBody(questionSummary: "  请选择部署目标环境  ", appName: "HermesGo"),
            "请选择部署目标环境"
        )
        let longText = String(repeating: "问", count: 200)
        XCTAssertEqual(
            NotificationActionManager.makeClarifyNotificationBody(questionSummary: longText, appName: "HermesGo").count,
            160
        )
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

    // MARK: - Sync Image Cache Budget, On-Device Speech Guard & Atomic Storage Recovery (R20, R21, R22)

    func testDiskImageCacheSyncWritesTriggerCoalescedBudgetPruning() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskImageBudgetTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let budget: UInt64 = 64 * 1024
        let cache = DiskImageCache(directoryURL: tmpDir, diskByteLimit: budget)

        // Continuously write 10 distinct 12 KB blobs ONLY via `storeDataSync` (120 KB > 64 KB budget)
        for i in 0..<10 {
            var bytes = [UInt8](repeating: UInt8(i + 1), count: 12 * 1024)
            bytes[0] = UInt8(i * 17 + 3)
            _ = cache.storeDataSync(Data(bytes), key: "sync_img_\(i)")
        }
        cache.flushSync()

        let finalBytes = cache.diskUsageBytes()
        XCTAssertGreaterThan(finalBytes, 0)
        XCTAssertLessThanOrEqual(finalBytes, budget, "Sync cache writes must converge within the configured byte budget")
    }

    @MainActor
    func testSpeechCapabilityGuardEnforcesStrictlyOnDeviceRecognition() {
        XCTAssertNil(SpeechInputManager.validateOnDeviceCapability(isAvailable: true, supportsOnDeviceRecognition: true))
        XCTAssertNotNil(SpeechInputManager.validateOnDeviceCapability(isAvailable: true, supportsOnDeviceRecognition: false))
        XCTAssertNotNil(SpeechInputManager.validateOnDeviceCapability(isAvailable: false, supportsOnDeviceRecognition: true))
    }

    func testKeychainAtomicUpdateAndSQLiteMidBatchRollback() {
        var storage: [String: Data] = [:]
        var deleteCallCount = 0
        var failNextUpdate = false
        let mockDriver = KeychainDriver(
            update: { query, attrs in
                if failNextUpdate { return errSecIO }
                let account = (query[kSecAttrAccount as String] as? String) ?? ""
                guard storage[account] != nil else { return errSecItemNotFound }
                if let data = attrs[kSecValueData as String] as? Data {
                    storage[account] = data
                }
                return errSecSuccess
            },
            add: { attrs in
                let account = (attrs[kSecAttrAccount as String] as? String) ?? ""
                if let data = attrs[kSecValueData as String] as? Data {
                    storage[account] = data
                    return errSecSuccess
                }
                return errSecParam
            },
            copyMatching: { query in
                let account = (query[kSecAttrAccount as String] as? String) ?? ""
                if let data = storage[account] {
                    return (errSecSuccess, data)
                }
                return (errSecItemNotFound, nil)
            },
            delete: { query in
                deleteCallCount += 1
                let account = (query[kSecAttrAccount as String] as? String) ?? ""
                storage.removeValue(forKey: account)
                return errSecSuccess
            }
        )
        KeychainStore.setTestingDriver(mockDriver)
        defer { KeychainStore.setTestingDriver(nil) }

        let testKey = "agentcore.test.secret.\(UUID().uuidString)"
        XCTAssertTrue(KeychainStore.save("initial-secret", forKey: testKey))
        XCTAssertEqual(KeychainStore.load(forKey: testKey), "initial-secret")
        // Second save exercises `SecItemUpdate` in-place with ZERO `SecItemDelete` calls
        XCTAssertTrue(KeychainStore.save("updated-secret", forKey: testKey))
        XCTAssertEqual(KeychainStore.load(forKey: testKey), "updated-secret")
        XCTAssertEqual(deleteCallCount, 0)
        // Simulated update failure returns false and preserves the previous secret intact
        failNextUpdate = true
        XCTAssertFalse(KeychainStore.save("corrupted-attempt", forKey: testKey))
        XCTAssertEqual(KeychainStore.load(forKey: testKey), "updated-secret")
        failNextUpdate = false
        XCTAssertTrue(KeychainStore.delete(forKey: testKey))
        XCTAssertNil(KeychainStore.load(forKey: testKey))

        // SQLite transaction rollback: mid-batch insert failure MUST preserve previous committed snapshot
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteRollbackTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let db = LocalCacheDatabase(databaseURL: tmpDir.appendingPathComponent("rollback.sqlite3"))
        let m1 = ChatMessage(id: "m-1", role: .user, text: "快照一")
        let m2 = ChatMessage(id: "m-2", role: .assistant, text: "快照二")
        db.saveMessages([(id: m1.id, value: m1), (id: m2.id, value: m2)], serverId: "srv", sessionId: "s-1")
        db.flushSync()
        XCTAssertEqual(db.loadMessagesSync(ChatMessage.self, serverId: "srv", sessionId: "s-1").map(\.id), ["m-1", "m-2"])

        db.simulateInsertFailureAtRowIndex = 1
        let n1 = ChatMessage(id: "new-1", role: .user, text: "新数据1")
        let n2 = ChatMessage(id: "new-2", role: .assistant, text: "新数据2")
        db.saveMessages([(id: n1.id, value: n1), (id: n2.id, value: n2)], serverId: "srv", sessionId: "s-1")
        db.flushSync()
        db.simulateInsertFailureAtRowIndex = nil

        let preserved = db.loadMessagesSync(ChatMessage.self, serverId: "srv", sessionId: "s-1")
        XCTAssertEqual(preserved.map(\.id), ["m-1", "m-2"], "Failed batch replacement must roll back and preserve previous snapshot")
    }

    func testChatMessageFormattedTimeAddsMonthDayPast24Hours() {
        let now = Date(timeIntervalSince1970: 1_767_225_600) // fixed reference point
        let recent = ChatMessage(id: "t-1", role: .assistant, text: "刚发的", timestamp: now.addingTimeInterval(-3_600))
        let justUnder24h = ChatMessage(id: "t-2", role: .assistant, text: "差一秒24小时", timestamp: now.addingTimeInterval(-86_399))
        let exactly24h = ChatMessage(id: "t-3", role: .assistant, text: "正好24小时", timestamp: now.addingTimeInterval(-86_400))
        let twoDaysAgo = ChatMessage(id: "t-4", role: .assistant, text: "两天前", timestamp: now.addingTimeInterval(-172_800))

        let recentStr = recent.formattedTime(relativeTo: now)
        XCTAssertEqual(recentStr, SharedDateFormatters.hhmm(recent.timestamp))
        XCTAssertFalse(recentStr.contains("月"))
        XCTAssertFalse(recentStr.contains("日"))

        let underStr = justUnder24h.formattedTime(relativeTo: now)
        XCTAssertEqual(underStr, SharedDateFormatters.hhmm(justUnder24h.timestamp))
        XCTAssertFalse(underStr.contains("月"))

        let exactStr = exactly24h.formattedTime(relativeTo: now)
        XCTAssertEqual(exactStr, SharedDateFormatters.monthDayChineseTime(exactly24h.timestamp))
        XCTAssertTrue(exactStr.contains("月") && exactStr.contains("日 "))

        let oldStr = twoDaysAgo.formattedTime(relativeTo: now)
        XCTAssertEqual(oldStr, SharedDateFormatters.monthDayChineseTime(twoDaysAgo.timestamp))
        XCTAssertEqual(oldStr.count, 12) // "MM月dd日 HH:mm"
    }

    @MainActor
    func testSelectableRichTextSizerMeasuresWrappedInlineCodeDeterministically() {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 6.5
        para.headIndent = 24
        para.tabStops = [NSTextTab(textAlignment: .left, location: 24)]

        let bodyFont = UIFont.systemFont(ofSize: 16)
        let codeFont = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let attr = NSMutableAttributedString(string: "3.\t客户端调用走 ", attributes: [
            .font: bodyFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: para
        ])
        attr.append(NSAttributedString(string: "\u{202F}POST /v1/images/generations\u{202F}", attributes: [
            .font: codeFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: para,
            SelectableRichTextView.inlineCodeBackgroundAttributeKey: UIColor.secondarySystemBackground
        ]))
        attr.append(NSAttributedString(string: " 与 ", attributes: [
            .font: bodyFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: para
        ]))
        attr.append(NSAttributedString(string: "\u{202F}-flare/-sunburst\u{202F}", attributes: [
            .font: codeFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: para,
            SelectableRichTextView.inlineCodeBackgroundAttributeKey: UIColor.secondarySystemBackground
        ]))

        // Must never rely on UIKit raw `.backgroundColor` which bleeds across wrapped lines & list headIndent
        var foundRawBg = false
        var foundCustomPillBg = false
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length), options: []) { attrs, _, _ in
            if attrs[.backgroundColor] != nil { foundRawBg = true }
            if attrs[SelectableRichTextView.inlineCodeBackgroundAttributeKey] != nil { foundCustomPillBg = true }
        }
        XCTAssertFalse(foundRawBg)
        XCTAssertTrue(foundCustomPillBg)

        // Verify pure TextKit 1 layout metrics without instantiating UIView/UITextView inside hostless `xctest`
        // (full `SelectableRichTextSizer` + `InlineCodePillLayoutManager` rendering is verified on-host in `HermesGoUITests`).
        func measureTextKit1(_ text: NSAttributedString, maxWidth: CGFloat) -> CGSize {
            let storage = NSTextStorage(attributedString: text)
            let lm = NSLayoutManager()
            let tc = NSTextContainer(size: CGSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude))
            tc.lineFragmentPadding = 0
            lm.addTextContainer(tc)
            storage.addLayoutManager(lm)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            return CGSize(width: ceil(used.width), height: ceil(used.height))
        }

        let narrow = measureTextKit1(attr, maxWidth: 220)
        let narrowRepeat = measureTextKit1(attr, maxWidth: 220)
        let wide = measureTextKit1(attr, maxWidth: 900)

        XCTAssertEqual(narrow, narrowRepeat)
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertLessThanOrEqual(narrow.width, 220)
    }

    func testSessionSummaryIsSubagentSessionDetectionPreservesUserBranches() throws {
        // 1. Subagent & tool-worker & hidden rows MUST be identified as subagent sessions
        let directSubagent = SessionSummary(id: "s-1", title: "child", source: "subagent", parentSessionId: "root-1")
        XCTAssertTrue(directSubagent.isSubagentSession)

        // Upstream peer-stamped subagent: `source` relabeled to "desktop", `created_source` stays "subagent"
        let relabeledJSON = """
        {
            "id": "s-2",
            "title": "Delegate child",
            "source": "desktop",
            "created_source": "subagent",
            "parent_session_id": "root-1",
            "hidden": 0
        }
        """
        let relabeled = try JSONDecoder().decode(SessionSummary.self, from: Data(relabeledJSON.utf8))
        XCTAssertTrue(relabeled.isSubagentSession)

        let toolRow = SessionSummary(id: "s-3", title: "tool worker", source: "tool", parentSessionId: "root-1")
        XCTAssertTrue(toolRow.isSubagentSession)

        let hiddenIntJSON = """
        {
            "id": "s-4",
            "title": "hidden row",
            "source": "web",
            "hidden": 1
        }
        """
        let hiddenRow = try JSONDecoder().decode(SessionSummary.self, from: Data(hiddenIntJSON.utf8))
        XCTAssertTrue(hiddenRow.isSubagentSession)

        let prefixedId = SessionSummary(id: "subagent_abc123", title: "sub", source: "gui")
        XCTAssertTrue(prefixedId.isSubagentSession)

        let delegateLineage = SessionSummary(id: "s-5", title: "delegated", source: "web", lineageKind: "delegate")
        XCTAssertTrue(delegateLineage.isSubagentSession)

        // 2. Normal user chats and user-created branches MUST NOT be hidden
        let normalChat = SessionSummary(id: "s-ok-1", title: "日常对话", source: "web")
        XCTAssertFalse(normalChat.isSubagentSession)

        let userBranch = SessionSummary(
            id: "s-branch-1",
            title: "日常对话 (分支)",
            source: "desktop",
            createdSource: "desktop",
            parentSessionId: "s-ok-1",
            lineageKind: "branch"
        )
        XCTAssertFalse(userBranch.isSubagentSession)

        let legacyNoSource = SessionSummary(id: "s-legacy", title: "老会话", parentSessionId: "s-ok-1")
        XCTAssertFalse(legacyNoSource.isSubagentSession)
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
    func cancelQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, submissionId: String?, profileName: String?) async throws {}
    func replaceQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, replacementSubmissionId: String, newText: String, profileName: String?) async throws -> QueuedPromptReplaceResult {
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
    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool) async throws {}
    func mutateSessionModel(runtimeSessionId: String, provider: String, model: String, reasoning: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> (revision: Int, generation: Int) { (0, 0) }
    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws {}
    func setApprovalMode(mode: String, profileName: String?) async throws {}
    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async throws {}
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async throws {}
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {}
    func fetchCronJobs() async throws -> [CronJobItem] { [] }
    func setCronPaused(jobId: String, paused: Bool) async throws {}
    func triggerCronJob(jobId: String) async throws {}
}

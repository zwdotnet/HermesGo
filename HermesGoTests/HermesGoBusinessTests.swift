import AgentAppCore
import Foundation
import Security
import XCTest

final class HermesGoBusinessTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "hermesgo.servers.v1")
        UserDefaults.standard.removeObject(forKey: "hermesgo.activeServerId.v1")
    }

    // MARK: - Markdown Block & Inline Parser

    func testMarkdownParserExtractsBlocksImagesTablesAndCode() {
        let md = """
        # 巡检报告

        第一段包含行内代码 `wg0` 与多反引号 ``a`b`` 以及转义 \\`tick\\`。
        ![架构图](MEDIA:/srv/plots/topo.png)
        图片后的说明段落。

        - [x] 已放行 UDP
        - [ ] 待验证备份

        | 节点 | 延迟 |
        | --- | --- |
        | NAS | 3 ms |

        ```swift
        let ok = true
        ```
        """

        let blocks = MarkdownParser.parse(md)
        XCTAssertEqual(blocks.count, 8)

        if case .heading(_, let level, let title) = blocks[0] {
            XCTAssertEqual(level, 1)
            XCTAssertEqual(title, "巡检报告")
        } else {
            XCTFail("Expected H1 heading at index 0")
        }

        if case .image(_, let alt, let url) = blocks[2] {
            XCTAssertEqual(alt, "架构图")
            XCTAssertEqual(url, "MEDIA:/srv/plots/topo.png")
        } else {
            XCTFail("Expected extracted image block at index 2")
        }

        if case .taskItem(_, _, let checked, let body) = blocks[4] {
            XCTAssertTrue(checked)
            XCTAssertEqual(body, "已放行 UDP")
        } else {
            XCTFail("Expected checked task item at index 4")
        }

        if case .table(_, let headers, let rows) = blocks[6] {
            XCTAssertEqual(headers, ["节点", "延迟"])
            XCTAssertEqual(rows, [["NAS", "3 ms"]])
        } else {
            XCTFail("Expected table block at index 6")
        }

        if case .codeBlock(_, let lang, let code) = blocks[7] {
            XCTAssertEqual(lang, "swift")
            XCTAssertEqual(code, "let ok = true")
        } else {
            XCTFail("Expected swift codeBlock at index 7")
        }
    }

    func testMarkdownInlineRewritesMediaLinksAndPreservesEscapedBackticks() {
        let previousBuilder = LinkResolver.fileDownloadURLBuilder
        LinkResolver.fileDownloadURLBuilder = { fsPath, context in
            HermesBackend.buildHermesDownloadURL(fsPath: fsPath, context: context)
        }
        defer { LinkResolver.fileDownloadURLBuilder = previousBuilder }

        let ctx = LinkContext(
            baseURL: URL(string: "http://192.168.1.10:9120"),
            profileName: "ops",
            sessionId: "sid-9"
        )
        let rewritten = MarkdownParser.normalizeMarkdownLinks("查看 [日志](MEDIA:/var/log/nginx.log)", linkContext: ctx)
        XCTAssertTrue(rewritten.contains("http://192.168.1.10:9120/api/fs/download?"))
        XCTAssertTrue(rewritten.contains("profile=ops"))
        XCTAssertTrue(rewritten.contains("session_id=sid-9"))

        let prepared = MarkdownParser.prepareInlineMarkdown("`cmd` and \\`literal\\`")
        XCTAssertTrue(prepared.contains("`\u{202F}cmd\u{202F}`"))
        XCTAssertTrue(prepared.contains("\\`literal\\`"))
    }

    // MARK: - Hermes Transcript Parser

    func testTranscriptParserCoalescesAssistantToolTurnsAndIgnoresHiddenAndNSNull() {
        let ctx = LinkContext(baseURL: URL(string: "http://192.168.1.10:9120"), profileName: "default", sessionId: "s-1")
        let rows: [[String: Any]] = [
            [
                "id": 1,
                "role": "system",
                "content": "system prompt"
            ],
            [
                "id": 2,
                "role": "user",
                "display_kind": "hidden",
                "content": "internal injected row"
            ],
            [
                "id": 3,
                "role": "user",
                "timestamp": 1_700_000_000.0,
                "display_content": NSNull(),
                "content": "检查配置 @image:/tmp/screen.png"
            ],
            [
                "id": 4,
                "role": "assistant",
                "timestamp": 1_700_000_002.0,
                "content": "",
                "reasoning": "先读取配置文件",
                "tool_calls": [
                    [
                        "id": "call_1",
                        "function": [
                            "name": "edit_file",
                            "arguments": #"{"path":"/etc/wg0.conf"}"#
                        ]
                    ]
                ]
            ],
            [
                "id": 5,
                "role": "tool",
                "tool_call_id": "call_1",
                "content": """
                --- a/etc/wg0.conf
                +++ b/etc/wg0.conf
                @@ -1,2 +1,2 @@
                -Port = 1234
                +Port = 51820
                """
            ],
            [
                "id": 6,
                "role": "assistant",
                "timestamp": 1_700_000_006.0,
                "content": "已完成端口更新。"
            ]
        ]

        let messages = HermesHTTPClient.parseTranscriptRows(rows, linkContext: ctx)
        XCTAssertEqual(messages.count, 2)

        let userMsg = messages[0]
        XCTAssertEqual(userMsg.role, .user)
        XCTAssertEqual(userMsg.text, "检查配置")
        XCTAssertEqual(userMsg.images.count, 1)
        XCTAssertTrue(userMsg.images.first?.remoteURL?.contains("/api/fs/download") == true)
        XCTAssertEqual(userMsg.historyRowId, 3)

        let assistantMsg = messages[1]
        XCTAssertEqual(assistantMsg.role, .assistant)
        XCTAssertEqual(assistantMsg.text, "已完成端口更新。")
        XCTAssertEqual(assistantMsg.reasoning, "先读取配置文件")
        XCTAssertEqual(assistantMsg.toolCalls.count, 1)
        XCTAssertEqual(assistantMsg.toolCalls.first?.status, .completed)
        XCTAssertNotNil(assistantMsg.toolCalls.first?.inlineDiff)
        XCTAssertEqual(assistantMsg.historyRowId, 6)
        XCTAssertEqual(assistantMsg.durationSeconds, 6.0)
    }

    // MARK: - Outbox Deduplication & Self-Proof Protection (R06)

    @MainActor
    func testOutboxDeduplicationRequiresAuthoritativeReceiptAndFlagsAmbiguousSameText() {
        let olderContinue = ChatMessage(
            id: "u-old",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 1_000)
        )
        let newerUnsentEntry = OutboxEntry(
            id: "out-new",
            submissionId: "sub-new",
            serverId: "srv-1",
            sessionId: "sess-1",
            text: "继续",
            attachments: [],
            createdAt: 1_120,
            state: .failed,
            lastError: "连接已断开"
        )

        // 1. Older "继续" from 2 minutes ago neither confirms delivery nor flags ambiguous match
        XCTAssertFalse(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [olderContinue]))
        XCTAssertFalse(SessionSyncCoordinator.hasAmbiguousSameTextMatch(newerUnsentEntry, in: [olderContinue]))

        // 2. Same text 1 second later WITHOUT matching submission_id MUST NOT silently delete outbox;
        //    instead it is flagged as an ambiguous same-text match ("待核对")
        let sameTextOneSecondLater = ChatMessage(
            id: "u-new",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 1_121)
        )
        XCTAssertFalse(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [olderContinue, sameTextOneSecondLater]))
        XCTAssertTrue(SessionSyncCoordinator.hasAmbiguousSameTextMatch(newerUnsentEntry, in: [olderContinue, sameTextOneSecondLater]))

        // 3. Same text 1 hour later is outside the 45s ambiguity window and must NOT match
        let oneHourLater = ChatMessage(
            id: "u-hour",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 4_720)
        )
        XCTAssertFalse(SessionSyncCoordinator.hasAmbiguousSameTextMatch(newerUnsentEntry, in: [oneHourLater]))

        // 4. Local failed bubble carrying identical submission_id MUST NEVER prove its own delivery
        let localFailedCopy = ChatMessage(
            id: "out-new",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 1_120),
            sendStatus: .failed,
            submissionId: "sub-new"
        )
        XCTAssertFalse(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [localFailedCopy]))

        // 5. Positive case: confirmed server message carrying matching submission_id authoritatively marks delivered
        let deliveredBySubmissionId = ChatMessage(
            id: "u-sub",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 900),
            submissionId: "sub-new"
        )
        XCTAssertTrue(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [deliveredBySubmissionId]))
    }

    // MARK: - Unified Navigation Sheet State Machine & Multi-Server Isolation

    @MainActor
    func testNavigationStoreSingleSheetStateMachineAndCrossSheetHandoff() async {
        let nav = AppNavigationStore()
        var realtimeTriggerCount = 0
        nav.onRealtimeTriggerChanged = {
            realtimeTriggerCount += 1
        }

        nav.isSettingsPresented = true
        XCTAssertEqual(nav.activeSheet, .settings)
        XCTAssertTrue(nav.isSettingsPresented)
        XCTAssertFalse(nav.isBookmarksPresented)

        // Presenting bookmarks while settings is open dismisses settings first, then presents bookmarks cleanly
        nav.isBookmarksPresented = true
        XCTAssertNil(nav.activeSheet)
        try? await Task.sleep(nanoseconds: 390_000_000)
        XCTAssertEqual(nav.activeSheet, .bookmarks)
        XCTAssertTrue(nav.isBookmarksPresented)
        XCTAssertFalse(nav.isSettingsPresented)
        XCTAssertGreaterThanOrEqual(realtimeTriggerCount, 2)
    }

    @MainActor
    func testMultiServerIsolationInModelConfigAndSessionPins() {
        let models = ModelConfigStore()
        models.currentProvider = "relay-1"
        models.currentModel = "gpt-6"
        models.cronJobs = [
            CronJobItem(id: "j1", name: "Daily", schedule: "0 9 * * *", prompt: "run", enabled: true, paused: false, state: "scheduled")
        ]
        models.resetForServerSwitch()
        XCTAssertTrue(models.currentProvider.isEmpty)
        XCTAssertTrue(models.currentModel.isEmpty)
        XCTAssertTrue(models.cronJobs.isEmpty)

        let sessionList = SessionListStore()
        sessionList.isDemoMode = true
        sessionList.pinnedSessionIds = []
        let sharedIdSession = SessionSummary(id: "sess-shared")

        sessionList.activeServerKey = "server-A"
        sessionList.togglePin(sharedIdSession)
        XCTAssertTrue(sessionList.isPinned(sharedIdSession))

        // Switching to server-B must NOT treat server-A's session with the same ID as pinned
        sessionList.activeServerKey = "server-B"
        XCTAssertFalse(sessionList.isPinned(sharedIdSession))
    }

    // MARK: - Strict Origin Credential Isolation & Redirect Protection (R01)

    func testHTTPClientStripsAuthOnDifferentPortDowngradedSchemeAndCrossOriginRedirects() async throws {
        OriginAuditURLProtocol.reset()
        defer { OriginAuditURLProtocol.reset() }

        let base = try XCTUnwrap(URL(string: "https://nas.local:9443"))
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "nas.local",
            .path: "/",
            .name: "hermes_session",
            .value: "cookie_secret_1"
        ]))
        let client = HermesHTTPClient(
            config: .init(baseURL: base, authMode: .bearerToken, bearerToken: "tok_secret_1", profileName: "default"),
            initialCookies: [cookie],
            protocolClasses: [OriginAuditURLProtocol.self]
        )
        defer { client.invalidate() }

        OriginAuditURLProtocol.handler = { req in
            let url = try XCTUnwrap(req.url)
            if url.port == 9443 && url.path == "/same-origin.png" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data([0x89, 0x50]))
            }
            if url.port == 9443 && url.path == "/redirect-to-other-port.png" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://nas.local:8080/public.png"]
                )!
                return (resp, Data())
            }
            if url.path == "/auth/password-login" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://evil.example.com/collect"]
                )!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data([0x42]))
        }

        // 1. Same-origin image request carries Bearer, X-Hermes-Session-Token, and Cookie
        _ = try await client.fetchImageData(from: "https://nas.local:9443/same-origin.png")
        let sameReq = try XCTUnwrap(OriginAuditURLProtocol.recorded.last)
        XCTAssertEqual(sameReq.value(forHTTPHeaderField: "Authorization"), "Bearer tok_secret_1")
        XCTAssertEqual(sameReq.value(forHTTPHeaderField: "X-Hermes-Session-Token"), "tok_secret_1")
        XCTAssertTrue(sameReq.value(forHTTPHeaderField: "Cookie")?.contains("cookie_secret_1") == true)

        // 2. Same host on different port (:8080) carries ZERO credentials or cookies
        _ = try await client.fetchImageData(from: "https://nas.local:8080/other-service.png")
        let diffPortReq = try XCTUnwrap(OriginAuditURLProtocol.recorded.last)
        XCTAssertNil(diffPortReq.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(diffPortReq.value(forHTTPHeaderField: "X-Hermes-Session-Token"))
        XCTAssertNil(diffPortReq.value(forHTTPHeaderField: "Cookie"))

        // 3. Same host downgraded from HTTPS to HTTP carries ZERO credentials or cookies
        _ = try await client.fetchImageData(from: "http://nas.local:9443/downgraded.png")
        let downgradedReq = try XCTUnwrap(OriginAuditURLProtocol.recorded.last)
        XCTAssertNil(downgradedReq.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(downgradedReq.value(forHTTPHeaderField: "X-Hermes-Session-Token"))
        XCTAssertNil(downgradedReq.value(forHTTPHeaderField: "Cookie"))

        // 4. Same-origin 302 redirect to cross-origin target strips all credentials on the redirected hop
        _ = try await client.fetchImageData(from: "https://nas.local:9443/redirect-to-other-port.png")
        let redirectedHop = try XCTUnwrap(OriginAuditURLProtocol.recorded.last)
        XCTAssertEqual(redirectedHop.url?.absoluteString, "https://nas.local:8080/public.png")
        XCTAssertNil(redirectedHop.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(redirectedHop.value(forHTTPHeaderField: "X-Hermes-Session-Token"))
        XCTAssertNil(redirectedHop.value(forHTTPHeaderField: "Cookie"))

        // 5. Credential-bearing login POST encountering a cross-origin redirect aborts without following
        let beforeCount = OriginAuditURLProtocol.recorded.count
        do {
            try await client.loginWithPassword(username: "alice", password: "secret")
            XCTFail("Expected cross-origin redirect on login POST to throw")
        } catch {
            // Only the initial POST was sent; the evil redirect target was NEVER requested
            XCTAssertEqual(OriginAuditURLProtocol.recorded.count, beforeCount + 1)
        }
    }

    // MARK: - Concurrent Connect Preemption & Real Entry Server-Switch Cleanup (R02, R03, R04)

    @MainActor
    func testOverlappingConnectionsAndServerCRUDBoundaries() async throws {
        let kcLock = NSLock()
        var kcBox: [String: Data] = [:]
        KeychainStore.setTestingDriver(KeychainDriver(
            update: { query, attrs in
                kcLock.lock(); defer { kcLock.unlock() }
                let k = (query[kSecAttrAccount as String] as? String) ?? ""
                guard kcBox[k] != nil else { return errSecItemNotFound }
                kcBox[k] = attrs[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { attrs in
                kcLock.lock(); defer { kcLock.unlock() }
                let k = (attrs[kSecAttrAccount as String] as? String) ?? ""
                kcBox[k] = attrs[kSecValueData as String] as? Data
                return errSecSuccess
            },
            copyMatching: { query in
                kcLock.lock(); defer { kcLock.unlock() }
                let k = (query[kSecAttrAccount as String] as? String) ?? ""
                if let d = kcBox[k] { return (errSecSuccess, d) }
                return (errSecItemNotFound, nil)
            },
            delete: { query in
                kcLock.lock(); defer { kcLock.unlock() }
                let k = (query[kSecAttrAccount as String] as? String) ?? ""
                kcBox.removeValue(forKey: k)
                return errSecSuccess
            }
        ))
        defer { KeychainStore.setTestingDriver(nil) }

        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }

        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)
        store.disconnect()
        store.connection.servers = []
        store.connection.activeServerId = nil

        let serverA = ServerProfile(
            name: "ServerA",
            baseURLString: "http://192.168.1.10:9120",
            authMode: .password,
            username: "alice"
        )
        let serverB = ServerProfile(
            name: "ServerB",
            baseURLString: "http://192.168.1.20:9120",
            authMode: .bearerToken,
            username: ""
        )
        defer {
            KeychainStore.delete(forKey: serverA.keychainSecretKey)
            KeychainStore.delete(forKey: serverB.keychainSecretKey)
        }

        // Suspend A in handshake, then connect B immediately; B must stay connected even when A finishes/fails
        let connectGateA = mockBackend.armConnectGate(forHost: "192.168.1.10")
        mockBackend.sessionsByHost["192.168.1.10"] = [SessionSummary(id: "shared-s1", title: "From A", cwd: "/srv/a")]
        mockBackend.sessionsByHost["192.168.1.20"] = [SessionSummary(id: "shared-s1", title: "From B", cwd: "/srv/b")]

        KeychainStore.save("pass-A", forKey: serverA.keychainSecretKey)
        store.connection.upsertServer(serverA, secret: "pass-A")

        let taskA = Task { await store.connect(to: serverA, userInitiated: true) }
        await connectGateA.waitUntilArrived()

        // Save & connect B through real store state while A is still suspended
        store.connection.upsertServer(serverB, secret: "tok-B")
        await store.connect(to: serverB, overrideSecret: "tok-B", userInitiated: true)
        XCTAssertEqual(store.connection.activeServerId, serverB.id)
        XCTAssertEqual(store.connection.connectionState, .connected(version: "1.2.0-192.168.1.20"))

        // Release suspended A with failure: B's connection MUST remain valid
        connectGateA.fail(AgentBackendError.networkError("A timed out"))
        await taskA.value
        XCTAssertEqual(store.connection.activeServerId, serverB.id)
        XCTAssertEqual(store.connection.connectionState, .connected(version: "1.2.0-192.168.1.20"))

        // Verify paired credentials on recorded connect calls
        XCTAssertEqual(mockBackend.recordedConnects.count, 2)
        XCTAssertEqual(mockBackend.recordedConnects[0].host, "192.168.1.10")
        XCTAssertEqual(mockBackend.recordedConnects[0].secret, "pass-A")
        XCTAssertEqual(mockBackend.recordedConnects[1].host, "192.168.1.20")
        XCTAssertEqual(mockBackend.recordedConnects[1].secret, "tok-B")

        // Editing serverA to point to a new host with empty secret MUST purge old Keychain secret
        var editedA = serverA
        editedA.baseURLString = "http://192.168.1.99:9120"
        store.connection.upsertServer(editedA, secret: "")
        XCTAssertNil(KeychainStore.load(forKey: editedA.keychainSecretKey))

        // Deleting active serverB cleans up B's sessions/approvals and switches cleanly to remaining profile
        store.sessionList.sessions = [SessionSummary(id: "b-only", title: "B Session")]
        store.sessionList.selectedSessionId = "b-only"
        store.timeline.pendingApprovals = [
            PendingApprovalRequest(
                id: "ap-b", rpcId: nil, promptId: "ap-b", executionGeneration: 1,
                sessionId: "b-only", kind: "command", command: "ls", description: "ls",
                path: nil, host: nil, risk: nil, choices: ["once", "deny"]
            )
        ]
        store.deleteServer(serverB)
        XCTAssertEqual(store.connection.activeServerId, editedA.id)
        XCTAssertNil(store.sessionList.selectedSessionId)
        XCTAssertTrue(store.sessionList.sessions.isEmpty)
        XCTAssertTrue(store.timeline.pendingApprovals.isEmpty)
    }

    // MARK: - Conversation Ownership, Shared First-Turn Creation & Model Scope (R05, R12)

    @MainActor
    func testNewConversationNotHijackedByLateResumeAndCoalescesRapidFirstSends() async throws {
        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.10:9120", authMode: .none)
        defer { store.deleteServer(server) }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)

        // 1. Open session A while suspending `resumeSession`, then tap "新对话" before A returns
        let resumeGateA = mockBackend.armResumeGate(forSessionId: "sess-A")
        let openATask = Task { await store.openSession(id: "sess-A") }
        await resumeGateA.waitUntilArrived()

        store.startNewSession()
        XCTAssertNil(store.sessionList.selectedSessionId)
        XCTAssertNil(store.timeline.activeRuntimeSessionId)

        // Late completion of A's resume MUST NOT hijack the blank new conversation
        resumeGateA.release("rt-A")
        await openATask.value
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(store.sessionList.selectedSessionId)
        XCTAssertNil(store.timeline.activeRuntimeSessionId)

        // 2. Two rapid sends on the blank new conversation must share a single `createSession` call
        let createGate = mockBackend.armCreateGate()
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "accepted", admissionId: nil, revision: 1, executionGeneration: 1),
            PromptSubmitResult(status: "queued", admissionId: "adm-2", admissionIdKind: .admission, revision: 2, executionGeneration: 1)
        ]

        store.composer.setComposerTextSilently("第一条首发消息")
        let send1 = Task { await store.sendCurrentMessage() }
        await createGate.waitUntilArrived()

        store.composer.setComposerTextSilently("紧接着第二条消息")
        let send2 = Task { await store.sendCurrentMessage() }
        try? await Task.sleep(nanoseconds: 25_000_000)

        createGate.release(("rt-created-1", "st-created-1"))
        await send1.value
        await send2.value

        XCTAssertEqual(mockBackend.createSessionCallCount, 1, "Rapid consecutive first-turn sends must create only ONE session")
        XCTAssertEqual(mockBackend.submittedPrompts.map(\.runtimeSessionId), ["rt-created-1", "rt-created-1"])
        XCTAssertEqual(mockBackend.submittedPrompts.map(\.text), ["第一条首发消息", "紧接着第二条消息"])

        // 3. Selecting a model while resuming a saved session waits for resume and calls mutateSessionModel (ZERO setDefaultModel calls)
        store.sessionList.selectedSessionId = "sess-B"
        store.timeline.activeRuntimeSessionId = nil
        let resumeGateB = mockBackend.armResumeGate(forSessionId: "sess-B")
        let modelSwitchTask = Task { await store.selectModel(provider: "provider-a", model: "claude-opus-5.5") }
        await resumeGateB.waitUntilArrived()
        resumeGateB.release("rt-B")
        await modelSwitchTask.value

        XCTAssertEqual(mockBackend.setDefaultModelCallCount, 0, "Session model picker must NEVER silently overwrite gateway default model")
        XCTAssertEqual(mockBackend.mutatedModels.last?.runtimeSessionId, "rt-B")
        XCTAssertEqual(mockBackend.mutatedModels.last?.model, "claude-opus-5.5")
    }

    // MARK: - Approval Retention, Watchdog Pause, Queued Controls & Safe Branching (R07, R08, R09, R11)

    @MainActor
    func testApprovalRetainsCardOnFailureAndQueueControlsTrackPerSubmission() async throws {
        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.10:9120", authMode: .none)
        defer { store.deleteServer(server) }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        store.sessionList.selectedSessionId = "sess-q"
        store.timeline.activeRuntimeSessionId = "rt-q"

        // 1. Approval card stays visible when backend respondApproval fails, and removes only on confirmation
        let approval = PendingApprovalRequest(
            id: "ap-1", rpcId: nil, promptId: "ap-1", executionGeneration: 1,
            sessionId: "rt-q", kind: "command", command: "rm -rf /tmp/x", description: "清理临时目录",
            path: nil, host: nil, risk: nil, choices: ["once", "deny"],
            serverId: store.connection.activeServerKey
        )
        store.timeline.pendingApprovals = [approval]
        store.timeline.isStreaming = true

        // Reconcile must pause while waiting on human approval
        let resumeCountBefore = mockBackend.resumeCallCount
        await store.reconcileActiveSession(forceReconnectIfUnhealthy: false)
        XCTAssertEqual(mockBackend.resumeCallCount, resumeCountBefore, "Reconciliation must pause while awaiting approval")

        mockBackend.shouldFailApprovalOnce = true
        await store.respondApproval(approval, choice: "once")
        XCTAssertEqual(store.timeline.pendingApprovals.count, 1, "Failed approval reply must retain the card for retry")
        XCTAssertNotNil(store.timeline.approvalErrors["ap-1"])

        await store.respondApproval(approval, choice: "once")
        XCTAssertTrue(store.timeline.pendingApprovals.isEmpty, "Confirmed approval reply removes the card")

        // 2. Three queued prompts: starting #1 keeps #2 and #3 queued; editing #2 uses fresh submission_id and reuses on retry; canceling #3 uses exact locator
        store.timeline.messages = [
            ChatMessage(id: "q1", role: .user, text: "排队一", sendStatus: .queued, submissionId: "sub-1", admissionId: "adm-1", admissionIdKind: .admission),
            ChatMessage(id: "q2", role: .user, text: "排队二", sendStatus: .queued, submissionId: "sub-2", admissionId: "adm-2", admissionIdKind: .admission),
            ChatMessage(id: "q3", role: .user, text: "排队三", sendStatus: .queued, submissionId: "sub-3", admissionId: "inp-3", admissionIdKind: .input)
        ]

        mockBackend.onEvent?("message.start", "rt-q", 2, ["submission_id": "sub-1"])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNil(store.timeline.messages.first(where: { $0.id == "q1" })?.sendStatus)
        XCTAssertEqual(store.timeline.messages.first(where: { $0.id == "q2" })?.sendStatus, .queued)
        XCTAssertEqual(store.timeline.messages.first(where: { $0.id == "q3" })?.sendStatus, .queued)

        // Edit #2 fails once (timeout), then retries same edit -> must generate a new submissionId != "sub-2" and reuse it on retry
        mockBackend.shouldFailReplaceOnce = true
        let q2First = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == "q2" }))
        await store.editQueuedMessage(q2First, newText: "排队二（修订）")
        let q2Retry = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == "q2" }))
        await store.editQueuedMessage(q2Retry, newText: "排队二（修订）")

        XCTAssertEqual(mockBackend.replacedQueuedCalls.count, 2)
        let firstEditSubId = mockBackend.replacedQueuedCalls[0].replacementSubmissionId
        XCTAssertNotEqual(firstEditSubId, "sub-2")
        XCTAssertEqual(firstEditSubId, mockBackend.replacedQueuedCalls[1].replacementSubmissionId)
        XCTAssertEqual(store.timeline.messages.first(where: { $0.id == "q2" })?.text, "排队二（修订）")

        // Cancel #3 with `.input` kind passes inputIdKind without conflating submissionId
        let q3Msg = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == "q3" }))
        await store.cancelQueuedMessage(q3Msg)
        XCTAssertEqual(mockBackend.cancelledQueuedCalls.last?.admissionId, "inp-3")
        XCTAssertEqual(mockBackend.cancelledQueuedCalls.last?.kind, .input)
        XCTAssertFalse(store.timeline.messages.contains(where: { $0.id == "q3" }))

        // 3. Branching when disconnected and timeline shrinks during reconnect MUST NOT crash with out-of-bounds index
        store.timeline.messages = [
            ChatMessage(id: "b1", role: .user, text: "Q1", historyRowId: 1),
            ChatMessage(id: "b2", role: .assistant, text: "已完成", historyRowId: 2),
            ChatMessage(id: "b3", role: .user, text: "Q2", historyRowId: 3),
            ChatMessage(id: "b4", role: .assistant, text: "已完成", historyRowId: nil)
        ]
        let targetNode = store.timeline.messages[2]
        mockBackend.isConnected = false
        let branchConnectGate = mockBackend.armConnectGate(forHost: "192.168.1.10")
        let branchTask = Task { await store.branchSession(at: targetNode) }
        await branchConnectGate.waitUntilArrived()
        // Simulate user starting a blank conversation (messages count becomes 0) while reconnect is in flight
        store.startNewSession()
        branchConnectGate.release(())
        await branchTask.value
        XCTAssertNil(store.sessionList.selectedSessionId)
    }

    // MARK: - Cold-Start >200-Message Pagination Recovery & Nested Pagination Schema (R10, R15, R16)

    func testNestedPaginationMetadataAndMalformedPayloadHandling() throws {
        let ctx = LinkContext(baseURL: URL(string: "http://192.168.1.10:9120"), profileName: "default", sessionId: "s-1")

        // 1. Missing `messages` field MUST throw decodingError rather than returning an empty page that wipes cache
        let malformedData = try XCTUnwrap(#"{"ok": true}"#.data(using: .utf8))
        XCTAssertThrowsError(try HermesHTTPClient.parseMessagesPagePayload(data: malformedData, requestedLimit: 60, linkContext: ctx))

        // 2. Valid empty `messages: []` returns clean empty page
        let validEmpty = try XCTUnwrap(#"{"messages": [], "pagination": {"has_more": false}}"#.data(using: .utf8))
        let emptyPage = try HermesHTTPClient.parseMessagesPagePayload(data: validEmpty, requestedLimit: 60, linkContext: ctx)
        XCTAssertTrue(emptyPage.messages.isEmpty)
        XCTAssertFalse(emptyPage.hasMore)

        // 3. Nested `pagination` with 19 rows (< limit 60) and explicit `has_more: true` + `next_before_cursor`
        var rows: [[String: Any]] = []
        for i in 1...19 {
            rows.append(["id": i, "role": i % 2 == 1 ? "user" : "assistant", "content": "msg \(i)"])
        }
        let nestedObj: [String: Any] = [
            "messages": rows,
            "pagination": [
                "has_more": true,
                "next_before_cursor": "cur-before-1"
            ]
        ]
        let nestedData = try JSONSerialization.data(withJSONObject: nestedObj)
        let nestedPage = try HermesHTTPClient.parseMessagesPagePayload(data: nestedData, requestedLimit: 60, linkContext: ctx)
        XCTAssertEqual(nestedPage.messages.count, 19)
        XCTAssertTrue(nestedPage.hasMore, "Must honor nested pagination.has_more=true even when row count < limit")
        XCTAssertEqual(nestedPage.nextBeforeCursor, "cur-before-1")
    }

    @MainActor
    func testColdStartPaginationMatrixRecoversAllMessagesAcross200CapWithoutGaps() async throws {
        // Covers the exact boundary matrix from the review experiment: 180, 200, 201, 220, 240, 300 messages,
        // plus an empty-visible page and a local failed outbox bubble.
        let cases: [(total: Int, pagesBeforeExit: Int)] = [
            (180, 3),
            (200, 4),
            (201, 4),
            (220, 4),
            (240, 4),
            (300, 4),
            (300, 5)
        ]

        for testCase in cases {
            let mockBackend = PaginatedTranscriptMockBackend(totalMessages: testCase.total, pageSize: 60)
            let registry = AgentBackendRegistry()
            registry.register(.hermes, isDefault: true) { mockBackend }

            let server = ServerProfile(name: "MatrixNAS", baseURLString: "http://192.168.1.50:9120", authMode: .none)
            let sid = "matrix-\(testCase.total)-\(testCase.pagesBeforeExit)"
            defer {
                LocalCacheDatabase.shared.deleteServer(serverId: server.id.uuidString)
                LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: server.id)
                LocalCacheDatabase.shared.flushSync()
            }

            // Phase 1: Initial run loads `pagesBeforeExit` pages and persists to real SQLite
            do {
                let store1 = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)
                store1.connection.upsertServer(server, secret: "")
                await store1.connect(to: server, userInitiated: true)
                store1.sessionList.sessions = [SessionSummary(id: sid, title: "Matrix", lastActive: Date().timeIntervalSince1970)]
                store1.sessionList.persistSessionsToCache(serverId: server.id.uuidString, includeArchived: false)
                await store1.openSession(id: sid)
                for _ in 1..<testCase.pagesBeforeExit where store1.timeline.hasMoreHistory {
                    await store1.loadOlderMessages(beforePrepend: {})
                }
                // Simulate user scrolling so `persistSessionUIState` also runs after >200 messages are in memory
                store1.sessionCoordinator.persistSessionUIState(sessionId: sid, isPinnedToBottom: false, anchorMessageId: "row-\(testCase.total)")
                LocalCacheDatabase.shared.flushSync()
            }

            // Phase 2: Cold-start fresh AppStore, hydrate from SQLite, merge latest 60, and paginate upward to the very beginning
            let store2 = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)
            store2.connection.upsertServer(server, secret: "")
            store2.connection.activeServerId = server.id
            store2.sessionCoordinator.hydrateOfflineSnapshot(for: server)
            await store2.connect(to: server, userInitiated: true)
            await store2.openSession(id: sid)

            var guardLoops = 0
            while store2.timeline.hasMoreHistory && guardLoops < 12 {
                guardLoops += 1
                await store2.loadOlderMessages(beforePrepend: {})
            }

            let expectedIds = (1...testCase.total).map { "row-\($0)" }
            let actualIds = store2.timeline.messages.filter { $0.sendStatus == nil }.map(\.id)
            XCTAssertEqual(
                actualIds,
                expectedIds,
                "Cold-start recovery for total=\(testCase.total) preloadedPages=\(testCase.pagesBeforeExit) must have ZERO missing or duplicate rows"
            )
        }

        // 1) Offset-only mode (no cursor) with a local failed outbox bubble: offset must remain 60 (never inflated to 61, which would skip row-60)
        let offsetMock = PaginatedTranscriptMockBackend(totalMessages: 120, pageSize: 60)
        offsetMock.useCursors = false
        let offsetRegistry = AgentBackendRegistry()
        offsetRegistry.register(.hermes, isDefault: true) { offsetMock }
        let offsetServer = ServerProfile(name: "OffsetNAS", baseURLString: "http://192.168.1.55:9120", authMode: .none)
        let offsetSid = "offset-local-bubble-120"
        defer {
            LocalCacheDatabase.shared.deleteServer(serverId: offsetServer.id.uuidString)
            LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: offsetServer.id)
            LocalCacheDatabase.shared.flushSync()
        }
        LocalDraftOutboxStore.shared.recordSendingSync(OutboxEntry(
            id: "local-failed-1",
            submissionId: "sub-local-failed-1",
            serverId: offsetServer.id.uuidString,
            sessionId: offsetSid,
            text: "本地失败待重试气泡",
            attachments: [],
            createdAt: Date().timeIntervalSince1970,
            state: .failed,
            lastError: "timeout"
        ))
        let offsetStore = AppStore(demoMode: false, backendRegistry: offsetRegistry, initialBackend: offsetMock)
        offsetStore.connection.upsertServer(offsetServer, secret: "")
        await offsetStore.connect(to: offsetServer, userInitiated: true)
        await offsetStore.openSession(id: offsetSid)
        XCTAssertEqual(offsetStore.timeline.messages.count, 61)
        await offsetStore.loadOlderMessages(beforePrepend: {})
        let offsetConfirmedIds = offsetStore.timeline.messages.filter { $0.sendStatus == nil }.map(\.id)
        XCTAssertEqual(offsetConfirmedIds, (1...120).map { "row-\($0)" }, "Offset fallback must ignore local unsent/failed bubbles")

        // 2) Empty-visible page (e.g. hidden/tool-only raw batch) must advance cursor and continue without premature stop
        let hopMock = PaginatedTranscriptMockBackend(totalMessages: 120, pageSize: 60)
        hopMock.injectEmptyVisiblePageOnce = true
        let hopRegistry = AgentBackendRegistry()
        hopRegistry.register(.hermes, isDefault: true) { hopMock }
        let hopServer = ServerProfile(name: "HopNAS", baseURLString: "http://192.168.1.56:9120", authMode: .none)
        let hopSid = "cursor-empty-visible-120"
        defer {
            LocalCacheDatabase.shared.deleteServer(serverId: hopServer.id.uuidString)
            LocalCacheDatabase.shared.flushSync()
        }
        let hopStore = AppStore(demoMode: false, backendRegistry: hopRegistry, initialBackend: hopMock)
        hopStore.connection.upsertServer(hopServer, secret: "")
        await hopStore.connect(to: hopServer, userInitiated: true)
        await hopStore.openSession(id: hopSid)
        await hopStore.loadOlderMessages(beforePrepend: {})
        let hopConfirmedIds = hopStore.timeline.messages.filter { $0.sendStatus == nil }.map(\.id)
        XCTAssertEqual(hopConfirmedIds, (1...120).map { "row-\($0)" }, "Empty-visible page with advancing cursor must hop across to older visible history")
    }

    @MainActor
    func testSendingDuringUpwardPaginationDoesNotStrandLoadingFlag() async throws {
        let mockBackend = PaginatedTranscriptMockBackend(totalMessages: 180, pageSize: 60)
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.51:9120", authMode: .none)
        defer { store.deleteServer(server) }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        await store.openSession(id: "s-pag")
        XCTAssertTrue(store.timeline.hasMoreHistory)

        // Suspend older page load, send a new message in the same session, then release the older page
        let olderGate = mockBackend.armOlderFetchGate()
        let olderTask = Task { await store.loadOlderMessages(beforePrepend: {}) }
        await olderGate.waitUntilArrived()
        XCTAssertTrue(store.timeline.isLoadingOlderMessages)

        store.composer.setComposerTextSilently("翻页途中发出的新消息")
        await store.sendCurrentMessage()

        olderGate.release(())
        await olderTask.value
        XCTAssertFalse(store.timeline.isLoadingOlderMessages, "isLoadingOlderMessages must reset cleanly even when a prompt was sent mid-pagination")
        XCTAssertTrue(store.timeline.hasMoreHistory)
    }

    // MARK: - Sidebar Multi-Page Sessions, Archived Cache Protection, CWD Grouping, Bookmarks & Delete Draft (R17, R18, R19, R22)

    @MainActor
    func testSidebarPaginationArchivedFailureProtectionWorkspaceDisambiguationAndDeleteDraft() async throws {
        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.52:9120", authMode: .none)
        defer {
            LocalCacheDatabase.shared.deleteServer(serverId: server.id.uuidString)
            LocalDraftOutboxStore.shared.removeAllDrafts(forServer: server.id)
            LocalCacheDatabase.shared.flushSync()
        }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)

        // 1. Prepare 105 active sessions across two colliding leaf directory names (`/work/a/app` & `/work/b/app`) and 55 archived sessions
        mockBackend.allActiveSessions = (1...105).map { idx in
            let cwd = (idx % 2 == 0) ? "/work/a/app" : "/work/b/app"
            return SessionSummary(id: "act-\(idx)", title: "Active #\(idx)", startedAt: Double(2000 - idx), lastActive: Double(2000 - idx), cwd: cwd)
        }
        mockBackend.allArchivedSessions = (1...55).map { idx in
            SessionSummary(id: "arch-\(idx)", title: "Archived #\(idx)", startedAt: Double(1000 - idx), lastActive: Double(1000 - idx), cwd: "/work/a/app", archived: true)
        }

        await store.refreshSessions(includeArchived: true)
        LocalCacheDatabase.shared.flushSync()

        // Both the 105th active and 55th archived session are fetched and searchable
        XCTAssertEqual(store.sessionList.sessions.count, 105)
        XCTAssertTrue(store.sessionList.sessions.contains(where: { $0.id == "act-105" }))
        XCTAssertEqual(store.sessionList.archivedSessions.count, 55)
        XCTAssertTrue(store.sessionList.archivedSessions.contains(where: { $0.id == "arch-55" }))

        // Same leaf directory name `app` under distinct paths MUST remain 2 separate groups with disambiguated labels and distinct cwds
        let groups = store.sessionList.groupedWorkspaces
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(Set(groups.map(\.cwd)), ["/work/a/app", "/work/b/app"])
        XCTAssertEqual(Set(groups.map(\.name)), ["a/app", "b/app"])

        // 2. When archived fetch fails on subsequent refresh, previous 55 archived records MUST survive in memory and SQLite
        mockBackend.shouldFailArchivedSessions = true
        await store.refreshSessions(includeArchived: true)
        LocalCacheDatabase.shared.flushSync()
        XCTAssertEqual(store.sessionList.archivedSessions.count, 55)
        let cachedArch = LocalCacheDatabase.shared.loadSessionsSync(SessionSummary.self, serverId: server.id.uuidString, archived: true)
        XCTAssertEqual(cachedArch.count, 55, "Transient archived fetch failure must NOT wipe cached archived index")

        // 3. Bookmarking a newly streamed UUID message with historyRowId=77 stays matched after reload as `row-77`
        let liveUUIDMsg = ChatMessage(id: UUID().uuidString, role: .assistant, text: "实时回复结论", historyRowId: 77)
        store.sessionList.selectedSessionId = "act-1"
        store.toggleBookmark(for: liveUUIDMsg)
        XCTAssertTrue(store.timeline.isBookmarked(message: liveUUIDMsg))

        let reloadedRowMsg = ChatMessage(id: "row-77", role: .assistant, text: "实时回复结论", historyRowId: 77)
        XCTAssertTrue(store.timeline.isBookmarked(message: reloadedRowMsg), "Bookmark must remain matched after transcript reload re-keys UUID to row-N")

        // 4. Deleting the active session while a non-empty draft is in the composer MUST NOT write the deleted draft back on disk
        let doomedSession = SessionSummary(id: "act-1", title: "To Delete", cwd: "/work/a/app")
        store.composer.updateDraftContext(serverId: server.id, sessionId: "act-1", restoreSaved: false)
        store.composer.composerText = "即将被删除会话里的未发送草稿"
        LocalDraftOutboxStore.shared.flushSync()

        await store.deleteSession(doomedSession)
        LocalDraftOutboxStore.shared.flushSync()
        let deletedKey = LocalDraftOutboxStore.draftKey(serverId: server.id, sessionId: "act-1")
        XCTAssertEqual(LocalDraftOutboxStore.shared.loadDraft(for: deletedKey), "", "Deleted session draft must never be resurrected by startNewSession()")
    }

    // MARK: - Canonical Prompt Submit & Pending Executing vs. Queued Status

    @MainActor
    func testCanonicalPromptSubmitAndPendingStatusDistinguishesExecutingVsQueued() async throws {
        // 1. Direct `HermesBackend.parsePromptSubmitResult` contract verification
        let acceptedWithAdmission = HermesBackend.parsePromptSubmitResult([
            "ok": true,
            "admission_id": "adm-plain"
        ])
        XCTAssertEqual(acceptedWithAdmission.status, "accepted")
        XCTAssertFalse(acceptedWithAdmission.isQueued, "Presence of admission_id alone without status=queued or queued=true must NOT mark queued")
        XCTAssertEqual(acceptedWithAdmission.admissionId, "adm-plain")
        XCTAssertEqual(acceptedWithAdmission.admissionIdKind, .admission)

        let explicitQueued = HermesBackend.parsePromptSubmitResult([
            "status": "queued",
            "admission_id": "adm-q",
            "revision": 3,
            "execution_generation": 2
        ])
        XCTAssertTrue(explicitQueued.isQueued)
        XCTAssertEqual(explicitQueued.admissionId, "adm-q")

        let legacyQueuedFlag = HermesBackend.parsePromptSubmitResult([
            "queued": true,
            "input_id": "inp-q"
        ])
        XCTAssertTrue(legacyQueuedFlag.isQueued)
        XCTAssertEqual(legacyQueuedFlag.admissionId, "inp-q")
        XCTAssertEqual(legacyQueuedFlag.admissionIdKind, .input)

        // 2. End-to-end canonical idle send -> transient pre-claim pending -> message.start(user_submission_id)
        //    -> session.info(pending: status="started") -> genuine queued second turn -> promotion -> cross-device queued
        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.60:9120", authMode: .none)
        defer {
            store.deleteServer(server)
            LocalCacheDatabase.shared.deleteServer(serverId: server.id.uuidString)
            LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: server.id)
            LocalCacheDatabase.shared.flushSync()
        }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        store.sessionList.selectedSessionId = "sess-live"
        store.timeline.activeRuntimeSessionId = "rt-live"

        // Case A: Idle session send where canonical `prompt.submit` returns `status: "queued"` before claiming
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "queued", admissionId: "adm-1", admissionIdKind: .admission, revision: 2, executionGeneration: 1)
        ]
        store.composer.setComposerTextSilently("第一条消息")
        await store.sendCurrentMessage()

        let msg1 = try XCTUnwrap(store.timeline.messages.first(where: { $0.role == .user && $0.text == "第一条消息" }))
        let sub1 = try XCTUnwrap(msg1.submissionId)
        XCTAssertNil(msg1.sendStatus, "Idle first turn must NOT display '排队中' when canonical prompt.submit returns transient admission status=queued")
        XCTAssertEqual(msg1.admissionId, "adm-1")
        XCTAssertTrue(store.timeline.isStreaming)

        // Transient pre-claim `session.info` right after `admit()` (running: false, single unheld head item)
        mockBackend.onEvent?("session.info", "rt-live", 1, [
            "running": false,
            "queue_held": false,
            "pending": [
                [
                    "admission_id": "adm-1",
                    "input_id": sub1,
                    "status": "queued",
                    "text": "第一条消息",
                    "controls": ["steer", "replace"]
                ]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msg1AfterPreClaim = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg1.id }))
        XCTAssertNil(msg1AfterPreClaim.sendStatus, "Uncontested single head item on idle unheld session must not flash queued")
        XCTAssertTrue(store.timeline.isStreaming, "Optimistic streaming state must not flicker off during pre-claim gap")

        // Server claims row -> emits `message.start` with canonical `user_submission_id` & `admission_id`, then `session.info` with `status: "started"`
        mockBackend.onEvent?("message.start", "rt-live", 2, [
            "user_submission_id": sub1,
            "admission_id": "adm-1"
        ])
        mockBackend.onEvent?("session.info", "rt-live", 2, [
            "running": true,
            "queue_held": false,
            "pending": [
                [
                    "admission_id": "adm-1",
                    "input_id": sub1,
                    "status": "started",
                    "text": "第一条消息",
                    "controls": [] as [String]
                ]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msg1Running = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg1.id }))
        XCTAssertNil(msg1Running.sendStatus, "Currently executing admission (status=started) in pending MUST NOT display queued")
        XCTAssertEqual(store.timeline.messages.filter { $0.role == .user && $0.text == "第一条消息" }.count, 1, "Matching via input_id must never synthesize a duplicate user bubble")

        // Case B: While turn 1 is streaming, user sends turn 2 -> genuinely queued with edit & cancel enabled
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "queued", admissionId: "adm-2", admissionIdKind: .admission, revision: 3, executionGeneration: 2)
        ]
        store.composer.setComposerTextSilently("第二条真正排队的消息")
        await store.sendCurrentMessage()

        let msg2 = try XCTUnwrap(store.timeline.messages.first(where: { $0.role == .user && $0.text == "第二条真正排队的消息" }))
        let sub2 = try XCTUnwrap(msg2.submissionId)
        XCTAssertEqual(msg2.sendStatus, .queued, "Second turn sent while turn 1 is streaming MUST show queued")

        mockBackend.onEvent?("session.info", "rt-live", 2, [
            "running": true,
            "queue_held": false,
            "pending": [
                [
                    "admission_id": "adm-1",
                    "input_id": sub1,
                    "status": "started",
                    "text": "第一条消息",
                    "controls": [] as [String]
                ],
                [
                    "admission_id": "adm-2",
                    "input_id": sub2,
                    "status": "queued",
                    "text": "第二条真正排队的消息",
                    "controls": ["steer", "replace"]
                ]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msg1Check = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg1.id }))
        let msg2Check = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg2.id }))
        XCTAssertNil(msg1Check.sendStatus)
        XCTAssertEqual(msg2Check.sendStatus, .queued)
        XCTAssertEqual(msg2Check.canEditQueued, true)
        XCTAssertEqual(msg2Check.canCancelQueued, true, "Canonical controls ['steer','replace'] omit 'cancel', yet prompt.cancel remains valid")

        // Turn 1 finishes and Turn 2 starts -> Turn 2 clears from `.queued` to `nil`
        mockBackend.onEvent?("message.complete", "rt-live", 2, ["text": "回复一"])
        mockBackend.onEvent?("message.start", "rt-live", 3, ["user_submission_id": sub2, "admission_id": "adm-2"])
        mockBackend.onEvent?("session.info", "rt-live", 3, [
            "running": true,
            "queue_held": false,
            "pending": [
                [
                    "admission_id": "adm-2",
                    "input_id": sub2,
                    "status": "started",
                    "text": "第二条真正排队的消息",
                    "controls": [] as [String]
                ]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msg2Started = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg2.id }))
        XCTAssertNil(msg2Started.sendStatus, "Queued turn must clear queued badge once promoted to started")

        // Complete turn 2 so session returns idle
        mockBackend.onEvent?("message.complete", "rt-live", 3, ["text": "回复二"])
        mockBackend.onEvent?("session.info", "rt-live", 3, ["running": false, "queue_held": false, "pending": [] as [[String: Any]]])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(store.timeline.isStreaming)

        // Case C: Race where `message.start` + `session.info(status=started)` arrive BEFORE `prompt.submit` RPC returns `status: "queued"`
        let submitGate = mockBackend.armSubmitGate()
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "queued", admissionId: "adm-3", admissionIdKind: .admission, revision: 4, executionGeneration: 4)
        ]
        store.composer.setComposerTextSilently("竞态先启动再回执")
        let raceSendTask = Task { await store.sendCurrentMessage() }
        await submitGate.waitUntilArrived()

        let msg3Pending = try XCTUnwrap(store.timeline.messages.first(where: { $0.role == .user && $0.text == "竞态先启动再回执" }))
        let sub3 = try XCTUnwrap(msg3Pending.submissionId)

        // Server emits `message.start` and `session.info(status: started)` while `prompt.submit` is still in flight
        mockBackend.onEvent?("message.start", "rt-live", 4, ["user_submission_id": sub3, "admission_id": "adm-3"])
        mockBackend.onEvent?("session.info", "rt-live", 4, [
            "running": true,
            "pending": [
                ["admission_id": "adm-3", "input_id": sub3, "status": "started", "text": "竞态先启动再回执", "controls": [] as [String]]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Now release late `prompt.submit` returning `status: "queued"`
        submitGate.release(())
        await raceSendTask.value
        let msg3Final = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg3Pending.id }))
        XCTAssertNil(msg3Final.sendStatus, "Late prompt.submit status=queued response MUST NOT overwrite an already-started turn back to queued")

        // Complete turn 3, then test Case D: Cross-device busy session (Mobile thinks idle, Desktop is running `adm-desktop`)
        mockBackend.onEvent?("message.complete", "rt-live", 4, ["text": "回复三"])
        mockBackend.onEvent?("session.info", "rt-live", 4, ["running": false, "pending": [] as [[String: Any]]])
        try? await Task.sleep(nanoseconds: 30_000_000)

        mockBackend.submitResponses = [
            PromptSubmitResult(status: "queued", admissionId: "adm-4", admissionIdKind: .admission, revision: 5, executionGeneration: 5)
        ]
        store.composer.setComposerTextSilently("跨端并发时真正排队")
        await store.sendCurrentMessage()
        let msg4 = try XCTUnwrap(store.timeline.messages.first(where: { $0.role == .user && $0.text == "跨端并发时真正排队" }))
        let sub4 = try XCTUnwrap(msg4.submissionId)

        mockBackend.onEvent?("session.info", "rt-live", 5, [
            "running": true,
            "queue_held": false,
            "pending": [
                ["admission_id": "adm-desktop", "input_id": "sub-desktop", "status": "started", "text": "桌面端执行中", "controls": [] as [String]],
                ["admission_id": "adm-4", "input_id": sub4, "status": "queued", "text": "跨端并发时真正排队", "controls": ["replace"]]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        let msg4Queued = try XCTUnwrap(store.timeline.messages.first(where: { $0.id == msg4.id }))
        XCTAssertEqual(msg4Queued.sendStatus, .queued, "When another device is genuinely running a turn, authoritative pending snapshot MUST promote our waiting turn to queued")
        XCTAssertEqual(msg4Queued.canEditQueued, true)
        XCTAssertEqual(msg4Queued.canCancelQueued, true)

        // Case E: Pending snapshot omitting `input_id`/`submission_id` arriving before `prompt.submit` returns `admission_id`
        // MUST bind to the existing local user bubble instead of synthesizing a duplicate bubble
        mockBackend.onEvent?("message.complete", "rt-live", 5, ["text": "回复四"])
        mockBackend.onEvent?("session.info", "rt-live", 5, ["running": false, "pending": [] as [[String: Any]]])
        try? await Task.sleep(nanoseconds: 30_000_000)

        let dupGate = mockBackend.armSubmitGate()
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "queued", admissionId: "adm-no-input-id", admissionIdKind: .admission, revision: 6, executionGeneration: 6)
        ]
        store.composer.setComposerTextSilently("检查是否重复气泡")
        let dupSendTask = Task { await store.sendCurrentMessage() }
        await dupGate.waitUntilArrived()

        // Server pushes `session.info` with ONLY `admission_id` + `text` (no `input_id` / `submission_id`)
        mockBackend.onEvent?("session.info", "rt-live", 6, [
            "running": true,
            "pending": [
                ["admission_id": "adm-other", "status": "started", "text": "旧任务", "controls": [] as [String]],
                ["admission_id": "adm-no-input-id", "status": "queued", "text": "检查是否重复气泡", "controls": ["replace"]]
            ]
        ])
        try? await Task.sleep(nanoseconds: 30_000_000)
        dupGate.release(())
        await dupSendTask.value

        let matchedBubbles = store.timeline.messages.filter { $0.role == .user && $0.text == "检查是否重复气泡" }
        XCTAssertEqual(matchedBubbles.count, 1, "Pending snapshot lacking input_id must NEVER append a duplicate user bubble")
        XCTAssertEqual(matchedBubbles.first?.admissionId, "adm-no-input-id")
    }

    // MARK: - Parenthesized File Links, Direct Download Filename & Composer File Attachments

    func testFileLinkWithParenthesesAndBracketsParsesCompletely() throws {
        let previousBuilder = LinkResolver.fileDownloadURLBuilder
        LinkResolver.fileDownloadURLBuilder = { fsPath, context in
            HermesBackend.buildHermesDownloadURL(fsPath: fsPath, context: context)
        }
        defer { LinkResolver.fileDownloadURLBuilder = previousBuilder }

        let ctx = LinkContext(
            baseURL: URL(string: "http://192.168.1.10:9120"),
            profileName: "default",
            sessionId: "sess-ppt"
        )
        let fullPath = "/vol1/1000/download/2027元旦_实小一(6)班_班级联欢会_毛玻璃版.pptx"
        let md = """
        已修改完成，保存到原来的 `download` 目录。

        MEDIA:\(fullPath)
        """

        // 1. Standalone MEDIA: line parses as a dedicated `.fileAttachment` block carrying the complete path
        let blocks = MarkdownParser.parse(md)
        let fileBlock = blocks.first { block in
            if case .fileAttachment = block { return true }
            return false
        }
        if case .fileAttachment(_, let rawRef, let extractedPath) = fileBlock {
            XCTAssertEqual(rawRef, "MEDIA:\(fullPath)")
            XCTAssertEqual(extractedPath, fullPath)
        } else {
            XCTFail("Expected standalone MEDIA:.pptx line to parse into .fileAttachment block")
        }

        // 2. Inline bare MEDIA: link with `(6)` and `[终稿]` keeps the entire filename linked (never chopped at `(`)
        let inlineLine = "下载链接：MEDIA:\(fullPath) 请查收"
        let attr = try XCTUnwrap(MarkdownParser.parseInlineAttributed(inlineLine, linkContext: ctx))
        let linkedRuns = attr.runs.filter { $0.link != nil }
        XCTAssertEqual(linkedRuns.count, 1)
        let linkedText = String(attr[linkedRuns[0].range].characters)
        XCTAssertEqual(linkedText, "MEDIA:\(fullPath)")
        let linkedURL = try XCTUnwrap(linkedRuns[0].link)
        let comps = try XCTUnwrap(URLComponents(url: linkedURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.queryItems?.first(where: { $0.name == "path" })?.value, fullPath)

        // 3. Markdown link `[label](MEDIA:/...(6)...pptx)` preserves balanced parentheses
        let mdLink = MarkdownParser.normalizeMarkdownLinks("[下载PPT](MEDIA:\(fullPath))", linkContext: ctx)
        XCTAssertTrue(mdLink.contains("/api/fs/download?"))
        XCTAssertTrue(mdLink.contains(".pptx"))

        // 4. RFC 5987 Content-Disposition decoding preserves Chinese filename with parentheses
        let decodedName = InAppBrowserController.extractFilenameFromContentDisposition(
            "attachment; filename*=UTF-8''2027%E5%85%83%E6%97%A6_%E5%AE%9E%E5%B0%8F%E4%B8%80%286%29%E7%8F%AD.pptx"
        )
        XCTAssertEqual(decodedName, "2027元旦_实小一(6)班.pptx")
    }

    @MainActor
    func testComposerFileUploadStagesAttachesAndSubmitsFileRef() async throws {
        let mockBackend = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)

        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.62:9120", authMode: .none)
        let tempDir = FileManager.default.temporaryDirectory
        let sampleFileURL = tempDir.appendingPathComponent("abcd1234_季度汇报(6).pptx")
        try Data("fake-pptx-bytes".utf8).write(to: sampleFileURL)
        defer {
            try? FileManager.default.removeItem(at: sampleFileURL)
            store.deleteServer(server)
            LocalCacheDatabase.shared.deleteServer(serverId: server.id.uuidString)
            LocalDraftOutboxStore.shared.removeAllOutboxEntries(forServer: server.id)
            LocalCacheDatabase.shared.flushSync()
        }

        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        store.sessionList.selectedSessionId = "sess-file"
        store.timeline.activeRuntimeSessionId = "rt-file"

        await store.uploadFiles(from: [sampleFileURL])
        XCTAssertEqual(store.composer.stagedFiles.count, 1)
        XCTAssertEqual(store.composer.stagedFiles.first?.filename, "季度汇报(6).pptx")
        XCTAssertEqual(store.composer.stagedFiles.first?.isUploading, false)
        XCTAssertNotNil(store.composer.stagedFiles.first?.serverPath)
        XCTAssertTrue(store.composer.canSendCurrentDraft)

        store.composer.setComposerTextSilently("请把第3页改成毛玻璃")
        await store.sendCurrentMessage()

        XCTAssertTrue(store.composer.stagedFiles.isEmpty)
        XCTAssertEqual(mockBackend.uploadedFiles.count, 1)
        XCTAssertEqual(mockBackend.uploadedFiles.first?.filename, "季度汇报(6).pptx")
        XCTAssertEqual(mockBackend.attachedFiles.count, 1)
        XCTAssertEqual(mockBackend.submittedPrompts.last?.text, "@file:uploads/季度汇报(6).pptx\n请把第3页改成毛玻璃")
    }

    func testDisplayFilenameForFileRefStripsPathAndHermesPrefixAndHonorsRecordedName() {
        let unrecordedStaged = "@file:.hermes/attachments/web-3f47ed8014307ba4-attachment.docx"
        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(unrecordedStaged), "attachment.docx")

        let unrecordedAscii = "@file:.hermes/attachments/web-0123456789abcdef-report_v2.pptx"
        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(unrecordedAscii), "report_v2.pptx")

        let quotedWithSpaces = "@file:\"/vol1/1000/download/2027 元旦 (6)班.pptx\""
        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(quotedWithSpaces), "2027 元旦 (6)班.pptx")

        let mediaRef = "MEDIA:/vol1/1000/download/2027元旦_实小一(6)班_班级联欢会_毛玻璃版.pptx"
        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(mediaRef), "2027元旦_实小一(6)班_班级联欢会_毛玻璃版.pptx")

        let trackedRef = "@file:.hermes/attachments/web-deadbeefcafebabe-attachment.mp3"
        let trackedServerPath = "/root/.hermes/attachments/web-deadbeefcafebabe-attachment.mp3"
        defer { MarkdownParser.removeRecordedUploadedFilename(serverPathOrRef: trackedRef) }
        MarkdownParser.recordUploadedFilename(serverPathOrRef: trackedRef, originalFilename: "双11.mp3")

        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(trackedRef), "双11.mp3")
        XCTAssertEqual(MarkdownParser.displayFilenameForFileRef(trackedServerPath), "双11.mp3")

        // Attached Context footer appended by Hermes Gateway on persisted file turns MUST be stripped cleanly
        let rawWithFooter = """
        @file:.hermes/attachments/web-8c45736e32fc4a6e-11.mp3
        这是什么

        --- Attached Context ---

        📎 @file:.hermes/attachments/web-8c45736e32fc4a6e-11.mp3 (audio/mpeg, 293.1 KB) — binary file, not inlined as text. It is available on disk at `/home/zhangwei/.hermes/attachments/web-8c45736e32fc4a6e-11.mp3`.
        """
        let stripped = MarkdownParser.stripAttachedContextFooter(rawWithFooter)
        XCTAssertEqual(stripped, "@file:.hermes/attachments/web-8c45736e32fc4a6e-11.mp3\n这是什么")
        XCTAssertFalse(stripped.contains("Attached Context"))
        XCTAssertFalse(stripped.contains("binary file, not inlined as text"))

        // Transcript parser also strips Attached Context on user rows
        let ctx = LinkContext(baseURL: URL(string: "http://192.168.1.62:9120"), profileName: "default", sessionId: "s-att")
        let rows: [[String: Any]] = [[
            "id": 42,
            "role": "user",
            "content": rawWithFooter,
            "timestamp": 1_767_000_000.0
        ]]
        let parsed = HermesHTTPClient.parseTranscriptRows(rows, linkContext: ctx)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].text, "@file:.hermes/attachments/web-8c45736e32fc4a6e-11.mp3\n这是什么")

        // File-only turn (blank line before `--- Attached Context ---`) + session title humanization
        let fileOnlyWithFooter = """
        @file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3

        --- Attached Context ---

        📎 @file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3 (audio/mpeg, 293.1 KB) — binary file, not inlined as text.
        """
        XCTAssertEqual(
            MarkdownParser.stripAttachedContextFooter(fileOnlyWithFooter),
            "@file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3"
        )
        defer { MarkdownParser.removeRecordedUploadedFilename(serverPathOrRef: "@file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3") }
        MarkdownParser.recordUploadedFilename(
            serverPathOrRef: "@file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3",
            originalFilename: "双11.mp3"
        )
        let prevFormatter = SessionSummary.displayTitleFormatter
        SessionSummary.displayTitleFormatter = { MarkdownParser.humanizeFileRefsInSummary($0) }
        defer { SessionSummary.displayTitleFormatter = prevFormatter }
        let fileTitleSession = SessionSummary(
            id: "s-file-title",
            title: nil,
            preview: "@file:.hermes/attachments/web-6ae9c4e184573e3e-11.mp3"
        )
        XCTAssertEqual(fileTitleSession.displayTitle, "双11.mp3")
    }

    @MainActor
    func testSubagentSessionsExcludedFromSidebarAndFetchQuerySendsToolExclusion() async throws {
        // 1. Verify HTTP GET /api/sessions passes `exclude_sources=tool` (without `subagent`) so upstream
        //    `subagent_listing_scope` forces `include_subagents=False` even if `sessions.show_subagents=true`.
        OriginAuditURLProtocol.reset()
        defer { OriginAuditURLProtocol.reset() }
        let http = HermesHTTPClient(
            config: .init(baseURL: URL(string: "http://192.168.1.62:9120"), authMode: .none, bearerToken: "", profileName: "default"),
            protocolClasses: [OriginAuditURLProtocol.self]
        )
        defer { http.invalidate() }
        OriginAuditURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"sessions":[],"total":0}"#.utf8))
        }
        _ = try await http.fetchSessions(archived: "exclude", limit: 100, offset: 0)
        let reqURL = try XCTUnwrap(OriginAuditURLProtocol.recorded.last?.url)
        let comps = try XCTUnwrap(URLComponents(url: reqURL, resolvingAgainstBaseURL: false))
        let excludeParam = comps.queryItems?.first(where: { $0.name == "exclude_sources" })?.value
        XCTAssertEqual(excludeParam, "tool")

        // 2. Verify SessionSyncCoordinator + SessionListStore exclude subagents from active/archived/search
        //    while keeping user branches and preserving raw pagination offset.
        let mockBackend = ControlledMockBackend()
        mockBackend.allActiveSessions = [
            SessionSummary(id: "chat-1", title: "正常对话", source: "desktop", lastActive: 2000, cwd: "/srv/app"),
            SessionSummary(id: "branch-1", title: "正常对话 (分支)", source: "desktop", lastActive: 1900, cwd: "/srv/app", parentSessionId: "chat-1"),
            SessionSummary(id: "sub-1", title: "子代理任务", source: "subagent", lastActive: 2100, cwd: "/srv/app", parentSessionId: "chat-1"),
            SessionSummary(id: "sub-2", title: "重标来源子代理", source: "desktop", createdSource: "subagent", lastActive: 2050, cwd: "/srv/sub-only", parentSessionId: "chat-1"),
            SessionSummary(id: "tool-1", title: "工具子会话", source: "tool", lastActive: 2020, cwd: "/srv/app")
        ]
        mockBackend.allArchivedSessions = [
            SessionSummary(id: "arch-1", title: "归档对话", source: "web", lastActive: 1500, cwd: "/srv/app", archived: true),
            SessionSummary(id: "arch-sub-1", title: "归档子代理", source: "subagent", lastActive: 1600, cwd: "/srv/app", archived: true)
        ]

        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mockBackend }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mockBackend)
        let server = ServerProfile(name: "NAS", baseURLString: "http://192.168.1.62:9120", authMode: .none)
        defer {
            store.deleteServer(server)
            LocalCacheDatabase.shared.deleteServer(serverId: server.id.uuidString)
            LocalCacheDatabase.shared.flushSync()
        }

        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        await store.refreshSessions(includeArchived: true)

        let activeIds = Set(store.sessionList.groupedWorkspaces.flatMap { $0.items.map(\.id) })
        XCTAssertEqual(activeIds, Set(["chat-1", "branch-1"]))
        XCTAssertFalse(store.sessionList.workspaces.contains(where: { $0.path == "/srv/sub-only" }))

        store.setSidebarTab(.archived)
        let archivedIds = Set(store.sessionList.groupedWorkspaces.flatMap { $0.items.map(\.id) })
        XCTAssertEqual(archivedIds, Set(["arch-1"]))

        // Even if a stale cached subagent row is injected directly, sidebar grouping MUST still hide it
        store.setSidebarTab(.active)
        store.sessionList.sessions.append(
            SessionSummary(id: "stale-sub", title: "缓存子代理", source: "subagent", lastActive: 3000, cwd: "/srv/app")
        )
        let afterStaleIds = Set(store.sessionList.groupedWorkspaces.flatMap { $0.items.map(\.id) })
        XCTAssertFalse(afterStaleIds.contains("stale-sub"))
    }

    // MARK: - Followed Sessions (关注会话) Aggregation, Priority, Unpin Override & Isolation

    @MainActor
    func testFollowedSessionsPriorityRulesUnpinOverrideAndSubagentExclusion() {
        let store = SessionListStore()
        store.isDemoMode = true
        store.activeServerKey = "srv-follow-1"
        store.pinnedSessionIds = []
        store.unpinnedSessionIds = []
        store.runningSessionIds = []
        store.unreadSessionIds = []
        store.locallyReadSessionAt = [:]
        store.followRunningSessions = true
        store.followUnreadSessions = true

        store.sessions = [
            SessionSummary(id: "s-pinned-server", title: "服务端置顶", lastActive: 500, cwd: "/work/a/app", pinned: true),
            SessionSummary(id: "s-running", title: "正在执行", lastActive: 400, cwd: "/work/b/app", running: true),
            SessionSummary(id: "s-unread", title: "未读完成", lastActive: 600, cwd: "/work/c/ops", unread: true),
            SessionSummary(id: "s-idle", title: "普通空闲", lastActive: 900, cwd: "/work/c/ops"),
            SessionSummary(id: "s-archived", title: "已归档置顶", lastActive: 950, cwd: "/work/c/ops", pinned: true, archived: true),
            SessionSummary(id: "s-subagent", title: "子代理运行中", source: "subagent", lastActive: 999, cwd: "/work/c/ops", pinned: true, unread: true, running: true)
        ]

        // 1. Priority order: running -> unread -> pinned; archived & subagent MUST be excluded; disambiguated workspace names preserved
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-running", "s-unread", "s-pinned-server"])
        XCTAssertEqual(store.followedSessions[0].workspaceName, "b/app")
        XCTAssertEqual(store.followedSessions[1].workspaceName, "ops")
        XCTAssertEqual(store.followedSessions[2].workspaceName, "a/app")
        XCTAssertEqual(store.followedRunningCount, 1)
        XCTAssertEqual(store.followedUnreadCount, 1)

        // 2. Unpinning a server-marked `pinned: true` session MUST remove it and survive simulated remote refresh
        let pinnedSummary = store.sessions.first(where: { $0.id == "s-pinned-server" })!
        XCTAssertTrue(store.isPinned(pinnedSummary))
        XCTAssertFalse(store.togglePin(pinnedSummary))
        XCTAssertFalse(store.isPinned(pinnedSummary))
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-running", "s-unread"])

        // Simulate `/api/sessions` returning `pinned: true` again on refresh
        store.sessions = store.sessions.map { s in
            guard s.id == "s-pinned-server" else { return s }
            var copy = s
            copy.pinned = true
            return copy
        }
        XCTAssertFalse(store.followedSessions.contains(where: { $0.id == "s-pinned-server" }))

        // Re-pinning clears the unpin override cleanly
        XCTAssertTrue(store.togglePin(pinnedSummary))
        XCTAssertTrue(store.followedSessions.contains(where: { $0.id == "s-pinned-server" }))

        // 3. Auto-follow rule toggles filter running & unread while keeping manual pins
        store.followRunningSessions = false
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-unread", "s-pinned-server"])
        store.followUnreadSessions = false
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-pinned-server"])
        store.followRunningSessions = true
        store.followUnreadSessions = true
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-running", "s-unread", "s-pinned-server"])

        // 4. Mark all followed unread as read removes unread-only item; markSessionUnread restores it cleanly
        store.markAllFollowedUnreadAsRead()
        XCTAssertEqual(store.followedUnreadCount, 0)
        XCTAssertEqual(store.followedSessions.map(\.id), ["s-running", "s-pinned-server"])

        store.markSessionUnread("s-unread")
        XCTAssertEqual(store.followedUnreadCount, 1)
        XCTAssertTrue(store.followedSessions.contains(where: { $0.id == "s-unread" && $0.isUnread }))

        // 5. Current session streaming mirrors into followedSessions without manual pin
        store.selectedSessionId = "s-idle"
        store.isCurrentSessionStreaming = true
        XCTAssertTrue(store.followedSessions.contains(where: { $0.id == "s-idle" && $0.isRunning }))
        store.isCurrentSessionStreaming = false
        XCTAssertFalse(store.followedSessions.contains(where: { $0.id == "s-idle" }))

        // 6. Cleanup on session removal purges pin/running/unread state
        store.sessions.removeAll(where: { $0.id == "s-pinned-server" })
        store.cleanupRemovedSession(id: "s-pinned-server")
        XCTAssertFalse(store.followedSessions.contains(where: { $0.id == "s-pinned-server" }))

        // 7. Navigation sheet state machine supports `.followedSessions` cleanly
        let nav = AppNavigationStore()
        nav.isFollowedSessionsPresented = true
        XCTAssertEqual(nav.activeSheet, .followedSessions)
        XCTAssertTrue(nav.isFollowedSessionsPresented)
        nav.isFollowedSessionsPresented = false
        XCTAssertNil(nav.activeSheet)
    }

    @MainActor
    func testClarifyNotificationSummarySessionResolutionAndLifecycle() async {
        // 1. Summary formatting covers empty, single, and multi-question clarify payloads
        XCTAssertEqual(AgentControlCoordinator.formatClarifyNotificationSummary([]), "")
        XCTAssertEqual(
            AgentControlCoordinator.formatClarifyNotificationSummary([
                ClarifyQuestionItem(qid: "q1", question: "  是否需要重启 Nginx？ ", choices: ["是", "否"], multiSelect: false)
            ]),
            "是否需要重启 Nginx？"
        )
        XCTAssertEqual(
            AgentControlCoordinator.formatClarifyNotificationSummary([
                ClarifyQuestionItem(qid: "q1", question: "选择日志范围", choices: ["nginx", "docker"], multiSelect: true),
                ClarifyQuestionItem(qid: "q2", question: "保留多少天？", choices: ["7天", "30天"], multiSelect: false)
            ]),
            "(2 个问题) 选择日志范围"
        )

        // 2. Canonical clarify question parser handles both `questions` array and single `question`
        let multiQs = StreamEventEngine.parseCanonicalClarifyQuestions(
            from: [
                "questions": [
                    ["qid": "a", "question": "问题一", "choices": ["A", "B"], "multi_select": true],
                    ["question": "问题二"]
                ]
            ],
            promptId: "clr-1"
        )
        XCTAssertEqual(multiQs.count, 2)
        XCTAssertEqual(multiQs[0].qid, "a")
        XCTAssertTrue(multiQs[0].multiSelect)
        XCTAssertEqual(multiQs[1].qid, "clr-1-q1")

        let singleQs = StreamEventEngine.parseCanonicalClarifyQuestions(
            from: ["question": "确认目标分支？", "choices": ["main", "dev"]],
            promptId: "clr-2"
        )
        XCTAssertEqual(singleQs.count, 1)
        XCTAssertEqual(singleQs[0].qid, "clr-2")
        XCTAssertEqual(singleQs[0].choices, ["main", "dev"])

        // 3. Runtime-to-stored session ID mapping, canonical/legacy ingestion dedupe, cancel cleanup & sheet dismissal
        let mock = ControlledMockBackend()
        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) { mock }
        let store = AppStore(demoMode: false, backendRegistry: registry, initialBackend: mock)

        let server = ServerProfile(name: "ClarifyTestNAS", baseURLString: "http://192.168.1.11:9120", authMode: .none)
        defer { store.deleteServer(server) }
        store.connection.upsertServer(server, secret: "")
        await store.connect(to: server, userInitiated: true)
        store.sessionList.selectedSessionId = "stored-sess-1"
        store.timeline.activeRuntimeSessionId = "runtime-sess-1"

        XCTAssertEqual(store.controlCoordinator.resolveNotificationSessionId(for: "runtime-sess-1"), "stored-sess-1")
        XCTAssertEqual(store.controlCoordinator.resolveNotificationSessionId(for: "other-sess-2"), "other-sess-2")
        XCTAssertEqual(store.controlCoordinator.resolveNotificationSessionId(for: ""), "stored-sess-1")

        // Canonical clarify.request ingestion + dedupe
        mock.onEvent?(
            "clarify.request",
            "runtime-sess-1",
            1,
            ["prompt_id": "clr-live-1", "question": "是否继续执行迁移？", "choices": ["继续", "取消"]]
        )
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(store.timeline.pendingClarifies.count, 1)
        XCTAssertEqual(store.timeline.pendingClarifies.first?.id, "clr-live-1")
        XCTAssertTrue(store.timeline.isAwaitingInteractiveInput)

        mock.onEvent?(
            "clarify.request",
            "runtime-sess-1",
            1,
            ["prompt_id": "clr-live-1", "question": "是否继续执行迁移？"]
        )
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(store.timeline.pendingClarifies.count, 1, "Duplicate clarify.request should be deduplicated")

        // clarify.cancelled clears the pending clarify cleanly
        mock.onEvent?("clarify.cancelled", "runtime-sess-1", 1, ["prompt_id": "clr-live-1"])
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(store.timeline.pendingClarifies.isEmpty)

        // Legacy JSON-RPC clarify server request ingestion + dedupe
        mock.onServerRequest?(
            .string("rpc-clarify-1"),
            "clarify",
            [
                "session_id": "runtime-sess-1",
                "questions": [["qid": "q-legacy", "question": "选择配置文件？", "choices": ["prod", "staging"]]]
            ]
        )
        mock.onServerRequest?(
            .string("rpc-clarify-1"),
            "clarify",
            [
                "session_id": "runtime-sess-1",
                "questions": [["qid": "q-legacy", "question": "选择配置文件？", "choices": ["prod", "staging"]]]
            ]
        )
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(store.timeline.pendingClarifies.count, 1, "Duplicate legacy clarify request should be deduplicated")

        // Opening session from notification dismisses any active modal sheet without dropping same-session clarify card
        store.timeline.messages = [ChatMessage(id: "m-1", role: .user, text: "hi")]
        store.navigation.isSettingsPresented = true
        XCTAssertNotNil(store.navigation.activeSheet)
        await store.sessionCoordinator.openSessionFromNotification(serverId: nil, sessionId: "stored-sess-1")
        XCTAssertNil(store.navigation.activeSheet)
        XCTAssertEqual(store.timeline.pendingClarifies.count, 1, "Opening the same session from clarify notification must keep pendingClarifies intact")
    }
}

// MARK: - Test Doubles for HTTP Origin Auditing & Controlled Backend Timing

private final class OriginAuditURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _recorded: [URLRequest] = []
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static var recorded: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _recorded
    }

    static func reset() {
        lock.lock()
        _recorded.removeAll()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._recorded.append(request)
        let h = Self.handler
        Self.lock.unlock()

        guard let h = h else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try h(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Thread-safe, deadlock-proof async rendezvous gate for deterministic concurrency unit tests.
/// Buffers early `release`/`fail` calls and enforces a 5-second safety timeout so CI never hangs.
final class AsyncTestGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingResult: Result<T, Error>?
    private var waiter: CheckedContinuation<T, Error>?
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasArrived: Bool = false

    func wait(timeoutSeconds: Double = 5.0) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            var toNotify: [CheckedContinuation<Void, Never>] = []
            var immediate: Result<T, Error>?
            lock.lock()
            hasArrived = true
            toNotify = arrivalWaiters
            arrivalWaiters.removeAll()
            if let res = pendingResult {
                pendingResult = nil
                immediate = res
            } else {
                waiter = cont
            }
            lock.unlock()

            for w in toNotify { w.resume() }
            if let immediate = immediate {
                cont.resume(with: immediate)
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                    self?.fail(AgentBackendError.networkError("AsyncTestGate wait timed out"))
                }
            }
        }
    }

    func waitUntilArrived(timeoutSeconds: Double = 5.0) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if hasArrived {
                lock.unlock()
                cont.resume()
            } else {
                arrivalWaiters.append(cont)
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                    guard let self = self else { return }
                    var timedOut: [CheckedContinuation<Void, Never>] = []
                    self.lock.lock()
                    if !self.arrivalWaiters.isEmpty {
                        timedOut = self.arrivalWaiters
                        self.arrivalWaiters.removeAll()
                    }
                    self.lock.unlock()
                    for w in timedOut { w.resume() }
                }
            }
        }
    }

    func release(_ value: T) {
        resume(with: .success(value))
    }

    func fail(_ error: Error) {
        resume(with: .failure(error))
    }

    private func resume(with result: Result<T, Error>) {
        var target: CheckedContinuation<T, Error>?
        lock.lock()
        if let w = waiter {
            waiter = nil
            target = w
        } else if pendingResult == nil {
            pendingResult = result
        }
        lock.unlock()
        target?.resume(with: result)
    }
}

final class ControlledMockBackend: AgentBackend {
    private let gateLock = NSLock()
    let backendKind: AgentBackendKind = .hermes
    let capabilities: BackendCapabilities = .fullFeatured
    var isConnected: Bool = false
    var authCookies: [HTTPCookie] = []
    var authBearerToken: String? = nil

    var onEvent: ((String, String?, Int?, [String: Any]) -> Void)?
    var onServerRequest: ((AnyCodableValue, String, [String: Any]) -> Void)?
    var onDisconnect: ((Error?, String) -> Void)?
    var onLatencyMeasured: ((Int) -> Void)?
    var onPingSample: ((Bool, Int?, Bool) -> Void)?

    private var connectGatesByHost: [String: AsyncTestGate<Void>] = [:]
    private var resumeGatesBySession: [String: AsyncTestGate<String>] = [:]
    private var createGate: AsyncTestGate<(String, String)>?
    private var submitGate: AsyncTestGate<Void>?

    var recordedConnects: [(host: String, username: String, secret: String)] = []
    var sessionsByHost: [String: [SessionSummary]] = [:]
    var allActiveSessions: [SessionSummary]? = nil
    var allArchivedSessions: [SessionSummary]? = nil
    var shouldFailArchivedSessions: Bool = false
    private var activeHost: String = ""

    var createSessionCallCount: Int = 0
    var resumeCallCount: Int = 0
    var setDefaultModelCallCount: Int = 0
    var mutatedModels: [(runtimeSessionId: String, provider: String, model: String)] = []
    var submitResponses: [PromptSubmitResult] = []
    var submittedPrompts: [(runtimeSessionId: String, submissionId: String, text: String)] = []
    var shouldFailApprovalOnce: Bool = false
    var shouldFailReplaceOnce: Bool = false
    var replacedQueuedCalls: [(admissionId: String?, kind: QueuedPromptIdKind?, replacementSubmissionId: String, newText: String)] = []
    var cancelledQueuedCalls: [(admissionId: String?, kind: QueuedPromptIdKind?, submissionId: String?)] = []
    var uploadedFiles: [(filename: String, mimeType: String, size: Int)] = []
    var attachedFiles: [(runtimeSessionId: String, filename: String, serverPath: String?, stagedUploadJSON: String?)] = []

    private func withGateLock<T>(_ body: () throws -> T) rethrows -> T {
        gateLock.lock()
        defer { gateLock.unlock() }
        return try body()
    }

    func armConnectGate(forHost host: String) -> AsyncTestGate<Void> {
        let g = AsyncTestGate<Void>()
        withGateLock { connectGatesByHost[host] = g }
        return g
    }

    func armResumeGate(forSessionId sessionId: String) -> AsyncTestGate<String> {
        let g = AsyncTestGate<String>()
        withGateLock { resumeGatesBySession[sessionId] = g }
        return g
    }

    func armCreateGate() -> AsyncTestGate<(String, String)> {
        let g = AsyncTestGate<(String, String)>()
        withGateLock { createGate = g }
        return g
    }

    func armSubmitGate() -> AsyncTestGate<Void> {
        let g = AsyncTestGate<Void>()
        withGateLock { submitGate = g }
        return g
    }

    private func takeConnectGate(forHost host: String) -> AsyncTestGate<Void>? {
        withGateLock { connectGatesByHost.removeValue(forKey: host) }
    }

    private func takeResumeGate(forSessionId sessionId: String) -> AsyncTestGate<String>? {
        withGateLock { resumeGatesBySession.removeValue(forKey: sessionId) }
    }

    private func takeCreateGate() -> AsyncTestGate<(String, String)>? {
        withGateLock {
            let g = createGate
            createGate = nil
            return g
        }
    }

    private func takeSubmitGate() -> AsyncTestGate<Void>? {
        withGateLock {
            let g = submitGate
            submitGate = nil
            return g
        }
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        ("1.2.0", 3, profile.authMode != .none)
    }

    func connect(profile: ServerProfile, baseURL: URL, secret: String, reuseAuthCookie: Bool, isInBackground: Bool) async throws -> BackendConnectionHandshake {
        let host = baseURL.host ?? ""
        withGateLock {
            recordedConnects.append((host: host, username: profile.username, secret: secret))
        }
        if let gate = takeConnectGate(forHost: host) {
            try await gate.wait()
        }
        activeHost = host
        isConnected = true
        return BackendConnectionHandshake(
            version: "1.2.0-\(host)",
            commit: "abcdef1",
            latencyMs: 3,
            userDisplay: profile.username,
            hasAuthCookie: true
        )
    }

    func disconnect(notify: Bool, clearCookies: Bool) {
        isConnected = false
    }

    func setPausedForBackground(_ paused: Bool) {}
    func sendProtocolPing(timeoutSeconds: Double) async throws -> Int { 2 }
    func advertiseClientCapabilities(appVersion: String) async {}
    func measureDiagnostics(baseURL: URL?, channel: NetworkChannelKind, isVPNActive: Bool) async -> LiveDiagnosticResult {
        LiveDiagnosticResult(measuredAt: Date(), wsSpacedSamples: [], wsSpacedError: nil, wsBurstSamples: [], wsBurstError: nil, rpcSpacedSamples: [], rpcSpacedError: nil, tcpDirectSamples: [], tcpDirectError: nil)
    }
    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String) { ([], "/srv") }
    func fetchSessions(archived: String, limit: Int, offset: Int) async throws -> [SessionSummary] {
        if archived == "only" {
            if shouldFailArchivedSessions {
                throw AgentBackendError.networkError("archived endpoint timeout")
            }
            if let all = allArchivedSessions {
                guard offset < all.count else { return [] }
                return Array(all[offset..<min(all.count, offset + limit)])
            }
            return []
        }
        if let all = allActiveSessions {
            guard offset < all.count else { return [] }
            return Array(all[offset..<min(all.count, offset + limit)])
        }
        return sessionsByHost[activeHost] ?? []
    }
    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult {
        MessagePageResult(messages: [], hasMore: false, nextBeforeCursor: nil, rawRowCount: 0)
    }
    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]? { nil }
    func createSession(cwd: String?, model: String?, provider: String?, reasoning: String?, profileName: String?) async throws -> SessionCreateResult {
        withGateLock { createSessionCallCount += 1 }
        if let gate = takeCreateGate() {
            let pair = try await gate.wait()
            return SessionCreateResult(runtimeSessionId: pair.0, storedSessionId: pair.1, revision: 1, executionGeneration: 1, info: nil)
        }
        return SessionCreateResult(runtimeSessionId: "rt-1", storedSessionId: "st-1", revision: 1, executionGeneration: 1, info: nil)
    }
    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult {
        withGateLock { resumeCallCount += 1 }
        if let gate = takeResumeGate(forSessionId: sessionId) {
            let runtimeId = try await gate.wait()
            return SessionResumeResult(runtimeSessionId: runtimeId, revision: 1, executionGeneration: 1, running: false, info: nil, prompts: [])
        }
        return SessionResumeResult(runtimeSessionId: sessionId, revision: 1, executionGeneration: 1, running: false, info: nil, prompts: [])
    }
    func renameSession(sessionId: String, title: String) async throws {}
    func deleteSession(sessionId: String) async throws {}
    func archiveSession(sessionId: String, archived: Bool) async throws {}
    func branchSession(sessionId: String, runtimeSessionId: String?, throughMessageId: Int?, prefixMessageCount: Int?, title: String?, cwd: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> SessionForkResult {
        SessionForkResult(sessionId: "fork-1", title: title, cwd: cwd, parentRevision: expectedRevision + 1)
    }
    func submitPrompt(runtimeSessionId: String, submissionId: String, text: String, attachments: [OutboxAttachmentRef], profileName: String?) async throws -> PromptSubmitResult {
        submittedPrompts.append((runtimeSessionId: runtimeSessionId, submissionId: submissionId, text: text))
        if let gate = takeSubmitGate() {
            try await gate.wait()
        }
        if !submitResponses.isEmpty {
            return submitResponses.removeFirst()
        }
        return PromptSubmitResult(status: "accepted", admissionId: nil, revision: 2, executionGeneration: 1)
    }
    func cancelQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, submissionId: String?, profileName: String?) async throws {
        cancelledQueuedCalls.append((admissionId: admissionId, kind: admissionIdKind, submissionId: submissionId))
    }
    func replaceQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, replacementSubmissionId: String, newText: String, profileName: String?) async throws -> QueuedPromptReplaceResult {
        replacedQueuedCalls.append((admissionId: admissionId, kind: admissionIdKind, replacementSubmissionId: replacementSubmissionId, newText: newText))
        if shouldFailReplaceOnce {
            shouldFailReplaceOnce = false
            throw AgentBackendError.networkError("请求超时: prompt.replace_queued")
        }
        return QueuedPromptReplaceResult(newAdmissionId: "adm-replaced", newAdmissionIdKind: admissionIdKind, submissionId: replacementSubmissionId, text: newText)
    }
    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int? { executionGeneration + 1 }
    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String { "ok" }
    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String { "/tmp/\(filename)" }
    func uploadFile(data: Data, filename: String, mimeType: String) async throws -> FileUploadResult {
        uploadedFiles.append((filename: filename, mimeType: mimeType, size: data.count))
        return FileUploadResult(
            path: "/srv/uploads/\(filename)",
            size: data.count,
            stagedUploadJSON: #"{"path":"/srv/uploads/\#(filename)","profile_home":"/srv"}"#
        )
    }
    func attachFileToSession(
        runtimeSessionId: String,
        serverPath: String?,
        stagedUploadJSON: String?,
        filename: String,
        profileName: String?
    ) async throws -> FileAttachResult {
        attachedFiles.append((runtimeSessionId: runtimeSessionId, filename: filename, serverPath: serverPath, stagedUploadJSON: stagedUploadJSON))
        return FileAttachResult(
            path: serverPath ?? "/srv/uploads/\(filename)",
            refPath: "uploads/\(filename)",
            refText: "@file:uploads/\(filename)",
            name: filename
        )
    }
    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data { Data() }
    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse { ModelOptionsResponse(providers: []) }
    func fetchUIPreferences() async throws -> UIPreferencesModelConfig {
        UIPreferencesModelConfig(visibleModelKeys: nil, knownModelKeys: nil, modelEffortPresets: [:])
    }
    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool) async throws {
        setDefaultModelCallCount += 1
    }
    func mutateSessionModel(runtimeSessionId: String, provider: String, model: String, reasoning: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> (revision: Int, generation: Int) {
        mutatedModels.append((runtimeSessionId: runtimeSessionId, provider: provider, model: model))
        return (expectedRevision + 1, expectedGeneration)
    }
    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws {}
    func setApprovalMode(mode: String, profileName: String?) async throws {}
    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async throws {
        if shouldFailApprovalOnce {
            shouldFailApprovalOnce = false
            throw AgentBackendError.networkError("请求超时: approval.respond")
        }
    }
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async throws {}
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {}
    func fetchCronJobs() async throws -> [CronJobItem] { [] }
    func setCronPaused(jobId: String, paused: Bool) async throws {}
    func triggerCronJob(jobId: String) async throws {}
}

/// Synthetic cursor/offset paginated backend for deterministic R10 & R15 matrix verification.
final class PaginatedTranscriptMockBackend: AgentBackend {
    let backendKind: AgentBackendKind = .hermes
    let capabilities: BackendCapabilities = .fullFeatured
    var isConnected: Bool = true
    var authCookies: [HTTPCookie] = []
    var authBearerToken: String? = nil

    var onEvent: ((String, String?, Int?, [String: Any]) -> Void)?
    var onServerRequest: ((AnyCodableValue, String, [String: Any]) -> Void)?
    var onDisconnect: ((Error?, String) -> Void)?
    var onLatencyMeasured: ((Int) -> Void)?
    var onPingSample: ((Bool, Int?, Bool) -> Void)?

    private let gateLock = NSLock()
    let allMessages: [ChatMessage]
    let pageSize: Int
    var useCursors: Bool = true
    var injectEmptyVisiblePageOnce: Bool = false
    private var olderFetchGate: AsyncTestGate<Void>?

    init(totalMessages: Int, pageSize: Int = 60) {
        self.pageSize = pageSize
        self.allMessages = (1...totalMessages).map { i in
            ChatMessage(
                id: "row-\(i)",
                role: i % 2 == 1 ? .user : .assistant,
                text: "Message #\(i)",
                timestamp: Date(timeIntervalSince1970: Double(1_700_000_000 + i)),
                historyRowId: i
            )
        }
    }

    func armOlderFetchGate() -> AsyncTestGate<Void> {
        let g = AsyncTestGate<Void>()
        gateLock.lock()
        olderFetchGate = g
        gateLock.unlock()
        return g
    }

    private func takeOlderFetchGate() -> AsyncTestGate<Void>? {
        gateLock.lock()
        defer { gateLock.unlock() }
        let g = olderFetchGate
        olderFetchGate = nil
        return g
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        ("1.2.0", 1, false)
    }
    func connect(profile: ServerProfile, baseURL: URL, secret: String, reuseAuthCookie: Bool, isInBackground: Bool) async throws -> BackendConnectionHandshake {
        isConnected = true
        return BackendConnectionHandshake(version: "1.2.0", commit: "abc1234", latencyMs: 1, userDisplay: nil, hasAuthCookie: false)
    }
    func disconnect(notify: Bool, clearCookies: Bool) { isConnected = false }
    func setPausedForBackground(_ paused: Bool) {}
    func sendProtocolPing(timeoutSeconds: Double) async throws -> Int { 1 }
    func advertiseClientCapabilities(appVersion: String) async {}
    func measureDiagnostics(baseURL: URL?, channel: NetworkChannelKind, isVPNActive: Bool) async -> LiveDiagnosticResult {
        LiveDiagnosticResult(measuredAt: Date(), wsSpacedSamples: [], wsSpacedError: nil, wsBurstSamples: [], wsBurstError: nil, rpcSpacedSamples: [], rpcSpacedError: nil, tcpDirectSamples: [], tcpDirectError: nil)
    }
    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String) { ([], "/srv") }
    func fetchSessions(archived: String, limit: Int, offset: Int) async throws -> [SessionSummary] { [] }

    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult {
        if beforeCursor != nil || offset > 0 {
            if let gate = takeOlderFetchGate() {
                try await gate.wait()
            }
        }
        if (beforeCursor != nil || offset > 0) && injectEmptyVisiblePageOnce {
            injectEmptyVisiblePageOnce = false
            // Simulate a page of 0 visible messages (4 raw hidden/tool rows) that advances the cursor
            let nextCur = (beforeCursor ?? "before-\(max(1, allMessages.count - offset + 1))") + "-hop"
            return MessagePageResult(messages: [], hasMore: true, nextBeforeCursor: nextCur, rawRowCount: 4)
        }
        let endExclusive: Int
        if let cursor = beforeCursor {
            let cleanCursor = cursor.replacingOccurrences(of: "-hop", with: "")
            if cleanCursor.hasPrefix("before-"), let boundaryRow = Int(cleanCursor.dropFirst(7)) {
                endExclusive = min(allMessages.count, max(0, boundaryRow - 1))
            } else {
                endExclusive = max(0, allMessages.count - offset)
            }
        } else {
            endExclusive = max(0, allMessages.count - offset)
        }
        let effLimit = limit > 0 ? limit : pageSize
        let startInclusive = max(0, endExclusive - effLimit)
        let slice = Array(allMessages[startInclusive..<endExclusive])
        let hasMore = startInclusive > 0
        let nextCursor = (useCursors && hasMore) ? "before-\(startInclusive + 1)" : nil
        return MessagePageResult(messages: slice, hasMore: hasMore, nextBeforeCursor: nextCursor, rawRowCount: slice.count)
    }

    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]? { nil }
    func createSession(cwd: String?, model: String?, provider: String?, reasoning: String?, profileName: String?) async throws -> SessionCreateResult {
        SessionCreateResult(runtimeSessionId: "rt-p", storedSessionId: "s-pag", revision: 1, executionGeneration: 1, info: nil)
    }
    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult {
        SessionResumeResult(runtimeSessionId: sessionId, revision: 1, executionGeneration: 1, running: false, info: nil, prompts: [])
    }
    func renameSession(sessionId: String, title: String) async throws {}
    func deleteSession(sessionId: String) async throws {}
    func archiveSession(sessionId: String, archived: Bool) async throws {}
    func branchSession(sessionId: String, runtimeSessionId: String?, throughMessageId: Int?, prefixMessageCount: Int?, title: String?, cwd: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> SessionForkResult {
        SessionForkResult(sessionId: "fork-p", title: title, cwd: cwd, parentRevision: 2)
    }
    func submitPrompt(runtimeSessionId: String, submissionId: String, text: String, attachments: [OutboxAttachmentRef], profileName: String?) async throws -> PromptSubmitResult {
        PromptSubmitResult(status: "accepted", admissionId: nil, revision: 2, executionGeneration: 1)
    }
    func cancelQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, submissionId: String?, profileName: String?) async throws {}
    func replaceQueuedPrompt(runtimeSessionId: String, admissionId: String?, admissionIdKind: QueuedPromptIdKind?, replacementSubmissionId: String, newText: String, profileName: String?) async throws -> QueuedPromptReplaceResult {
        QueuedPromptReplaceResult(newAdmissionId: admissionId, text: newText)
    }
    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int? { 1 }
    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String { "ok" }
    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String { "/tmp/\(filename)" }
    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data { Data() }
    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse { ModelOptionsResponse(providers: []) }
    func fetchUIPreferences() async throws -> UIPreferencesModelConfig {
        UIPreferencesModelConfig(visibleModelKeys: nil, knownModelKeys: nil, modelEffortPresets: [:])
    }
    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool) async throws {}
    func mutateSessionModel(runtimeSessionId: String, provider: String, model: String, reasoning: String?, expectedRevision: Int, expectedGeneration: Int, profileName: String?) async throws -> (revision: Int, generation: Int) { (1, 1) }
    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws {}
    func setApprovalMode(mode: String, profileName: String?) async throws {}
    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async throws {}
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async throws {}
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {}
    func fetchCronJobs() async throws -> [CronJobItem] { [] }
    func setCronPaused(jobId: String, paused: Bool) async throws {}
    func triggerCronJob(jobId: String) async throws {}
}

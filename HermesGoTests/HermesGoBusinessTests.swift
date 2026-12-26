import AgentAppCore
import Foundation
import XCTest

final class HermesGoBusinessTests: XCTestCase {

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
        mockBackend.suspendTargetHost = "192.168.1.10"
        mockBackend.sessionsByHost["192.168.1.10"] = [SessionSummary(id: "shared-s1", title: "From A", cwd: "/srv/a")]
        mockBackend.sessionsByHost["192.168.1.20"] = [SessionSummary(id: "shared-s1", title: "From B", cwd: "/srv/b")]

        KeychainStore.save("pass-A", forKey: serverA.keychainSecretKey)
        store.connection.upsertServer(serverA, secret: "pass-A")

        let taskA = Task { await store.connect(to: serverA, userInitiated: true) }
        try? await Task.sleep(nanoseconds: 60_000_000)

        // Save & connect B through real store state while A is still suspended
        store.connection.upsertServer(serverB, secret: "tok-B")
        await store.connect(to: serverB, overrideSecret: "tok-B", userInitiated: true)
        XCTAssertEqual(store.connection.activeServerId, serverB.id)
        XCTAssertEqual(store.connection.connectionState, .connected(version: "1.2.0-192.168.1.20"))

        // Release suspended A with failure: B's connection MUST remain valid
        mockBackend.releaseSuspended(throwing: AgentBackendError.networkError("A timed out"))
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
        mockBackend.suspendResumeSessionId = "sess-A"
        let openATask = Task { await store.openSession(id: "sess-A") }
        try? await Task.sleep(nanoseconds: 40_000_000)

        store.startNewSession()
        XCTAssertNil(store.sessionList.selectedSessionId)
        XCTAssertNil(store.timeline.activeRuntimeSessionId)

        // Late completion of A's resume MUST NOT hijack the blank new conversation
        mockBackend.releaseSuspendedResume(runtimeId: "rt-A")
        await openATask.value
        XCTAssertNil(store.sessionList.selectedSessionId)
        XCTAssertNil(store.timeline.activeRuntimeSessionId)

        // 2. Two rapid sends on the blank new conversation must share a single `createSession` call
        mockBackend.suspendCreateSession = true
        mockBackend.submitResponses = [
            PromptSubmitResult(status: "accepted", admissionId: nil, revision: 1, executionGeneration: 1),
            PromptSubmitResult(status: "queued", admissionId: "adm-2", admissionIdKind: .admission, revision: 2, executionGeneration: 1)
        ]

        store.composer.setComposerTextSilently("第一条首发消息")
        let send1 = Task { await store.sendCurrentMessage() }
        try? await Task.sleep(nanoseconds: 30_000_000)

        store.composer.setComposerTextSilently("紧接着第二条消息")
        let send2 = Task { await store.sendCurrentMessage() }
        try? await Task.sleep(nanoseconds: 30_000_000)

        mockBackend.releaseSuspendedCreate(runtimeId: "rt-created-1", storedId: "st-created-1")
        await send1.value
        await send2.value

        XCTAssertEqual(mockBackend.createSessionCallCount, 1, "Rapid consecutive first-turn sends must create only ONE session")
        XCTAssertEqual(mockBackend.submittedPrompts.map(\.runtimeSessionId), ["rt-created-1", "rt-created-1"])
        XCTAssertEqual(mockBackend.submittedPrompts.map(\.text), ["第一条首发消息", "紧接着第二条消息"])

        // 3. Selecting a model while resuming a saved session waits for resume and calls mutateSessionModel (ZERO setDefaultModel calls)
        store.sessionList.selectedSessionId = "sess-B"
        store.timeline.activeRuntimeSessionId = nil
        mockBackend.suspendResumeSessionId = "sess-B"
        let modelSwitchTask = Task { await store.selectModel(provider: "provider-a", model: "claude-opus-5.5") }
        try? await Task.sleep(nanoseconds: 30_000_000)
        mockBackend.releaseSuspendedResume(runtimeId: "rt-B")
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
        mockBackend.suspendTargetHost = "192.168.1.10"
        let branchTask = Task { await store.branchSession(at: targetNode) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        // Simulate user starting a blank conversation (messages count becomes 0) while reconnect is in flight
        store.startNewSession()
        mockBackend.releaseSuspended()
        await branchTask.value
        XCTAssertNil(store.sessionList.selectedSessionId)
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

final class ControlledMockBackend: AgentBackend {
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

    var suspendTargetHost: String?
    private var suspendedContinuation: CheckedContinuation<Void, Error>?
    var suspendResumeSessionId: String?
    private var suspendedResumeContinuation: CheckedContinuation<String, Never>?
    var suspendCreateSession: Bool = false
    private var suspendedCreateContinuation: CheckedContinuation<(String, String), Never>?

    var recordedConnects: [(host: String, username: String, secret: String)] = []
    var sessionsByHost: [String: [SessionSummary]] = [:]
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

    func releaseSuspended(throwing error: Error? = nil) {
        let cont = suspendedContinuation
        suspendedContinuation = nil
        if let error = error {
            cont?.resume(throwing: error)
        } else {
            cont?.resume(returning: ())
        }
    }

    func releaseSuspendedResume(runtimeId: String) {
        let cont = suspendedResumeContinuation
        suspendedResumeContinuation = nil
        cont?.resume(returning: runtimeId)
    }

    func releaseSuspendedCreate(runtimeId: String, storedId: String) {
        let cont = suspendedCreateContinuation
        suspendedCreateContinuation = nil
        cont?.resume(returning: (runtimeId, storedId))
    }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        ("1.2.0", 3, profile.authMode != .none)
    }

    func connect(profile: ServerProfile, baseURL: URL, secret: String, reuseAuthCookie: Bool, isInBackground: Bool) async throws -> BackendConnectionHandshake {
        let host = baseURL.host ?? ""
        recordedConnects.append((host: host, username: profile.username, secret: secret))
        if suspendTargetHost == host {
            suspendTargetHost = nil
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.suspendedContinuation = cont
            }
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
        archived == "only" ? [] : (sessionsByHost[activeHost] ?? [])
    }
    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult {
        MessagePageResult(messages: [], hasMore: false, nextBeforeCursor: nil, rawRowCount: 0)
    }
    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]? { nil }
    func createSession(cwd: String?, model: String?, provider: String?, reasoning: String?, profileName: String?) async throws -> SessionCreateResult {
        createSessionCallCount += 1
        if suspendCreateSession {
            suspendCreateSession = false
            let pair = await withCheckedContinuation { (cont: CheckedContinuation<(String, String), Never>) in
                self.suspendedCreateContinuation = cont
            }
            return SessionCreateResult(runtimeSessionId: pair.0, storedSessionId: pair.1, revision: 1, executionGeneration: 1, info: nil)
        }
        return SessionCreateResult(runtimeSessionId: "rt-1", storedSessionId: "st-1", revision: 1, executionGeneration: 1, info: nil)
    }
    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult {
        resumeCallCount += 1
        if suspendResumeSessionId == sessionId {
            suspendResumeSessionId = nil
            let runtimeId = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                self.suspendedResumeContinuation = cont
            }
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

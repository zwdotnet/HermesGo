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

    // MARK: - Outbox Deduplication Accuracy

    @MainActor
    func testOutboxDeduplicationDoesNotFalseMatchOlderIdenticalShortReply() {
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

        // Older "继续" from 2 minutes ago MUST NOT cause the newer failed "继续" to be treated as delivered
        XCTAssertFalse(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [olderContinue]))

        // Once server records a user message at/after entry.createdAt (or matching submissionId), it IS delivered
        let deliveredByTime = ChatMessage(
            id: "u-new",
            role: .user,
            text: "继续",
            timestamp: Date(timeIntervalSince1970: 1_121)
        )
        XCTAssertTrue(SessionSyncCoordinator.isOutboxEntryDelivered(newerUnsentEntry, in: [olderContinue, deliveredByTime]))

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
}

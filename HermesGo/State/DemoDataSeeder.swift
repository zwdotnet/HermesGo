import AgentAppCore
import Foundation
import UIKit

/// Extracted Demo / Automated Cloud UITest data seeder (keeps production state stores clean).
@MainActor
enum DemoDataSeeder {
    static func seed(store: AppStore) {
        let now = Date().timeIntervalSince1970
        let demoServer = ServerProfile(
            name: "HomeNAS",
            baseURLString: "http://192.168.1.10:9120",
            authMode: .password,
            username: "admin"
        )
        store.connection.servers = [demoServer]
        store.connection.activeServerId = demoServer.id
        store.sessionList.activeServerKey = demoServer.id.uuidString
        store.connection.connectionState = .connected(version: "1.0.6")
        store.connection.serverVersion = "1.0.6"
        store.connection.serverCommit = "bfc3c81"
        store.connection.currentUserDisplay = "admin"
        store.connection.telemetry.latencyMs = 3
        store.connection.telemetry.channel = .wifi
        store.connection.telemetry.isVPNActive = true
        store.connection.telemetry.reconnectCount = 0
        store.connection.telemetry.lastRpcPingMs = 4
        store.connection.telemetry.recentSamples = [2, 3, 3, 4, 2, 3, 5, 3, 2, 3]
        store.connection.telemetry.lastDiagnostic = LiveDiagnosticResult(
            measuredAt: Date(),
            wsSpacedSamples: [3, 4, 29, 3, 4],
            wsSpacedError: nil,
            wsBurstSamples: [3, 3, 3, 4, 3],
            wsBurstError: nil,
            rpcSpacedSamples: [4, 5, 4, 4, 4],
            rpcSpacedError: nil,
            tcpDirectSamples: [2, 2, 3, 2, 2],
            tcpDirectError: nil
        )
        AppLogger.shared.seedDemoLines()
        NetworkMetricsStore.shared.seedDemoSamples()

        if ProcessInfo.processInfo.arguments.contains("--uitest-light") {
            store.preferences.colorSchemePreference = .light
        } else {
            store.preferences.colorSchemePreference = .dark
        }

        store.modelConfig.currentProvider = "provider-a"
        store.modelConfig.currentModel = "gpt-6.2-sol"
        store.modelConfig.reasoningEffort = .high
        store.sessionList.defaultWorkspaceCwd = "/home/user"
        store.composer.selectedWorkspaceCwd = "/srv/workspace/ops"

        store.sessionList.workspaces = [
            WorkspaceOption(path: "/home/user", name: "user (默认)", isDefault: true),
            WorkspaceOption(path: "/srv/workspace/ops", name: "ops", isDefault: false),
            WorkspaceOption(path: "/srv/workspace/HermesGo", name: "HermesGo", isDefault: false)
        ]

        let fullCap = ModelCapabilities(
            fast: false,
            reasoning: true,
            canDisableReasoning: true,
            reasoningEfforts: ["none", "low", "medium", "high", "max"],
            contextWindow: 200000
        )
        store.modelConfig.modelProviders = [
            ModelProviderGroup(
                slug: "nous",
                name: "Nous Portal",
                models: ["anthropic/claude-sonnet-5.5", "anthropic/claude-opus-5.5"],
                isCurrent: false,
                isUserDefined: false,
                source: "hermes",
                authenticated: true,
                freeTier: true,
                featuredModels: nil,
                capabilities: nil
            ),
            ModelProviderGroup(
                slug: "provider-a",
                name: "Primary Relay",
                models: ["gpt-6.2-sol", "DeepSeek-V4.1-Flash"],
                isCurrent: true,
                isUserDefined: true,
                source: "user-config",
                authenticated: true,
                freeTier: false,
                featuredModels: nil,
                capabilities: ["gpt-6.2-sol": fullCap, "DeepSeek-V4.1-Flash": fullCap]
            ),
            ModelProviderGroup(
                slug: "provider-b",
                name: "Backup Relay",
                models: ["gpt-6.2-sol", "gemini-4-carbon"],
                isCurrent: false,
                isUserDefined: true,
                source: "user-config",
                authenticated: true,
                freeTier: false,
                featuredModels: nil,
                capabilities: ["gpt-6.2-sol": fullCap, "gemini-4-carbon": fullCap]
            )
        ]
        store.modelConfig.visibleModelKeys = [
            "nous::",
            "provider-a::gpt-6.2-sol",
            "provider-a::DeepSeek-V4.1-Flash",
            "provider-b::gpt-6.2-sol",
            "provider-b::gemini-4-carbon"
        ]
        store.modelConfig.showAllModels = false

        store.sessionList.sessions = [
            SessionSummary(id: "demo-1", title: "让路由器的 wg 放行 UDP", preview: "已完成核查", model: "gpt-6.2-sol", startedAt: now - 3600, lastActive: now - 120, messageCount: 6, toolCallCount: 11, inputTokens: 120000, outputTokens: 25000, isActive: false, cwd: "/srv/workspace/ops", pinned: true, unread: false, archived: false),
            SessionSummary(id: "demo-2", title: "巡检 | 每日 NAS 内存与磁盘水位", preview: "正在检查...", model: "DeepSeek-V4.1-Flash", startedAt: now - 7200, lastActive: now - 60, messageCount: 4, toolCallCount: 2, isActive: true, cwd: "/srv/workspace/ops", unread: false, running: true),
            SessionSummary(id: "demo-3", title: "配置 Nginx 反代与 WireGuard 路由", preview: "已更新", startedAt: now - 18000, lastActive: now - 18000, messageCount: 8, cwd: "/srv/workspace/ops", unread: true),
            SessionSummary(id: "demo-4", title: "检查 Docker 备份脚本执行结果", preview: "正常", startedAt: now - 36000, lastActive: now - 36000, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-5", title: "优化 SSD 缓存与定时清理任务", preview: "完成", startedAt: now - 54000, lastActive: now - 54000, messageCount: 5, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-6", title: "第六条会话（默认折叠）", preview: "折叠测试", startedAt: now - 86400, lastActive: now - 86400, messageCount: 3, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-7", title: "第七条会话（默认折叠）", preview: "折叠测试", startedAt: now - 172800, lastActive: now - 172800, messageCount: 2, cwd: "/srv/workspace/ops"),
            SessionSummary(id: "demo-8", title: "功能 | HermesGo iOS 15.4 适配", preview: "v0.3.0", startedAt: now - 40000, lastActive: now - 40000, messageCount: 10, cwd: "/srv/workspace/HermesGo", pinned: true),
            // Subagent child rows seeded solely to verify sidebar drawer filtering in XCUITest & screenshots
            SessionSummary(id: "demo-subagent-1", title: "Subagent | 后台分析子任务", preview: "delegated run", source: "subagent", model: "DeepSeek-V4.1-Flash", startedAt: now - 30, lastActive: now - 10, messageCount: 4, cwd: "/srv/workspace/ops", parentSessionId: "demo-1"),
            SessionSummary(id: "demo-subagent-2", title: "Subagent | 继承来源子代理", preview: "delegated child", source: "desktop", createdSource: "subagent", model: "DeepSeek-V4.1-Flash", startedAt: now - 25, lastActive: now - 5, messageCount: 3, cwd: "/srv/workspace/ops", parentSessionId: "demo-1")
        ]
        store.sessionList.expandedWorkspaces = ["ops"]
        store.sessionList.isFollowedSectionCollapsed = false
        store.sessionList.followRunningSessions = true
        store.sessionList.followUnreadSessions = true
        store.sessionList.unpinnedSessionIds = []
        store.sessionList.pinnedSessionIds = ["demo-1", "demo-8"]
        store.sessionList.runningSessionIds = ["demo-2"]
        store.sessionList.unreadSessionIds = ["demo-3"]

        store.modelConfig.cronJobs = [
            CronJobItem(
                id: "cron-1",
                name: "每日账单与流量日报",
                schedule: "0 9 * * *",
                prompt: "",
                script: "daily_report.py",
                enabled: true,
                paused: false,
                state: "scheduled",
                nextRunText: "12-18 09:00",
                lastRunText: "12-17 09:00",
                lastStatus: "success",
                repeatInfo: "3/65 次"
            ),
            CronJobItem(
                id: "cron-2",
                name: "磁盘健康 SMART 摘要",
                schedule: "0 9 * * 0",
                prompt: "汇总主存储阵列的 SMART 状态",
                script: nil,
                enabled: false,
                paused: true,
                state: "paused",
                nextRunText: nil,
                lastRunText: "12-13 09:00",
                lastStatus: "success",
                repeatInfo: nil
            )
        ]

        // Seed one demo bookmark for bookmark sheet inspection
        let bmRecord = BookmarkedMessageRecord(
            id: BookmarkedMessageRecord.makeId(serverId: demoServer.id.uuidString, sessionId: "demo-1", messageId: "m-2"),
            serverId: demoServer.id.uuidString,
            sessionId: "demo-1",
            sessionTitle: "让路由器的 wg 放行 UDP",
            messageId: "m-2",
            role: "assistant",
            snippet: "已放行 wg0 入站 UDP 51820 端口并验证握手，规则对比与链路验证命令汇总。",
            fullText: "已放行 wg0 入站 UDP 51820 端口并验证握手。",
            createdAt: now - 90
        )
        store.timeline.bookmarks = [bmRecord]

        if ProcessInfo.processInfo.arguments.contains("--uitest-long-chat") {
            store.sessionList.selectedSessionId = "demo-1"
            loadLongChatDemoMessages(into: store, count: 220)
            store.timeline.refreshBookmarkIdSet(forSessionId: "demo-1")
        } else if ProcessInfo.processInfo.arguments.contains("--uitest-chat") {
            store.sessionList.selectedSessionId = "demo-1"
            loadDemoMessages(into: store, for: "demo-1")
            store.timeline.refreshBookmarkIdSet(forSessionId: "demo-1")
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-streaming") {
            let started = Date().addingTimeInterval(-65)
            store.timeline.isStreaming = true
            store.timeline.activeTurnStartedAt = started
            if let sel = store.sessionList.selectedSessionId {
                store.sessionList.runningSessionIds.insert(sel)
            }
            store.timeline.messages.append(contentsOf: [
                ChatMessage(
                    id: "m-3",
                    role: .user,
                    text: "顺便帮我检查一下 WireGuard 隧道握手时间。",
                    timestamp: started
                ),
                ChatMessage(
                    id: "m-4",
                    role: .assistant,
                    text: "",
                    reasoning: "正在读取 wg0 接口最新握手时间与流量计数。",
                    toolCalls: [
                        ToolCallItem(id: "tc-live-1", name: "execute_code", argsSummary: "wg show wg0 latest-handshakes", rawArgs: "{}", status: .running)
                    ],
                    timestamp: started,
                    isStreaming: true,
                    startedAt: started
                ),
                ChatMessage(
                    id: "m-5",
                    role: .user,
                    text: "查完之后帮我把结果发一份摘要。",
                    timestamp: Date(),
                    sendStatus: .queued,
                    submissionId: "demo-queued-sub-1",
                    admissionId: "demo-adm-1"
                )
            ])
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-staged-image") {
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 180))
            let img = renderer.image { ctx in
                UIColor(red: 0.10, green: 0.12, blue: 0.18, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 180, height: 180))
                UIColor(red: 0.36, green: 0.55, blue: 0.95, alpha: 1).setFill()
                UIBezierPath(roundedRect: CGRect(x: 45, y: 45, width: 90, height: 90), cornerRadius: 20).fill()
            }
            store.composer.stagedImages = [StagedImageAttachment(image: img, serverPath: "/tmp/demo.jpg", isUploading: false)]
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-long-draft") {
            store.composer.setComposerTextSilently("""
            第一行：这是一段用于验证 iOS 15 输入框最大高度严格限制在 132pt 且不溢出上下边界的超长多行测试文本。
            第二行：当内容超过五六行后，输入框必须自动锁定在最大高度并在内部顺滑滚动。
            第三行：检查顶部圆角与底部工具栏按钮之间是否保留清晰间距，绝不能让文字画到输入框外侧。
            第四行：继续追加测试内容以模拟粘贴整段错误堆栈或长 Prompt 的真实场景。
            第五行：确认右侧自动折行且不会出现横向越界。
            第六行：最后一行验证滚动条与边界裁剪表现。
            """)
        }
        if ProcessInfo.processInfo.arguments.contains("--uitest-failed-send") {
            store.timeline.messages.append(ChatMessage(
                id: "m-failed-demo",
                role: .user,
                text: "请帮我拉取昨天的 nginx 错误日志并做统计。",
                timestamp: Date(),
                sendStatus: .failed,
                sendStatusDetail: "请求超时: prompt.submit",
                submissionId: "demo-sub-retry-1"
            ))
            store.timeline.pendingClarifies = [
                PendingClarifyRequest(
                    id: "clarify-demo-multi",
                    rpcId: nil,
                    promptId: "clarify-demo-multi",
                    executionGeneration: 1,
                    sessionId: "demo-1",
                    questions: [
                        ClarifyQuestionItem(
                            qid: "q-targets",
                            question: "需要检查哪些日志源？（可多选）",
                            choices: ["nginx error.log", "wireguard journal", "docker logs"],
                            multiSelect: true
                        )
                    ]
                )
            ]
        }
    }

    static func loadDemoMessages(into store: AppStore, for id: String) {
        let baseDate = Date().addingTimeInterval(-300)
        if id == "demo-2" {
            store.timeline.messages = [
                ChatMessage(id: "d2-1", role: .user, text: "检查一下今日 NAS 内存和磁盘水位。", timestamp: baseDate),
                ChatMessage(id: "d2-2", role: .assistant, text: "正在巡检存储池与容器内存占用，稍后汇总详细报告。", timestamp: baseDate.addingTimeInterval(5))
            ]
            store.timeline.usage = SessionUsage(model: store.modelConfig.currentModel, provider: store.modelConfig.currentProvider, turns: 1, calls: 2, totalTokens: 4200)
            store.timeline.hasMoreHistory = false
            return
        }

        store.timeline.usage = SessionUsage(
            model: store.modelConfig.currentModel,
            provider: store.modelConfig.currentProvider,
            turns: 2,
            calls: 14,
            inputTokens: 110_000,
            outputTokens: 35_000,
            totalTokens: 145_000,
            contextPercent: 18,
            cacheHitPct: 72,
            avgTPS: 128
        )

        var tools: [ToolCallItem] = []
        let samples: [(String, String)] = [
            ("execute_code", "from hermes_tools import check_wg_status"),
            ("vision_analyze", "请完整读出这张路由器配置截图中的端口规则"),
            ("vision_analyze", "请完整转录第二张防火墙规则列表"),
            ("read_file", "/srv/workspace/ops/README.md"),
            ("search_files", "wg0 udp 51820 firewall"),
            ("execute_code", "ssh router 'uci show firewall | grep wg'"),
            ("web_fetch", "https://example.com/docs/wireguard-udp"),
            ("edit_file", "/srv/workspace/ops/router.md"),
            ("execute_code", "ping -c 3 192.168.1.10"),
            ("read_file", "/etc/wireguard/wg0.conf"),
            ("tool_search", "queries=(network diagnostics)")
        ]
        for (i, pair) in samples.enumerated() {
            let sampleDiff: String? = (pair.0 == "edit_file") ? """
            --- a/srv/workspace/ops/router.md
            +++ b/srv/workspace/ops/router.md
            @@ -12,4 +12,5 @@
             # WireGuard Firewall Rules
            -option proto 'tcp'
            +option proto 'udp'
            +option dest_port '51820'
             option target 'ACCEPT'
            """ : nil
            tools.append(ToolCallItem(
                id: "tc-\(i)",
                name: pair.0,
                argsSummary: pair.1,
                rawArgs: "{\"input\": \"\(pair.1)\"}",
                status: .completed,
                durationSeconds: 0.35 + Double(i) * 0.1,
                summary: "执行完成",
                resultText: "OK: step \(i + 1) succeeded with clean output.",
                inlineDiff: sampleDiff,
                progressPercent: nil,
                progressMessage: nil
            ))
        }

        store.timeline.messages = [
            ChatMessage(
                id: "m-1",
                role: .user,
                text: "让路由器的 wg 放行 UDP，并整理成对比表。",
                timestamp: baseDate
            ),
            ChatMessage(
                id: "m-2",
                role: .assistant,
                text: """
                你抓得很准——如果任何一环指向你的桌面主机（`192.168.1.20`），主机一关机当然跑不了！

                是我上一条把**两种独立的玩法**挨着写，外加 `--host` 参数和**「NAS 本机」**的叫法容易让人看串。把这两个概念拆开一下就彻底清楚了：

                ## 1. 误会点一：`--host 192.168.1.10` 不是「指向台式机」，而是「绑定 NAS 自己的网卡」

                - [x] 已放行 `wg0` 入站 UDP `51820` 端口并验证握手
                - [ ] 后续可在 NAS 侧追加定时健康检查脚本

                > 链路验证：4G 抖动 → 路由变化 → 应用重连，完整快照见 [wg-rules.conf](MEDIA:/home/zhangwei/.hermes/cache/scratch/wg-rules.conf)

                ```bash
                # 验证 WireGuard 隧道与路由表
                wg show wg0 latest-handshakes
                ip route get 192.168.1.10 --brief
                ```

                ## 2. 规则对比

                | 区域 | 协议 | 状态 |
                | --- | --- | --- |
                | WAN → wg0 | UDP | 已放行 |
                | wg0 → LAN | ALL | 已放行 |
                | LAN → WAN | ALL | 默认允许 |
                """,
                reasoning: "先检查路由器防火墙配置与 WireGuard 接口状态，确认 UDP 入站规则是否生效，再汇总结果。",
                toolCalls: tools,
                timestamp: baseDate.addingTimeInterval(84),
                tokenCount: 145_000,
                durationSeconds: 84
            )
        ]
        store.timeline.hasMoreHistory = false
        store.timeline.hasSyncedCurrentSession = true
    }

    /// Seeds a 220-message conversation to stress-test `VirtualizedChatListView` cell reuse,
    /// instant bottom-landing without rendering offscreen cells, smooth upward fling, and
    /// `PROCESS_TOGGLE_Y delta=0.0` at 200+ messages.
    static func loadLongChatDemoMessages(into store: AppStore, count: Int = 220) {
        let total = max(20, count)
        let baseDate = Date().addingTimeInterval(-Double(total * 30))
        var list: [ChatMessage] = []
        list.reserveCapacity(total)

        for i in 1...(total - 2) {
            let ts = baseDate.addingTimeInterval(Double(i * 25))
            if i % 2 == 1 {
                list.append(ChatMessage(
                    id: "m-long-\(i)",
                    role: .user,
                    text: "第 \(i) 条压测提问：检查节点 #\(i) 的延迟、连接池与 SQLite WAL 写入耗时。",
                    timestamp: ts
                ))
            } else if i % 10 == 0 {
                list.append(ChatMessage(
                    id: "m-long-\(i)",
                    role: .assistant,
                    text: """
                    节点 #\(i) 巡检通过：平均 RTT **3.2 ms**，缓存命中率 `94%`。

                    ```swift
                    // Cell reuse benchmark #\(i)
                    let budgetMs = 8.3 // 120Hz frame budget
                    ```
                    """,
                    timestamp: ts,
                    tokenCount: 520 + i
                ))
            } else {
                list.append(ChatMessage(
                    id: "m-long-\(i)",
                    role: .assistant,
                    text: "第 \(i) 条回复：已核对 `wg0` 隧道与本地 SQLite 索引，所有指标正常，未触发额外重绘。",
                    timestamp: ts,
                    tokenCount: 310 + i
                ))
            }
        }

        let finalUserTs = baseDate.addingTimeInterval(Double((total - 1) * 25))
        list.append(ChatMessage(
            id: "m-long-\(total - 1)",
            role: .user,
            text: "这是第 \(total - 1) 条消息：汇总 220 条长对话虚拟化压测结果与核心指标。",
            timestamp: finalUserTs
        ))

        let tools: [ToolCallItem] = (0..<8).map { idx in
            ToolCallItem(
                id: "tc-long-\(idx)",
                name: idx % 2 == 0 ? "execute_code" : "read_file",
                argsSummary: "benchmark_step_\(idx + 1).sh --rows=\(total)",
                rawArgs: "{\"step\": \(idx + 1)}",
                status: .completed,
                durationSeconds: 0.25 + Double(idx) * 0.08,
                summary: "执行完成",
                resultText: "OK: step \(idx + 1) verified 220 rows.",
                inlineDiff: nil,
                progressPercent: nil,
                progressMessage: nil
            )
        }

        list.append(ChatMessage(
            id: "m-long-\(total)",
            role: .assistant,
            text: """
            已完成 **\(total) 条长对话** 虚拟化列表验证：

            ## 虚拟化关键指标

            | 项目 | 状态 | 目标值 |
            | --- | --- | --- |
            | 复用池 | UICollectionView | 仅实例化可见 Cell |
            | 锚点展开 | 零跳动 | delta = 0.0 |
            | 列表宽度 | 严格锁定 | 零横向漂移 |

            ```bash
            # 第 \(total) 条消息底部落点校验
            echo "virtualized_rows=\(total) status=ok"
            ```
            """,
            reasoning: "核对 220 条长对话的 Cell 复用池、首帧直接跳底策略以及向上锚点展开精度。",
            toolCalls: tools,
            timestamp: finalUserTs.addingTimeInterval(18),
            tokenCount: 168_400,
            durationSeconds: 18
        ))

        store.timeline.messages = list
        store.timeline.usage = SessionUsage(
            model: store.modelConfig.currentModel,
            provider: store.modelConfig.currentProvider,
            turns: total / 2,
            calls: 42,
            inputTokens: 128_000,
            outputTokens: 40_400,
            totalTokens: 168_400,
            contextPercent: 22,
            cacheHitPct: 81,
            avgTPS: 132
        )
        store.timeline.hasMoreHistory = false
        store.timeline.hasSyncedCurrentSession = true
    }
}

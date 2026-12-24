# AGENTS.md — HermesGo 工程规范与协作约定

本文件记录 **HermesGo** 与独立底座 **`AgentAppCore`** 长期生效的架构原则、iOS 15 兼容红线、协议约定、避坑清单与 CI 验证标准。跨会话开发均须遵守。

---

## 0. 语言与沟通习惯

- **默认简体中文**：无论是与用户沟通、汇报方案/进度，还是编写项目文档（如 `README.md`、`AGENTS.md`、说明注释等），均以**简体中文为主**（代码标识符、协议字段、API 名称等保留原样）。

---

## 1. 产品定位与不可违背的护栏

- **目标形态**：个人自用的 **iOS 15.0+ / iPadOS** 纯原生客户端，对接官方 **Hermes Agent** Web Gateway，以 **TrollStore（巨魔免签）IPA** 方式分发安装；底层通用能力沉淀为独立本地 Swift Package **`AgentAppCore`**，支撑后续多 Agent 统一客户端（`Agent-Hub`）。
- **零重型第三方依赖**：仅使用纯 Swift 与系统原生框架（`SwiftUI`、`UIKit`、`CoreAnimation`、`Network`、`WebKit`、`QuickLook`、`PhotosUI`、`Speech`、`UserNotifications`、`MetricKit`、`SQLite3`、`Security` 等）。禁止引入外部 SPM/CocoaPods 重型依赖，禁止内嵌 JS/WASM/ONNX 运行时，保持 IPA 体积紧凑（~2–4 MB）。
- **服务端零入侵**：直连官方 Hermes Gateway HTTP 与 `/api/ws` JSON-RPC 2.0 接口，不依赖自定义服务端插件或公网中转服务。
- **底座边界红线**：
  - `Packages/AgentAppCore/` 必须保持 **100% 后端无关**（零 `Hermes*` 类型或协议硬编码），所有需要外部访问的 API 与 `struct` 构造器必须显式声明 `public`。
  - `HermesGo/State/` 中的协调引擎与领域 Store 必须仅依赖 `AgentAppCore` 协议与模型（禁止直接引用 `HermesHTTPClient` / `HermesWebSocketClient` / `HermesHTTPError` / `HermesBackend`）。

---

## 2. 工程目录结构（XcodeGen / `project.yml`）

- `Packages/AgentAppCore/`：独立本地 Swift Package（iOS 15.0+，链接 `libsqlite3`）：
  - `Identity/`：宿主身份与存储命名空间配置（`AgentAppIdentity`，默认向后兼容 `"HermesGo"` 数据路径与 Keychain）。
  - `Models/`：多 Agent 协议边界与后端注册表（`AgentBackend`、`AgentBackendKind`、`AgentBackendRegistry`、`AgentBackendError`、`ServerProfile`、`AgentModels`、`ToolPayloadFormatter`）。
  - `Foundation/`：动态版本号（`AppVersion`）、共享日期格式化器（`DateFormatters`）、Keychain（`KeychainStore`）、日志与网络指标（`AppLogger` / `NetworkTelemetry` / `NetworkMetricsStore`）、崩溃诊断（`CrashDiagnostics`）。
  - `Storage/`：原生 WAL SQLite 本地缓存与书签（`LocalCacheDatabase`）、草稿与幂等发件箱（`LocalDraftOutboxStore`）、150 MB 磁盘 LRU + `ImageIO` 降采样缓存（`DiskImageCache`）。
  - `Capabilities/`：端侧语音输入（`SpeechInputManager`）、后台保活与通知栏快捷审批回包（`NotificationActionManager`）。
  - `Theme/`：设计 Token 与字体动效（`DesignTokens`）、深/浅色主题与触感（`AppTheme`）、圆形扩散切主题（`ThemeRevealAnimator`）。
  - `UI/`：零嵌套全屏抽屉手势（`NativeDrawerContainerView`）、8 色预算语法高亮与 Diff（`SyntaxHighlighter`）、内置浏览器与可插拔链接转写（`InAppBrowserView`）、鉴权远程图片（`AuthenticatedRemoteImageView`）、原生直接划词富文本（`SelectableRichTextView`）、多选相册/压缩/刚截图贴入与分享页（`MediaHelpers`）。
- `HermesGo/App/`：宿主入口装配（`HermesGoApp`，配置 `AgentAppIdentity` 并注册 `HermesBackend` 到 `AgentBackendRegistry`）与根部抽屉/iPad 横屏分栏容器（`RootContainerView`）。
- `HermesGo/Models/`：Hermes 专属 HTTP 响应 DTO（`HermesProtocolDTOs`）。
- `HermesGo/Networking/`：Hermes 协议适配器（`HermesBackend`、`HermesHTTPClient`、`HermesWebSocketClient`）。
- `HermesGo/State/`：7 个重绘隔离领域 Store（`AppPreferencesStore`、`AppNavigationStore`、`ConnectionStore`、`SessionListStore`、`ChatTimelineStore`、`ComposerStore`、`ModelConfigStore`）+ 薄总控 `AppStore` + 5 个单一职责运行引擎（`ConnectionCoordinator`、`StreamEventEngine`、`SessionSyncCoordinator`、`PromptExecutionPipeline`、`AgentControlCoordinator`）+ `DemoDataSeeder`。
- `HermesGo/Views/`：`Branding/`（`HermesLogoMark`）、`Chat/`（`ChatScreenView`、`ChatComposerSectionView`、`VirtualizedChatListView`、`MarkdownParser`、`MarkdownRendererView`、`ComposerOverlaysView`、`InteractionCardsView`）、`Sidebar/`（`SidebarDrawerView`、`BookmarksSheetView`）、`Settings/`（`SettingsView`、`NetworkReportView`）。
- `HermesGoTests/`：`AgentAppCore` 与宿主核心业务单元测试套件（`AgentAppCoreTests`、`HermesGoBusinessTests`）。
- `HermesGoUITests/`：自动化 XCUITest 与 12 张截图验收套件（`HermesGoSnapshotTests`）。

---

## 3. iOS 15.0 兼容性与 Swift 规范

- **严守 iOS 15.0 最低版本**：禁止无条件调用 iOS 16+ 独占 API（如 `NavigationStack`、`TextField(..., axis: .vertical)`、`.scrollDismissesKeyboard`、`.presentationDetents`、`ShareLink`、`AnyLayout`）。所有 iOS 16+ 增强能力必须使用 `@available(iOS 16.0, *)`（或 `16.1` / `17.0`）包裹并提供干净的 iOS 15 回退。
- **`AttributedString` 着色写法**：对 `AttributedString` 设置前景色一律使用 `.swiftUI.foregroundColor`（不要用裸 `.foregroundColor`），避免 iOS 15 上 Foundation/SwiftUI 命名歧义。
- **动态版本号**：统一通过 `AppVersion`（读取 `Bundle.main`）获取版本与构建号，禁止在 Swift 代码中硬编码版本字符串。
- **零编译警告**：保持 Debug、Release 与 `AgentAppCore` 编译均为 **0 Swift warnings**。

---

## 4. 已验证的 iOS 15 UI 与性能避坑清单（严禁回退）

1. **禁止嵌套 `UIHostingController`，禁止对侧边栏施加 `CGAffineTransform`**：
   - 保持零嵌套的 `RootContainerView` + `DrawerDragController` + `WindowDrawerPanInstaller`（`UIWindow` 级手势，侧边栏固定在 `x = 0`；iPad 横屏常驻双栏时自动禁用抽屉拖拽）。
   - `WindowDrawerPanInstaller` 的 `shouldBeRequiredToFailBy` 只协调 `sv.panGestureRecognizer`，且在禁用态或存在任意模态弹层（`presentedViewController != nil`）时必须立即返回 `false`。
   - 不要在动画 `ZStack` 中动态切换侧栏 `.accessibilityHidden` / `.allowsHitTesting`，避免 iOS 18 AX 命中缓存陈旧。
2. **长对话虚拟化与原生划词纪律**：
   - 保持 `VirtualizedChatListView`（`UICollectionView` + `AnchorPreservingChatLayout` + Cell 复用），严禁在 `HostingChatCell.viewDidLayoutSubviews()` 内反向调用 `setNeedsLayout()`（防止 CoreAnimation 死循环）。
   - 已完成回复连续文本合并为单个 `NSAttributedString` 交由 `SelectableRichTextView`（配单实例离屏测量 + `NSCache`）渲染实现原生直接划词复制；流式输出期间保持纯 SwiftUI `Text` 33ms 极速渲染。
   - 必须保住标准与 220 条长对话的 `PROCESS_TOGGLE_Y delta=0.0`（展开/折叠思考与工具步骤只能向上延展，正文起始 Y 坐标零跳动）。
   - 用户上滑翻看历史时，`message.complete` 绝不能强制拉回底部（坚持 `onlyIfPinned` 逻辑）。
   - 引用块（`blockquote`）左侧竖条必须用 `.overlay(alignment: .leading)` 绘制；输入框 `UITextView` 高度严格限制并裁剪在 `36...132pt`。
3. **无障碍标识符作用域**：
   - 如果容器 `VStack` 内部子按钮需要被 XCUITest 定位，不要把 `.accessibilityIdentifier` 挂在外层 `VStack` 上。

---

## 5. Hermes 协议与鉴权约定

- **本地/内网文件与图片链接转写**：
  - `MEDIA:/abs/path`、`@image:/abs/path`、`@file:/abs/path` 与 `file://` 链接统一经 `LinkResolver.fileDownloadURLBuilder`（Hermes 默认 `buildHermesDownloadURL`）转写为：
    `<serverBaseURL>/api/fs/download?path=<URL编码路径>&profile=<profile>&session_id=<sessionId>`
- **节点分支协议**：
  - Canonical Gateway 走 WS RPC `session.mutate`（`operation: "branch"`，携带 `expected_revision`、`expected_generation`、`through_message_id`，冲突自动 `session.resume` 重试）；Legacy 回退 `session.branch` / `session.branch_whole` / `session.branch_stored`。
- **同域鉴权同步**：
  - 访问当前服务器的请求（HTTP、远程图片、内置 `WKWebView` 与文件下载）均须携带登录会话 Cookie，并同步附带 `Authorization: Bearer <token>` 与 `X-Hermes-Session-Token: <token>`。
- **可靠性保障**：
  - 失败消息重试必须复用原 `submission_id` 保证服务端幂等。
  - 18s/35s 流式看门狗与切前台对账在等待审批（Approval）或提问（Clarify）期间必须暂停。

---

## 6. 构建、CI 与验收流程

- **工程生成与云端构建**：GitHub Actions（`.github/workflows/build-ipa.yml`，运行在 `macos-15`）在每次推送 `main` 时执行 `xcodegen generate`，产出免签 arm64 `HermesGo-iOS15-TrollStore.ipa` 并在 iOS 模拟器上跑完 `HermesGoTests` 与 `HermesGoUITests`。
- **推送前静态检查**：提交推送前须校验括号配平、`Info.plist` XML 合法性、无 iOS 16+ 独占 API 回归，以及 `AgentAppCore` 零 Hermes 耦合与 `public` API 完整。
- **推送后自查自审**：
  - 等待 `Build Unsigned IPA (iOS 15.0+ / TrollStore)` 与 `Simulator UI Verification & Screenshots` 两项任务全部通过。
  - 凡涉及 UI、排版、手势或架构大改，必须下载 `ui-screenshots` 产物包核对 `xcodebuild-uitest.log`（确认 **0 Swift warnings**、`HermesGoTests` 全绿、**`PROCESS_TOGGLE_Y ... delta=0.0`** 与 **`LONG_CHAT_PROCESS_TOGGLE_Y ... delta=0.0`**）并复核关键截图。
- **正式版本标签**：推送 `main` 会自动更新 `latest` 预发布 IPA；**未经用户真机验证确认，严禁提前创建或推送 `v*` 正式发布 tag**。

# AGENTS.md — HermesGo 工程规范与协作约定

本文件记录 **HermesGo** 长期生效的架构原则、iOS 15 兼容红线、Hermes 协议约定、避坑清单与 CI 验证标准。跨会话开发均须遵守。

---

## 0. 语言与沟通习惯

- **默认简体中文**：无论是与用户沟通、汇报方案/进度，还是编写项目文档（如 `README.md`、`AGENTS.md`、说明注释等），均以**简体中文为主**（代码标识符、协议字段、API 名称等保留原样）。

---

## 1. 产品定位与不可违背的护栏

- **目标形态**：个人自用的 **iOS 15.0+ / iPadOS** 纯原生客户端，对接官方 **Hermes Agent** Web Gateway，以 **TrollStore（巨魔免签）IPA** 方式分发安装。
- **零重型第三方依赖**：仅使用纯 Swift 与系统原生框架（`SwiftUI`、`UIKit`、`CoreAnimation`、`Network`、`WebKit`、`QuickLook`、`PhotosUI`、`MetricKit`、`SQLite3`、`Security` 等）。禁止引入外部 SPM/CocoaPods 重型依赖，禁止内嵌 JS/WASM/ONNX 运行时，保持 IPA 体积紧凑（~2–4 MB）。
- **服务端零入侵**：直连官方 Hermes Gateway HTTP 与 `/api/ws` JSON-RPC 2.0 接口，不依赖自定义服务端插件或公网中转服务。
- **未来可复用底座边界**：放在 `HermesGo/Core/` 目录下的模块必须保持**后端无关**（不直接耦合 Hermes 专属协议模型或 `AppStore` 内部细节），以便后续抽离为可复用的多 Agent iOS 底座（`AgentAppCore`）。

---

## 2. 工程目录结构（XcodeGen / `project.yml`）

- `HermesGo/App/`：应用入口（`HermesGoApp`）与根部抽屉/弹层编排（`RootContainerView`）。
- `HermesGo/Core/`：后端无关可复用基础组件——设计 Token 与字体动效（`DesignTokens`）、圆形扩散切主题（`ThemeRevealAnimator`）、零嵌套全屏抽屉手势（`NativeDrawerContainerView`）、带预算语法高亮与 Diff（`SyntaxHighlighter`）、内置浏览器与链接转写（`InAppBrowserView`）、鉴权远程图片视图（`AuthenticatedRemoteImageView`）、自由选字页（`SelectableTextView`）、本地草稿与幂等发件箱（`LocalDraftOutboxStore`）、多选相册/缩放/刚截图贴入（`MediaHelpers`）、崩溃与卡顿诊断（`CrashDiagnostics`）、共享日期格式化器（`DateFormatters`）以及动态版本号（`AppVersion`）。
- `HermesGo/Models/`：协议与领域模型（`HermesModels`、`ServerProfile`）。
- `HermesGo/Networking/`：HTTP 客户端（`HermesHTTPClient`）、JSON-RPC WebSocket 客户端（`HermesWebSocketClient`）、Keychain 封装（`KeychainStore`）、结构化日志与网络指标（`AppLogger`）。
- `HermesGo/State/`：应用状态层（`AppStore`，`v0.3.0+` 的首要拆分对象）。
- `HermesGo/Theme/`：基于 `DesignTokens` 的主题适配层（`AppTheme`）。
- `HermesGo/Views/`：`Chat/`（`ChatScreenView`、`NativeChatListView`、`MarkdownRendererView`、`ComposerOverlaysView`、`InteractionCardsView`）、`Sidebar/`（`SidebarDrawerView`）、`Settings/`（`SettingsView`、`NetworkReportView`）。
- `HermesGoUITests/`：自动化 XCUITest 与截图验收套件（`HermesGoSnapshotTests`）。

---

## 3. iOS 15.0 兼容性与 Swift 规范

- **严守 iOS 15.0 最低版本**：禁止无条件调用 iOS 16+ 独占 API（如 `NavigationStack`、`TextField(..., axis: .vertical)`、`.scrollDismissesKeyboard`、`.presentationDetents`、`ShareLink`、`AnyLayout`）。所有 iOS 16+ 增强能力必须使用 `@available(iOS 16.0, *)`（或 `16.1`）包裹并提供干净的 iOS 15 回退。
- **`AttributedString` 着色写法**：对 `AttributedString` 设置前景色一律使用 `.swiftUI.foregroundColor`（不要用裸 `.foregroundColor`），避免 iOS 15 上 Foundation/SwiftUI 命名歧义。
- **动态版本号**：统一通过 `AppVersion`（读取 `Bundle.main`）获取版本与构建号，禁止在 Swift 代码中硬编码版本字符串。
- **零编译警告**：保持 Debug 与 Release 编译均为 **0 Swift warnings**。

---

## 4. 已验证的 iOS 15 UI 与性能避坑清单（严禁回退）

1. **禁止嵌套 `UIHostingController`，禁止对侧边栏施加 `CGAffineTransform`**：
   - 将 `SidebarDrawerView` / `ChatScreenView` 包进嵌套 `UIHostingController` 或给宿主侧栏施加 `CGAffineTransform`，在 iOS 15 上会导致点击坐标左偏约 68pt，并引发切会话 ~1 秒明显卡顿。
   - 保持零嵌套的 `RootContainerView` + `DrawerDragController` + `WindowDrawerPanInstaller`（`UIWindow` 级手势，侧边栏固定在 `x = 0`）。
   - `WindowDrawerPanInstaller` 的 `shouldBeRequiredToFailBy` 只协调 `sv.panGestureRecognizer`（绝不拦截点击、长按或上下文菜单），且在禁用态或存在任意模态弹层（`presentedViewController != nil`）时必须立即返回 `false`。
2. **禁止在聊天列表中为每段 Markdown 实例化 `UITextView`**：
   - 每段创建一个 UIKit `UITextView` 会导致切会话卡顿 ~1 秒。
   - Markdown 正文与用户气泡保持纯 SwiftUI `Text` 极速渲染；部分文字自由选择统一通过消息长按菜单（「自由选择文字」）与底部 `字I` 按钮唤起 `SelectableTextSheet`。
3. **聊天滚动、锚点与流式渲染纪律**：
   - 必须保住 `PROCESS_TOGGLE_Y delta=0.0`（展开/折叠思考与工具步骤只能向上延展，正文起始 Y 坐标零跳动）。
   - 用户上滑翻看历史时，`message.complete` 绝不能强制拉回底部（坚持 `onlyIfPinned` 逻辑）。
   - 保持 33ms 增量合并节流、流式态绕过 `blockCache`/`inlineCache` 缓存、以及 300ms 阅读滚动冻结机制。
   - 引用块（`blockquote`）左侧竖条必须用 `.overlay(alignment: .leading)` 绘制（禁止在 `HStack` 里放无高度约束的 `RoundedRectangle`，否则 iOS 15 会把区块撑成整屏空白）。
   - 输入框 `UITextView` 高度严格限制并裁剪在 `36...132pt`，超长草稿在内部滚动，不得溢出卡片边界。
4. **无障碍标识符作用域**：
   - 如果容器 `VStack` 内部子按钮需要被 XCUITest 定位，不要把 `.accessibilityIdentifier` 挂在外层 `VStack` 上（应挂在叶子/合并子视图上，避免覆盖子控件标识）。

---

## 5. Hermes 协议与鉴权约定

- **本地/内网文件与图片链接转写**：
  - `MEDIA:/abs/path`、`@image:/abs/path`、`@file:/abs/path` 与 `file://` 链接统一经 `LinkResolver.buildHermesDownloadURL` 转写为：
    `<serverBaseURL>/api/fs/download?path=<URL编码路径>&profile=<profile>&session_id=<sessionId>`
  - 加载历史会话时，解析用户消息中的 `@image:/abs/path` 为鉴权图片附件展示，防止切会话后退化成纯路径文本。
  - Markdown 图片块（`![alt](MEDIA:...)` 及远程图）通过 `AuthenticatedRemoteImageView` 渲染，并支持全屏缩放与保存/分享。
- **同域鉴权同步**：
  - 访问当前 Hermes 服务器的请求（HTTP、远程图片、内置 `WKWebView` 与文件下载）均须携带登录会话 Cookie，并同步附带 `Authorization: Bearer <token>` 与 `X-Hermes-Session-Token: <token>`。
- **可靠性保障**：
  - 失败消息重试必须复用原 `submission_id` 保证服务端幂等。
  - WebSocket 跨线程共享状态一律加 `lock` 保护，RPC 超时任务在收到响应或断连时立即取消。
  - 18s/35s 流式看门狗与切前台对账在等待审批（Approval）或提问（Clarify）期间必须暂停，避免误判卡死。

---

## 6. 构建、CI 与验收流程

- **工程生成与云端构建**：GitHub Actions（`.github/workflows/build-ipa.yml`，运行在 `macos-15`）在每次推送 `main` 时执行 `xcodegen generate`，产出免签 arm64 `HermesGo-iOS15-TrollStore.ipa` 并在 iOS 模拟器上跑完 `HermesGoUITests`。
- **推送前静态检查**：提交推送前须校验括号配平、`Info.plist` XML 合法性，以及无 iOS 16+ 独占 API 回归。
- **推送后自查自审**：
  - 等待 `Build Unsigned IPA (iOS 15.0+ / TrollStore)` 与 `Simulator UI Verification & Screenshots` 两项任务全部通过。
  - 凡涉及 UI、排版或手势改动，必须下载 `ui-screenshots` 产物包逐张审图，并核对 `xcodebuild-uitest.log` 确认 **0 Swift warnings** 及 `PROCESS_TOGGLE_Y ... delta=0.0`。
- **正式版本标签**：推送 `main` 会自动更新 `latest` 预发布 IPA；**未经用户真机验证确认，严禁提前创建或推送 `v*` 正式发布 tag**。

# HermesGo

一款专为 **iOS 15.0+ / iPadOS** 打造的纯原生 SwiftUI [Hermes Agent](https://github.com/NousResearch/hermes-agent) 客户端，直连自托管 Hermes Web Gateway，**零第三方重型依赖、服务端零入侵**，支持 **TrollStore（巨魔免签）** 直接安装（IPA 体积约 2.4 MB）。

底层通用能力已抽离为独立本地 Swift Package **[`Packages/AgentAppCore`](Packages/AgentAppCore)**，采用多 Agent 后端注册表（`AgentBackendRegistry`）与重绘隔离的模块化架构，为后续扩展多后端（`Agent-Hub`）奠定稳固底座。

## 核心特性

- **独立可复用底座 `AgentAppCore`（iOS 15.0+）**：
  - 零外部 SPM/CocoaPods 重型依赖，无内嵌 JS/WASM/ONNX 运行时，兼容 iPhone（含 iOS 15.4 巨魔设备）与 iPad（横屏自适应双栏常驻布局）。
  - 后端无关设计：`AgentBackend` 协议与 `AgentBackendRegistry` 动态适配不同 `ServerProfile.backendKind`，应用层拆分为 7 个重绘隔离状态域 + 5 个单一职责运行引擎。
  - 圆形扩散切主题、OLED 深色字重降档补偿、4 档字号与字体风格实时预览、零嵌套 `UIWindow` 级全屏右滑抽屉手势。
- **长对话虚拟化 & 高效阅读**：
  - 基于 `UICollectionView` + `AnchorPreservingChatLayout` 的 iOS 15.0+ 长对话真虚拟化，200+ 条历史消息流畅滚动，展开/折叠思考与工具步骤严格保持正文零跳动（`delta = 0.0`）。
  - 完整 Markdown 渲染：8 色语法高亮代码块、全宽可横滑与全屏查看表格、Unified Diff 红绿着色、鉴权远程图片与 `MEDIA:`/`@image:` 内网下载转写、内置 `WKWebView` 浏览器。
  - 已完成回复正文（跨段落）、用户气泡、引用块、任务列表与代码块均支持原生直接长按划词选中复制。
- **本地 SQLite 离线持久化 & 可靠传输**：
  - 原生 `libsqlite3` WAL 模式本地缓存会话、最近历史、阅读锚点与消息收藏（冷启动秒开、断网离线可读），配合服务端游标/偏移向上分页加载更早历史。
  - 150 MB 磁盘 LRU 图片缓存与 `ImageIO` 缩略图降采样。
  - 每会话草稿自动保存、幂等发件箱（复用 `submission_id` 一键重试）、18s/35s 流式看门狗与切前台自动对账。
- **完整 Hermes Agent 协议交互**：
  - 直连官方 `/auth/password-login` + `/api/auth/ws-ticket` + `/api/ws` JSON-RPC 2.0，同域鉴权 Cookie / Bearer Token 自动同步。
  - 节点分支会话（每条 AI 回复底部一键从任意历史节点创建独立分支）、排队消息编辑/撤回、侧边栏新建会话乐观插入、模型/Provider 分组搜索与实时推理档位滑块、斜杠快捷指令、审批/Clarify 交互卡片、Cron 定时任务管理。
  - 原生设备端 `SFSpeechRecognizer` 语音输入；后台 ~30 秒保活窗口与通知栏「允许一次 / 本会话允许 / 拒绝」快捷审批回包。
- **安全与隐私**：密码与 Session Token 仅存于设备本地 iOS Keychain；日志与崩溃诊断自动脱敏。

## 安装与使用

1. 前往 [GitHub Releases](https://github.com/zwdotnet/HermesGo/releases) 下载最新正式版（或 [`latest`](https://github.com/zwdotnet/HermesGo/releases/download/latest/HermesGo-iOS15-TrollStore.ipa) 预发布构建）中的 `HermesGo-iOS15-TrollStore.ipa`。
2. 使用 **TrollStore（巨魔）**（或其他自签工具）安装到 iPhone / iPad。
3. 打开 App，填写自托管 Hermes Web 面板地址（例如 `http://192.168.x.x:9120`）与账号密码（或 Session Token），点击 **测试连通性** 后 **保存并连接**。

## 构建与 CI 验证

本仓库使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 管理工程配置（`project.yml`）。每次推送到 `main` 分支后，GitHub Actions（`macos-15`）会自动：
1. 生成工程并编译 unsigned arm64 Release `.app`，使用 `ldid` 伪签并打包为 `HermesGo-iOS15-TrollStore.ipa`，自动更新 `latest` 预发布版本。
2. 在 iOS 模拟器上运行 `HermesGoTests`（`AgentAppCore` 单元测试）与 `HermesGoUITests`（`--uitest-demo` 模式），核对 **0 Swift warnings** 与关键交互断言，并导出 12 张页面截图至 `ui-screenshots` Artifact。
3. 推送 `v*` 正式标签时自动发布对应的正式 GitHub Release。

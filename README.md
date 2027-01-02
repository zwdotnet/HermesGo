# HermesGo

一款专为 **iOS 15.0+ / iPadOS** 打造的纯原生 SwiftUI [Hermes Agent](https://github.com/NousResearch/hermes-agent) 客户端，直连自托管 Hermes Web Gateway，**零第三方重型依赖、服务端零入侵**，支持 **TrollStore（巨魔免签）** 直接安装（IPA 体积约 2.9 MB）。

底层通用能力已抽离为独立本地 Swift Package **[`Packages/AgentAppCore`](Packages/AgentAppCore)**，采用多 Agent 后端注册表（`AgentBackendRegistry`）与重绘隔离的模块化架构，为后续扩展多后端（`Agent-Hub`）奠定稳固底座。

## 核心特性

- **独立可复用底座 `AgentAppCore`（iOS 15.0+）**：
  - 零外部 SPM/CocoaPods 重型依赖，无内嵌 JS/WASM/ONNX 运行时，兼容 iPhone（含 iOS 15.4 巨魔设备）与 iPad（横屏自适应双栏常驻布局）。
  - 严格后端无关设计：`AgentBackend` 协议与 `AgentBackendRegistry` 按 `ServerProfile.backendKind` 显式路由（不静默回退未注册后端），链接转写（`LinkResolver.fileDownloadURLBuilder`）与会话标题规范化（`SessionSummary.displayTitleFormatter`）均由宿主注入；应用层拆分为 7 个重绘隔离状态域 + 5 个单一职责运行引擎。
  - 圆形扩散切主题、OLED 深色字重降档补偿、4 档字号与字体风格实时预览、零嵌套 `UIWindow` 级全屏右滑抽屉手势。
- **长对话虚拟化 & 高效阅读**：
  - 基于 `UICollectionView` + `AnchorPreservingChatLayout` 的 iOS 15.0+ 长对话真虚拟化，200+ 条历史消息流畅滚动，展开与折叠思考/工具步骤严格双向保持正文零跳动（`delta = 0.0`、`bodyDelta = 0.0`）。
  - 完整 Markdown 渲染：8 色语法高亮代码块、基于 TextKit 1 `InlineCodePillLayoutManager` 的多行折行行内代码圆角胶囊（基线对齐、严禁溢出到行尾或列表缩进区）、全宽可横滑与全屏查看表格、Unified Diff 红绿着色、严格同源鉴权远程图片与非持久化（`.nonPersistent()`）内置 `WKWebView` 浏览器。
  - 文件链接与历史消息净化：完整支持含括号与中文路径的 `MEDIA:` / `@file:` 文件卡片与行内链接一键鉴权下载和 `QuickLook` 预览分享；自动展示干净的 `文件名.扩展名`（记住本机上传的原始中文名），自动剥离服务端写入历史消息的 `--- Attached Context ---` 模型附带上下文，并将纯文件会话标题规范化为文件名。
  - 已完成回复正文（跨段落）、用户气泡、引用块、任务列表与代码块均支持原生直接长按划词选中复制；回复底栏配备一键复制、节点分支、收藏、自由选择文字（`字|`）及超 24 小时自动带 `MM月dd日` 前缀的时间戳。
- **本地 SQLite 离线持久化 & 可靠传输**：
  - 原生 `libsqlite3` WAL 模式本地缓存会话、历史切片、阅读锚点与消息收藏（支持 `historyRowId` 精准映射与事务级回滚）；超过 200 条长对话冷启动以完整分页检查点原子落盘，向上翻页零缺口续拉。
  - 150 MB 磁盘 LRU 图片缓存（后台解码与合并容量裁剪）与 `ImageIO` 缩略图降采样。
  - 每会话草稿自动保存（删会话不复活）、发件箱先同步落盘再清草稿并凭权威 `submission_id` 回执清理（幂等重试防漏发/误删与重复气泡）、18s/35s 流式看门狗与切前台自动对账。
- **完整 Hermes Agent 协议交互**：
  - 直连官方 `/auth/password-login` + `/api/auth/ws-ticket` + `/api/ws` JSON-RPC 2.0，基于 `(scheme, host, port)` 严格同源同步 Cookie / Bearer Token，跨源请求与 302 跨源跳转自动剥离凭据；支持连接代次隔离与真实 WebSocket 握手就绪确认。
  - 输入框支持拍照、相册多选（含原图/压缩开关）与「添加文件」上传挂载（`POST /api/chat/file-upload` + `file.attach`）。
  - 节点分支会话（从任意历史节点安全重定位创建独立分支）、精准区分「执行中」与「排队中」的提交状态及排队消息编辑/撤回、侧边栏顶部可折叠「关注会话」区块与全量管理页（支持运行中/未读自动关注、手动置顶关注与一键全部已读）、完整 `cwd` 路径分组消歧与多页会话续拉、自动屏蔽 `subagent` / `tool` 等委托子会话（保留用户分支）、会话级与全局默认模型显式区分、推理档位滑块、斜杠快捷指令、审批/Clarify 交互卡片（确认后消卡、失败留卡提示）、Cron 定时任务管理。
  - 强制纯端侧 `SFSpeechRecognizer` 语音输入（不支持离线识别的设备不静默上传云端）；后台 ~30 秒保活窗口与完成/提问（`clarify`）/需解锁身份核验的通知栏「允许一次 / 本会话允许 / 拒绝」快捷审批回包。
- **安全与隐私**：密码与 Session Token 仅存于设备本地 iOS Keychain（`SecItemUpdate` 原子更新，变更来源/账号时不复用旧密钥）；内置浏览器会话非持久化隔离；日志与崩溃诊断自动脱敏。

## 安装与使用

1. 前往 [GitHub Releases](https://github.com/zwdotnet/HermesGo/releases) 下载最新正式版（或 [`latest`](https://github.com/zwdotnet/HermesGo/releases/download/latest/HermesGo-iOS15-TrollStore.ipa) 预发布构建）中的 `HermesGo-iOS15-TrollStore.ipa`。
2. 使用 **TrollStore（巨魔）**（或其他自签工具）安装到 iPhone / iPad。
3. 打开 App，填写自托管 Hermes Web 面板地址（例如 `http://192.168.x.x:9120`）与账号密码（或 Session Token），点击 **测试连通性** 后 **保存并连接**。

## 构建与 CI 验证

本仓库使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 管理工程配置（`project.yml`）。每次推送到 `main` 分支、推送 `v*` 正式标签或通过 `workflow_dispatch` 手动触发构建后，GitHub Actions（默认 `macos-15`，支持按需切换 `macos-15-intel` / `macos-26`）会自动执行全链路门禁验证：
1. 生成工程并编译 unsigned arm64 Release `.app`，严格校验 **0 Swift warnings**（非正式构建在设置页显示构建号，`v*` 正式版自动隐藏构建号），使用 `ldid`（或 `codesign` ad-hoc）伪签并打包为 `HermesGo-iOS15-TrollStore.ipa`。
2. 在 iOS 模拟器上运行 `HermesGoTests`（覆盖 `AgentAppCore` 与宿主核心业务的 40 项单元测试）与 `HermesGoUITests`（`--uitest-demo` 模式），硬门禁核对 Debug/Tests **0 Swift warnings**、标准与 220 条长对话展开/折叠 4 项双向零跳动指标（`delta = 0.0`）、中间节点分支、排队撤回、关注会话及 iPhone/iPad 侧栏屏蔽 `subagent` 断言，并导出 14 张 iPhone 基准截图与 iPad 横屏双栏截图（`13_ipad_landscape_split.png`）至 `ui-screenshots` Artifact。
3. 仅当 Release 构建与模拟器单测/UI 验收全部通过后，独立的 `publish-release` 任务才会自动更新 `latest` 预发布版本（`main` 分支，带 HEAD 防覆盖校验）或发布对应的 `v*` 正式 GitHub Release。

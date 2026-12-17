# HermesGo

一款专为 **iOS 15.0+** 打造的纯原生 SwiftUI [Hermes Agent](https://github.com/NousResearch/hermes-agent) 手机客户端，直连自托管 Hermes Web/Dashboard 服务，无需公网中转或额外服务端插件，适合搭配 WireGuard / Tailscale / 局域网与 **TrollStore（巨魔）** 使用。

## 特性

- **原生兼容 iOS 15.0+**：纯 SwiftUI（无 iOS 16+ 独占 API，零第三方重型依赖），完美支持 iOS 15.4 巨魔安装。
- **直连官方 Hermes Gateway**：直接对接 Hermes 1.0+ 内置 Web 面板接口（`/auth/password-login` + `/api/auth/ws-ticket` + `/api/ws` JSON-RPC 2.0），服务端零入侵。
- **丝滑暗黑极客 UI**：
  - 侧边栏抽屉：按工作区折叠会话、实时毫秒延迟与绿点信号条、搜索、置顶、重命名、归档与删除。
  - 流式对话：智能贴底滚动、Markdown 渲染（标题、列表、代码块一键复制、表格横向滑动与全屏查看）、思考过程与工具调用折叠卡片。
  - 交互浮层：输入框上方弹出式模型搜索切换器（按 Provider 分组）、`+` 拍照/选图与快捷斜杠指令（`/compact`、`/new`、`/status`、`/cron`、`/export`）、权限模式切换菜单。
  - 实时遥测栏：底部展示轮次、步数、生成速度（tok/s）、Token 总量、缓存命中率与上下文占比圆环。
  - 服务端交互卡片：支持危险命令/目录/网络审批卡片（仅本次 / 本会话 / 始终允许 / 拒绝）与 Clarify 提问卡片。
  - 定时任务（Cron）：查看、暂停/恢复与手动触发 NAS 定时任务。
- **安全存储**：密码与 Token 仅保存在设备本地 iOS Keychain。

## 使用方式

1. 从 GitHub Actions 最新成功构建下载 **`HermesGo-IPA`** 中的 `HermesGo-iOS15-TrollStore.ipa`。
2. 使用 **TrollStore（巨魔）**（或其他自签工具）安装到 iPhone / iPad。
3. 打开 App，填写你的 Hermes Web 面板地址（例如 `http://192.168.x.x:9120`）与 Dashboard 登录账号密码（或 Session Token），点击 **测试连通性** 后 **保存并连接**。

## 本地/云端构建

本仓库使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 管理工程配置（`project.yml`），推送到 `main` 分支后 GitHub Actions 会自动：
1. 在 `macos-15` 上编译 unsigned arm64 Release `.app` 并打包为 `HermesGo-iOS15-TrollStore.ipa`。
2. 在 iOS 模拟器上运行 `HermesGoUITests`（`--uitest-demo` 模式），自动截取核心页面 PNG 上传到 `ui-screenshots` Artifact。

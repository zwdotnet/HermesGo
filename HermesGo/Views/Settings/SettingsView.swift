import AgentAppCore
import SwiftUI

// MARK: - Grouped Rounded-Card Settings Screen

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @EnvironmentObject var connection: ConnectionStore
    @EnvironmentObject var telemetry: NetworkTelemetry
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var cacheSizeText: String = ""
    @State private var showClearCacheConfirm: Bool = false

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        NavigationView {
            ZStack {
                theme.groupedBackground.ignoresSafeArea()
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 22) {
                        settingsGroup(title: "设备") {
                            NavigationLink(destination: ServerManagementView()) {
                                settingsRow(
                                    icon: "server.rack",
                                    title: "设备管理",
                                    subtitle: "\(connection.servers.count) 台已保存主机 · 添加、切换与配置",
                                    showChevron: true
                                )
                            }
                            .buttonStyle(.plain)

                            groupDivider

                            NavigationLink(destination: CronJobsContentView()) {
                                settingsRow(
                                    icon: "clock.arrow.2.circlepath",
                                    title: "定时任务",
                                    subtitle: "查看、暂停恢复与手动触发定时任务",
                                    showChevron: true
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        settingsGroup(title: "外观与排版") {
                            HStack(spacing: 14) {
                                iconTile("paintbrush")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("主题模式")
                                        .font(theme.font(16, weight: .medium, scalable: false))
                                        .foregroundColor(theme.textPrimary)
                                    Text("当前：\(preferences.colorSchemePreference.displayName)")
                                        .font(.system(size: 13))
                                        .foregroundColor(theme.textSecondary)
                                }
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { preferences.colorSchemePreference },
                                    set: { newValue in
                                        guard newValue != preferences.colorSchemePreference else { return }
                                        Haptic.selection()
                                        ThemeRevealAnimator.shared.reveal(from: nil) {
                                            preferences.colorSchemePreference = newValue
                                        }
                                    }
                                )) {
                                    ForEach(AppColorSchemePreference.allCases) { pref in
                                        Text(pref.displayName).tag(pref)
                                    }
                                }
                                .pickerStyle(.menu)
                                .accentColor(theme.accent)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)

                            groupDivider

                            // 4-step AI-HUB font scale selector + live preview
                            VStack(alignment: .leading, spacing: 12) {
                                HStack(spacing: 14) {
                                    iconTile("textformat.size")
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("对话字号")
                                            .font(theme.font(16, weight: .medium, scalable: false))
                                            .foregroundColor(theme.textPrimary)
                                        Text("正文 \(String(format: "%.1f", theme.scaled(16))) pt · 四档比例调节")
                                            .font(.system(size: 13))
                                            .monospacedDigit()
                                            .foregroundColor(theme.textSecondary)
                                    }
                                    Spacer()
                                }

                                HStack(spacing: 6) {
                                    ForEach(FontScaleLevel.allCases) { level in
                                        let active = (preferences.fontScaleLevel == level)
                                        Button {
                                            Haptic.selection()
                                            withAnimation(MotionCurves.control) {
                                                preferences.fontScaleLevel = level
                                            }
                                        } label: {
                                            Text(level.displayName)
                                                .font(.system(size: 13, weight: active ? .semibold : .regular))
                                                .foregroundColor(active ? .white : theme.textSecondary)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 7)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                        .fill(active ? theme.accent : theme.surfaceElevated)
                                                )
                                                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        }
                                        .buttonStyle(PressScaleButtonStyle())
                                        .accessibilityIdentifier("settings_font_scale_\(level.rawValue)")
                                    }
                                }

                                // Live miniature typography preview card
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("排版预览 · HermesGo")
                                        .font(theme.font(15, weight: .semibold))
                                        .foregroundColor(theme.textPrimary)
                                    Text("深色 OLED 降档字重让中英混排与 128 tok/s 数据更锐利、长时间阅读不发胖。")
                                        .font(theme.font(16))
                                        .monospacedDigit()
                                        .lineSpacing(theme.lineSpacing(5))
                                        .foregroundColor(theme.textPrimary)
                                    Text(CodeSyntaxHighlighter.highlight(
                                        code: "let fps = 120 // 原生 120Hz 渲染",
                                        language: "swift",
                                        isDark: theme.isDark
                                    ))
                                    .font(.system(size: max(11.5, theme.scaled(13)), design: .monospaced))
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(theme.background)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .stroke(theme.border, lineWidth: 0.6)
                                            )
                                    )
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(theme.sunken)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(theme.border, lineWidth: 0.7)
                                        )
                                )
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)

                            groupDivider

                            HStack(spacing: 14) {
                                iconTile("textformat")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("正文字体")
                                        .font(theme.font(16, weight: .medium, scalable: false))
                                        .foregroundColor(theme.textPrimary)
                                    Text("代码块保持等宽字体")
                                        .font(.system(size: 13))
                                        .foregroundColor(theme.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Picker("", selection: $preferences.fontStyle) {
                                    ForEach(AppFontStyle.allCases) { style in
                                        Text(style.displayName).tag(style)
                                    }
                                }
                                .pickerStyle(.menu)
                                .accentColor(theme.accent)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)

                            groupDivider

                            toggleRow(
                                icon: "moon.stars",
                                title: "OLED 暗色字重降档",
                                subtitle: "深色减轻一档笔画，文字更锐利",
                                isOn: $preferences.oledWeightStepDown
                            )
                        }

                        settingsGroup(title: "通知、输入与屏幕") {
                            toggleRow(
                                icon: "bell.badge",
                                title: "后台通知与审批回包",
                                subtitle: "切出 App 约 30 秒内推送完成、提问与快捷审批",
                                isOn: Binding(
                                    get: { preferences.backgroundNotificationsEnabled },
                                    set: { enabled in
                                        Task { await store.setBackgroundNotificationsEnabled(enabled) }
                                    }
                                )
                            )

                            groupDivider

                            toggleRow(
                                icon: "sun.max",
                                title: "屏幕常亮",
                                subtitle: "使用时保持不自动熄屏",
                                isOn: $preferences.keepScreenAwake
                            )

                            groupDivider

                            toggleRow(
                                icon: "return",
                                title: "回车发送",
                                subtitle: "按下键盘回车键直接发送消息",
                                isOn: $preferences.enterToSend
                            )
                        }

                        settingsGroup(title: "诊断与缓存") {
                            NavigationLink(destination: NetworkReportContentView()) {
                                settingsRow(
                                    icon: "waveform.path.ecg",
                                    title: "网络报告",
                                    subtitle: "成功率、延迟抖动、按天统计与实时测速",
                                    showChevron: true
                                )
                            }
                            .buttonStyle(.plain)

                            groupDivider

                            NavigationLink(destination: DiagnosticLogView()) {
                                settingsRow(
                                    icon: "doc.text.magnifyingglass",
                                    title: "运行与崩溃日志",
                                    subtitle: "查看、复制与导出脱敏日志及崩溃堆栈（支持巨魔/文件提取）",
                                    showChevron: true
                                )
                            }
                            .buttonStyle(.plain)

                            groupDivider

                            Button {
                                Haptic.light()
                                showClearCacheConfirm = true
                            } label: {
                                settingsRow(
                                    icon: "internaldrive",
                                    title: "清理离线缓存",
                                    subtitle: cacheSizeText.isEmpty ? "本地 SQLite 会话与图片缓存（保留收藏）" : "当前占用 \(cacheSizeText) · 清理后保留消息收藏",
                                    showChevron: false
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        settingsGroup(title: "关于与连接") {
                            settingsRow(
                                icon: "info.circle",
                                title: "HermesGo \(AppVersion.settingsDisplayString)",
                                subtitle: aboutSubtitle,
                                showChevron: false,
                                titleAccessibilityIdentifier: "settings_version_title"
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Haptic.light()
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(theme.accent)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            refreshCacheSize()
        }
        .alert("清理离线缓存？", isPresented: $showClearCacheConfirm) {
            Button("清理", role: .destructive) {
                store.clearLocalCache()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    refreshCacheSize()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空本地 SQLite 历史缓存与图片磁盘缓存，已收藏的消息书签会保留。")
        }
    }

    private func refreshCacheSize() {
        let total = LocalCacheDatabase.shared.databaseFileSizeBytes() + DiskImageCache.shared.diskUsageBytes()
        cacheSizeText = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
    }

    private var aboutSubtitle: String {
        let ver = connection.serverVersion.isEmpty ? "未连接" : "v\(connection.serverVersion)"
        let lat = telemetry.latencyMs.map { " · \($0) ms" } ?? ""
        return "iOS 15+ 原生客户端 · 后端 \(ver)\(lat)"
    }

    private var groupDivider: some View {
        Divider()
            .background(theme.divider)
            .padding(.leading, 68)
    }

    private func settingsGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(theme.textSecondary)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(theme.surface)
            )
        }
    }

    private func iconTile(_ name: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(theme.surfaceElevated)
            Image(systemName: name)
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(theme.accent)
        }
        .frame(width: 38, height: 38)
    }

    private func settingsRow(
        icon: String,
        title: String,
        subtitle: String,
        showChevron: Bool,
        titleAccessibilityIdentifier: String? = nil
    ) -> some View {
        HStack(spacing: 14) {
            iconTile(icon)
            VStack(alignment: .leading, spacing: 3) {
                if let titleAccessibilityIdentifier = titleAccessibilityIdentifier {
                    Text(title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .accessibilityIdentifier(titleAccessibilityIdentifier)
                } else {
                    Text(title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                }
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    private func toggleRow(icon: String, title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 14) {
            iconTile(icon)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: theme.onlineGreen))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

// MARK: - Server Management List

private enum ServerEditorModal: Identifiable {
    case add
    case edit(ServerProfile)

    var id: String {
        switch self {
        case .add: return "add"
        case .edit(let p): return "edit-\(p.id.uuidString)"
        }
    }

    var profile: ServerProfile? {
        switch self {
        case .add: return nil
        case .edit(let p): return p
        }
    }
}

struct ServerManagementView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var connection: ConnectionStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeEditorModal: ServerEditorModal? = nil

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        ZStack {
            theme.groupedBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 12) {
                    if connection.servers.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 36))
                                .foregroundColor(theme.textTertiary)
                            Text("还没有添加 Hermes 主机")
                                .font(.system(size: 15))
                                .foregroundColor(theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                    } else {
                        ForEach(connection.servers) { server in
                            let isActive = server.id == connection.activeServerId
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(isActive && connection.connectionState.isConnected ? theme.onlineGreen : theme.textTertiary.opacity(0.4))
                                    .frame(width: 9, height: 9)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(server.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(theme.textPrimary)
                                    Text(server.baseURLString)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundColor(theme.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("编辑") {
                                    activeEditorModal = .edit(server)
                                }
                                .font(.system(size: 13))
                                .foregroundColor(theme.accent)
                                .buttonStyle(.plain)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 14).fill(theme.surface))
                            .onTapGesture {
                                if !store.isDemoMode {
                                    Task { await store.connect(to: server, userInitiated: true) }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(16)
            }
        }
        .navigationTitle("设备管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    activeEditorModal = .add
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(item: $activeEditorModal) { modal in
            ServerSetupView(editingProfile: modal.profile)
                .environmentObject(store)
                .environmentObject(preferences)
                .environmentObject(connection)
        }
    }
}

// MARK: - Server Setup / Login Sheet

struct ServerSetupView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentationMode) private var presentationMode

    let editingProfile: ServerProfile?

    @State private var name: String = "我的 NAS"
    @State private var baseURL: String = ""
    @State private var authMode: ServerAuthMode = .password
    @State private var username: String = ""
    @State private var secret: String = ""
    @State private var profileName: String = ""
    @State private var backendKind: AgentBackendKind = .hermes
    @State private var isTesting: Bool = false
    @State private var testResultText: String?
    @State private var testSucceeded: Bool = false

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        NavigationView {
            ZStack {
                theme.groupedBackground.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(spacing: 10) {
                            HermesLogoMark(size: 56)
                            Text("连接 Hermes Gateway")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundColor(theme.textPrimary)
                            Text("直连局域网 / WireGuard 内网的 Hermes Web 面板端口")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)

                        fieldGroup(title: "基本配置") {
                            labeledInput("主机名称", placeholder: "例如：HomeNAS", text: $name)
                            Divider().background(theme.divider)
                            labeledInput("服务地址", placeholder: "http://192.168.x.x:9120", text: $baseURL, isURL: true)
                        }

                        fieldGroup(title: "身份认证") {
                            Picker("认证方式", selection: $authMode) {
                                ForEach(ServerAuthMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .padding(12)

                            if authMode == .password {
                                Divider().background(theme.divider)
                                labeledInput("用户名", placeholder: "Dashboard 登录用户名", text: $username, isURL: true)
                                Divider().background(theme.divider)
                                labeledSecure(
                                    "密码",
                                    placeholder: editingProfile == nil
                                        ? "Dashboard 登录密码"
                                        : (canReuseExistingSecret ? "留空保持原密码" : "已更改地址或账号，请重新输入"),
                                    text: $secret
                                )
                            } else if authMode == .bearerToken {
                                Divider().background(theme.divider)
                                labeledSecure(
                                    "Token",
                                    placeholder: (editingProfile != nil && canReuseExistingSecret)
                                        ? "留空保持原 Token"
                                        : "Hermes Session Token",
                                    text: $secret
                                )
                            }
                        }

                        fieldGroup(title: "高级（可选）") {
                            if store.backendRegistry.supportedKinds().count > 1 || backendKind != .hermes {
                                HStack {
                                    Text("后端协议")
                                        .font(.system(size: 14.5))
                                        .foregroundColor(theme.textSecondary)
                                        .frame(width: 82, alignment: .leading)
                                    Spacer()
                                    Picker("", selection: $backendKind) {
                                        let kinds = store.backendRegistry.supportedKinds()
                                        ForEach(kinds.isEmpty ? AgentBackendKind.allCases : kinds) { kind in
                                            Text(kind.displayName).tag(kind)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .accentColor(theme.accent)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                Divider().background(theme.divider)
                            }
                            labeledInput("Profile 名称", placeholder: "留空使用默认 profile", text: $profileName, isURL: true)
                        }

                        if let res = testResultText {
                            HStack(spacing: 8) {
                                Image(systemName: testSucceeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundColor(testSucceeded ? theme.onlineGreen : theme.dangerRed)
                                Text(res)
                                    .font(.system(size: 13))
                                    .foregroundColor(testSucceeded ? theme.onlineGreen : theme.dangerRed)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12).fill(theme.surface))
                        }

                        HStack(spacing: 12) {
                            Button {
                                runTest()
                            } label: {
                                HStack {
                                    if isTesting { ProgressView().scaleEffect(0.8) }
                                    Text("测试连通性")
                                        .font(.system(size: 15, weight: .semibold))
                                }
                                .foregroundColor(theme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(RoundedRectangle(cornerRadius: 12).fill(theme.surfaceElevated))
                            }
                            .buttonStyle(.plain)
                            .disabled(isTesting || baseURL.trimmingCharacters(in: .whitespaces).isEmpty)

                            Button {
                                saveAndConnect()
                            } label: {
                                Text("保存并连接")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(theme.accent))
                            }
                            .buttonStyle(.plain)
                            .disabled(baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                        }

                        if let existing = editingProfile {
                            Button(role: .destructive) {
                                store.deleteServer(existing)
                                presentationMode.wrappedValue.dismiss()
                            } label: {
                                Text("删除此主机")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(theme.dangerRed)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
            .navigationTitle(editingProfile == nil ? "添加主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if let p = editingProfile {
                name = p.name
                baseURL = p.baseURLString
                authMode = p.authMode
                username = p.username
                profileName = p.profileName
                backendKind = p.backendKind
            }
        }
    }

    private func buildProfile() -> ServerProfile {
        ServerProfile(
            id: editingProfile?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Hermes NAS" : name,
            baseURLString: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            profileName: profileName.trimmingCharacters(in: .whitespacesAndNewlines),
            backendKind: backendKind
        )
    }

    private var canReuseExistingSecret: Bool {
        buildProfile().canReuseStoredSecret(from: editingProfile)
    }

    private func resolveEffectiveSecret(for profile: ServerProfile) -> String {
        if !secret.isEmpty {
            return secret
        }
        if profile.canReuseStoredSecret(from: editingProfile) {
            return KeychainStore.load(forKey: profile.keychainSecretKey) ?? ""
        }
        return ""
    }

    private func runTest() {
        let profile = buildProfile()
        let effectiveSecret = resolveEffectiveSecret(for: profile)
        if editingProfile != nil && profile.authMode != .none && secret.isEmpty && !profile.canReuseStoredSecret(from: editingProfile) {
            testSucceeded = false
            testResultText = "服务地址、认证方式或用户名已变更，请重新输入凭据后再测试"
            return
        }
        isTesting = true
        testResultText = nil
        Task {
            defer { isTesting = false }
            do {
                let res = try await store.testConnection(profile: profile, secret: effectiveSecret)
                testSucceeded = true
                testResultText = "连接成功 · Hermes \(res.version) · 延迟 \(res.latencyMs) ms"
            } catch {
                testSucceeded = false
                testResultText = error.localizedDescription
            }
        }
    }

    private func saveAndConnect() {
        let profile = buildProfile()
        store.saveServer(profile, secret: secret, connectImmediately: true)
        presentationMode.wrappedValue.dismiss()
    }

    private func fieldGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(theme.textSecondary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(theme.surface))
        }
    }

    private func labeledInput(_ label: String, placeholder: String, text: Binding<String>, isURL: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14.5))
                .foregroundColor(theme.textSecondary)
                .frame(width: 82, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.system(size: 14.5))
                .foregroundColor(theme.textPrimary)
                .autocapitalization(isURL ? .none : .words)
                .disableAutocorrection(isURL)
                .keyboardType(isURL ? .URL : .default)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func labeledSecure(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14.5))
                .foregroundColor(theme.textSecondary)
                .frame(width: 82, alignment: .leading)
            SecureField(placeholder, text: text)
                .font(.system(size: 14.5))
                .foregroundColor(theme.textPrimary)
                .autocapitalization(.none)
                .disableAutocorrection(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

// MARK: - Cron Jobs Management Sheet (Full-Width ZStack Background Fix for iOS 15)

struct CronJobsView: View {
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            CronJobsContentView()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { presentationMode.wrappedValue.dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}

struct CronJobsContentView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var modelConfig: ModelConfigStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        ZStack {
            theme.groupedBackground.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    if modelConfig.isLoadingCron && modelConfig.cronJobs.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                    } else if modelConfig.cronJobs.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "clock")
                                .font(.system(size: 34))
                                .foregroundColor(theme.textTertiary)
                            Text("暂无定时任务")
                                .font(.system(size: 14.5))
                                .foregroundColor(theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                    } else {
                        ForEach(modelConfig.cronJobs) { job in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .top, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(job.name)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundColor(theme.textPrimary)
                                        HStack(spacing: 8) {
                                            Text(job.schedule)
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundColor(theme.accent)
                                            if let rep = job.repeatInfo {
                                                Text(rep)
                                                    .font(.system(size: 11.5))
                                                    .foregroundColor(theme.textTertiary)
                                            }
                                            Text(job.paused ? "已暂停" : "运行中")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundColor(job.paused ? theme.textTertiary : theme.onlineGreen)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Capsule().fill(job.paused ? theme.surfaceElevated : theme.onlineGreen.opacity(0.14)))
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Toggle("", isOn: Binding(
                                        get: { !job.paused },
                                        set: { _ in Task { await store.toggleCronJob(job) } }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(SwitchToggleStyle(tint: theme.onlineGreen))
                                }

                                if let script = job.script, !script.isEmpty {
                                    HStack(spacing: 5) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 11.5))
                                        Text(script)
                                            .font(.system(size: 12.5, design: .monospaced))
                                            .lineLimit(1)
                                    }
                                    .foregroundColor(theme.textSecondary)
                                } else if !job.prompt.isEmpty {
                                    Text(job.prompt)
                                        .font(.system(size: 13))
                                        .foregroundColor(theme.textSecondary)
                                        .lineLimit(2)
                                }

                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        if let next = job.nextRunText {
                                            Text("下次：\(next)")
                                                .font(.system(size: 11.5))
                                                .foregroundColor(theme.textTertiary)
                                        }
                                        if let last = job.lastRunText {
                                            let st = job.lastStatus.map { " (\($0))" } ?? ""
                                            Text("上次：\(last)\(st)")
                                                .font(.system(size: 11.5))
                                                .foregroundColor(theme.textTertiary)
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        Task { await store.triggerCronJob(job) }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 10))
                                            Text("立即运行")
                                                .font(.system(size: 12.5, weight: .medium))
                                        }
                                        .foregroundColor(theme.textPrimary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(theme.surfaceElevated))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(theme.surface))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(16)
            }
        }
        .navigationTitle("定时任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await store.refreshCronJobs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            Task { await store.refreshCronJobs() }
        }
    }
}

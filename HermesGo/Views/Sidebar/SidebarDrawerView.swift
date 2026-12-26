import AgentAppCore
import SwiftUI

struct SidebarDrawerView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var sessionList: SessionListStore
    @EnvironmentObject var connection: ConnectionStore
    @EnvironmentObject var navigation: AppNavigationStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    let drawerWidth: CGFloat

    @State private var isSearchVisible: Bool = false
    @State private var renamingSession: SessionSummary?
    @State private var renameDraft: String = ""
    @State private var showRenameSheet: Bool = false
    @State private var sessionPendingDelete: SessionSummary?
    @State private var themeToggleCenter: CGPoint = .zero

    private let maxVisibleSessionsPerFolder = 5

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab switcher: 工作区 | 已归档 + search, bookmarks & cron
            HStack(spacing: 12) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in
                    Button {
                        Haptic.selection()
                        withAnimation(MotionCurves.swift) {
                            store.setSidebarTab(tab)
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(theme.font(15.5, weight: navigation.sidebarTab == tab ? .semibold : .regular, scalable: false))
                            .foregroundColor(navigation.sidebarTab == tab ? theme.accent : theme.textSecondary)
                    }
                    .buttonStyle(PressScaleButtonStyle())

                    if tab == .active {
                        Rectangle()
                            .fill(theme.divider)
                            .frame(width: 1, height: 14)
                    }
                }

                Spacer()

                HStack(spacing: 4) {
                    Button {
                        Haptic.light()
                        withAnimation(isSearchVisible ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                            isSearchVisible.toggle()
                            if !isSearchVisible { sessionList.sessionSearchText = "" }
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15.5, weight: .regular))
                            .foregroundColor(isSearchVisible ? theme.accent : theme.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.sidebarBackground))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptic.light()
                        navigation.isBookmarksPresented = true
                    } label: {
                        Image(systemName: "bookmark")
                            .font(.system(size: 14.5, weight: .regular))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.sidebarBackground))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sidebar_bookmarks_button")
                    .accessibilityLabel("消息收藏")

                    Button {
                        Haptic.light()
                        navigation.isCronSheetPresented = true
                    } label: {
                        Image(systemName: "clock.arrow.2.circlepath")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.sidebarBackground))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("定时任务")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            if isSearchVisible {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textTertiary)
                    TextField("搜索会话或工作区...", text: $sessionList.sessionSearchText)
                        .font(.system(size: 14))
                        .foregroundColor(theme.textPrimary)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    if !sessionList.sessionSearchText.isEmpty {
                        Button {
                            sessionList.sessionSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.surfaceElevated))
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            // Host row with live 2-second latency ms & signal dot bar
            hostStatusHeader
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

            Divider()
                .background(theme.divider)

            // Scrollable workspace / session tree (memoized `groupedWorkspaces`)
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if navigation.sidebarTab == .archived, let archErr = sessionList.archivedLoadError {
                        Button {
                            Haptic.light()
                            Task { await store.refreshSessions(includeArchived: true) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("归档同步失败（\(archErr)）· 点击重试")
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                            }
                            .foregroundColor(theme.warningAmber)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 9).fill(theme.surfaceElevated))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 4)
                    }

                    if sessionList.isLoadingSessions && sessionList.groupedWorkspaces.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView()
                                .padding(.vertical, 32)
                            Spacer()
                        }
                    } else if sessionList.groupedWorkspaces.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray")
                                .font(.system(size: 26))
                                .foregroundColor(theme.textTertiary)
                            Text(navigation.sidebarTab == .active ? "暂无会话" : "暂无已归档会话")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textTertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        ForEach(sessionList.groupedWorkspaces) { group in
                            workspaceSection(group: group)
                        }

                        let hasMore = (navigation.sidebarTab == .active)
                            ? sessionList.hasMoreActiveSessions
                            : sessionList.hasMoreArchivedSessions
                        if hasMore {
                            Button {
                                Haptic.light()
                                Task { await store.loadMoreSessions() }
                            } label: {
                                HStack(spacing: 6) {
                                    Spacer()
                                    if sessionList.isLoadingMoreSessions {
                                        ProgressView().scaleEffect(0.68)
                                    } else {
                                        Image(systemName: "arrow.down.circle")
                                            .font(.system(size: 12))
                                    }
                                    Text(sessionList.isLoadingMoreSessions ? "正在加载更多会话…" : "加载更多会话")
                                        .font(.system(size: 12, weight: .medium))
                                    Spacer()
                                }
                                .foregroundColor(theme.accent)
                                .padding(.vertical, 9)
                            }
                            .buttonStyle(.plain)
                            .disabled(sessionList.isLoadingMoreSessions)
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 16)
            }

            Divider()
                .background(theme.divider)

            // Bottom footer: Logo + HermesGo + theme toggle + settings gear
            HStack(spacing: 10) {
                HermesLogoMark(size: 28)
                Text("HermesGo")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(theme.textPrimary)

                Spacer()

                Button {
                    Haptic.selection()
                    ThemeRevealAnimator.shared.reveal(from: themeToggleCenter) {
                        preferences.toggleThemeQuick()
                    }
                } label: {
                    Image(systemName: colorScheme == .dark ? "moon.fill" : "sun.max.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(theme.surfaceElevated))
                }
                .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                .captureGlobalCenter($themeToggleCenter)
                .accessibilityIdentifier("sidebar_theme_toggle")

                Button {
                    Haptic.light()
                    navigation.isSettingsPresented = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(theme.surfaceElevated))
                }
                .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                .accessibilityIdentifier("sidebar_settings_button")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(theme.sidebarBackground.ignoresSafeArea())
        .sheet(isPresented: $showRenameSheet) {
            renameSheetView
        }
        .alert(
            "删除会话？",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            ),
            presenting: sessionPendingDelete
        ) { session in
            Button("删除", role: .destructive) {
                Task { await store.deleteSession(session) }
            }
            Button("取消", role: .cancel) {}
        } message: { session in
            Text("将永久删除「\(session.displayTitle)」，此操作无法撤销。")
        }
        .onChange(of: navigation.isDrawerOpen) { isOpen in
            if isOpen && connection.connectionState.isConnected {
                Task { await store.refreshActiveSessionStatuses() }
            }
        }
    }

    private var hostStatusHeader: some View {
        HStack(spacing: 10) {
            Button {
                Haptic.light()
                if let server = connection.activeServer, !store.isDemoMode {
                    Task { await store.connect(to: server, userInitiated: true) }
                } else {
                    navigation.isServerSetupPresented = true
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(connection.connectionState.isConnected ? theme.textPrimary : theme.textTertiary)
                    Text(connection.activeServer?.name ?? "未配置主机")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            SidebarLatencyBadge(
                connectionState: connection.connectionState,
                theme: theme,
                onTap: {
                    Haptic.light()
                    navigation.isNetworkReportPresented = true
                }
            )

            Button {
                Haptic.light()
                store.startNewSession()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.sidebarBackground))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar_new_chat_button")
        }
    }

    private func workspaceSection(group: WorkspaceSessionGroup) -> some View {
        let name = group.name
        let cwd = group.cwd
        let items = group.items
        let isSearching = !sessionList.sessionSearchText.isEmpty
        let isExpanded = sessionList.isWorkspaceExpanded(group) || isSearching
        let isShowingAll = sessionList.isWorkspaceFullyExpanded(group) || isSearching
        let hasOverflow = items.count > maxVisibleSessionsPerFolder
        let displayedItems = (hasOverflow && !isShowingAll) ? Array(items.prefix(maxVisibleSessionsPerFolder)) : items
        let hiddenCount = items.count - displayedItems.count

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button {
                    Haptic.selection()
                    let closing = sessionList.isWorkspaceExpanded(group)
                    withAnimation(closing ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                        sessionList.toggleWorkspaceExpanded(group)
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: isExpanded ? "folder.fill" : "folder")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundColor(theme.textSecondary)
                        Text(name)
                            .font(theme.font(14, weight: .medium, scalable: false))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("folder_header_\(name)")

                Button {
                    Haptic.light()
                    store.startNewSession(cwd: cwd)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 14))
                        if isExpanded {
                            Text("对话")
                                .font(.system(size: 12))
                        }
                    }
                    .foregroundColor(theme.textSecondary)
                    .padding(.vertical, 9)
                    .padding(.leading, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            if isExpanded {
                ForEach(displayedItems) { session in
                    sessionRow(session)
                }

                if hasOverflow && !isSearching {
                    Button {
                        Haptic.selection()
                        withAnimation(isShowingAll ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                            sessionList.toggleWorkspaceFullyExpanded(group)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Spacer()
                            Text(isShowingAll ? "收起" : "展开其余 \(hiddenCount) 条")
                                .font(.system(size: 12))
                            Image(systemName: isShowingAll ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                            Spacer()
                        }
                        .foregroundColor(theme.textTertiary)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("folder_toggle_\(name)")
                }
            }
        }
    }

    private func sessionRow(_ session: SessionSummary) -> some View {
        let isSelected = sessionList.selectedSessionId == session.id
        let isPinned = sessionList.isPinned(session)
        let isRunning = sessionList.isSessionRunning(session, currentSessionStreaming: store.composer.isTurnStreaming)
        let isUnread = sessionList.isSessionUnread(session, currentSessionStreaming: store.composer.isTurnStreaming)

        return HStack(spacing: 8) {
            if isRunning {
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 12, height: 12)
            } else if isUnread {
                Circle()
                    .fill(theme.onlineGreen)
                    .frame(width: 6.5, height: 6.5)
                    .frame(width: 12, height: 12)
            } else {
                Spacer().frame(width: 12)
            }

            Button {
                Haptic.light()
                Task { await store.openSession(id: session.id) }
            } label: {
                HStack(spacing: 6) {
                    Text(session.displayTitle)
                        .font(theme.font(13.5, weight: isSelected ? .medium : .regular, scalable: false))
                        .foregroundColor(isSelected ? theme.textPrimary : theme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("session_row_\(session.id)")

            if isSelected {
                HStack(spacing: 10) {
                    Menu {
                        Button("重命名") {
                            renamingSession = session
                            renameDraft = session.displayTitle
                            showRenameSheet = true
                        }
                        Button {
                            Task { await store.forkSession(session) }
                        } label: {
                            Label("创建分支会话", systemImage: "arrow.triangle.branch")
                        }
                        Button(session.archived == true ? "取消归档" : "归档") {
                            Task { await store.archiveSession(session, archived: session.archived != true) }
                        }
                        Button("删除", role: .destructive) {
                            sessionPendingDelete = session
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12))
                            .foregroundColor(theme.textSecondary)
                    }

                    Button {
                        Haptic.light()
                        sessionPendingDelete = session
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundColor(theme.textSecondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptic.selection()
                        sessionList.togglePin(session)
                    } label: {
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 12))
                            .foregroundColor(isPinned ? theme.accent : theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(session.relativeTimeString)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundColor(theme.textTertiary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? theme.selectedRow : Color.clear)
        )
        .padding(.horizontal, 10)
    }

    private var renameSheetView: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                VStack(spacing: 16) {
                    TextField("输入新的会话标题", text: $renameDraft)
                        .textFieldStyle(.roundedBorder)
                        .padding(.horizontal)
                        .padding(.top, 20)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("重命名会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRenameSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let s = renamingSession {
                            Task { await store.renameSession(s, to: renameDraft) }
                        }
                        showRenameSheet = false
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// Isolated subview so 2-second ping updates only redraw this badge (never the full sidebar or chat list).
private struct SidebarLatencyBadge: View {
    @EnvironmentObject var telemetry: NetworkTelemetry
    let connectionState: ConnectionState
    let theme: AppTheme
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Group {
                if connectionState.isConnected {
                    if let ms = telemetry.latencyMs {
                        VStack(spacing: 2) {
                            Text("\(ms) ms")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(theme.textSecondary)
                            HStack(spacing: 2) {
                                ForEach(0..<10, id: \.self) { i in
                                    let activeBars = ms < 25 ? 10 : (ms < 70 ? 8 : (ms < 160 ? 6 : 4))
                                    let color: Color = ms < 100 ? theme.onlineGreen : theme.warningAmber
                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(i < activeBars ? color : theme.textTertiary.opacity(0.3))
                                        .frame(width: 2.2, height: 3.5)
                                }
                            }
                        }
                    } else {
                        Text("在线")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(theme.onlineGreen)
                    }
                } else if connectionState.isConnectingOrReconnecting {
                    HStack(spacing: 5) {
                        ProgressView().scaleEffect(0.62)
                        Text("重连中")
                            .font(.system(size: 11))
                            .foregroundColor(theme.textSecondary)
                    }
                } else {
                    Text("离线")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(theme.dangerRed)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar_ping_button")
        .accessibilityLabel("网络报告")
    }
}

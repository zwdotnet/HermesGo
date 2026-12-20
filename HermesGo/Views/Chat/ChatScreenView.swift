import SwiftUI
import UIKit

struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

/// Thin redraw-isolated chat screen shell.
/// Typing in `ComposerBarView` NEVER redraws `ChatMessageListSection` (`VirtualizedChatListView`),
/// and 33ms streaming deltas NEVER redraw `ComposerBarView`.
struct ChatScreenView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var navigation: AppNavigationStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var scrollHandle = ChatScrollHandle()
    @StateObject private var recentPhotoMonitor = RecentPhotoStripMonitor(
        isDemoMode: ProcessInfo.processInfo.arguments.contains("--uitest-demo")
    )

    @State private var inputHeight: CGFloat = 36
    @State private var showCameraPicker: Bool = false
    @State private var showPhotoLibraryPicker: Bool = false
    @State private var compressUpload: Bool = true
    @State private var sharePayload: SharePayload?
    @State private var freeSelectPayload: FreeTextSelectionPayload?
    @State private var previewImage: PreviewImagePayload?
    @State private var inspectedProcessEntry: ProcessEntry?
    @State private var fullscreenTablePayload: FullscreenTablePayload?
    @State private var sessionPendingDelete: SessionSummary?
    @State private var editingQueuedMessage: ChatMessage?
    @State private var queuedEditDraft: String = ""

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        VStack(spacing: 0) {
            ChatTopBarView(
                theme: theme,
                onExportTranscript: exportCurrentTranscript,
                onRequestDeleteSession: { sessionPendingDelete = $0 }
            )

            ChatMainContentContainer(
                theme: theme,
                scrollHandle: scrollHandle,
                onFreeSelect: { freeSelectPayload = $0 },
                onShare: { sharePayload = $0 },
                onPreviewImage: { previewImage = $0 },
                onInspectProcessEntry: { inspectedProcessEntry = $0 },
                onOpenFullscreenTable: { fullscreenTablePayload = $0 },
                onEditQueuedMessage: { msg in
                    editingQueuedMessage = msg
                    queuedEditDraft = msg.text
                }
            )

            ComposerSectionContainer(
                theme: theme,
                speechInput: store.composer.speechInput,
                recentPhotoMonitor: recentPhotoMonitor,
                inputHeight: $inputHeight,
                compressUpload: compressUpload,
                onPreviewImage: { previewImage = $0 }
            )
        }
        .background(theme.background.ignoresSafeArea())
        .onAppear {
            recentPhotoMonitor.refresh()
        }
        .overlay(
            Group {
                if navigation.activeOverlay != .none {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(MotionCurves.swift) {
                                navigation.activeOverlay = .none
                            }
                        }
                }
            }
        )
        .overlay(
            Group {
                if navigation.activeOverlay != .none {
                    ChatOverlayHostView(
                        theme: theme,
                        inputHeight: inputHeight,
                        compressUpload: $compressUpload,
                        onCamera: {
                            navigation.activeOverlay = .none
                            showCameraPicker = true
                        },
                        onPhotoLibrary: {
                            navigation.activeOverlay = .none
                            showPhotoLibraryPicker = true
                        },
                        onExportChat: {
                            navigation.activeOverlay = .none
                            exportCurrentTranscript()
                        }
                    )
                }
            },
            alignment: .bottom
        )
        .sheet(isPresented: $showCameraPicker) {
            LegacyImagePicker(sourceType: .camera) { image in
                Task { await store.uploadImage(image, compress: compressUpload) }
            }
        }
        .sheet(isPresented: $showPhotoLibraryPicker) {
            MultiPhotoPicker(maxSelection: 4) { images in
                Task { await store.uploadImages(images, compress: compressUpload) }
            }
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: [payload.text])
        }
        .sheet(item: $freeSelectPayload) { payload in
            SelectableTextSheet(payload: payload, theme: theme)
                .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
        }
        .sheet(item: $inspectedProcessEntry) { entry in
            ProcessStepDetailSheet(entry: entry, theme: theme)
                .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
        }
        .sheet(item: $fullscreenTablePayload) { payload in
            FullscreenTableSheet(payload: payload, theme: theme, linkContext: store.currentLinkContext)
                .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
        }
        .sheet(item: $editingQueuedMessage) { queuedMsg in
            QueuedMessageEditSheet(
                draft: $queuedEditDraft,
                theme: theme,
                onCancel: { editingQueuedMessage = nil },
                onSave: { updated in
                    editingQueuedMessage = nil
                    Task { await store.editQueuedMessage(queuedMsg, newText: updated) }
                }
            )
            .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
        }
        .fullScreenCover(item: $previewImage) { payload in
            FullscreenImageViewer(image: payload.image)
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
    }

    private func exportCurrentTranscript() {
        var lines: [String] = ["# \(store.sessionList.selectedSession?.displayTitle ?? "HermesGo 对话")", ""]
        for m in store.timeline.messages {
            lines.append(m.role == .user ? "## 用户" : "## Hermes")
            lines.append(m.text)
            lines.append("")
        }
        sharePayload = SharePayload(text: lines.joined(separator: "\n"))
    }
}

// MARK: - Top Navigation Bar (Observes SessionList only; Spinner Isolated)

private struct ChatTopBarView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var sessionList: SessionListStore
    @EnvironmentObject var navigation: AppNavigationStore
    let theme: AppTheme
    let onExportTranscript: () -> Void
    let onRequestDeleteSession: (SessionSummary) -> Void

    private var isEmptyHome: Bool {
        sessionList.selectedSessionId == nil && store.timeline.messages.isEmpty
    }

    private var isCurrentSessionRunning: Bool {
        guard let sid = sessionList.selectedSessionId else { return false }
        return sessionList.runningSessionIds.contains(sid)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                Haptic.light()
                hideKeyboardGlobal()
                navigation.activeOverlay = .none
                if navigation.isSplitLayoutActive {
                    withAnimation(MotionCurves.drawer) {
                        navigation.isSplitSidebarVisible.toggle()
                    }
                } else {
                    withAnimation(MotionCurves.drawer) {
                        navigation.isDrawerOpen.toggle()
                    }
                }
            } label: {
                Image(systemName: navigation.isSplitLayoutActive ? "sidebar.left" : "line.3.horizontal")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityIdentifier("nav_drawer_button")

            if isEmptyHome {
                Spacer()
            } else {
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    if isCurrentSessionRunning {
                        ProgressView()
                            .scaleEffect(0.58)
                            .frame(width: 13, height: 13)
                    }
                    Text(sessionList.selectedSession?.displayTitle ?? "新对话")
                        .font(theme.font(15.5, weight: .medium, scalable: false))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)

                Menu {
                    Button {
                        store.startNewSession(cwd: store.composer.selectedWorkspaceCwd)
                    } label: {
                        Label("新建对话", systemImage: "square.and.pencil")
                    }
                    if let session = sessionList.selectedSession {
                        Button {
                            Task { await store.forkSession(session) }
                        } label: {
                            Label("创建分支会话", systemImage: "arrow.triangle.branch")
                        }
                    }
                    Button {
                        Task { await store.executeSlashCommand("/compact") }
                    } label: {
                        Label("压缩上下文", systemImage: "arrow.triangle.2.circlepath.circle")
                    }
                    Button {
                        onExportTranscript()
                    } label: {
                        Label("导出 Markdown", systemImage: "square.and.arrow.up")
                    }
                    if let session = sessionList.selectedSession {
                        Divider()
                        Button(role: .destructive) {
                            onRequestDeleteSession(session)
                        } label: {
                            Label("删除当前会话", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(theme.background)
    }
}

// MARK: - Main Content Container (Switches Between Empty Home & Message Timeline)

private struct ChatMainContentContainer: View {
    @EnvironmentObject var sessionList: SessionListStore
    @EnvironmentObject var timeline: ChatTimelineStore
    let theme: AppTheme
    let scrollHandle: ChatScrollHandle
    let onFreeSelect: (FreeTextSelectionPayload) -> Void
    let onShare: (SharePayload) -> Void
    let onPreviewImage: (PreviewImagePayload) -> Void
    let onInspectProcessEntry: (ProcessEntry) -> Void
    let onOpenFullscreenTable: (FullscreenTablePayload) -> Void
    let onEditQueuedMessage: (ChatMessage) -> Void

    @State private var isPinnedToBottom: Bool = true

    private var isEmptyHome: Bool {
        sessionList.selectedSessionId == nil && timeline.messages.isEmpty
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if isEmptyHome {
                ChatEmptyHomeView(theme: theme)
            } else {
                ChatMessageListSection(
                    theme: theme,
                    scrollHandle: scrollHandle,
                    isPinnedToBottom: $isPinnedToBottom,
                    onFreeSelect: onFreeSelect,
                    onShare: onShare,
                    onPreviewImage: onPreviewImage,
                    onInspectProcessEntry: onInspectProcessEntry,
                    onOpenFullscreenTable: onOpenFullscreenTable,
                    onEditQueuedMessage: onEditQueuedMessage
                )
            }

            // Floating scroll-to-bottom pill (generous 44x44 hit target outside UIScrollView)
            if !isEmptyHome && !isPinnedToBottom {
                HStack {
                    Spacer()
                    Button {
                        Haptic.light()
                        scrollHandle.scrollToBottom(animated: true)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(theme.surfaceElevated)
                                    .overlay(Circle().stroke(theme.border, lineWidth: 0.9))
                            )
                            .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.90))
                    .accessibilityIdentifier("scroll_to_bottom_button")
                    .padding(.trailing, 12)
                    .padding(.bottom, 8)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .animation(MotionCurves.control, value: isPinnedToBottom)
    }
}

// MARK: - Empty Home View

private struct ChatEmptyHomeView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var connection: ConnectionStore
    @EnvironmentObject var sessionList: SessionListStore
    @EnvironmentObject var composer: ComposerStore
    @EnvironmentObject var navigation: AppNavigationStore
    let theme: AppTheme

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    HermesLogoMark(size: 52)
                    ZStack(alignment: .topTrailing) {
                        Text("HermesGo")
                            .font(.system(size: 32, weight: .semibold, design: .rounded))
                            .foregroundColor(theme.textPrimary)
                            .padding(.top, 10)
                        Text("Beta")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(theme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(theme.accentSoft))
                            .offset(x: 6, y: -4)
                    }
                }

                if !connection.connectionState.isConnected {
                    Button {
                        if let server = connection.activeServer {
                            Task { await store.connect(to: server, userInitiated: true) }
                        } else {
                            navigation.isServerSetupPresented = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if connection.connectionState.isConnectingOrReconnecting {
                                ProgressView().scaleEffect(0.65)
                            } else {
                                Circle()
                                    .fill(theme.warningAmber)
                                    .frame(width: 7, height: 7)
                            }
                            Text(connection.activeServer == nil ? "点击配置 NAS 连接" : "\(connection.connectionState.statusText) · 点击重连")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(theme.surface))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()

            HStack(spacing: 16) {
                Button {
                    Haptic.light()
                    navigation.isSettingsPresented = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 12))
                        Text(connection.activeServer?.name ?? "未连接")
                            .font(.system(size: 13))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5))
                    }
                    .foregroundColor(theme.textSecondary)
                }
                .buttonStyle(.plain)

                Menu {
                    if sessionList.workspaces.isEmpty {
                        Text("暂无可选项目目录")
                    } else {
                        ForEach(sessionList.workspaces) { ws in
                            Button {
                                composer.selectedWorkspaceCwd = ws.path
                            } label: {
                                if ws.path == composer.selectedWorkspaceCwd {
                                    Label(ws.name, systemImage: "checkmark")
                                } else {
                                    Label(ws.name, systemImage: "folder")
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        Task { await store.refreshWorkspaces() }
                    } label: {
                        Label("刷新目录列表", systemImage: "arrow.clockwise")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 12))
                        Text(sessionList.currentWorkspaceDisplayName(for: composer.selectedWorkspaceCwd))
                            .font(.system(size: 13))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5))
                    }
                    .foregroundColor(theme.textSecondary)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("home_workspace_picker")

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .contentShape(Rectangle())
        .onTapGesture { hideKeyboardGlobal() }
    }
}

// MARK: - Message List Section (ZERO ComposerStore Observation!)

private struct ChatMessageListSection: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var timeline: ChatTimelineStore
    @EnvironmentObject var sessionList: SessionListStore
    @Environment(\.colorScheme) private var colorScheme
    let theme: AppTheme
    let scrollHandle: ChatScrollHandle
    @Binding var isPinnedToBottom: Bool
    let onFreeSelect: (FreeTextSelectionPayload) -> Void
    let onShare: (SharePayload) -> Void
    let onPreviewImage: (PreviewImagePayload) -> Void
    let onInspectProcessEntry: (ProcessEntry) -> Void
    let onOpenFullscreenTable: (FullscreenTablePayload) -> Void
    let onEditQueuedMessage: (ChatMessage) -> Void

    @State private var expandedProcessIds: Set<String> = []
    @State private var listContentWidth: CGFloat = max(240, UIScreen.main.bounds.width - 36)
    @State private var copiedMessageId: String?

    var body: some View {
        let sessionKey = sessionList.selectedSessionId ?? "new_session"
        let lastHasProcess = timeline.messages.last(where: { $0.role == .assistant })?.isStreaming == true
            && timeline.messages.last(where: { $0.role == .assistant })?.hasProcess == true
        let rows = buildRowDescriptors(lastHasProcess: lastHasProcess)

        return VirtualizedChatListView(
            sessionKey: sessionKey,
            items: rows,
            scrollRequestId: timeline.scrollToBottomToken,
            scrollRequestAnimated: timeline.scrollToBottomAnimated,
            scrollRequestOnlyIfPinned: timeline.scrollToBottomOnlyIfPinned,
            backgroundColor: UIColor(theme.background),
            horizontalInset: 18,
            handle: scrollHandle,
            onPinnedChanged: { pinned in
                isPinnedToBottom = pinned
            },
            onReadingScrollChanged: { active in
                timeline.setReadingScrollActive(active)
            },
            onContentWidthChanged: { width in
                listContentWidth = width
            },
            onBackgroundTap: {
                hideKeyboardGlobal()
            },
            onNearTop: {
                triggerLoadOlderIfNeeded()
            }
        )
        .background(theme.background)
        .onChange(of: sessionList.selectedSessionId) { newId in
            if newId != nil {
                expandedProcessIds.removeAll()
                isPinnedToBottom = true
            }
        }
    }

    private func wrapCell<V: View>(_ content: V) -> AnyView {
        AnyView(
            content
                .environment(\.colorScheme, colorScheme)
                .environment(\.openURL, OpenURLAction { url in
                    store.openLink(url)
                    return .handled
                })
        )
    }

    private func computeThemeSignature() -> Int {
        var h = Hasher()
        h.combine(theme.isDark)
        h.combine(theme.typography.scaleLevel.rawValue)
        h.combine(theme.typography.fontStyle.rawValue)
        h.combine(theme.typography.oledDarkWeightStepDown)
        h.combine(Int(listContentWidth.rounded()))
        return h.finalize()
    }

    private var shouldShowHistoryHeader: Bool {
        timeline.isLoadingOlderMessages
            || timeline.olderHistoryError != nil
            || timeline.hasMoreHistory
            || (timeline.hasSyncedCurrentSession && timeline.messages.count >= 10)
    }

    private func buildRowDescriptors(lastHasProcess: Bool) -> [ChatListRowDescriptor] {
        let themeSig = computeThemeSignature()
        let linkCtx = store.currentLinkContext
        var rows: [ChatListRowDescriptor] = []
        rows.reserveCapacity(timeline.messages.count * 2 + 4)

        if timeline.messages.isEmpty {
            if timeline.isLoadingMessages {
                rows.append(ChatListRowDescriptor(
                    id: "__loading__",
                    contentSignature: themeSig ^ 0x1101,
                    estimatedHeight: 160,
                    topSpacing: 0,
                    makeView: {
                        wrapCell(
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("加载会话中...")
                                    .font(.system(size: 13))
                                    .foregroundColor(theme.textTertiary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 96)
                        )
                    }
                ))
            } else {
                rows.append(ChatListRowDescriptor(
                    id: "__empty__",
                    contentSignature: themeSig ^ 0x1102,
                    estimatedHeight: 170,
                    topSpacing: 0,
                    makeView: {
                        wrapCell(
                            VStack(spacing: 8) {
                                Image(systemName: "bubble.left.and.bubble.right")
                                    .font(.system(size: 24))
                                    .foregroundColor(theme.textTertiary.opacity(0.75))
                                Text("暂无消息，在下方输入开始对话")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(theme.textTertiary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 110)
                        )
                    }
                ))
            }
        } else if shouldShowHistoryHeader {
            var h = Hasher()
            h.combine(themeSig)
            h.combine(timeline.isLoadingOlderMessages)
            h.combine(timeline.olderHistoryError)
            h.combine(timeline.hasMoreHistory)
            h.combine(timeline.hasSyncedCurrentSession)
            h.combine(timeline.messages.count >= 10)
            rows.append(ChatListRowDescriptor(
                id: "__history_header__",
                contentSignature: h.finalize(),
                estimatedHeight: 36,
                topSpacing: 0,
                makeView: {
                    wrapCell(historyPaginationHeader)
                }
            ))
        }

        for message in timeline.messages {
            let isBookmarked = timeline.isBookmarked(messageId: message.id)
            if message.role == .user {
                var h = Hasher()
                h.combine(themeSig)
                h.combine(linkCtx.baseURL?.absoluteString)
                h.combine(linkCtx.profileName)
                h.combine(linkCtx.sessionId)
                h.combine(message.text)
                h.combine(message.images.count)
                for img in message.images {
                    h.combine(img.id)
                    h.combine(img.remoteURL)
                    h.combine(img.diskCacheKey)
                }
                h.combine(message.sendStatus?.rawValue)
                h.combine(message.sendStatusDetail)
                h.combine(isBookmarked)

                let estimatedLines = max(1, (message.text.count + 19) / 20)
                let imgExtra: CGFloat = message.images.isEmpty ? 0 : 104
                let statusExtra: CGFloat = (message.sendStatus != nil) ? 48 : 0
                let estH: CGFloat = max(46, CGFloat(estimatedLines) * 23 + 24 + imgExtra + statusExtra)

                rows.append(ChatListRowDescriptor(
                    id: "msg-\(message.id)",
                    contentSignature: h.finalize(),
                    estimatedHeight: estH,
                    topSpacing: 22,
                    makeView: {
                        wrapCell(userMessageRow(message, isBookmarked: isBookmarked, linkContext: linkCtx))
                    }
                ))
            } else {
                let hasProcess = message.hasProcess
                if hasProcess {
                    let isExpanded = expandedProcessIds.contains(message.id)
                    var ph = Hasher()
                    ph.combine(themeSig)
                    ph.combine(message.reasoning)
                    ph.combine(message.isStreaming)
                    ph.combine(message.durationSeconds)
                    ph.combine(isExpanded)
                    ph.combine(message.toolCalls.count)
                    for tc in message.toolCalls {
                        ph.combine(tc.id)
                        ph.combine(tc.status.rawValue)
                        ph.combine(tc.durationSeconds)
                        ph.combine(tc.progressPercent)
                        ph.combine(tc.progressMessage)
                        ph.combine(tc.summary)
                        ph.combine(tc.inlineDiff?.count)
                        ph.combine(tc.resultText?.count)
                    }
                    let entryCount = (message.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1) + message.toolCalls.count
                    let estH: CGFloat = isExpanded ? min(CGFloat(entryCount) * 34 + 48, 290) : 38

                    rows.append(ChatListRowDescriptor(
                        id: "proc-\(message.id)",
                        contentSignature: ph.finalize(),
                        estimatedHeight: estH,
                        topSpacing: 22,
                        makeView: {
                            wrapCell(
                                ProcessGroupView(
                                    reasoning: message.reasoning,
                                    toolCalls: message.toolCalls,
                                    isStreaming: message.isStreaming,
                                    startedAt: message.startedAt ?? timeline.activeTurnStartedAt,
                                    durationSeconds: message.durationSeconds,
                                    isExpanded: isExpanded,
                                    theme: theme,
                                    onToggleExpand: {
                                        scrollHandle.preserveAnchorOnNextResize()
                                        if expandedProcessIds.contains(message.id) {
                                            expandedProcessIds.remove(message.id)
                                        } else {
                                            expandedProcessIds.insert(message.id)
                                        }
                                    },
                                    onInspectEntry: onInspectProcessEntry
                                )
                            )
                        }
                    ))
                }

                let hasBodyContent = !message.text.isEmpty
                    || !message.images.isEmpty
                    || !(message.errorMessage ?? "").isEmpty
                if hasBodyContent {
                    let isCopied = (copiedMessageId == message.id)
                    var bh = Hasher()
                    bh.combine(themeSig)
                    bh.combine(linkCtx.baseURL?.absoluteString)
                    bh.combine(linkCtx.profileName)
                    bh.combine(linkCtx.sessionId)
                    bh.combine(message.text)
                    bh.combine(message.images.count)
                    for img in message.images {
                        bh.combine(img.id)
                        bh.combine(img.remoteURL)
                        bh.combine(img.diskCacheKey)
                    }
                    bh.combine(message.errorMessage)
                    bh.combine(message.isStreaming)
                    bh.combine(message.tokenCount)
                    bh.combine(isBookmarked)
                    bh.combine(isCopied)

                    let newlineCount = message.text.filter { $0 == "\n" }.count
                    let estLines = max(1, (message.text.count + 23) / 24)
                    let imgExtra: CGFloat = message.images.isEmpty ? 0 : 108
                    let errExtra: CGFloat = (message.errorMessage ?? "").isEmpty ? 0 : 54
                    let footerExtra: CGFloat = (!message.isStreaming && !message.text.isEmpty) ? 28 : 0
                    let estH: CGFloat = max(44, CGFloat(estLines) * 23 + CGFloat(newlineCount) * 12 + imgExtra + errExtra + footerExtra)

                    rows.append(ChatListRowDescriptor(
                        id: "body-\(message.id)",
                        contentSignature: bh.finalize(),
                        estimatedHeight: estH,
                        topSpacing: hasProcess ? 10 : 22,
                        makeView: {
                            wrapCell(
                                assistantBodyRow(
                                    message,
                                    isBookmarked: isBookmarked,
                                    isCopied: isCopied,
                                    linkContext: linkCtx
                                )
                            )
                        }
                    ))
                }
            }
        }

        for req in timeline.pendingApprovals {
            var ah = Hasher()
            ah.combine(themeSig)
            ah.combine(req.id)
            ah.combine(req.command)
            ah.combine(req.description)
            ah.combine(req.choices)
            rows.append(ChatListRowDescriptor(
                id: "approval-\(req.id)",
                contentSignature: ah.finalize(),
                estimatedHeight: 170,
                topSpacing: 22,
                makeView: {
                    wrapCell(
                        ApprovalCardView(request: req, theme: theme) { choice in
                            Haptic.light()
                            Task { await store.respondApproval(req, choice: choice) }
                        }
                    )
                }
            ))
        }

        for req in timeline.pendingClarifies {
            var ch = Hasher()
            ch.combine(themeSig)
            ch.combine(req.id)
            ch.combine(req.questions.count)
            var questionsHeight = 116
            for q in req.questions {
                questionsHeight += 38 + max(1, q.choices.count) * 42
            }
            let estH = CGFloat(questionsHeight)
            rows.append(ChatListRowDescriptor(
                id: "clarify-\(req.id)",
                contentSignature: ch.finalize(),
                estimatedHeight: estH,
                topSpacing: 22,
                makeView: {
                    wrapCell(
                        ClarifyCardView(request: req, theme: theme) { answers in
                            Haptic.light()
                            Task { await store.respondClarify(req, answers: answers) }
                        }
                    )
                }
            ))
        }

        if timeline.isStreaming && !lastHasProcess {
            var sh = Hasher()
            sh.combine(themeSig)
            sh.combine(timeline.statusLine)
            sh.combine(timeline.activeTurnStartedAt?.timeIntervalSince1970 ?? 0)
            let statusLine = timeline.statusLine
            let startedAt = timeline.activeTurnStartedAt ?? Date()
            rows.append(ChatListRowDescriptor(
                id: "__streaming_fallback__",
                contentSignature: sh.finalize(),
                estimatedHeight: 32,
                topSpacing: 16,
                makeView: {
                    wrapCell(
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            if statusLine == "正在中断..." {
                                Text("正在中断…")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(theme.textSecondary)
                            } else {
                                RunningStatusLabelView(
                                    startedAt: startedAt,
                                    fontSize: 13.5,
                                    color: theme.textSecondary
                                )
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 2)
                    )
                }
            ))
        }

        return rows
    }

    @ViewBuilder
    private var historyPaginationHeader: some View {
        if timeline.isLoadingOlderMessages {
            HStack(spacing: 8) {
                Spacer()
                ProgressView().scaleEffect(0.72)
                Text("正在加载更早消息...")
                    .font(.system(size: 12))
                    .foregroundColor(theme.textTertiary)
                Spacer()
            }
            .padding(.bottom, 4)
        } else if let err = timeline.olderHistoryError {
            HStack {
                Spacer()
                Button {
                    Haptic.light()
                    triggerLoadOlderIfNeeded()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                        Text("加载失败（\(err)）· 点击重试")
                            .font(.system(size: 12))
                            .lineLimit(1)
                    }
                    .foregroundColor(theme.dangerRed)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(theme.dangerRed.opacity(0.12)))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.bottom, 4)
        } else if timeline.hasMoreHistory {
            HStack {
                Spacer()
                Button {
                    Haptic.light()
                    triggerLoadOlderIfNeeded()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 11.5))
                        Text("加载更早消息")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundColor(theme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(theme.accentSoft))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("load_older_messages_button")
                Spacer()
            }
            .padding(.bottom, 4)
        } else if timeline.hasSyncedCurrentSession && timeline.messages.count >= 10 {
            HStack {
                Spacer()
                Text("已显示全部历史消息")
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.textTertiary.opacity(0.75))
                Spacer()
            }
            .padding(.bottom, 2)
        }
    }

    private func triggerLoadOlderIfNeeded() {
        guard timeline.hasMoreHistory, !timeline.isLoadingOlderMessages else { return }
        Task {
            await store.loadOlderMessages {
                scrollHandle.preserveAnchorOnNextResize()
            }
        }
    }

    @ViewBuilder
    private func userMessageRow(_ message: ChatMessage, isBookmarked: Bool, linkContext: LinkContext) -> some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.images.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(message.images) { imgItem in
                            messageImageThumbnail(imgItem)
                        }
                    }
                }
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownRendererView.renderPlainLinkedText(
                        message.text,
                        theme: theme,
                        linkContext: linkContext
                    )
                    .font(theme.font(16))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(theme.lineSpacing(5))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(theme.userBubble)
                    )
                    .contextMenu {
                        Button {
                            onFreeSelect(FreeTextSelectionPayload(text: message.text, title: "自由选择文字"))
                        } label: {
                            Label("自由选择文字", systemImage: "text.cursor")
                        }
                        Button {
                            UIPasteboard.general.string = message.text
                            store.showToast("已复制消息")
                        } label: {
                            Label("复制消息", systemImage: "doc.on.doc")
                        }
                        Button {
                            store.toggleBookmark(for: message)
                        } label: {
                            Label(isBookmarked ? "取消收藏" : "收藏消息", systemImage: isBookmarked ? "bookmark.slash" : "bookmark")
                        }
                    }
                }
                if let status = message.sendStatus {
                    userSendStatusLabel(for: message, status: status)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func assistantBodyRow(
        _ message: ChatMessage,
        isBookmarked: Bool,
        isCopied: Bool,
        linkContext: LinkContext
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !message.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(message.images) { imgItem in
                            messageImageThumbnail(imgItem)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if !message.text.isEmpty {
                MarkdownRendererView(
                    markdown: message.text,
                    theme: theme,
                    contentWidth: listContentWidth,
                    isStreaming: message.isStreaming,
                    linkContext: linkContext,
                    onLoadImageData: { urlStr in
                        try await store.fetchAuthenticatedImageData(from: urlStr)
                    },
                    onPreviewImage: { img in
                        onPreviewImage(PreviewImagePayload(image: img))
                    },
                    onOpenFullscreenTable: onOpenFullscreenTable
                )
                .equatable()
                .contextMenu {
                    Button {
                        onFreeSelect(FreeTextSelectionPayload(text: message.text, title: "自由选择文字"))
                    } label: {
                        Label("自由选择文字", systemImage: "text.cursor")
                    }
                    Button {
                        UIPasteboard.general.string = message.text
                        store.showToast("已复制回复")
                    } label: {
                        Label("复制全文", systemImage: "doc.on.doc")
                    }
                    Button {
                        store.toggleBookmark(for: message)
                    } label: {
                        Label(isBookmarked ? "取消收藏" : "收藏回复", systemImage: isBookmarked ? "bookmark.slash" : "bookmark")
                    }
                    Button {
                        onShare(SharePayload(text: message.text))
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }

            if let err = message.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(theme.dangerRed)
                    Text(err)
                        .font(.system(size: 13))
                        .foregroundColor(theme.dangerRed)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(theme.dangerRed.opacity(0.12))
                )
            }

            // Assistant footer bar: Copy, Free Select, Bookmark, Share, token usage, timestamp
            if !message.isStreaming && !message.text.isEmpty {
                HStack(spacing: 15) {
                    Spacer()
                    Button {
                        Haptic.light()
                        UIPasteboard.general.string = message.text
                        copiedMessageId = message.id
                        store.showToast("已复制回复")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedMessageId == message.id { copiedMessageId = nil }
                        }
                    } label: {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13.5))
                            .foregroundColor(isCopied ? theme.onlineGreen : theme.textTertiary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptic.light()
                        onFreeSelect(FreeTextSelectionPayload(text: message.text, title: "自由选择文字"))
                    } label: {
                        Image(systemName: "text.cursor")
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textTertiary)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityLabel("自由选择文字")

                    Button {
                        Haptic.selection()
                        store.toggleBookmark(for: message)
                    } label: {
                        Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 13))
                            .foregroundColor(isBookmarked ? theme.warningAmber : theme.textTertiary)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityIdentifier("message_bookmark_\(message.id)")
                    .accessibilityLabel(isBookmarked ? "取消收藏" : "收藏")

                    Button {
                        Haptic.light()
                        onShare(SharePayload(text: message.text))
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textTertiary)
                    }
                    .buttonStyle(PressScaleButtonStyle())

                    if let tok = message.tokenCount, tok > 0 {
                        HStack(spacing: 4) {
                            Image(systemName: "cylinder")
                                .font(.system(size: 10.5))
                            Text("用量 \(SessionUsage.formatTokenCount(tok)) tok")
                                .font(.system(size: 11.5))
                        }
                        .foregroundColor(theme.textTertiary)
                    }

                    Text(message.formattedTime)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(theme.textTertiary)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func messageImageThumbnail(_ item: ChatImageItem) -> some View {
        if let uiImg = item.uiImage {
            Button {
                Haptic.light()
                Task {
                    let full = await item.loadFullResolutionImage()
                    onPreviewImage(PreviewImagePayload(image: full ?? uiImg))
                }
            } label: {
                Image(uiImage: uiImg)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
            }
            .buttonStyle(.plain)
        } else if let urlStr = item.remoteURL, !urlStr.isEmpty {
            AuthenticatedRemoteImageView(
                urlString: urlStr,
                theme: theme,
                loadData: { targetURL in
                    try await store.fetchAuthenticatedImageData(from: targetURL)
                },
                onPreview: { uiImg in
                    onPreviewImage(PreviewImagePayload(image: uiImg))
                }
            )
        }
    }

    @ViewBuilder
    private func userSendStatusLabel(for message: ChatMessage, status: MessageSendStatus) -> some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 4) {
                switch status {
                case .sending:
                    ProgressView()
                        .scaleEffect(0.52)
                        .frame(width: 11, height: 11)
                    Text("发送中…")
                        .foregroundColor(theme.textTertiary)
                case .queued:
                    Image(systemName: "clock")
                        .font(.system(size: 10))
                        .foregroundColor(theme.warningAmber)
                    Text("排队中，等待当前步骤完成")
                        .foregroundColor(theme.textTertiary)
                case .failed:
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 10.5))
                        .foregroundColor(theme.dangerRed)
                    let suffix = (message.sendStatusDetail ?? "").isEmpty ? "" : "：\(message.sendStatusDetail!)"
                    Text("发送失败\(suffix)")
                        .foregroundColor(theme.dangerRed)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
            .font(.system(size: 11.5))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("message_send_status_\(status.rawValue)")

            if status == .queued {
                HStack(spacing: 8) {
                    Button {
                        Haptic.light()
                        onEditQueuedMessage(message)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .semibold))
                            Text("编辑")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(theme.accentSoft))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("edit_queued_message_button")

                    Button {
                        Haptic.light()
                        Task { await store.cancelQueuedMessage(message) }
                    } label: {
                        Text("撤回")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(theme.surfaceElevated))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("cancel_queued_message_button")
                }
            } else if status == .failed {
                HStack(spacing: 8) {
                    Button {
                        Haptic.light()
                        Task { await store.retryFailedMessage(message) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("重试")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(theme.accentSoft))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("retry_failed_message_button")

                    Button {
                        Haptic.light()
                        store.dismissFailedMessage(message)
                    } label: {
                        Text("移除")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(theme.surfaceElevated))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dismiss_failed_message_button")
                }
            }
        }
        .padding(.trailing, 4)
    }
}

// MARK: - Composer Bar (ZERO ChatTimelineStore Observation!)

private struct ComposerSectionContainer: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var composer: ComposerStore
    @EnvironmentObject var modelConfig: ModelConfigStore
    @EnvironmentObject var navigation: AppNavigationStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @EnvironmentObject var sessionList: SessionListStore

    let theme: AppTheme
    @ObservedObject var speechInput: SpeechInputManager
    @ObservedObject var recentPhotoMonitor: RecentPhotoStripMonitor
    @Binding var inputHeight: CGFloat
    let compressUpload: Bool
    let onPreviewImage: (PreviewImagePayload) -> Void

    private var isEmptyHome: Bool {
        sessionList.selectedSessionId == nil
    }

    var body: some View {
        VStack(spacing: 6) {
            if speechInput.isRecording {
                voiceRecordingBanner
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let recent = recentPhotoMonitor.suggestion {
                recentPhotoStrip(recent)
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 8) {
                if !composer.stagedImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(composer.stagedImages) { item in
                                stagedImageCard(item)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                }

                AutoGrowingTextView(
                    text: $composer.composerText,
                    calculatedHeight: $inputHeight,
                    placeholder: isEmptyHome ? "描述你想要构建的内容，/ 调用指令" : "发消息或创建任务，/ 调用指令",
                    font: theme.uiFont(16),
                    textColor: UIColor(theme.textPrimary),
                    placeholderColor: UIColor(theme.textTertiary),
                    enterToSend: preferences.enterToSend,
                    onSend: {
                        Task { await store.sendCurrentMessage() }
                    },
                    minHeight: 36,
                    maxHeight: 132
                )
                .frame(maxWidth: .infinity)
                .frame(height: min(132, max(36, inputHeight)))
                .clipped()
                .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    Button {
                        Haptic.light()
                        hideKeyboardGlobal()
                        withAnimation(MotionCurves.panel) {
                            navigation.activeOverlay = (navigation.activeOverlay == .actions) ? .none : .actions
                        }
                    } label: {
                        Image(systemName: navigation.activeOverlay == .actions ? "xmark" : "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(theme.surfaceElevated))
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("composer_plus_button")

                    Button {
                        Haptic.light()
                        hideKeyboardGlobal()
                        withAnimation(MotionCurves.panel) {
                            navigation.activeOverlay = (navigation.activeOverlay == .permissions) ? .none : .permissions
                        }
                    } label: {
                        Image(systemName: modelConfig.approvalMode.iconName)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundColor(navigation.activeOverlay == .permissions ? theme.accent : theme.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("composer_shield_button")

                    // Native iOS 15 on-device SFSpeechRecognizer voice dictation button
                    Button {
                        Haptic.light()
                        navigation.activeOverlay = .none
                        speechInput.toggleRecording(
                            currentText: composer.composerText,
                            isDemoMode: store.isDemoMode
                        ) { updatedText in
                            composer.composerText = updatedText
                        }
                    } label: {
                        Image(systemName: speechInput.isRecording ? "mic.fill" : "mic")
                            .font(.system(size: 15.5, weight: speechInput.isRecording ? .semibold : .regular))
                            .foregroundColor(speechInput.isRecording ? theme.dangerRed : theme.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(
                                Circle()
                                    .fill(speechInput.isRecording ? theme.dangerRed.opacity(0.15) : Color.clear)
                            )
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("composer_voice_button")
                    .accessibilityLabel(speechInput.isRecording ? "停止语音输入" : "语音输入")

                    Spacer(minLength: 4)

                    Button {
                        Haptic.light()
                        hideKeyboardGlobal()
                        withAnimation(MotionCurves.panel) {
                            navigation.activeOverlay = navigation.isModelOverlayOpen ? .none : .modelSettings
                        }
                        if modelConfig.modelProviders.isEmpty {
                            Task { await store.refreshModels() }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(modelConfig.currentModelShortName)
                                .font(theme.font(13.5, weight: .medium, scalable: false))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                            if modelConfig.currentModelSupportsReasoning && modelConfig.supportedEffortsForCurrentModel.count > 1 && !modelConfig.currentModel.isEmpty {
                                Text(modelConfig.reasoningEffort.displayName)
                                    .font(theme.font(13, weight: .semibold, scalable: false))
                                    .foregroundColor(modelConfig.reasoningEffort.accentColor)
                                    .fixedSize()
                            }
                            Image(systemName: navigation.isModelOverlayOpen ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityIdentifier("composer_model_button")

                    let canSend = composer.canSendCurrentDraft
                    let showStop = composer.isTurnStreaming && !canSend
                    Button {
                        Haptic.light()
                        if showStop {
                            Task { await store.stopStreaming() }
                        } else {
                            Task { await store.sendCurrentMessage() }
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(showStop ? theme.dangerRed : (canSend ? theme.accent : theme.accent.opacity(0.32)))
                                .frame(width: 36, height: 36)
                            if composer.isUploadingAnyImage {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.7)
                            } else if showStop {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.white)
                                    .frame(width: 12, height: 12)
                            } else {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(canSend ? .white : (theme.isDark ? Color.white.opacity(0.55) : Color.white.opacity(0.92)))
                            }
                        }
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.90))
                    .disabled(!canSend && !composer.isTurnStreaming)
                    .accessibilityIdentifier("composer_send_button")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, composer.stagedImages.isEmpty ? 10 : 6)
            .padding(.bottom, 10)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(theme.composerBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(speechInput.isRecording ? theme.dangerRed.opacity(0.55) : theme.border, lineWidth: speechInput.isRecording ? 1.1 : 0.9)
                    )
            )
            .padding(.horizontal, 12)

            ChatTelemetryBarView(theme: theme)
        }
        .padding(.top, 4)
        .background(theme.background)
        .onChange(of: speechInput.errorMessage) { err in
            if let err = err, !err.isEmpty {
                store.showToast(err)
                speechInput.errorMessage = nil
            }
        }
    }

    private var voiceRecordingBanner: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { idx in
                    let factor = CGFloat(idx + 1) * 0.22
                    let height = max(5, min(18, 5 + speechInput.audioLevel * 16 * (1.2 - abs(factor - 0.55))))
                    Capsule()
                        .fill(theme.dangerRed)
                        .frame(width: 3, height: height)
                        .animation(.easeOut(duration: 0.1), value: speechInput.audioLevel)
                }
            }
            .frame(width: 24, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(speechInput.isOnDevice ? "端侧语音识别中…" : "语音识别中…")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                Text(speechInput.liveTranscript.isEmpty ? "请开始说话，点击右侧完成" : speechInput.liveTranscript)
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                Haptic.light()
                speechInput.cancelRecording()
            } label: {
                Text("取消")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(theme.surfaceElevated))
            }
            .buttonStyle(.plain)

            Button {
                Haptic.light()
                speechInput.stopRecording()
            } label: {
                Text("完成")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(theme.accent))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.dangerRed.opacity(0.35), lineWidth: 0.8)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.28 : 0.08), radius: 10, y: 4)
    }

    private func stagedImageCard(_ item: StagedImageAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                Haptic.light()
                if item.errorMessage != nil && !item.isUploading {
                    Task { await store.retryUploadStagedImage(item) }
                } else {
                    onPreviewImage(PreviewImagePayload(image: item.image))
                }
            } label: {
                Image(uiImage: item.image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(item.errorMessage != nil ? theme.dangerRed.opacity(0.85) : theme.border, lineWidth: item.errorMessage != nil ? 1.2 : 0.7)
                    )
                    .overlay(
                        Group {
                            if item.isUploading {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.black.opacity(0.45))
                                    .overlay(
                                        ProgressView()
                                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                            .scaleEffect(0.8)
                                    )
                            } else if item.errorMessage != nil {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.black.opacity(0.58))
                                    .overlay(
                                        VStack(spacing: 2) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(.white)
                                            Text("重试")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundColor(.white)
                                        }
                                    )
                            }
                        }
                    )
            }
            .buttonStyle(.plain)

            Button {
                Haptic.light()
                composer.removeStagedImage(item)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.black.opacity(0.72)))
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .offset(x: 7, y: -7)
        }
        .padding(.top, 8)
        .padding(.trailing, 4)
    }

    private func recentPhotoStrip(_ item: RecentPhotoSuggestion) -> some View {
        HStack(spacing: 10) {
            Button {
                Haptic.light()
                recentPhotoMonitor.consumeCurrent { fullImage in
                    Task { await store.uploadImage(fullImage, compress: compressUpload) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(uiImage: item.thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(theme.border, lineWidth: 0.6)
                        )

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(item.isScreenshot ? "刚刚截的图" : "刚拍的照片")
                            .font(theme.font(13, weight: .semibold, scalable: false))
                            .foregroundColor(theme.textPrimary)
                        Text("点击一键贴入当前对话")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.textSecondary)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 17))
                        .foregroundColor(theme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(pressedScale: 0.98))

            Button {
                Haptic.light()
                recentPhotoMonitor.dismissCurrent()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(theme.textTertiary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(theme.surfaceElevated))
            }
            .buttonStyle(PressScaleButtonStyle(pressedScale: 0.90))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.menuBorder, lineWidth: 0.8)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.28 : 0.08), radius: 10, y: 4)
    }
}

// MARK: - Isolated Micro Telemetry Bar

private struct ChatTelemetryBarView: View {
    @EnvironmentObject var timeline: ChatTimelineStore
    @EnvironmentObject var sessionList: SessionListStore
    let theme: AppTheme

    private var isEmptyHome: Bool {
        sessionList.selectedSessionId == nil && timeline.messages.isEmpty
    }

    var body: some View {
        if !isEmptyHome && timeline.usage.hasAnyMetric {
            let leftParts: [String] = {
                var parts: [String] = []
                if timeline.usage.turns > 0 { parts.append("\(timeline.usage.turns) 轮") }
                if let calls = timeline.usage.calls, calls > 0 { parts.append("\(calls) 步") }
                if let tps = timeline.usage.avgTPS, tps > 0 { parts.append("\(Int(tps.rounded())) tok/s") }
                return parts
            }()

            HStack(spacing: 10) {
                if !leftParts.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge")
                            .font(.system(size: 10))
                        Text(leftParts.joined(separator: " · "))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let total = timeline.usage.totalTokens, total > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "cylinder")
                            .font(.system(size: 9.5))
                        let cachePart = timeline.usage.cacheHitPct.map { " · 缓存命中 \($0)%" } ?? ""
                        Text("\(SessionUsage.formatTokenCount(total)) tok\(cachePart)")
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }

                if let rawPct = timeline.usage.contextPercent {
                    let pct = min(100, max(0, rawPct))
                    HStack(spacing: 4) {
                        ZStack {
                            Circle()
                                .stroke(theme.textTertiary.opacity(0.3), lineWidth: 1.8)
                            Circle()
                                .trim(from: 0, to: CGFloat(pct) / 100.0)
                                .stroke(pct > 80 ? theme.warningAmber : theme.textSecondary, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 11, height: 11)
                        Text("\(pct)%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                    }
                }
            }
            .foregroundColor(theme.textTertiary)
            .padding(.horizontal, 18)
            .padding(.bottom, 4)
        } else {
            Spacer().frame(height: 6)
        }
    }
}

// MARK: - Floating Overlays Host (Isolated)

private struct ChatOverlayHostView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var navigation: AppNavigationStore
    @EnvironmentObject var composer: ComposerStore
    @EnvironmentObject var modelConfig: ModelConfigStore
    @EnvironmentObject var sessionList: SessionListStore

    let theme: AppTheme
    let inputHeight: CGFloat
    @Binding var compressUpload: Bool
    let onCamera: () -> Void
    let onPhotoLibrary: () -> Void
    let onExportChat: () -> Void

    var body: some View {
        let imgExtra: CGFloat = composer.stagedImages.isEmpty ? 0 : 78
        let hasTelemetry = sessionList.selectedSessionId != nil && store.timeline.usage.hasAnyMetric
        let aboveComposerOffset: CGFloat = (hasTelemetry ? 124 : 106) + imgExtra + max(0, inputHeight - 36)
        let aboveToolbarOffset: CGFloat = hasTelemetry ? 82 : 62

        Group {
            switch navigation.activeOverlay {
            case .none:
                EmptyView()
            case .modelSettings:
                HStack {
                    Spacer()
                    ModelSettingsPopover(theme: theme) {
                        withAnimation(MotionCurves.panel) {
                            navigation.activeOverlay = .modelPicker
                        }
                    }
                    .padding(.trailing, 12)
                }
                .padding(.bottom, aboveComposerOffset)
                .transition(.scale(scale: 0.94, anchor: .bottomTrailing).combined(with: .opacity))
            case .modelPicker:
                HStack {
                    Spacer()
                    ModelPickerPopover(theme: theme) {
                        withAnimation(MotionCurves.panel) {
                            navigation.activeOverlay = .modelSettings
                        }
                    }
                    .padding(.trailing, 12)
                }
                .padding(.bottom, aboveComposerOffset)
                .transition(.scale(scale: 0.95, anchor: .bottomTrailing).combined(with: .opacity))
            case .actions:
                ActionsPopover(
                    theme: theme,
                    compressUpload: $compressUpload,
                    onCamera: onCamera,
                    onPhotoLibrary: onPhotoLibrary,
                    onSlashCommand: { cmd in
                        Task { await store.executeSlashCommand(cmd) }
                    },
                    onExportChat: onExportChat
                )
                .padding(.horizontal, 12)
                .padding(.bottom, aboveToolbarOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            case .permissions:
                HStack {
                    PermissionPopover(selected: modelConfig.approvalMode, theme: theme) { mode in
                        Task { await store.applyApprovalMode(mode) }
                    }
                    .padding(.leading, 46)
                    Spacer()
                }
                .padding(.bottom, aboveComposerOffset)
                .transition(.scale(scale: 0.94, anchor: .bottomLeading).combined(with: .opacity))
            }
        }
    }
}

// MARK: - Queued Prompt Inline Edit Sheet

private struct QueuedMessageEditSheet: View {
    @Binding var draft: String
    let theme: AppTheme
    let onCancel: () -> Void
    let onSave: (String) -> Void

    var body: some View {
        NavigationView {
            ZStack {
                theme.groupedBackground.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 12) {
                    Text("修改排队中的消息内容（将重新排入队列等待执行）")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textSecondary)

                    TextEditor(text: $draft)
                        .font(theme.font(15.5))
                        .foregroundColor(theme.textPrimary)
                        .padding(10)
                        .frame(minHeight: 140, maxHeight: 260)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(theme.border, lineWidth: 0.8)
                                )
                        )

                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("编辑排队消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("queued_edit_save_button")
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private func hideKeyboardGlobal() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

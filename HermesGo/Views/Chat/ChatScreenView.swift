import AgentAppCore
import SwiftUI
import UIKit

struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

struct FreeTextSelectionPayload: Identifiable {
    let id = UUID()
    let text: String
    let title: String
}

/// Unified chat-level modal sheet state machine preventing iOS 15 multi-`.sheet` presentation collisions.
private enum ChatModalSheet: Identifiable {
    case camera
    case photoLibrary
    case documentPicker
    case share(SharePayload)
    case freeSelect(FreeTextSelectionPayload)
    case processDetail(ProcessEntry)
    case fullscreenTable(FullscreenTablePayload)
    case editQueued(ChatMessage)

    var id: String {
        switch self {
        case .camera: return "camera"
        case .photoLibrary: return "photoLibrary"
        case .documentPicker: return "documentPicker"
        case .share(let payload): return "share-\(payload.id.uuidString)"
        case .freeSelect(let payload): return "freeSelect-\(payload.id.uuidString)"
        case .processDetail(let entry): return "proc-\(entry.id)"
        case .fullscreenTable(let table): return "table-\(table.id.uuidString)"
        case .editQueued(let msg): return "editQueued-\(msg.id)"
        }
    }
}

/// Memoizes static content digests for completed (`!isStreaming && sendStatus == nil`) messages so
/// 33ms streaming ticks on a 220-message timeline compute row signatures in O(1) per historical message.
private final class CompletedMessageSignatureCache {
    struct Entry {
        let contentHash: Int
        let reasoningBytes: Int
        let bodyDigest: Int
        let processDigest: Int
        let estimatedBodyLines: Int
        let newlineCount: Int
    }

    private var entries: [String: Entry] = [:]

    func clear() {
        entries.removeAll(keepingCapacity: true)
    }

    func lookupOrCompute(for message: ChatMessage) -> Entry {
        var fullHasher = Hasher()
        fullHasher.combine(message.text)
        fullHasher.combine(message.reasoning)
        fullHasher.combine(message.errorMessage)
        fullHasher.combine(message.tokenCount)
        fullHasher.combine(message.durationSeconds)
        fullHasher.combine(message.images.count)
        for img in message.images {
            fullHasher.combine(img.id)
            fullHasher.combine(img.remoteURL)
            fullHasher.combine(img.diskCacheKey)
        }
        fullHasher.combine(message.toolCalls.count)
        for tc in message.toolCalls {
            fullHasher.combine(tc.id)
            fullHasher.combine(tc.status.rawValue)
            fullHasher.combine(tc.durationSeconds)
            fullHasher.combine(tc.summary)
            fullHasher.combine(tc.resultText)
            fullHasher.combine(tc.inlineDiff)
            fullHasher.combine(tc.progressPercent)
            fullHasher.combine(tc.progressMessage)
        }
        let contentHash = fullHasher.finalize()

        if let hit = entries[message.id], hit.contentHash == contentHash {
            return hit
        }

        let reasoningBytes = message.reasoning.utf8.count
        let imageCount = message.images.count
        let toolCount = message.toolCalls.count

        var bh = Hasher()
        bh.combine(message.text)
        bh.combine(imageCount)
        for img in message.images {
            bh.combine(img.id)
            bh.combine(img.remoteURL)
            bh.combine(img.diskCacheKey)
        }
        bh.combine(message.errorMessage)
        bh.combine(message.tokenCount)
        let bodyDigest = bh.finalize()

        var ph = Hasher()
        ph.combine(message.reasoning)
        ph.combine(message.durationSeconds)
        ph.combine(toolCount)
        for tc in message.toolCalls {
            ph.combine(tc.id)
            ph.combine(tc.status.rawValue)
            ph.combine(tc.durationSeconds)
            ph.combine(tc.progressPercent)
            ph.combine(tc.progressMessage)
            ph.combine(tc.summary)
            ph.combine(tc.inlineDiff)
            ph.combine(tc.resultText)
        }
        let processDigest = ph.finalize()

        let newlineCount = message.text.utf8.reduce(0) { $1 == 10 ? ($0 + 1) : $0 }
        let charCount = message.text.count
        let estLines = max(1, (charCount + 23) / 24)

        let entry = Entry(
            contentHash: contentHash,
            reasoningBytes: reasoningBytes,
            bodyDigest: bodyDigest,
            processDigest: processDigest,
            estimatedBodyLines: estLines,
            newlineCount: newlineCount
        )
        if entries.count > 450 {
            entries.removeAll(keepingCapacity: true)
        }
        entries[message.id] = entry
        return entry
    }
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
    @State private var compressUpload: Bool = true
    @State private var activeChatSheet: ChatModalSheet? = nil
    @State private var previewImage: PreviewImagePayload?
    @State private var sessionPendingDelete: SessionSummary?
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
                onFreeSelect: { activeChatSheet = .freeSelect($0) },
                onPreviewImage: { previewImage = $0 },
                onInspectProcessEntry: { activeChatSheet = .processDetail($0) },
                onOpenFullscreenTable: { activeChatSheet = .fullscreenTable($0) },
                onEditQueuedMessage: { msg in
                    queuedEditDraft = msg.text
                    activeChatSheet = .editQueued(msg)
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
                            activeChatSheet = .camera
                        },
                        onPhotoLibrary: {
                            navigation.activeOverlay = .none
                            activeChatSheet = .photoLibrary
                        },
                        onDocumentPicker: {
                            navigation.activeOverlay = .none
                            activeChatSheet = .documentPicker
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
        .sheet(item: $activeChatSheet) { sheet in
            switch sheet {
            case .camera:
                LegacyImagePicker(sourceType: .camera) { image in
                    Task { await store.uploadImage(image, compress: compressUpload) }
                }
            case .photoLibrary:
                MultiPhotoPicker(maxSelection: 4) { images in
                    Task { await store.uploadImages(images, compress: compressUpload) }
                }
            case .documentPicker:
                DocumentFilePicker(allowsMultipleSelection: true) { urls in
                    Task { await store.uploadFiles(from: urls, compressImages: compressUpload) }
                }
            case .share(let payload):
                ShareSheet(items: [payload.text])
            case .freeSelect(let payload):
                SelectableTextSheet(payload: payload, theme: theme)
                    .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
            case .processDetail(let entry):
                ProcessStepDetailSheet(entry: entry, theme: theme)
                    .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
            case .fullscreenTable(let payload):
                FullscreenTableSheet(payload: payload, theme: theme, linkContext: store.currentLinkContext)
                    .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
            case .editQueued(let queuedMsg):
                QueuedMessageEditSheet(
                    draft: $queuedEditDraft,
                    theme: theme,
                    onCancel: { activeChatSheet = nil },
                    onSave: { updated in
                        activeChatSheet = nil
                        Task { await store.editQueuedMessage(queuedMsg, newText: updated) }
                    }
                )
                .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
            }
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
        activeChatSheet = .share(SharePayload(text: lines.joined(separator: "\n")))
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
                        .accessibilityIdentifier("chat_top_bar_title")
                }
                Spacer(minLength: 4)

                Menu {
                    Button {
                        store.startNewSession(cwd: store.composer.selectedWorkspaceCwd)
                    } label: {
                        Label("新建对话", systemImage: "square.and.pencil")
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
                        let isFollowed = sessionList.isPinned(session)
                        Button {
                            Haptic.selection()
                            store.toggleFollowSession(session, showToast: true)
                        } label: {
                            Label(isFollowed ? "取消关注会话" : "关注当前会话", systemImage: isFollowed ? "pin.slash" : "pin")
                        }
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
    let onPreviewImage: (PreviewImagePayload) -> Void
    let onInspectProcessEntry: (ProcessEntry) -> Void
    let onOpenFullscreenTable: (FullscreenTablePayload) -> Void
    let onEditQueuedMessage: (ChatMessage) -> Void

    @State private var expandedProcessIds: Set<String> = []
    @State private var listContentWidth: CGFloat = max(240, UIScreen.main.bounds.width - 36)
    @State private var copiedMessageId: String?
    @State private var branchingMessageId: String?
    @State private var signatureCache = CompletedMessageSignatureCache()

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
            scrollToMessageRequest: timeline.scrollToMessageRequest,
            backgroundColor: UIColor(theme.background),
            horizontalInset: 18,
            handle: scrollHandle,
            onPinnedChanged: { pinned in
                isPinnedToBottom = pinned
            },
            onReadingPositionChanged: { pinned, anchorId in
                store.updateReadingPosition(isPinnedToBottom: pinned, anchorMessageId: anchorId)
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
            signatureCache.clear()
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
            let isBookmarked = timeline.isBookmarked(message: message)
            let isHighlighted = (timeline.highlightedMessageId == message.id)
            let staticEntry: CompletedMessageSignatureCache.Entry? = (!message.isStreaming && message.sendStatus == nil)
                ? signatureCache.lookupOrCompute(for: message)
                : nil

            if message.role == .user {
                var h = Hasher()
                h.combine(themeSig)
                h.combine(linkCtx.baseURL?.absoluteString)
                h.combine(linkCtx.profileName)
                h.combine(linkCtx.sessionId)
                if let entry = staticEntry {
                    h.combine(entry.bodyDigest)
                } else {
                    h.combine(message.text)
                    h.combine(message.images.count)
                    for img in message.images {
                        h.combine(img.id)
                        h.combine(img.remoteURL)
                        h.combine(img.diskCacheKey)
                    }
                }
                h.combine(message.sendStatus?.rawValue)
                h.combine(message.sendStatusDetail)
                h.combine(message.canEditQueued)
                h.combine(message.canCancelQueued)
                h.combine(isBookmarked)
                h.combine(isHighlighted)

                let estimatedLines = staticEntry?.estimatedBodyLines ?? max(1, (message.text.count + 19) / 20)
                let imgExtra: CGFloat = message.images.isEmpty ? 0 : 104
                let statusExtra: CGFloat = (message.sendStatus != nil) ? 48 : 0
                let estH: CGFloat = max(46, CGFloat(estimatedLines) * 23 + 24 + imgExtra + statusExtra)

                rows.append(ChatListRowDescriptor(
                    id: "msg-\(message.id)",
                    contentSignature: h.finalize(),
                    estimatedHeight: estH,
                    topSpacing: 22,
                    makeView: {
                        wrapCell(userMessageRow(message, isHighlighted: isHighlighted, linkContext: linkCtx))
                    }
                ))
            } else {
                let hasProcess = message.hasProcess
                if hasProcess {
                    let isExpanded = expandedProcessIds.contains(message.id)
                    var ph = Hasher()
                    ph.combine(themeSig)
                    ph.combine(message.isStreaming)
                    ph.combine(isExpanded)
                    if let entry = staticEntry {
                        ph.combine(entry.processDigest)
                    } else {
                        ph.combine(message.reasoning)
                        ph.combine(message.durationSeconds)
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
                    }
                    let hasReasoning = staticEntry != nil
                        ? (staticEntry!.reasoningBytes > 0 && !message.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        : !message.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let entryCount = (hasReasoning ? 1 : 0) + message.toolCalls.count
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
                    let isBranching = (branchingMessageId == message.id)
                    var bh = Hasher()
                    bh.combine(themeSig)
                    bh.combine(linkCtx.baseURL?.absoluteString)
                    bh.combine(linkCtx.profileName)
                    bh.combine(linkCtx.sessionId)
                    if let entry = staticEntry {
                        bh.combine(entry.bodyDigest)
                    } else {
                        bh.combine(message.text)
                        bh.combine(message.images.count)
                        for img in message.images {
                            bh.combine(img.id)
                            bh.combine(img.remoteURL)
                            bh.combine(img.diskCacheKey)
                        }
                        bh.combine(message.errorMessage)
                        bh.combine(message.tokenCount)
                    }
                    bh.combine(message.isStreaming)
                    bh.combine(message.formattedTime)
                    bh.combine(isBookmarked)
                    bh.combine(isCopied)
                    bh.combine(isBranching)
                    bh.combine(isHighlighted)

                    let newlineCount = staticEntry?.newlineCount ?? message.text.filter { $0 == "\n" }.count
                    let estLines = staticEntry?.estimatedBodyLines ?? max(1, (message.text.count + 23) / 24)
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
                                    isBranching: isBranching,
                                    isHighlighted: isHighlighted,
                                    linkContext: linkCtx
                                )
                            )
                        }
                    ))
                }
            }
        }

        for req in timeline.pendingApprovals {
            let isSubmitting = timeline.submittingApprovalIds.contains(req.id)
            let errText = timeline.approvalErrors[req.id]
            var ah = Hasher()
            ah.combine(themeSig)
            ah.combine(req.id)
            ah.combine(req.command)
            ah.combine(req.description)
            ah.combine(req.choices)
            ah.combine(isSubmitting)
            ah.combine(errText)
            rows.append(ChatListRowDescriptor(
                id: "approval-\(req.id)",
                contentSignature: ah.finalize(),
                estimatedHeight: 170 + (errText == nil ? 0 : 28),
                topSpacing: 22,
                makeView: {
                    wrapCell(
                        ApprovalCardView(
                            request: req,
                            theme: theme,
                            isSubmitting: isSubmitting,
                            errorMessage: errText
                        ) { choice in
                            Haptic.light()
                            Task { await store.respondApproval(req, choice: choice) }
                        }
                    )
                }
            ))
        }

        for req in timeline.pendingClarifies {
            let isSubmitting = timeline.submittingClarifyIds.contains(req.id)
            let errText = timeline.clarifyErrors[req.id]
            var ch = Hasher()
            ch.combine(themeSig)
            ch.combine(req.id)
            ch.combine(req.questions.count)
            ch.combine(isSubmitting)
            ch.combine(errText)
            var questionsHeight = 116 + (errText == nil ? 0 : 28)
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
                        ClarifyCardView(
                            request: req,
                            theme: theme,
                            isSubmitting: isSubmitting,
                            errorMessage: errText
                        ) { answers in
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
    private func userMessageRow(_ message: ChatMessage, isHighlighted: Bool, linkContext: LinkContext) -> some View {
        let maxBubbleTextWidth = max(120, listContentWidth - 44 - 32)
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.images.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(message.images) { imgItem in
                            messageImageThumbnail(imgItem, linkContext: linkContext)
                        }
                    }
                }
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let built = MarkdownRendererView.buildPlainLinkedNSAttributed(
                        message.text,
                        theme: theme,
                        linkContext: linkContext
                    )
                    SelectableRichTextView(
                        attributedText: built.attributed,
                        cacheKey: built.cacheKey,
                        maxWidth: maxBubbleTextWidth,
                        shrinkToFitWidth: true,
                        tintColor: UIColor(theme.accent),
                        onOpenURL: { url in
                            store.openLink(url)
                        }
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(theme.userBubble)
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(isHighlighted ? theme.accent : Color.clear, lineWidth: isHighlighted ? 1.5 : 0)
                            )
                    )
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
        isBranching: Bool,
        isHighlighted: Bool,
        linkContext: LinkContext
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !message.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(message.images) { imgItem in
                            messageImageThumbnail(imgItem, linkContext: linkContext)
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
                    onOpenFullscreenTable: onOpenFullscreenTable,
                    onOpenURL: { url in
                        store.openLink(url)
                    }
                )
                .equatable()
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

            // Assistant footer bar: Copy, Branch from node, Bookmark, Free Text Select, token usage, timestamp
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
                        guard branchingMessageId == nil else { return }
                        Haptic.light()
                        branchingMessageId = message.id
                        Task {
                            await store.branchSession(at: message)
                            branchingMessageId = nil
                        }
                    } label: {
                        if isBranching {
                            ProgressView()
                                .scaleEffect(0.58)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .disabled(branchingMessageId != nil)
                    .accessibilityIdentifier("message_branch_\(message.id)")
                    .accessibilityLabel("从此处创建分支")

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
                        onFreeSelect(FreeTextSelectionPayload(text: message.text, title: "自由选择文字"))
                    } label: {
                        Image(systemName: "text.cursor")
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textTertiary)
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityIdentifier("message_select_text_\(message.id)")
                    .accessibilityLabel("自由选择文字")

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
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.top, 2)
            }
        }
        .padding(isHighlighted ? 8 : 0)
        .background(
            Group {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(theme.accentSoft.opacity(0.65))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(theme.accent.opacity(0.6), lineWidth: 1.1)
                        )
                }
            }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func messageImageThumbnail(_ item: ChatImageItem, linkContext: LinkContext) -> some View {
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
                cacheScope: linkContext.cacheScope,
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
                case .unconfirmed:
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 10.5))
                        .foregroundColor(theme.warningAmber)
                    Text(message.sendStatusDetail ?? "发送结果待核对，请核实后重试")
                        .foregroundColor(theme.warningAmber)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
            .font(.system(size: 11.5))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("message_send_status_\(status.rawValue)")

            if status == .queued {
                let allowEdit = message.canEditQueued ?? true
                let allowCancel = message.canCancelQueued ?? true
                if allowEdit || allowCancel {
                    HStack(spacing: 8) {
                        if allowEdit {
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
                        }

                        if allowCancel {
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
                    }
                }
            } else if status == .failed || status == .unconfirmed {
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

// MARK: - Full-Message Cross-Block Free Selection Sheet ("字" Icon)

private struct SelectableTextSheet: View {
    let payload: FreeTextSelectionPayload
    let theme: AppTheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var copiedAll: Bool = false

    var body: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                FullScreenSelectableTextView(
                    text: payload.text,
                    font: theme.uiFont(16),
                    textColor: UIColor(theme.textPrimary),
                    lineSpacing: theme.lineSpacing(6.5),
                    tintColor: UIColor(theme.accent)
                )
            }
            .navigationTitle(payload.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(copiedAll ? "已复制" : "复制全部") {
                        Haptic.light()
                        UIPasteboard.general.string = payload.text
                        copiedAll = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedAll = false }
                    }
                    .foregroundColor(copiedAll ? theme.onlineGreen : theme.accent)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct FullScreenSelectableTextView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor
    let lineSpacing: CGFloat
    let tintColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.tintColor = tintColor
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 28, right: 18)
        tv.attributedText = makeAttributed()
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        uiView.tintColor = tintColor
        let next = makeAttributed()
        if !uiView.attributedText.isEqual(to: next) {
            uiView.attributedText = next
        }
    }

    private func makeAttributed() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style
        ])
    }
}

import SwiftUI
import UIKit

struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

struct ChatScreenView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var scrollHandle = ChatScrollHandle()
    @StateObject private var recentPhotoMonitor = RecentPhotoStripMonitor(
        isDemoMode: ProcessInfo.processInfo.arguments.contains("--uitest-demo")
    )
    @State private var inputHeight: CGFloat = 36
    @State private var visibleLimit: Int = 50
    @State private var expandedProcessIds: Set<String> = []
    @State private var isPinnedToBottom: Bool = true
    @State private var listContentWidth: CGFloat = max(240, UIScreen.main.bounds.width - 36)
    @State private var showCameraPicker: Bool = false
    @State private var showPhotoLibraryPicker: Bool = false
    @State private var compressUpload: Bool = true
    @State private var sharePayload: SharePayload?
    @State private var freeSelectPayload: FreeTextSelectionPayload?
    @State private var previewImage: PreviewImagePayload?
    @State private var copiedMessageId: String?
    @State private var sessionPendingDelete: SessionSummary?

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: store.typography)
    }

    private var isEmptyHome: Bool {
        store.selectedSessionId == nil && store.messages.isEmpty
    }

    private var isModelOverlayOpen: Bool {
        store.activeOverlay == .modelSettings || store.activeOverlay == .modelPicker
    }

    var body: some View {
        VStack(spacing: 0) {
            topNavigationBar

            ZStack(alignment: .bottom) {
                if isEmptyHome {
                    emptyHomeView
                } else {
                    messageListView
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

            composerSection
        }
        .background(theme.background.ignoresSafeArea())
        .onAppear {
            recentPhotoMonitor.refresh()
        }
        .overlay(
            Group {
                if store.activeOverlay != .none {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(MotionCurves.swift) {
                                store.activeOverlay = .none
                            }
                        }
                }
            }
        )
        .overlay(overlayPopovers, alignment: .bottom)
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
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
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

    // MARK: - Top Navigation Bar

    private var topNavigationBar: some View {
        HStack(spacing: 12) {
            Button {
                Haptic.light()
                hideKeyboard()
                store.activeOverlay = .none
                withAnimation(MotionCurves.drawer) {
                    store.isDrawerOpen.toggle()
                }
            } label: {
                Image(systemName: "line.3.horizontal")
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
                    if store.isStreaming {
                        ProgressView()
                            .scaleEffect(0.58)
                            .frame(width: 13, height: 13)
                    }
                    Text(store.selectedSession?.displayTitle ?? "新对话")
                        .font(theme.font(15.5, weight: .medium, scalable: false))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)

                Menu {
                    Button {
                        store.startNewSession(cwd: store.selectedWorkspaceCwd)
                    } label: {
                        Label("新建对话", systemImage: "square.and.pencil")
                    }
                    Button {
                        Task { await store.executeSlashCommand("/compact") }
                    } label: {
                        Label("压缩上下文", systemImage: "arrow.triangle.2.circlepath.circle")
                    }
                    Button {
                        exportCurrentTranscript()
                    } label: {
                        Label("导出 Markdown", systemImage: "square.and.arrow.up")
                    }
                    if let session = store.selectedSession {
                        Divider()
                        Button(role: .destructive) {
                            sessionPendingDelete = session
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

    // MARK: - Empty Home View

    private var emptyHomeView: some View {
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

                if !store.connectionState.isConnected {
                    Button {
                        if let server = store.activeServer {
                            Task { await store.connect(to: server, userInitiated: true) }
                        } else {
                            store.isServerSetupPresented = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if store.connectionState.isConnectingOrReconnecting {
                                ProgressView().scaleEffect(0.65)
                            } else {
                                Circle()
                                    .fill(theme.warningAmber)
                                    .frame(width: 7, height: 7)
                            }
                            Text(store.activeServer == nil ? "点击配置 NAS 连接" : "\(store.connectionState.statusText) · 点击重连")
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

            // Quick host + interactive workspace picker right above composer
            HStack(spacing: 16) {
                Button {
                    Haptic.light()
                    store.isSettingsPresented = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 12))
                        Text(store.activeServer?.name ?? "未连接")
                            .font(.system(size: 13))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5))
                    }
                    .foregroundColor(theme.textSecondary)
                }
                .buttonStyle(.plain)

                Menu {
                    if store.workspaces.isEmpty {
                        Text("暂无可选项目目录")
                    } else {
                        ForEach(store.workspaces) { ws in
                            Button {
                                store.selectedWorkspaceCwd = ws.path
                            } label: {
                                if ws.path == store.selectedWorkspaceCwd {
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
                        Text(store.currentWorkspaceDisplayName)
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
        .onTapGesture { hideKeyboard() }
    }

    // MARK: - Message List (Native UIKit UIScrollView Container)

    private var messageListView: some View {
        let totalCount = store.messages.count
        let hiddenCount = max(0, totalCount - visibleLimit)
        let displayedMessages = hiddenCount > 0 ? Array(store.messages.suffix(visibleLimit)) : store.messages
        let sessionKey = store.selectedSessionId ?? "new_session"
        let lastHasProcess = store.messages.last(where: { $0.role == .assistant })?.isStreaming == true
            && store.messages.last(where: { $0.role == .assistant })?.hasProcess == true

        return NativeChatListView(
            sessionKey: sessionKey,
            scrollRequestId: store.scrollToBottomToken,
            scrollRequestAnimated: store.scrollToBottomAnimated,
            scrollRequestOnlyIfPinned: store.scrollToBottomOnlyIfPinned,
            backgroundColor: UIColor(theme.background),
            horizontalInset: 18,
            handle: scrollHandle,
            onPinnedChanged: { pinned in
                isPinnedToBottom = pinned
            },
            onReadingScrollChanged: { active in
                store.setReadingScrollActive(active)
            },
            onContentWidthChanged: { width in
                listContentWidth = width
            },
            onBackgroundTap: {
                hideKeyboard()
            }
        ) {
            VStack(alignment: .leading, spacing: 22) {
                if store.isLoadingMessages && store.messages.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("加载会话中...")
                            .font(.system(size: 13))
                            .foregroundColor(theme.textTertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else if !store.isLoadingMessages && store.messages.isEmpty {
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
                }

                if hiddenCount > 0 {
                    HStack {
                        Spacer()
                        Button {
                            Haptic.light()
                            scrollHandle.preserveAnchorOnNextResize()
                            visibleLimit += 40
                        } label: {
                            Text("显示更早的 \(hiddenCount) 条消息")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(theme.accent)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(theme.accentSoft))
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.bottom, 4)
                }

                ForEach(displayedMessages) { message in
                    messageRow(message)
                }

                ForEach(store.pendingApprovals) { req in
                    ApprovalCardView(request: req, theme: theme) { choice in
                        Haptic.light()
                        Task { await store.respondApproval(req, choice: choice) }
                    }
                }

                ForEach(store.pendingClarifies) { req in
                    ClarifyCardView(request: req, theme: theme) { answers in
                        Haptic.light()
                        Task { await store.respondClarify(req, answers: answers) }
                    }
                }

                if store.isStreaming && !lastHasProcess {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.7)
                        if store.statusLine == "正在中断..." {
                            Text("正在中断…")
                                .font(.system(size: 13.5))
                                .foregroundColor(theme.textSecondary)
                        } else {
                            RunningStatusLabelView(
                                startedAt: store.activeTurnStartedAt ?? Date(),
                                fontSize: 13.5,
                                color: theme.textSecondary
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.background)
        .onChange(of: store.selectedSessionId) { newId in
            if newId != nil {
                visibleLimit = 50
                expandedProcessIds.removeAll()
                isPinnedToBottom = true
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: ChatMessage) -> some View {
        if message.role == .user {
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
                            linkContext: store.currentLinkContext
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
                                freeSelectPayload = FreeTextSelectionPayload(text: message.text, title: "自由选择文字")
                            } label: {
                                Label("自由选择文字", systemImage: "text.cursor")
                            }
                            Button {
                                UIPasteboard.general.string = message.text
                                store.showToast("已复制消息")
                            } label: {
                                Label("复制消息", systemImage: "doc.on.doc")
                            }
                        }
                    }
                    if let status = message.sendStatus {
                        userSendStatusLabel(for: message, status: status)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if message.hasProcess {
                    ProcessGroupView(
                        reasoning: message.reasoning,
                        toolCalls: message.toolCalls,
                        isStreaming: message.isStreaming,
                        startedAt: message.startedAt ?? store.activeTurnStartedAt,
                        durationSeconds: message.durationSeconds,
                        isExpanded: expandedProcessIds.contains(message.id),
                        theme: theme,
                        onToggleExpand: {
                            scrollHandle.preserveAnchorOnNextResize()
                            if expandedProcessIds.contains(message.id) {
                                expandedProcessIds.remove(message.id)
                            } else {
                                expandedProcessIds.insert(message.id)
                            }
                        }
                    )
                }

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
                        linkContext: store.currentLinkContext,
                        onLoadImageData: { urlStr in
                            try await store.http.fetchImageData(from: urlStr, sessionId: store.selectedSessionId)
                        },
                        onPreviewImage: { img in
                            previewImage = PreviewImagePayload(image: img)
                        }
                    )
                    .equatable()
                    .contextMenu {
                        Button {
                            freeSelectPayload = FreeTextSelectionPayload(text: message.text, title: "自由选择文字")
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
                            sharePayload = SharePayload(text: message.text)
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

                // Assistant footer bar: Copy, Share, real token usage (if present), timestamp
                if !message.isStreaming && !message.text.isEmpty {
                    HStack(spacing: 16) {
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
                            Image(systemName: copiedMessageId == message.id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 13.5))
                                .foregroundColor(copiedMessageId == message.id ? theme.onlineGreen : theme.textTertiary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptic.light()
                            freeSelectPayload = FreeTextSelectionPayload(text: message.text, title: "自由选择文字")
                        } label: {
                            Image(systemName: "text.cursor")
                                .font(.system(size: 13.5))
                                .foregroundColor(theme.textTertiary)
                        }
                        .buttonStyle(PressScaleButtonStyle())
                        .accessibilityLabel("自由选择文字")

                        Button {
                            Haptic.light()
                            sharePayload = SharePayload(text: message.text)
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
    }

    @ViewBuilder
    private func messageImageThumbnail(_ item: ChatImageItem) -> some View {
        if let uiImg = item.uiImage {
            Button {
                Haptic.light()
                previewImage = PreviewImagePayload(image: uiImg)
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
                    try await store.http.fetchImageData(from: targetURL, sessionId: store.selectedSessionId)
                },
                onPreview: { uiImg in
                    previewImage = PreviewImagePayload(image: uiImg)
                }
            )
        }
    }

    // MARK: - Composer Bar + Inside Staged Image Thumbnails + Real Telemetry

    private var composerSection: some View {
        VStack(spacing: 6) {
            if let recent = recentPhotoMonitor.suggestion {
                recentPhotoStrip(recent)
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 8) {
                // Staged image thumbnails INSIDE composer top (matches Screenshot 4)
                if !store.stagedImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(store.stagedImages) { item in
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        Haptic.light()
                                        if item.errorMessage != nil && !item.isUploading {
                                            Task { await store.retryUploadStagedImage(item) }
                                        } else {
                                            previewImage = PreviewImagePayload(image: item.image)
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
                                        store.removeStagedImage(item)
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
                        }
                        .padding(.horizontal, 2)
                    }
                }

                AutoGrowingTextView(
                    text: $store.composerText,
                    calculatedHeight: $inputHeight,
                    placeholder: isEmptyHome ? "描述你想要构建的内容，/ 调用指令" : "发消息或创建任务，/ 调用指令",
                    font: theme.uiFont(16),
                    textColor: UIColor(theme.textPrimary),
                    placeholderColor: UIColor(theme.textTertiary),
                    enterToSend: store.enterToSend,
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

                HStack(spacing: 12) {
                    // Plus / Close button
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(MotionCurves.panel) {
                            store.activeOverlay = (store.activeOverlay == .actions) ? .none : .actions
                        }
                    } label: {
                        Image(systemName: store.activeOverlay == .actions ? "xmark" : "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(theme.surfaceElevated))
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("composer_plus_button")

                    // Shield approval mode button
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(MotionCurves.panel) {
                            store.activeOverlay = (store.activeOverlay == .permissions) ? .none : .permissions
                        }
                    } label: {
                        Image(systemName: store.approvalMode.iconName)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundColor(store.activeOverlay == .permissions ? theme.accent : theme.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("composer_shield_button")

                    Spacer(minLength: 4)

                    // Model + colored reasoning effort trigger -> opens Stage 1 ModelSettingsPopover
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(MotionCurves.panel) {
                            store.activeOverlay = isModelOverlayOpen ? .none : .modelSettings
                        }
                        if store.modelProviders.isEmpty {
                            Task { await store.refreshModels() }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(store.currentModelShortName)
                                .font(theme.font(13.5, weight: .medium, scalable: false))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                            if store.currentModelSupportsReasoning && store.supportedEffortsForCurrentModel.count > 1 && !store.currentModel.isEmpty {
                                Text(store.reasoningEffort.displayName)
                                    .font(theme.font(13, weight: .semibold, scalable: false))
                                    .foregroundColor(store.reasoningEffort.accentColor)
                                    .fixedSize()
                            }
                            Image(systemName: isModelOverlayOpen ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityIdentifier("composer_model_button")

                    // Send / Stop circular button
                    let hasText = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let canSend = (hasText || store.hasReadyStagedImages) && !store.isUploadingAnyImage
                    Button {
                        Haptic.light()
                        if store.isStreaming && !canSend {
                            Task { await store.stopStreaming() }
                        } else {
                            Task { await store.sendCurrentMessage() }
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(store.isStreaming && !canSend ? theme.dangerRed : (canSend ? theme.accent : theme.accent.opacity(0.32)))
                                .frame(width: 36, height: 36)
                            if store.isUploadingAnyImage {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.7)
                            } else if store.isStreaming && !canSend {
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
                    .disabled(!canSend && !store.isStreaming)
                    .accessibilityIdentifier("composer_send_button")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, store.stagedImages.isEmpty ? 10 : 6)
            .padding(.bottom, 10)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(theme.composerBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(theme.border, lineWidth: 0.9)
                    )
            )
            .padding(.horizontal, 12)

            // Micro telemetry bar — ONLY render real backend-reported metrics (zero fake 0%)
            if !isEmptyHome && store.usage.hasAnyMetric {
                telemetryBar
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            } else {
                Spacer().frame(height: 6)
            }
        }
        .padding(.top, 4)
        .background(theme.background)
    }

    private var telemetryBar: some View {
        let leftParts: [String] = {
            var parts: [String] = []
            if store.usage.turns > 0 { parts.append("\(store.usage.turns) 轮") }
            if let calls = store.usage.calls, calls > 0 { parts.append("\(calls) 步") }
            if let tps = store.usage.avgTPS, tps > 0 { parts.append("\(Int(tps.rounded())) tok/s") }
            return parts
        }()

        return HStack(spacing: 10) {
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

            if let total = store.usage.totalTokens, total > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "cylinder")
                        .font(.system(size: 9.5))
                    let cachePart = store.usage.cacheHitPct.map { " · 缓存命中 \($0)%" } ?? ""
                    Text("\(SessionUsage.formatTokenCount(total)) tok\(cachePart)")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            if let rawPct = store.usage.contextPercent {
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

    // MARK: - Floating Overlays Anchored Above Composer

    @ViewBuilder
    private var overlayPopovers: some View {
        let imgExtra: CGFloat = store.stagedImages.isEmpty ? 0 : 78
        let hasTelemetry = !isEmptyHome && store.usage.hasAnyMetric
        let aboveComposerOffset: CGFloat = (hasTelemetry ? 124 : 106) + imgExtra + max(0, inputHeight - 36)
        let aboveToolbarOffset: CGFloat = hasTelemetry ? 82 : 62
        Group {
            switch store.activeOverlay {
            case .none:
                EmptyView()
            case .modelSettings:
                HStack {
                    Spacer()
                    ModelSettingsPopover(theme: theme) {
                        withAnimation(MotionCurves.panel) {
                            store.activeOverlay = .modelPicker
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
                            store.activeOverlay = .modelSettings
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
                    onCamera: {
                        store.activeOverlay = .none
                        showCameraPicker = true
                    },
                    onPhotoLibrary: {
                        store.activeOverlay = .none
                        showPhotoLibraryPicker = true
                    },
                    onSlashCommand: { cmd in
                        Task { await store.executeSlashCommand(cmd) }
                    },
                    onExportChat: {
                        store.activeOverlay = .none
                        exportCurrentTranscript()
                    }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, aboveToolbarOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            case .permissions:
                HStack {
                    PermissionPopover(selected: store.approvalMode, theme: theme) { mode in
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

    private func exportCurrentTranscript() {
        var lines: [String] = ["# \(store.selectedSession?.displayTitle ?? "HermesGo 对话")", ""]
        for m in store.messages {
            lines.append(m.role == .user ? "## 用户" : "## Hermes")
            lines.append(m.text)
            lines.append("")
        }
        sharePayload = SharePayload(text: lines.joined(separator: "\n"))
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

            if status == .failed {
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

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

import SwiftUI
import UIKit

struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

private struct BottomAnchorYKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct ChatScreenView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var inputHeight: CGFloat = 36
    @State private var visibleLimit: Int = 50
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var isAutoScrollEnabled: Bool = true
    @State private var isUserDraggingList: Bool = false
    @State private var isProgrammaticScrolling: Bool = false
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var showImagePicker: Bool = false
    @State private var imagePickerSource: UIImagePickerController.SourceType = .photoLibrary
    @State private var compressUpload: Bool = true
    @State private var sharePayload: SharePayload?
    @State private var previewImage: PreviewImagePayload?
    @State private var copiedMessageId: String?

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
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

                // Floating scroll-to-bottom pill
                if !isEmptyHome && !isAutoScrollEnabled {
                    HStack {
                        Spacer()
                        Button {
                            Haptic.light()
                            isAutoScrollEnabled = true
                            NotificationCenter.default.post(name: .hermesScrollToBottom, object: nil)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(theme.textPrimary)
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle()
                                        .fill(theme.surfaceElevated)
                                        .overlay(Circle().stroke(theme.border, lineWidth: 0.9))
                                )
                                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 16)
                        .padding(.bottom, 10)
                    }
                    .transition(.opacity.combined(with: .scale))
                }
            }

            composerSection
        }
        .background(theme.background)
        .overlay(
            Group {
                if store.activeOverlay != .none {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.16)) {
                                store.activeOverlay = .none
                            }
                        }
                }
            }
        )
        .overlay(overlayPopovers, alignment: .bottom)
        .sheet(isPresented: $showImagePicker) {
            LegacyImagePicker(sourceType: imagePickerSource) { image in
                Task { await store.uploadImage(image, compress: compressUpload) }
            }
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: [payload.text])
        }
        .fullScreenCover(item: $previewImage) { payload in
            FullscreenImageViewer(image: payload.image)
        }
    }

    // MARK: - Top Navigation Bar

    private var topNavigationBar: some View {
        HStack(spacing: 12) {
            Button {
                Haptic.light()
                hideKeyboard()
                store.activeOverlay = .none
                withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.86)) {
                    store.isDrawerOpen.toggle()
                }
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
                        .font(.system(size: 15.5, weight: .medium))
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
                            Task { await store.deleteSession(session) }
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

    // MARK: - Message List

    private var messageListView: some View {
        let totalCount = store.messages.count
        let hiddenCount = max(0, totalCount - visibleLimit)
        let displayedMessages = hiddenCount > 0 ? Array(store.messages.suffix(visibleLimit)) : store.messages

        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                // Use eager VStack over a windowed tail instead of LazyVStack to avoid iOS 15 visibility culling blank screens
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
                            .id(message.id)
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

                    if let status = store.statusLine, store.isStreaming {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            Text(status)
                                .font(.system(size: 13))
                                .foregroundColor(theme.textSecondary)
                        }
                        .padding(.top, 2)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("BOTTOM_ANCHOR")
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: BottomAnchorYKey.self,
                                    value: g.frame(in: .named("chatScroll")).maxY
                                )
                            }
                        )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            .coordinateSpace(name: "chatScroll")
            .background(
                GeometryReader { g in
                    theme.background
                        .onAppear { scrollViewportHeight = g.size.height }
                        .onChange(of: g.size.height) { scrollViewportHeight = $0 }
                }
            )
            .onPreferenceChange(BottomAnchorYKey.self) { maxY in
                guard scrollViewportHeight > 0, !store.messages.isEmpty, !isProgrammaticScrolling else { return }
                let nearBottom = maxY <= scrollViewportHeight + 70
                if isAutoScrollEnabled != nearBottom {
                    isAutoScrollEnabled = nearBottom
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { _ in
                        isUserDraggingList = true
                        isProgrammaticScrolling = false
                        scrollSettleTask?.cancel()
                    }
                    .onEnded { _ in
                        isUserDraggingList = false
                    }
            )
            .onTapGesture { hideKeyboard() }
            .onAppear {
                visibleLimit = 50
                isAutoScrollEnabled = true
                if !store.messages.isEmpty {
                    performScrollToBottom(proxy: proxy, animated: false, settlePasses: true)
                }
            }
            .onChange(of: store.scrollToBottomToken) { _ in
                if !store.messages.isEmpty {
                    performScrollToBottom(proxy: proxy, animated: false, settlePasses: true)
                }
            }
            .onChange(of: store.messages.count) { _ in
                if isAutoScrollEnabled && !isUserDraggingList && !store.messages.isEmpty {
                    performScrollToBottom(proxy: proxy, animated: false, settlePasses: true)
                }
            }
            .onChange(of: store.messages.last?.text.count ?? 0) { _ in
                if isAutoScrollEnabled && store.isStreaming && !isUserDraggingList {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .hermesScrollToBottom)) { _ in
                performScrollToBottom(proxy: proxy, animated: true, settlePasses: true)
            }
            .onDisappear {
                scrollSettleTask?.cancel()
            }
        }
        // Recreate ScrollViewReader + UIScrollView per session so stale contentOffset never blanks shorter chats on iOS 15
        .id(store.selectedSessionId ?? "new_session")
    }

    private func performScrollToBottom(proxy: ScrollViewProxy, animated: Bool, settlePasses: Bool) {
        guard !store.messages.isEmpty else { return }
        scrollSettleTask?.cancel()
        isAutoScrollEnabled = true
        isProgrammaticScrolling = true

        DispatchQueue.main.async {
            guard !isUserDraggingList, !store.messages.isEmpty else { return }
            if animated {
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
            }
        }

        guard settlePasses else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isProgrammaticScrolling = false
            }
            return
        }

        scrollSettleTask = Task { @MainActor in
            let delaysMs: [UInt64] = [80, 260]
            for delay in delaysMs {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                if Task.isCancelled || isUserDraggingList || store.messages.isEmpty { return }
                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if !Task.isCancelled {
                isProgrammaticScrolling = false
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
                        Text(message.text)
                            .font(.system(size: 16))
                            .foregroundColor(theme.textPrimary)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(theme.userBubble)
                            )
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if message.hasProcess {
                    ProcessGroupView(
                        reasoning: message.reasoning,
                        toolCalls: message.toolCalls,
                        isStreaming: message.isStreaming,
                        durationSeconds: message.durationSeconds,
                        theme: theme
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
                }

                if !message.text.isEmpty {
                    MarkdownRendererView(markdown: message.text, theme: theme)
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
                            sharePayload = SharePayload(text: message.text)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 13.5))
                                .foregroundColor(theme.textTertiary)
                        }
                        .buttonStyle(.plain)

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
        } else if let urlStr = item.remoteURL, let url = URL(string: urlStr) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                default:
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.surfaceElevated)
                        .frame(width: 96, height: 96)
                        .overlay(Image(systemName: "photo").foregroundColor(theme.textTertiary))
                }
            }
        }
    }

    // MARK: - Composer Bar + Inside Staged Image Thumbnails + Real Telemetry

    private var composerSection: some View {
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                // Staged image thumbnails INSIDE composer top (matches Screenshot 4)
                if !store.stagedImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(store.stagedImages) { item in
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        Haptic.light()
                                        previewImage = PreviewImagePayload(image: item.image)
                                    } label: {
                                        Image(uiImage: item.image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 64, height: 64)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .stroke(theme.border, lineWidth: 0.7)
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
                    textColor: UIColor(theme.textPrimary),
                    placeholderColor: UIColor(theme.textTertiary),
                    enterToSend: store.enterToSend,
                    onSend: {
                        Task { await store.sendCurrentMessage() }
                    }
                )
                .frame(maxWidth: .infinity)
                .frame(height: inputHeight)
                .padding(.horizontal, 4)

                HStack(spacing: 12) {
                    // Plus / Close button
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            store.activeOverlay = (store.activeOverlay == .actions) ? .none : .actions
                        }
                    } label: {
                        Image(systemName: store.activeOverlay == .actions ? "xmark" : "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(theme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("composer_plus_button")

                    // Shield approval mode button
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            store.activeOverlay = (store.activeOverlay == .permissions) ? .none : .permissions
                        }
                    } label: {
                        Image(systemName: store.approvalMode.iconName)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundColor(store.activeOverlay == .permissions ? theme.accent : theme.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("composer_shield_button")

                    Spacer(minLength: 4)

                    // Model + colored reasoning effort trigger -> opens Stage 1 ModelSettingsPopover
                    Button {
                        Haptic.light()
                        hideKeyboard()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            store.activeOverlay = isModelOverlayOpen ? .none : .modelSettings
                        }
                        if store.modelProviders.isEmpty {
                            Task { await store.refreshModels() }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(store.currentModelShortName)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                            if store.currentModelSupportsReasoning && store.supportedEffortsForCurrentModel.count > 1 && !store.currentModel.isEmpty {
                                Text(store.reasoningEffort.displayName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(store.reasoningEffort.accentColor)
                                    .fixedSize()
                            }
                            Image(systemName: isModelOverlayOpen ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)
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
                    .buttonStyle(.plain)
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
                }
            }
        }
        .foregroundColor(theme.textTertiary)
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
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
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
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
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
                        imagePickerSource = .camera
                        showImagePicker = true
                    },
                    onPhotoLibrary: {
                        store.activeOverlay = .none
                        imagePickerSource = .photoLibrary
                        showImagePicker = true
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

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

extension Notification.Name {
    static let hermesScrollToBottom = Notification.Name("hermesgo.scrollToBottom")
}

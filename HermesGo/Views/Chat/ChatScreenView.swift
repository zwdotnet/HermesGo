import SwiftUI
import UIKit

struct SharePayload: Identifiable {
    let id = UUID()
    let text: String
}

struct ChatScreenView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var inputHeight: CGFloat = 34
    @State private var isAutoScrollEnabled: Bool = true
    @State private var showImagePicker: Bool = false
    @State private var imagePickerSource: UIImagePickerController.SourceType = .photoLibrary
    @State private var compressUpload: Bool = true
    @State private var sharePayload: SharePayload?
    @State private var copiedMessageId: String?

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
    }

    private var isEmptyHome: Bool {
        store.selectedSessionId == nil && store.messages.isEmpty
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
    }

    // MARK: - Top Navigation Bar (Screenshots 1 & 8)

    private var topNavigationBar: some View {
        HStack(spacing: 12) {
            Button {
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
                // Work / Chat segmented pill (Screenshot 8)
                HStack(spacing: 2) {
                    ForEach(HomeMode.allCases, id: \.self) { mode in
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                store.homeMode = mode
                            }
                        } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 13.5, weight: store.homeMode == mode ? .semibold : .regular))
                                .foregroundColor(store.homeMode == mode ? theme.textPrimary : theme.textSecondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(store.homeMode == mode ? theme.selectedRow : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(
                    Capsule()
                        .fill(theme.surface)
                        .overlay(Capsule().stroke(theme.border, lineWidth: 0.7))
                )
            } else {
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    if store.isStreaming {
                        Circle()
                            .fill(theme.onlineGreen)
                            .frame(width: 7, height: 7)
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

    // MARK: - Empty Home View (Screenshot 8)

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
                            Task { await store.connect(to: server) }
                        } else {
                            store.isServerSetupPresented = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(theme.warningAmber)
                                .frame(width: 7, height: 7)
                            Text(store.activeServer == nil ? "点击配置 NAS 连接" : "\(store.connectionState.statusText) · 点击重连")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(theme.surface))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()

            // Quick selector row right above composer (Screenshot 8)
            HStack(spacing: 14) {
                Button {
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

                HStack(spacing: 5) {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                    Text(currentWorkspaceLabel)
                        .font(.system(size: 13))
                        .lineLimit(1)
                }
                .foregroundColor(theme.textSecondary)

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        store.activeOverlay = (store.activeOverlay == .permissions) ? .none : .permissions
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(store.approvalMode.shortLabel)
                            .font(.system(size: 12.5))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5))
                    }
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(theme.surfaceElevated))
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .contentShape(Rectangle())
        .onTapGesture { hideKeyboard() }
    }

    private var currentWorkspaceLabel: String {
        if store.selectedWorkspaceCwd.isEmpty { return "默认工作区" }
        let last = (store.selectedWorkspaceCwd as NSString).lastPathComponent
        return last.isEmpty ? store.selectedWorkspaceCwd : last
    }

    // MARK: - Message List (Screenshot 1)

    private var messageListView: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if store.isLoadingMessages && store.messages.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView().padding(.top, 48)
                            Spacer()
                        }
                    }

                    ForEach(store.messages) { message in
                        messageRow(message)
                            .id(message.id)
                    }

                    // Active Approval Requests
                    ForEach(store.pendingApprovals) { req in
                        ApprovalCardView(request: req, theme: theme) { choice in
                            Task { await store.respondApproval(req, choice: choice) }
                        }
                    }

                    // Active Clarify Requests
                    ForEach(store.pendingClarifies) { req in
                        ClarifyCardView(request: req, theme: theme) { answers in
                            Task { await store.respondClarify(req, answers: answers) }
                        }
                    }

                    if let status = store.statusLine, store.isStreaming {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            Text(status)
                                .font(.system(size: 12.5))
                                .foregroundColor(theme.textSecondary)
                        }
                        .padding(.top, 2)
                    }

                    Color.clear
                        .frame(height: 8)
                        .id("BOTTOM_ANCHOR")
                        .onAppear { isAutoScrollEnabled = true }
                        .onDisappear { isAutoScrollEnabled = false }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 16)
            }
            .onTapGesture { hideKeyboard() }
            .onChange(of: store.messages.count) { _ in
                if isAutoScrollEnabled {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
            }
            .onChange(of: store.messages.last?.text.count ?? 0) { _ in
                if isAutoScrollEnabled && store.isStreaming {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .hermesScrollToBottom)) { _ in
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: ChatMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.text)
                        .font(.system(size: 15.5))
                        .foregroundColor(theme.textPrimary)
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(theme.userBubble)
                        )
                    if !message.attachments.isEmpty {
                        Text("附件: \(message.attachments.joined(separator: ", "))")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.textTertiary)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if !message.reasoning.isEmpty {
                    ThinkingCardView(
                        text: message.reasoning,
                        isStreaming: message.isStreaming && message.text.isEmpty,
                        theme: theme
                    )
                }

                if !message.toolCalls.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(message.toolCalls) { tool in
                            ToolCallCardView(tool: tool, theme: theme)
                        }
                    }
                }

                if !message.text.isEmpty {
                    MarkdownRendererView(markdown: message.text, theme: theme)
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

                // Assistant footer bar (Screenshot 1: copy, bookmark, share, usage tokens, time)
                if !message.isStreaming && !message.text.isEmpty {
                    HStack(spacing: 16) {
                        Spacer()
                        Button {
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
                            if let idx = store.messages.firstIndex(where: { $0.id == message.id }) {
                                store.messages[idx].isBookmarked.toggle()
                            }
                        } label: {
                            Image(systemName: message.isBookmarked ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 13.5))
                                .foregroundColor(message.isBookmarked ? theme.accent : theme.textTertiary)
                        }
                        .buttonStyle(.plain)

                        Button {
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

    // MARK: - Composer Bar + Bottom Micro Telemetry (Screenshot 1)

    private var composerSection: some View {
        VStack(spacing: 6) {
            if !store.stagedImagePaths.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.stagedImagePaths, id: \.self) { path in
                            HStack(spacing: 5) {
                                Image(systemName: "photo")
                                    .font(.system(size: 11))
                                Text((path as NSString).lastPathComponent)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                Button {
                                    store.stagedImagePaths.removeAll(where: { $0 == path })
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                }
                                .buttonStyle(.plain)
                            }
                            .foregroundColor(theme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(theme.surfaceElevated))
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            VStack(spacing: 8) {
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
                .frame(height: inputHeight)
                .padding(.horizontal, 4)

                HStack(spacing: 12) {
                    // Plus / Close button (Screenshot 6)
                    Button {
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

                    // Shield permission button (Screenshot 7)
                    Button {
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

                    Spacer()

                    // Model picker trigger (Screenshot 4)
                    Button {
                        hideKeyboard()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            store.activeOverlay = (store.activeOverlay == .modelPicker) ? .none : .modelPicker
                        }
                        if store.modelProviders.isEmpty {
                            Task { await store.refreshModels() }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(store.currentModelShortName)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                            Image(systemName: store.activeOverlay == .modelPicker ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("composer_model_button")

                    // Send / Stop circular button
                    let canSend = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.stagedImagePaths.isEmpty
                    Button {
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
                            if store.isUploadingAttachment {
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
            .padding(.top, 10)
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

            // Micro telemetry bar (Screenshot 1 bottom line!)
            if !isEmptyHome {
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
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: "gauge")
                    .font(.system(size: 10))
                let tpsPart = store.usage.avgTPS.map { " · \(Int($0.rounded())) tok/s" } ?? ""
                Text("\(max(1, store.usage.turns)) 轮 · \(store.usage.calls) 步\(tpsPart)")
                    .font(.system(size: 10.5))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if store.usage.totalTokens > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "cylinder")
                        .font(.system(size: 9.5))
                    let cachePart = store.usage.cacheHitPct.map { " · 缓存命中 \($0)%" } ?? ""
                    Text("\(SessionUsage.formatTokenCount(store.usage.totalTokens)) tok\(cachePart)")
                        .font(.system(size: 10.5))
                        .lineLimit(1)
                }
            }

            // Context ring
            let pct = min(100, max(0, store.usage.contextPercent))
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
        .foregroundColor(theme.textTertiary)
    }

    // MARK: - Floating Overlays Anchored Above Composer

    @ViewBuilder
    private var overlayPopovers: some View {
        let aboveComposerOffset: CGFloat = isEmptyHome ? 108 : 132
        let aboveToolbarOffset: CGFloat = isEmptyHome ? 62 : 84
        Group {
            switch store.activeOverlay {
            case .none:
                EmptyView()
            case .modelPicker:
                HStack {
                    Spacer()
                    ModelPickerPopover(theme: theme)
                        .padding(.trailing, 12)
                }
                .padding(.bottom, aboveComposerOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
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
                .transition(.move(edge: .bottom).combined(with: .opacity))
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

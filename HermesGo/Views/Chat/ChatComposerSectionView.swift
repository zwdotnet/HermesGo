import AgentAppCore
import SwiftUI
import UIKit

// MARK: - Composer Bar (ZERO ChatTimelineStore Observation!)

struct ComposerSectionContainer: View {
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
                if composer.hasAnyStagedAttachments {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(composer.stagedImages) { item in
                                stagedImageCard(item)
                            }
                            ForEach(composer.stagedFiles) { item in
                                stagedFileCard(item)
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
                            if composer.isUploadingAnyAttachment {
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
            .padding(.top, !composer.hasAnyStagedAttachments ? 10 : 6)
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

    private func stagedFileCard(_ item: StagedFileAttachment) -> some View {
        let ext = (item.filename as NSString).pathExtension.lowercased()
        let iconName: String = {
            switch ext {
            case "ppt", "pptx", "key": return "rectangle.on.rectangle.angled"
            case "pdf": return "doc.richtext.fill"
            case "doc", "docx", "pages": return "doc.text.fill"
            case "xls", "xlsx", "csv", "numbers": return "tablecells.fill"
            case "zip", "tar", "gz", "7z", "rar": return "doc.zipper"
            case "mp3", "wav", "m4a", "aac", "ogg", "flac": return "waveform"
            case "mp4", "mov", "mkv", "webm", "avi": return "film.fill"
            default: return "doc.fill"
            }
        }()

        return ZStack(alignment: .topTrailing) {
            Button {
                Haptic.light()
                if item.errorMessage != nil && !item.isUploading {
                    Task { await store.retryUploadStagedFile(item) }
                }
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(item.errorMessage != nil ? theme.dangerRed.opacity(0.15) : theme.accentSoft)
                        if item.isUploading {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else if item.errorMessage != nil {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(theme.dangerRed)
                        } else {
                            Image(systemName: iconName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(theme.accent)
                        }
                    }
                    .frame(width: 34, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.filename)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(item.isUploading ? "上传中…" : (item.errorMessage != nil ? "上传失败，点击重试" : (item.formattedSize.isEmpty ? "已就绪" : item.formattedSize)))
                            .font(.system(size: 10.5))
                            .foregroundColor(item.errorMessage != nil ? theme.dangerRed : theme.textTertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: 196, minHeight: 54, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(item.errorMessage != nil ? theme.dangerRed.opacity(0.8) : theme.border, lineWidth: item.errorMessage != nil ? 1.1 : 0.7)
                        )
                )
            }
            .buttonStyle(.plain)

            Button {
                Haptic.light()
                composer.removeStagedFile(item)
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

struct ChatTelemetryBarView: View {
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

struct ChatOverlayHostView: View {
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
    let onDocumentPicker: () -> Void
    let onExportChat: () -> Void

    var body: some View {
        let imgExtra: CGFloat = !composer.hasAnyStagedAttachments ? 0 : 78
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
                    onDocumentPicker: onDocumentPicker,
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

struct QueuedMessageEditSheet: View {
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

func hideKeyboardGlobal() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

import AgentAppCore
import SwiftUI
import UIKit

// MARK: - Shared Provider Icon Helper

struct ProviderBadgeIcon: View {
    let slug: String
    let theme: AppTheme

    var body: some View {
        let lower = slug.lowercased()
        let (symbol, tint): (String, Color) = {
            if lower.contains("google") || lower.contains("vertex") || lower.contains("gemini") {
                return ("sparkle", Color(hex: 0xA855F7))
            }
            if lower.contains("deepseek") {
                return ("waveform.path.ecg", Color(hex: 0x3B82F6))
            }
            if lower.contains("openai") || lower.contains("codex") || lower.contains("gpt") {
                return ("atom", Color(hex: 0x10B981))
            }
            if lower.contains("anthropic") || lower.contains("claude") {
                return ("sun.min.fill", Color(hex: 0xF59E0B))
            }
            if lower.contains("router") || lower.contains("relay") || lower.contains("custom") || lower.contains("proxy") {
                return ("bolt.fill", Color(hex: 0x8B5CF6))
            }
            return ("cpu", Color(hex: 0x5B8DEF))
        }()

        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.surfaceElevated)
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
        }
        .frame(width: 26, height: 26)
    }
}

// MARK: - Stage 1 (Screenshots 10-13): Model Summary + Reasoning Effort Slider Card

struct ModelSettingsPopover: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var modelConfig: ModelConfigStore
    let theme: AppTheme
    let onOpenModelPicker: () -> Void
    @State private var previewEffort: ReasoningEffortLevel? = nil

    var body: some View {
        let effort = previewEffort ?? modelConfig.reasoningEffort
        let levels = modelConfig.supportedEffortsForCurrentModel
        let cardBg = theme.floatSurface

        VStack(alignment: .leading, spacing: 10) {
            // Model selector row -> taps into Stage 2 full ModelPickerPopover
            Button {
                Haptic.light()
                onOpenModelPicker()
            } label: {
                HStack(spacing: 10) {
                    Text("模型")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                    Spacer(minLength: 8)
                    ProviderBadgeIcon(slug: modelConfig.currentProvider, theme: theme)
                    Text(modelConfig.currentModelShortName)
                        .font(.system(size: 14.5))
                        .foregroundColor(theme.textSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(theme.textTertiary)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, modelConfig.currentModelSupportsReasoning && levels.count > 1 ? 4 : 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("model_settings_open_picker")

            // Reasoning effort slider block with animated gradient + starfield particles
            if modelConfig.currentModelSupportsReasoning && levels.count > 1 {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("推理等级")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                        Spacer()
                        Text(effort.displayName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(effort.accentColor)
                            .animation(.easeInOut(duration: 0.2), value: effort)
                    }

                    ReasoningEffortSlider(
                        levels: levels,
                        selected: effort,
                        theme: theme,
                        onPreviewChanged: { liveLevel in
                            previewEffort = liveLevel
                        },
                        onSelect: { newLevel in
                            previewEffort = newLevel
                            Task {
                                await store.setReasoningEffort(newLevel)
                                previewEffort = nil
                            }
                        }
                    )
                    .frame(height: 36)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(theme.sunken)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(
                                    effort.showsGlowBorder ? effort.accentColor.opacity(theme.isDark ? 0.55 : 0.42) : theme.border,
                                    lineWidth: effort.showsGlowBorder ? 1.1 : 0.7
                                )
                        )
                        .shadow(
                            color: effort.particleCount >= 18 ? effort.accentColor.opacity(0.28) : .clear,
                            radius: 10,
                            y: 2
                        )
                )
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
                .animation(MotionCurves.control, value: effort)
            }

            // Explicit scope indicator + opt-in "设为默认" so session switches never silently overwrite gateway main config
            HStack(spacing: 6) {
                Text(store.sessionList.selectedSessionId != nil ? "范围：仅当前会话" : "范围：当前新对话")
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.textTertiary)
                Spacer(minLength: 4)
                if !modelConfig.currentModel.isEmpty {
                    Button {
                        Haptic.light()
                        Task {
                            await store.selectModel(
                                provider: modelConfig.currentProvider,
                                model: modelConfig.currentModel,
                                setAsGlobalDefault: true
                            )
                        }
                    } label: {
                        Text("设为默认")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(theme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(theme.accentSoft))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .frame(width: 292)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(theme.menuBorder, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.48 : 0.16), radius: 22, y: 10)
    }
}

struct ReasoningEffortSlider: View {
    let levels: [ReasoningEffortLevel]
    let selected: ReasoningEffortLevel
    let theme: AppTheme
    var onPreviewChanged: (ReasoningEffortLevel?) -> Void = { _ in }
    let onSelect: (ReasoningEffortLevel) -> Void

    @State private var dragIndex: Int?
    private let haptic = UISelectionFeedbackGenerator()

    private var activeIndex: Int {
        if let d = dragIndex { return max(0, min(levels.count - 1, d)) }
        return levels.firstIndex(of: selected) ?? 0
    }

    private var activeLevel: ReasoningEffortLevel {
        levels[activeIndex]
    }

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 32
            let thumbSize: CGFloat = 32
            let totalWidth = max(thumbSize + 1, geo.size.width)
            let usableWidth = totalWidth - thumbSize
            let stepCount = max(1, levels.count - 1)
            let fraction = CGFloat(activeIndex) / CGFloat(stepCount)
            let thumbX = fraction * usableWidth
            let fillWidth = thumbX + thumbSize * 0.52

            ZStack(alignment: .leading) {
                // Base track
                Capsule()
                    .fill(theme.isDark ? Color(hex: 0x2F3138) : Color(hex: 0xE6E8EE))
                    .frame(height: trackHeight)

                // Step notch dots on inactive side
                ForEach(0..<levels.count, id: \.self) { idx in
                    let dotX = thumbSize * 0.5 + (CGFloat(idx) / CGFloat(stepCount)) * usableWidth
                    Circle()
                        .fill(theme.textTertiary.opacity(idx > activeIndex ? 0.45 : 0))
                        .frame(width: 4, height: 4)
                        .position(x: dotX, y: geo.size.height * 0.5)
                }

                // Active gradient fill + animated starfield particles on Medium/High/Max
                if activeLevel != .none {
                    ZStack {
                        LinearGradient(
                            colors: activeLevel.trackGradientColors,
                            startPoint: .leading,
                            endPoint: .trailing
                        )

                        if activeLevel.particleCount > 0 {
                            StarfieldParticleLayer(count: activeLevel.particleCount)
                        }
                    }
                    .frame(width: min(totalWidth, fillWidth + thumbSize * 0.48), height: trackHeight)
                    .clipShape(Capsule())
                    .animation(MotionCurves.control, value: activeIndex)
                }

                // Crisp circular white thumb
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize - 2, height: thumbSize - 2)
                    .shadow(color: .black.opacity(0.24), radius: 4, x: 0, y: 1.5)
                    .offset(x: thumbX + 1)
                    .animation(MotionCurves.control, value: activeIndex)
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let clampedX = min(totalWidth, max(0, value.location.x))
                        let ratio = clampedX / totalWidth
                        let idx = Int((ratio * CGFloat(stepCount)).rounded())
                        let safeIdx = max(0, min(levels.count - 1, idx))
                        if dragIndex != safeIdx {
                            dragIndex = safeIdx
                            haptic.selectionChanged()
                            onPreviewChanged(levels[safeIdx])
                        }
                    }
                    .onEnded { value in
                        let clampedX = min(totalWidth, max(0, value.location.x))
                        let ratio = clampedX / totalWidth
                        let idx = max(0, min(levels.count - 1, Int((ratio * CGFloat(stepCount)).rounded())))
                        dragIndex = nil
                        onPreviewChanged(levels[idx])
                        onSelect(levels[idx])
                    }
            )
            .accessibilityIdentifier("reasoning_effort_slider")
        }
    }
}

private struct StarfieldParticleLayer: View {
    let count: Int

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                guard size.width > 4, size.height > 4 else { return }
                for i in 0..<count {
                    let seed = Double(i) * 1.6180339
                    let baseX = (seed * 73.13).truncatingRemainder(dividingBy: 1.0)
                    let baseY = (seed * 41.77).truncatingRemainder(dividingBy: 1.0)
                    let speed = 0.08 + (seed * 19.3).truncatingRemainder(dividingBy: 0.14)
                    let phase = seed * 6.28318
                    let xFrac = (baseX + t * speed).truncatingRemainder(dividingBy: 1.0)
                    let yFrac = 0.16 + baseY * 0.68
                    let twinkle = 0.3 + 0.7 * (0.5 + 0.5 * sin(t * (2.2 + speed * 8.0) + phase))
                    let radius = 0.9 + (seed * 11.7).truncatingRemainder(dividingBy: 1.45)

                    let rect = CGRect(
                        x: xFrac * size.width - radius,
                        y: yFrac * size.height - radius,
                        width: radius * 2,
                        height: radius * 2
                    )
                    context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(twinkle)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Stage 2: Searchable Provider-Grouped Model Picker (Exact provider::model matching)

struct ModelPickerPopover: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var modelConfig: ModelConfigStore
    @EnvironmentObject var navigation: AppNavigationStore
    let theme: AppTheme
    let onBack: () -> Void

    private var filteredGroups: [(provider: ModelProviderGroup, models: [String])] {
        let q = modelConfig.modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? modelConfig.displayModelProviders : modelConfig.modelProviders
        return base.compactMap { group in
            let matches: [String]
            if q.isEmpty {
                matches = group.models
            } else if group.name.lowercased().contains(q) || group.slug.lowercased().contains(q) {
                matches = group.models
            } else {
                matches = group.models.filter { $0.lowercased().contains(q) }
            }
            return matches.isEmpty ? nil : (group, matches)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header: back arrow + search field + eye visibility toggle + refresh
            HStack(spacing: 10) {
                Button {
                    Haptic.light()
                    onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)

                TextField("搜索模型", text: $modelConfig.modelSearchText)
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textPrimary)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)

                Button {
                    Haptic.selection()
                    withAnimation(.easeInOut(duration: 0.16)) {
                        modelConfig.showAllModels.toggle()
                    }
                    store.showToast(modelConfig.showAllModels ? "已显示全部模型" : "仅显示已启用模型", duration: 1.6)
                } label: {
                    Image(systemName: modelConfig.showAllModels ? "eye" : "eye.slash")
                        .font(.system(size: 14))
                        .foregroundColor(modelConfig.showAllModels ? theme.accent : theme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("model_picker_toggle_all")

                if modelConfig.isLoadingModels {
                    ProgressView().scaleEffect(0.68).frame(width: 24, height: 24)
                } else {
                    Button {
                        Haptic.light()
                        Task { await store.refreshModels(refresh: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)

            Divider().background(theme.divider)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if filteredGroups.isEmpty {
                        VStack(spacing: 8) {
                            Text(modelConfig.isLoadingModels ? "正在加载模型列表..." : "未找到已启用模型")
                                .font(.system(size: 13.5))
                                .foregroundColor(theme.textTertiary)
                            if !modelConfig.showAllModels && !modelConfig.modelProviders.isEmpty {
                                Button("显示全部模型") {
                                    modelConfig.showAllModels = true
                                }
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(theme.accent)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else {
                        ForEach(filteredGroups, id: \.provider.id) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.provider.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(theme.textSecondary)
                                    .padding(.horizontal, 16)

                                ForEach(item.models, id: \.self) { model in
                                    let isSelected = modelConfig.isModelSelected(provider: item.provider.slug, model: model)
                                    Button {
                                        Haptic.selection()
                                        Task {
                                            await store.selectModel(provider: item.provider.slug, model: model)
                                        }
                                        withAnimation(MotionCurves.panel) {
                                            navigation.activeOverlay = .modelSettings
                                        }
                                    } label: {
                                        HStack(spacing: 11) {
                                            ProviderBadgeIcon(slug: item.provider.slug, theme: theme)
                                            Text(ModelConfigStore.shortModelName(model))
                                                .font(.system(size: 14.5, weight: isSelected ? .semibold : .regular))
                                                .foregroundColor(isSelected ? theme.accent : theme.textPrimary)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if isSelected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 12, weight: .bold))
                                                    .foregroundColor(theme.accent)
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 7)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 12)
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(theme.menuBorder, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.48 : 0.16), radius: 22, y: 10)
    }
}

// MARK: - Plus Actions & Slash Commands Popover

struct ActionsPopover: View {
    let theme: AppTheme
    @Binding var compressUpload: Bool
    let onCamera: () -> Void
    let onPhotoLibrary: () -> Void
    let onDocumentPicker: () -> Void
    let onSlashCommand: (String) -> Void
    let onExportChat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("添加")

            HStack(spacing: 12) {
                Button {
                    Haptic.light()
                    onCamera()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "camera")
                            .font(.system(size: 16))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 22)
                        Text("拍照")
                            .font(.system(size: 15))
                            .foregroundColor(theme.textPrimary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                qualityToggle
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            HStack(spacing: 12) {
                Button {
                    Haptic.light()
                    onPhotoLibrary()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "photo")
                            .font(.system(size: 16))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 22)
                        Text("添加媒体")
                            .font(.system(size: 15))
                            .foregroundColor(theme.textPrimary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                qualityToggle
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Button {
                Haptic.light()
                onDocumentPicker()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.badge.plus")
                        .font(.system(size: 16))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: 22)
                    Text("添加文件")
                        .font(.system(size: 15))
                        .foregroundColor(theme.textPrimary)
                    Spacer()
                    Text("文档 / 表格 / PPT")
                        .font(.system(size: 12))
                        .foregroundColor(theme.textTertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("actions_add_file_button")

            Divider().background(theme.divider).padding(.vertical, 6)

            sectionHeader("指令")

            commandRow(icon: "arrow.triangle.2.circlepath.circle", title: "压缩", cmd: "/compact", subtitle: "压缩以上对话内容") {
                onSlashCommand("/compact")
            }
            commandRow(icon: "plus.bubble", title: "新对话", cmd: "/new", subtitle: "开启全新上下文会话") {
                onSlashCommand("/new")
            }
            commandRow(icon: "info.circle", title: "状态", cmd: "/status", subtitle: "查看当前会话与服务状态") {
                onSlashCommand("/status")
            }
            commandRow(icon: "clock", title: "定时任务", cmd: "/cron", subtitle: "查看或触发定时任务") {
                onSlashCommand("/cron")
            }
            commandRow(icon: "square.and.arrow.up", title: "导出对话", cmd: "/export", subtitle: "分享为 Markdown") {
                onExportChat()
            }
        }
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(theme.menuBorder, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.48 : 0.16), radius: 22, y: 10)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(theme.textTertiary)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
            .padding(.top, 2)
    }

    private var qualityToggle: some View {
        HStack(spacing: 0) {
            Button {
                Haptic.selection()
                compressUpload = false
            } label: {
                Text("原图")
                    .font(.system(size: 11.5, weight: !compressUpload ? .semibold : .regular))
                    .foregroundColor(!compressUpload ? theme.textPrimary : theme.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(!compressUpload ? theme.selectedRow : Color.clear))
            }
            .buttonStyle(.plain)

            Button {
                Haptic.selection()
                compressUpload = true
            } label: {
                Text("压缩")
                    .font(.system(size: 11.5, weight: compressUpload ? .semibold : .regular))
                    .foregroundColor(compressUpload ? theme.textPrimary : theme.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(compressUpload ? theme.selectedRow : Color.clear))
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.background.opacity(0.5)))
    }

    private func commandRow(icon: String, title: String, cmd: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptic.light()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15.5))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundColor(theme.textPrimary)
                Text(cmd)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(theme.textTertiary)
                Spacer(minLength: 6)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Compact Permission Mode Popover (Real Hermes approvals.mode: manual | smart | off)

struct PermissionPopover: View {
    let selected: ApprovalModeOption
    let theme: AppTheme
    let onSelect: (ApprovalModeOption) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ApprovalModeOption.allCases) { option in
                let isSelected = (option == selected)
                Button {
                    Haptic.selection()
                    onSelect(option)
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: option.iconName)
                            .font(.system(size: 15))
                            .foregroundColor(isSelected ? theme.accent : theme.textPrimary)
                            .frame(width: 20)
                        Text(option.title)
                            .font(.system(size: 14.5, weight: isSelected ? .medium : .regular))
                            .foregroundColor(isSelected ? theme.accent : theme.textPrimary)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 196)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(theme.menuBorder, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.46 : 0.15), radius: 20, y: 8)
    }
}

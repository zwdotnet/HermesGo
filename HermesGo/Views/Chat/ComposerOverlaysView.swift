import SwiftUI

// MARK: - Screenshot 4: Searchable Provider-Grouped Model Picker

struct ModelPickerPopover: View {
    @EnvironmentObject var store: AppStore
    let theme: AppTheme

    private var filteredGroups: [(provider: ModelProviderGroup, models: [String])] {
        let q = store.modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.modelProviders.compactMap { group in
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
            // Search bar header
            HStack(spacing: 8) {
                TextField("搜索模型", text: $store.modelSearchText)
                    .font(.system(size: 15))
                    .foregroundColor(theme.textPrimary)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if store.isLoadingModels {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Button {
                        Task { await store.refreshModels(refresh: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14))
                            .foregroundColor(theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            Divider().background(theme.divider)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if filteredGroups.isEmpty {
                        Text(store.isLoadingModels ? "正在加载模型列表..." : "未找到可用模型")
                            .font(.system(size: 13.5))
                            .foregroundColor(theme.textTertiary)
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
                                    let isSelected = (store.currentModel == model)
                                    let isFeatured = item.provider.featuredModels?.contains(model) == true
                                    Button {
                                        Task { await store.selectModel(provider: item.provider.slug, model: model) }
                                    } label: {
                                        HStack(spacing: 11) {
                                            providerIcon(slug: item.provider.slug)
                                            Text(shortModelLabel(model))
                                                .font(.system(size: 14.5, weight: isSelected ? .semibold : .regular))
                                                .foregroundColor(isSelected ? theme.accent : theme.textPrimary)
                                                .lineLimit(1)
                                            if isFeatured {
                                                Text("推荐")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundColor(theme.accent)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Capsule().fill(theme.accentSoft))
                                            }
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
            .frame(maxHeight: 330)
        }
        .frame(width: 292)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(theme.isDark ? Color(hex: 0x26272C) : Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(theme.border, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.42), radius: 22, y: 10)
    }

    private func shortModelLabel(_ model: String) -> String {
        if let slash = model.lastIndex(of: "/") {
            return String(model[model.index(after: slash)...])
        }
        return model
    }

    private func providerIcon(slug: String) -> some View {
        let lower = slug.lowercased()
        let (symbol, tint): (String, Color) = {
            if lower.contains("google") || lower.contains("vertex") || lower.contains("gemini") {
                return ("sparkle", Color(hex: 0xA855F7))
            }
            if lower.contains("deepseek") {
                return ("waveform.path.ecg", Color(hex: 0x3B82F6))
            }
            if lower.contains("openai") || lower.contains("gpt") {
                return ("atom", Color(hex: 0x10B981))
            }
            if lower.contains("anthropic") || lower.contains("claude") {
                return ("sun.min.fill", Color(hex: 0xF59E0B))
            }
            return ("cpu", Color(hex: 0x5B8DEF))
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.surfaceElevated)
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
        }
        .frame(width: 26, height: 26)
    }
}

// MARK: - Screenshot 6: Plus Actions & Slash Commands Popover

struct ActionsPopover: View {
    let theme: AppTheme
    @Binding var compressUpload: Bool
    let onCamera: () -> Void
    let onPhotoLibrary: () -> Void
    let onSlashCommand: (String) -> Void
    let onExportChat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("添加")

            HStack(spacing: 12) {
                Button(action: onCamera) {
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
                Button(action: onPhotoLibrary) {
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
            commandRow(icon: "clock", title: "定时任务", cmd: "/cron", subtitle: "查看或触发 NAS 定时任务") {
                onSlashCommand("/cron")
            }
            commandRow(icon: "square.and.arrow.up", title: "导出对话", cmd: "/export", subtitle: "分享当前会话 Markdown 文本") {
                onExportChat()
            }
        }
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(theme.isDark ? Color(hex: 0x24252A) : Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(theme.border, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.42), radius: 22, y: 10)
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
                compressUpload = false
            } label: {
                Text("原图")
                    .font(.system(size: 11.5, weight: !compressUpload ? .semibold : .regular))
                    .foregroundColor(!compressUpload ? theme.textPrimary : theme.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(!compressUpload ? theme.selectedRow : Color.clear)
                    )
            }
            .buttonStyle(.plain)

            Button {
                compressUpload = true
            } label: {
                Text("压缩")
                    .font(.system(size: 11.5, weight: compressUpload ? .semibold : .regular))
                    .foregroundColor(compressUpload ? theme.textPrimary : theme.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(compressUpload ? theme.selectedRow : Color.clear)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.background.opacity(0.5)))
    }

    private func commandRow(icon: String, title: String, cmd: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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

// MARK: - Screenshot 7: Compact Permission Mode Popover

struct PermissionPopover: View {
    let selected: ApprovalModeOption
    let theme: AppTheme
    let onSelect: (ApprovalModeOption) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ApprovalModeOption.allCases) { option in
                let isSelected = (option == selected)
                Button {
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
        .frame(width: 206)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(theme.isDark ? Color(hex: 0x24252A) : Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(theme.border, lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.42), radius: 20, y: 8)
    }
}

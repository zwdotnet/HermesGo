import AgentAppCore
import SwiftUI

/// Dedicated sheet for viewing, filtering, and managing followed/watched sessions across all workspaces.
/// iOS 15.0+ compatible (`NavigationView` + `.navigationViewStyle(.stack)`).
struct FollowedSessionsSheetView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var sessionList: SessionListStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentationMode) private var presentationMode

    @State private var searchText: String = ""

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredFollowed: [FollowedSessionEntry] {
        let q = trimmedQuery
        guard !q.isEmpty else { return sessionList.followedSessions }
        return sessionList.followedSessions.filter { item in
            item.session.displayTitle.lowercased().contains(q)
                || (item.session.preview ?? "").lowercased().contains(q)
                || item.workspaceName.lowercased().contains(q)
        }
    }

    private var unpinnedCandidates: [SessionWorkspaceItem] {
        let all = sessionList.unpinnedActiveSessions(matching: trimmedQuery)
        return trimmedQuery.isEmpty ? Array(all.prefix(8)) : all
    }

    var body: some View {
        NavigationView {
            ZStack {
                theme.groupedBackground.ignoresSafeArea()
                VStack(spacing: 0) {
                    if !sessionList.sessions.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textTertiary)
                            TextField("搜索关注会话或工作区...", text: $searchText)
                                .font(.system(size: 14))
                                .foregroundColor(theme.textPrimary)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 14))
                                        .foregroundColor(theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.surface))
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 8)
                    }

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            followedListSection
                            autoFollowRulesSection
                            if !unpinnedCandidates.isEmpty {
                                quickAddSection
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 28)
                    }
                }
            }
            .navigationTitle("关注会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismissSheet()
                    }
                    .accessibilityIdentifier("followed_sheet_close_button")
                }
                if sessionList.followedUnreadCount > 0 {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("全部已读") {
                            Haptic.selection()
                            sessionList.markAllFollowedUnreadAsRead()
                            store.showToast("已将未读会话全部标为已读", duration: 1.8)
                        }
                        .accessibilityIdentifier("followed_sheet_mark_all_read_button")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var followedListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("当前关注")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(theme.textSecondary)
                if !sessionList.followedSessions.isEmpty {
                    Text("\(sessionList.followedSessions.count)")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(theme.surfaceElevated))
                }
                Spacer()
            }
            .padding(.horizontal, 4)

            if filteredFollowed.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "pin")
                        .font(.system(size: 26))
                        .foregroundColor(theme.textTertiary)
                    Text(sessionList.followedSessions.isEmpty ? "暂无关注会话" : "没有匹配的关注会话")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundColor(theme.textSecondary)
                    if sessionList.followedSessions.isEmpty {
                        Text("点击会话右侧图钉图标、长按会话菜单，或在下方快速添加关注；运行中与未读回复会话也会按规则自动汇集于此。")
                            .font(.system(size: 12.5))
                            .foregroundColor(theme.textTertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .background(cardBackground)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(filteredFollowed.enumerated()), id: \.element.id) { idx, item in
                        followedCardRow(item)
                        if idx < filteredFollowed.count - 1 {
                            Divider()
                                .background(theme.divider)
                                .padding(.leading, 40)
                        }
                    }
                }
                .background(cardBackground)
            }
        }
    }

    private func followedCardRow(_ item: FollowedSessionEntry) -> some View {
        let isSelected = sessionList.selectedSessionId == item.id

        return HStack(spacing: 10) {
            Button {
                Haptic.light()
                dismissSheet()
                Task { await store.openSession(id: item.id) }
            } label: {
                HStack(spacing: 10) {
                    statusIndicator(for: item)
                        .frame(width: 16, height: 16)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.session.displayTitle)
                            .font(theme.font(14.5, weight: isSelected ? .semibold : .medium, scalable: false))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            Text(item.workspaceName)
                                .font(.system(size: 12))
                                .foregroundColor(theme.textTertiary)
                                .lineLimit(1)

                            statusTag(for: item)

                            if !item.session.relativeTimeString.isEmpty {
                                Text("·")
                                    .font(.system(size: 11))
                                    .foregroundColor(theme.textTertiary.opacity(0.7))
                                Text(item.session.relativeTimeString)
                                    .font(.system(size: 11.5))
                                    .monospacedDigit()
                                    .foregroundColor(theme.textTertiary)
                                    .fixedSize()
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("followed_sheet_row_\(item.id)")

            HStack(spacing: 6) {
                if item.isUnread {
                    Button {
                        Haptic.selection()
                        sessionList.markSessionRead(item.id)
                    } label: {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 15))
                            .foregroundColor(theme.onlineGreen)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("标为已读")
                }

                Button {
                    Haptic.selection()
                    store.toggleFollowSession(item.session)
                } label: {
                    Image(systemName: item.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 14))
                        .foregroundColor(item.isPinned ? theme.accent : theme.textTertiary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("followed_sheet_pin_\(item.id)")
                .accessibilityLabel(item.isPinned ? "取消固定关注" : "固定关注")
            }
        }
        .padding(.horizontal, 14)
        .background(isSelected ? theme.selectedRow.opacity(0.55) : Color.clear)
    }

    private var autoFollowRulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("自动关注规则")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ruleToggleRow(
                    title: "自动关注运行中会话",
                    subtitle: "正在后台生成或执行工具的会话自动置顶显示",
                    isOn: $sessionList.followRunningSessions,
                    accessibilityId: "followed_rule_running_toggle"
                )
                Divider()
                    .background(theme.divider)
                    .padding(.leading, 14)
                ruleToggleRow(
                    title: "自动关注未读回复",
                    subtitle: "后台完成后显示绿点提醒，打开阅读后自动消退",
                    isOn: $sessionList.followUnreadSessions,
                    accessibilityId: "followed_rule_unread_toggle"
                )
            }
            .background(cardBackground)
        }
    }

    private func ruleToggleRow(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        accessibilityId: String
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: theme.onlineGreen))
                .accessibilityIdentifier(accessibilityId)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var quickAddSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("从最近会话快速关注")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(unpinnedCandidates.enumerated()), id: \.element.id) { idx, entry in
                    HStack(spacing: 10) {
                        Button {
                            Haptic.light()
                            dismissSheet()
                            Task { await store.openSession(id: entry.session.id) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.session.displayTitle)
                                    .font(theme.font(14, weight: .regular, scalable: false))
                                    .foregroundColor(theme.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    Text(entry.workspaceName)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(theme.textTertiary)
                                        .lineLimit(1)
                                    if !entry.session.relativeTimeString.isEmpty {
                                        Text("·")
                                            .font(.system(size: 11))
                                            .foregroundColor(theme.textTertiary.opacity(0.7))
                                        Text(entry.session.relativeTimeString)
                                            .font(.system(size: 11.5))
                                            .monospacedDigit()
                                            .foregroundColor(theme.textTertiary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptic.selection()
                            store.toggleFollowSession(entry.session)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pin")
                                    .font(.system(size: 11, weight: .medium))
                                Text("关注")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(theme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(theme.accentSoft))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("followed_sheet_quick_add_\(entry.session.id)")
                    }
                    .padding(.horizontal, 14)

                    if idx < unpinnedCandidates.count - 1 {
                        Divider()
                            .background(theme.divider)
                            .padding(.leading, 14)
                    }
                }
            }
            .background(cardBackground)
        }
    }

    @ViewBuilder
    private func statusIndicator(for item: FollowedSessionEntry) -> some View {
        if item.isRunning {
            ProgressView()
                .scaleEffect(0.6)
        } else if item.isUnread {
            Circle()
                .fill(theme.onlineGreen)
                .frame(width: 7.5, height: 7.5)
        } else {
            Image(systemName: "pin.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(theme.accent)
        }
    }

    @ViewBuilder
    private func statusTag(for item: FollowedSessionEntry) -> some View {
        if item.isRunning {
            Text("运行中")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(theme.accent)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(theme.accentSoft))
        } else if item.isUnread {
            Text("未读")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(theme.onlineGreen)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(theme.onlineGreen.opacity(theme.isDark ? 0.18 : 0.12)))
        } else if item.isPinned {
            Text("已固定")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(theme.surfaceElevated))
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(theme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(theme.border, lineWidth: 0.6)
            )
    }

    private func dismissSheet() {
        store.navigation.isFollowedSessionsPresented = false
        presentationMode.wrappedValue.dismiss()
    }
}

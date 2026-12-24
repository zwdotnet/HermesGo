import AgentAppCore
import SwiftUI
import UIKit

/// Local SQLite-backed message bookmarks sheet (backend-agnostic, offline readable).
struct BookmarksSheetView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var timeline: ChatTimelineStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentationMode) private var presentationMode

    @State private var searchText: String = ""

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    private var filteredBookmarks: [BookmarkedMessageRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return timeline.bookmarks }
        return timeline.bookmarks.filter {
            $0.snippet.lowercased().contains(q)
                || $0.fullText.lowercased().contains(q)
                || $0.sessionTitle.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationView {
            ZStack {
                theme.groupedBackground.ignoresSafeArea()
                VStack(spacing: 0) {
                    if !timeline.bookmarks.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13))
                                .foregroundColor(theme.textTertiary)
                            TextField("搜索收藏内容或会话标题...", text: $searchText)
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
                        LazyVStack(spacing: 12) {
                            if filteredBookmarks.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "bookmark")
                                        .font(.system(size: 32))
                                        .foregroundColor(theme.textTertiary)
                                    Text(timeline.bookmarks.isEmpty ? "暂无收藏消息" : "没有匹配的收藏")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundColor(theme.textSecondary)
                                    if timeline.bookmarks.isEmpty {
                                        Text("长按任意消息或点击回复底部的书签图标即可收藏，离线随时可查。")
                                            .font(.system(size: 13))
                                            .foregroundColor(theme.textTertiary)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 36)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 96)
                            } else {
                                ForEach(filteredBookmarks) { item in
                                    bookmarkCard(item)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                    }
                }
            }
            .navigationTitle("消息收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        store.navigation.isBookmarksPresented = false
                        presentationMode.wrappedValue.dismiss()
                    }
                    .accessibilityIdentifier("bookmarks_close_button")
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func bookmarkCard(_ item: BookmarkedMessageRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(item.role == "user" ? "用户" : "Hermes")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(item.role == "user" ? theme.textPrimary : theme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule().fill(item.role == "user" ? theme.surfaceElevated : theme.accentSoft)
                    )

                Text(item.sessionTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(SharedDateFormatters.monthDayTime(Date(timeIntervalSince1970: item.createdAt)))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(theme.textTertiary)
            }

            Button {
                Haptic.light()
                Task { await store.openBookmarkedSession(item) }
            } label: {
                Text(item.snippet.isEmpty ? item.fullText : item.snippet)
                    .font(theme.font(14.5))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(theme.lineSpacing(4))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 14) {
                Button {
                    Haptic.light()
                    Task { await store.openBookmarkedSession(item) }
                } label: {
                    Label("打开会话", systemImage: "arrow.up.forward.app")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.accent)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    Haptic.light()
                    UIPasteboard.general.string = item.fullText
                    store.showToast("已复制收藏内容")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textSecondary)
                }
                .buttonStyle(.plain)

                Button {
                    Haptic.light()
                    timeline.removeBookmark(item)
                    store.showToast("已取消收藏", duration: 1.6)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.border, lineWidth: 0.6)
                )
        )
    }
}

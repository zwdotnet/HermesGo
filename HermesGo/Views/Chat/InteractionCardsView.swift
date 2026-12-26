import AgentAppCore
import SwiftUI
import UIKit

// MARK: - Unified Collapsible Process Group (DSH Style: Single Summary Bar + Bounded Scroll Container)

struct ProcessEntry: Identifiable {
    let id: String
    let icon: String
    let label: String
    let detail: String
    let status: ToolCallStatus
    let durationSeconds: Double?
    let fullReasoning: String?
    let tool: ToolCallItem?
}

func formatElapsedMinutesSeconds(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    return "\(total / 60)分\(total % 60)秒"
}

/// Live 1-second ticking label scoped as a leaf view so parent Markdown never redraws per tick.
struct RunningStatusLabelView: View {
    let startedAt: Date
    var fontSize: CGFloat = 13.5
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startedAt))
            Text("正在处理，已用时\(formatElapsedMinutesSeconds(elapsed))…")
                .font(.system(size: fontSize))
                .foregroundColor(color)
                .lineLimit(1)
                .monospacedDigit()
        }
    }
}

struct ProcessGroupView: View {
    let reasoning: String
    let toolCalls: [ToolCallItem]
    let isStreaming: Bool
    var startedAt: Date? = nil
    var durationSeconds: Double? = nil
    let isExpanded: Bool
    let theme: AppTheme
    let onToggleExpand: () -> Void
    var onInspectEntry: ((ProcessEntry) -> Void)? = nil

    @State private var inspectedEntry: ProcessEntry?

    private var entries: [ProcessEntry] {
        var list: [ProcessEntry] = []
        let trimmedReasoning = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedReasoning.isEmpty {
            let oneLine = trimmedReasoning.replacingOccurrences(of: "\n", with: " ")
            list.append(ProcessEntry(
                id: "__reasoning__",
                icon: "atom",
                label: "思考",
                detail: String(oneLine.prefix(90)),
                status: (isStreaming && toolCalls.isEmpty) ? .running : .completed,
                durationSeconds: nil,
                fullReasoning: trimmedReasoning,
                tool: nil
            ))
        }
        for tool in toolCalls {
            list.append(ProcessEntry(
                id: tool.id,
                icon: tool.categoryIcon,
                label: tool.categoryLabel,
                detail: tool.compactDetail,
                status: tool.status,
                durationSeconds: tool.durationSeconds,
                fullReasoning: nil,
                tool: tool
            ))
        }
        return list
    }

    private var totalDurationSeconds: Double {
        toolCalls.compactMap { $0.durationSeconds }.reduce(0, +)
    }

    private var completedSummaryText: String {
        let count = entries.count
        let effectiveDuration: Double? = {
            if let d = durationSeconds, d >= 0.5 { return d }
            if totalDurationSeconds >= 0.5 { return totalDurationSeconds }
            return nil
        }()
        if let dur = effectiveDuration {
            let totalSec = Int(dur.rounded())
            let mins = totalSec / 60
            let secs = totalSec % 60
            let durStr = mins > 0 ? "\(mins)分\(secs)秒" : "\(secs)秒"
            return "已完成，共\(count)步，用时\(durStr)"
        }
        return "已完成，共\(count)步"
    }

    var body: some View {
        let allEntries = entries
        if !allEntries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if isExpanded {
                    let rowHeight: CGFloat = 34
                    let containerHeight = min(CGFloat(allEntries.count) * rowHeight + 8, 250)
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(allEntries) { entry in
                                processRow(entry)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: containerHeight)
                }

                // Bottom summary / toggle bar (anchored in place by NativeChatListView when expanding upward)
                Button {
                    Haptic.light()
                    onToggleExpand()
                } label: {
                    HStack(spacing: 8) {
                        if isStreaming {
                            ProgressView()
                                .scaleEffect(0.62)
                                .frame(width: 14, height: 14)
                            RunningStatusLabelView(
                                startedAt: startedAt ?? Date(),
                                fontSize: 13.5,
                                color: theme.textSecondary
                            )
                        } else {
                            Text(completedSummaryText)
                                .font(theme.font(13.5, scalable: false))
                                .monospacedDigit()
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("process_group_toggle")

                Rectangle()
                    .fill(theme.divider)
                    .frame(height: 0.7)
            }
            .sheet(item: $inspectedEntry) { entry in
                ProcessStepDetailSheet(entry: entry, theme: theme)
            }
        }
    }

    private func processRow(_ entry: ProcessEntry) -> some View {
        Button {
            Haptic.selection()
            if let onInspectEntry = onInspectEntry {
                onInspectEntry(entry)
            } else {
                inspectedEntry = entry
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: entry.icon)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 16, alignment: .center)

                Circle()
                    .fill(dotColor(for: entry.status))
                    .frame(width: 4.5, height: 4.5)

                Text(entry.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .fixedSize()

                if !entry.detail.isEmpty {
                    Text("·")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textTertiary)
                    Text(entry.detail)
                        .font(.system(size: 13))
                        .foregroundColor(entry.status == .failed ? theme.dangerRed : theme.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if entry.status == .running {
                    ProgressView()
                        .scaleEffect(0.55)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(theme.textTertiary.opacity(0.65))
                }
            }
            .frame(height: 34)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func dotColor(for status: ToolCallStatus) -> Color {
        switch status {
        case .running: return theme.accent
        case .completed: return theme.textTertiary.opacity(0.75)
        case .failed: return theme.dangerRed
        }
    }
}

struct ProcessStepDetailSheet: View {
    let entry: ProcessEntry
    let theme: AppTheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var copied: Bool = false

    var body: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) {
                        if let reasoning = entry.fullReasoning {
                            detailBlock(title: "思考内容", content: reasoning)
                        } else if let tool = entry.tool {
                            HStack(spacing: 8) {
                                Text(tool.name)
                                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                    .foregroundColor(theme.textPrimary)
                                if let dur = tool.durationSeconds {
                                    Text(String(format: "%.2fs", dur))
                                        .font(.system(size: 12, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundColor(theme.textSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(theme.surfaceElevated))
                                }
                                Spacer()
                            }

                            if !tool.rawArgs.isEmpty {
                                detailBlock(title: "调用参数", content: tool.rawArgs, mono: true)
                            }
                            if let summary = tool.summary, !summary.isEmpty {
                                detailBlock(title: "摘要", content: summary)
                            }
                            let effectiveDiff: String? = {
                                if let d = tool.inlineDiff, !d.isEmpty { return d }
                                if let out = tool.resultText, ToolPayloadFormatter.looksLikeUnifiedDiff(out) { return out }
                                return nil
                            }()
                            if let out = tool.resultText, !out.isEmpty, out != effectiveDiff {
                                detailBlock(title: "执行输出", content: String(out.prefix(12000)), mono: true)
                            }
                            if let diff = effectiveDiff, !diff.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("变更 Diff")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(theme.textSecondary)
                                    DiffBlockView(
                                        diffText: String(diff.prefix(12000)),
                                        theme: theme,
                                        fontSize: 12.5
                                    )
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.codeBlockBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
                                }
                            }
                            if tool.rawArgs.isEmpty && (tool.resultText ?? "").isEmpty && (tool.summary ?? "").isEmpty && effectiveDiff == nil {
                                Text("暂无更多详情")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(theme.textTertiary)
                                    .padding(.top, 12)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
            .navigationTitle(entry.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = copyableText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var copyableText: String {
        if let r = entry.fullReasoning { return r }
        guard let t = entry.tool else { return entry.detail }
        return [t.name, t.rawArgs, t.summary ?? "", t.resultText ?? "", t.inlineDiff ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private func detailBlock(title: String, content: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(theme.textSecondary)
            ScrollView(mono ? Axis.Set.horizontal : Axis.Set(), showsIndicators: false) {
                Text(content)
                    .font(mono ? .system(size: 12.5, design: .monospaced) : .system(size: 14))
                    .foregroundColor(theme.textPrimary)
                    .lineSpacing(3.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.codeBlockBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
        }
    }
}

// MARK: - Fullscreen Pinch-to-Zoom Image Viewer

struct PreviewImagePayload: Identifiable {
    let id = UUID()
    let image: UIImage
}

struct FullscreenImageViewer: View {
    let image: UIImage
    @Environment(\.presentationMode) private var presentationMode

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var showShareSheet: Bool = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .scaleEffect(scale)
                .offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let delta = value / lastScale
                            lastScale = value
                            scale = min(5.0, max(1.0, scale * delta))
                        }
                        .onEnded { _ in
                            lastScale = 1.0
                            if scale <= 1.02 {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    scale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1.02 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { value in
                            if scale <= 1.02 {
                                if value.translation.height > 120 {
                                    presentationMode.wrappedValue.dismiss()
                                }
                            } else {
                                lastOffset = offset
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if scale > 1.2 {
                            scale = 1.0
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.6
                        }
                    }
                }

            HStack(spacing: 12) {
                Button {
                    Haptic.light()
                    showShareSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("保存或分享图片")

                Button {
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
            .padding(.trailing, 18)
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: [image])
        }
    }
}

// MARK: - Approval Request Card

struct ApprovalCardView: View {
    let request: PendingApprovalRequest
    let theme: AppTheme
    var isSubmitting: Bool = false
    var errorMessage: String? = nil
    let onDecide: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 16))
                    .foregroundColor(theme.warningAmber)
                Text(headerTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                Spacer()
                if isSubmitting {
                    ProgressView()
                        .scaleEffect(0.72)
                }
            }

            if !request.description.isEmpty {
                Text(request.description)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textSecondary)
            }

            if !targetDetail.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(targetDetail)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                        .padding(10)
                }
                .background(theme.codeBlockBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let risk = request.risk, !risk.isEmpty {
                Text(risk)
                    .font(.system(size: 12))
                    .foregroundColor(theme.warningAmber)
            }

            if let err = errorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(theme.dangerRed)
            }

            HStack(spacing: 8) {
                if request.choices.contains("deny") {
                    actionButton("拒绝", bg: theme.dangerRed.opacity(0.18), fg: theme.dangerRed) {
                        onDecide("deny")
                    }
                }
                if request.choices.contains("once") {
                    actionButton("仅本次", bg: theme.accent, fg: .white) {
                        onDecide("once")
                    }
                }
                if request.choices.contains("session") {
                    actionButton("本会话", bg: theme.surfaceElevated, fg: theme.textPrimary) {
                        onDecide("session")
                    }
                }
                if request.choices.contains("always") {
                    actionButton("始终允许", bg: theme.surfaceElevated, fg: theme.textPrimary) {
                        onDecide("always")
                    }
                }
            }
            .disabled(isSubmitting)
            .opacity(isSubmitting ? 0.6 : 1.0)
        }
        .padding(14)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.warningAmber.opacity(0.45), lineWidth: 1)
        )
    }

    private var headerTitle: String {
        switch request.kind {
        case "access": return "目录访问审批"
        case "network": return "网络访问审批"
        default: return "命令执行审批"
        }
    }

    private var targetDetail: String {
        if !request.command.isEmpty { return request.command }
        if let path = request.path { return path }
        if let host = request.host { return host }
        return ""
    }

    private func actionButton(_ title: String, bg: Color, fg: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(fg)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(bg))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Clarify Question Card

struct ClarifyCardView: View {
    let request: PendingClarifyRequest
    let theme: AppTheme
    var isSubmitting: Bool = false
    var errorMessage: String? = nil
    let onSubmit: ([String: String]) -> Void
    @State private var answers: [String: String] = [:]
    @State private var multiAnswers: [String: Set<String>] = [:]

    private var hasAnyAnswer: Bool {
        for q in request.questions {
            if q.multiSelect && !q.choices.isEmpty {
                if !(multiAnswers[q.qid]?.isEmpty ?? true) { return true }
            } else {
                if !(answers[q.qid]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                    return true
                }
            }
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.circle.fill")
                    .foregroundColor(theme.accent)
                Text("Hermes 需要你确认")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
            }

            ForEach(request.questions) { q in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(q.question)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                        if q.multiSelect && !q.choices.isEmpty {
                            Text("多选")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(theme.accentSoft))
                        }
                    }

                    if !q.choices.isEmpty {
                        ForEach(q.choices, id: \.self) { choice in
                            let selected: Bool = q.multiSelect
                                ? (multiAnswers[q.qid]?.contains(choice) ?? false)
                                : (answers[q.qid] == choice)
                            Button {
                                Haptic.selection()
                                if q.multiSelect {
                                    var set = multiAnswers[q.qid] ?? []
                                    if set.contains(choice) {
                                        set.remove(choice)
                                    } else {
                                        set.insert(choice)
                                    }
                                    multiAnswers[q.qid] = set
                                } else {
                                    answers[q.qid] = choice
                                }
                            } label: {
                                HStack {
                                    Image(systemName: choiceIcon(selected: selected, multiSelect: q.multiSelect))
                                        .foregroundColor(selected ? theme.accent : theme.textTertiary)
                                    Text(choice)
                                        .font(.system(size: 13))
                                        .foregroundColor(theme.textPrimary)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(selected ? theme.accentSoft : theme.surfaceElevated)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("clarify_choice_\(q.qid)_\(choice)")
                        }
                    } else {
                        TextField("输入回答...", text: Binding(
                            get: { answers[q.qid] ?? "" },
                            set: { answers[q.qid] = $0 }
                        ))
                        .font(.system(size: 13.5))
                        .padding(9)
                        .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceElevated))
                        .foregroundColor(theme.textPrimary)
                    }
                }
            }

            if let err = errorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(theme.dangerRed)
            }

            Button {
                onSubmit(buildSubmissionAnswers())
            } label: {
                HStack(spacing: 6) {
                    if isSubmitting {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.72)
                    }
                    Text(isSubmitting ? "正在提交…" : "提交回答")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10).fill((hasAnyAnswer && !isSubmitting) ? theme.accent : theme.accent.opacity(0.45)))
            }
            .buttonStyle(.plain)
            .disabled(!hasAnyAnswer || isSubmitting)
            .accessibilityIdentifier("clarify_submit_button")
        }
        .padding(14)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.accent.opacity(0.4), lineWidth: 1)
        )
    }

    private func choiceIcon(selected: Bool, multiSelect: Bool) -> String {
        if multiSelect {
            return selected ? "checkmark.square.fill" : "square"
        }
        return selected ? "checkmark.circle.fill" : "circle"
    }

    private func buildSubmissionAnswers() -> [String: String] {
        var result: [String: String] = [:]
        for q in request.questions {
            if q.multiSelect && !q.choices.isEmpty {
                let pickedSet = multiAnswers[q.qid] ?? []
                let ordered = q.choices.filter { pickedSet.contains($0) }
                if !ordered.isEmpty {
                    result[q.qid] = ordered.joined(separator: ", ")
                }
            } else if let text = answers[q.qid], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result[q.qid] = text
            }
        }
        return result
    }
}

// MARK: - iOS 15 Auto-Growing Multiline TextView (Strict Horizontal Wrapping)

final class WrappingUITextView: UITextView {
    var onLayoutWidthChanged: ((CGFloat) -> Void)?
    var minHeight: CGFloat = 36
    var maxHeight: CGFloat = 132
    private var lastReportedWidth: CGFloat = 0

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 1 ? bounds.width : max(120, UIScreen.main.bounds.width - 64)
        let fit = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let clamped = min(maxHeight, max(minHeight, ceil(fit.height)))
        return CGSize(width: UIView.noIntrinsicMetric, height: clamped)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        if w > 1 && abs(w - lastReportedWidth) > 0.5 {
            lastReportedWidth = w
            textContainer.size = CGSize(width: max(40, w - textContainerInset.left - textContainerInset.right), height: .greatestFiniteMagnitude)
            invalidateIntrinsicContentSize()
            onLayoutWidthChanged?(w)
        }
    }
}

struct AutoGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var calculatedHeight: CGFloat
    var placeholder: String
    var font: UIFont = UIFont.systemFont(ofSize: 16)
    var textColor: UIColor
    var placeholderColor: UIColor
    var enterToSend: Bool
    var onSend: () -> Void
    var minHeight: CGFloat = 36
    var maxHeight: CGFloat = 132

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WrappingUITextView {
        let tv = WrappingUITextView()
        tv.minHeight = minHeight
        tv.maxHeight = maxHeight
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.clipsToBounds = true
        tv.font = font
        tv.textColor = textColor
        tv.tintColor = UIColor(red: 0.404, green: 0.620, blue: 0.996, alpha: 1.0)
        // Always keep scrolling enabled & strictly clip to [minHeight, maxHeight] so long input never overflows bounds
        tv.isScrollEnabled = true
        tv.bounces = false
        tv.showsHorizontalScrollIndicator = false
        tv.showsVerticalScrollIndicator = false
        tv.alwaysBounceHorizontal = false
        tv.alwaysBounceVertical = false
        tv.textContainerInset = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = .byWordWrapping
        tv.textContainer.widthTracksTextView = true
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tv.returnKeyType = enterToSend ? .send : .default
        tv.onLayoutWidthChanged = { [weak tv, weak coord = context.coordinator] _ in
            guard let tv = tv, let coord = coord else { return }
            coord.parent.recalculateHeight(view: tv)
        }

        let label = UILabel()
        label.text = placeholder
        label.font = font
        label.textColor = placeholderColor
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        tv.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: tv.frameLayoutGuide.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: tv.frameLayoutGuide.trailingAnchor),
            label.topAnchor.constraint(equalTo: tv.frameLayoutGuide.topAnchor, constant: 7)
        ])
        context.coordinator.placeholderLabel = label
        return tv
    }

    func updateUIView(_ uiView: WrappingUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.minHeight = minHeight
        uiView.maxHeight = maxHeight
        uiView.clipsToBounds = true
        if uiView.text != text && uiView.markedTextRange == nil {
            uiView.text = text
        }
        if uiView.font != font {
            uiView.font = font
            context.coordinator.placeholderLabel?.font = font
        }
        uiView.textColor = textColor
        uiView.returnKeyType = enterToSend ? .send : .default
        context.coordinator.placeholderLabel?.text = placeholder
        context.coordinator.placeholderLabel?.textColor = placeholderColor
        context.coordinator.placeholderLabel?.isHidden = !uiView.text.isEmpty
        recalculateHeight(view: uiView)
    }

    func recalculateHeight(view: UITextView) {
        let maxContainerWidth = max(120, UIScreen.main.bounds.width - 60)
        let width = (view.bounds.width > 1 && view.bounds.width <= maxContainerWidth + 40)
            ? view.bounds.width
            : maxContainerWidth
        let textWidth = max(40, width - view.textContainerInset.left - view.textContainerInset.right)
        if abs(view.textContainer.size.width - textWidth) > 0.5 {
            view.textContainer.size = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        }
        let fitting = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let clamped = min(maxHeight, max(minHeight, ceil(fitting.height)))
        let overflows = fitting.height > maxHeight + 1
        if view.bounces != overflows {
            view.bounces = overflows
        }
        if view.showsVerticalScrollIndicator != overflows {
            view.showsVerticalScrollIndicator = overflows
        }
        if !overflows && abs(view.contentOffset.y) > 0.5 {
            view.setContentOffset(.zero, animated: false)
        }
        if abs(calculatedHeight - clamped) > 0.5 {
            view.invalidateIntrinsicContentSize()
            DispatchQueue.main.async {
                self.calculatedHeight = clamped
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: AutoGrowingTextView
        weak var placeholderLabel: UILabel?

        init(_ parent: AutoGrowingTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            placeholderLabel?.isHidden = !(textView.text ?? "").isEmpty
            parent.recalculateHeight(view: textView)
            if textView.showsVerticalScrollIndicator {
                DispatchQueue.main.async {
                    textView.scrollRangeToVisible(textView.selectedRange)
                }
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if parent.enterToSend && text == "\n" && textView.markedTextRange == nil {
                let trimmed = (textView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parent.onSend()
                    return false
                }
            }
            return true
        }
    }
}

// MARK: - iOS 15 Image Picker Wrapper

struct LegacyImagePicker: UIViewControllerRepresentable {
    let sourceType: UIImagePickerController.SourceType
    let onPicked: (UIImage) -> Void
    @Environment(\.presentationMode) private var presentationMode

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(sourceType) ? sourceType : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: LegacyImagePicker
        init(_ parent: LegacyImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onPicked(image)
            }
            parent.presentationMode.wrappedValue.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}

import SwiftUI
import UIKit

// MARK: - Collapsible Thinking Card

struct ThinkingCardView: View {
    let text: String
    let isStreaming: Bool
    let theme: AppTheme
    @State private var isExpanded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    if isStreaming {
                        ProgressView().scaleEffect(0.65)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.accent)
                    }
                    Text(isStreaming ? "正在思考..." : "思考过程")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(theme.textSecondary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(theme.textTertiary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().background(theme.divider)
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundColor(theme.textSecondary)
                    .lineSpacing(3.5)
                    .padding(11)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(theme.surface.opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(theme.border, lineWidth: 0.7)
        )
    }
}

// MARK: - Collapsible Tool Call Card

struct ToolCallCardView: View {
    let tool: ToolCallItem
    let theme: AppTheme
    @State private var isExpanded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    statusIcon
                    Text(tool.name)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                    if !tool.argsSummary.isEmpty {
                        Text(tool.argsSummary)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let pct = tool.progressPercent, tool.status == .running {
                        Text("\(pct)%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(theme.accent)
                    } else if let dur = tool.durationSeconds {
                        Text(String(format: "%.1fs", dur))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(theme.textTertiary)
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(theme.textTertiary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().background(theme.divider)
                VStack(alignment: .leading, spacing: 8) {
                    if !tool.rawArgs.isEmpty {
                        Text("参数")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(tool.rawArgs)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(theme.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                    if let summary = tool.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.onlineGreen)
                    }
                    if let out = tool.resultText, !out.isEmpty {
                        Text("输出")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(String(out.prefix(4000)))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(theme.textPrimary)
                                .textSelection(.enabled)
                        }
                    }
                    if let diff = tool.inlineDiff, !diff.isEmpty {
                        Text("变更 Diff")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(String(diff.prefix(4000)))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(theme.accent)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(11)
            }
        }
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(theme.border, lineWidth: 0.7)
        )
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch tool.status {
        case .running:
            ProgressView().scaleEffect(0.65).frame(width: 14, height: 14)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundColor(theme.onlineGreen)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundColor(theme.dangerRed)
        }
    }
}

// MARK: - Approval Request Card

struct ApprovalCardView: View {
    let request: PendingApprovalRequest
    let theme: AppTheme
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
    let onSubmit: ([String: String]) -> Void
    @State private var answers: [String: String] = [:]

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
                    Text(q.question)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(theme.textPrimary)

                    if !q.choices.isEmpty {
                        ForEach(q.choices, id: \.self) { choice in
                            let selected = answers[q.qid] == choice
                            Button {
                                answers[q.qid] = choice
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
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
                            }
                            .buttonStyle(.plain)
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

            Button {
                onSubmit(answers)
            } label: {
                Text("提交回答")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(theme.accent))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.accent.opacity(0.4), lineWidth: 1)
        )
    }
}

// MARK: - iOS 15 Auto-Growing Multiline TextView

struct AutoGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var calculatedHeight: CGFloat
    var placeholder: String
    var textColor: UIColor
    var placeholderColor: UIColor
    var enterToSend: Bool
    var onSend: () -> Void
    var maxHeight: CGFloat = 128

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.font = UIFont.systemFont(ofSize: 15.5)
        tv.textColor = textColor
        tv.tintColor = UIColor(red: 0.357, green: 0.553, blue: 0.949, alpha: 1.0)
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.returnKeyType = enterToSend ? .send : .default

        let label = UILabel()
        label.text = placeholder
        label.font = UIFont.systemFont(ofSize: 15.5)
        label.textColor = placeholderColor
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        tv.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: tv.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: tv.trailingAnchor),
            label.topAnchor.constraint(equalTo: tv.topAnchor, constant: 6)
        ])
        context.coordinator.placeholderLabel = label
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if uiView.text != text {
            uiView.text = text
        }
        uiView.textColor = textColor
        uiView.returnKeyType = enterToSend ? .send : .default
        context.coordinator.placeholderLabel?.text = placeholder
        context.coordinator.placeholderLabel?.textColor = placeholderColor
        context.coordinator.placeholderLabel?.isHidden = !text.isEmpty
        recalculateHeight(view: uiView)
    }

    private func recalculateHeight(view: UITextView) {
        let width = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width - 60
        let fitting = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let clamped = min(maxHeight, max(34, fitting.height))
        view.isScrollEnabled = fitting.height > maxHeight
        if abs(calculatedHeight - clamped) > 0.5 {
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
            parent.text = textView.text
            placeholderLabel?.isHidden = !textView.text.isEmpty
            parent.recalculateHeight(view: textView)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if parent.enterToSend && text == "\n" {
                let trimmed = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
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

// MARK: - iOS 15 Share Sheet Wrapper

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

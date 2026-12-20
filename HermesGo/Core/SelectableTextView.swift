import SwiftUI
import UIKit

// MARK: - Native UIKit Inline Selectable Text (Character-Level Partial Selection + Reliable Intranet Link Tap)

/// Custom non-scrolling `UITextView` that supports native iOS blue drag-handles for partial text selection
/// and exact width-constrained height computation inside `NativeChatListView`.
final class InlineSelectableUITextView: UITextView {
    var preferredMaxWidth: CGFloat = max(240, UIScreen.main.bounds.width - 36)
    var shrinkToFitWidth: Bool = false

    override var intrinsicContentSize: CGSize {
        let maxW = shrinkToFitWidth ? preferredMaxWidth : (bounds.width > 1 ? bounds.width : preferredMaxWidth)
        if bounds.width < 1 {
            textContainer.size = CGSize(width: maxW, height: .greatestFiniteMagnitude)
        }
        let fit = sizeThatFits(CGSize(width: maxW, height: .greatestFiniteMagnitude))
        if shrinkToFitWidth {
            let w = min(preferredMaxWidth, max(16, ceil(fit.width) + 1))
            return CGSize(width: w, height: max(18, ceil(fit.height)))
        }
        return CGSize(width: UIView.noIntrinsicMetric, height: max(18, ceil(fit.height)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        if w > 1 && abs(textContainer.size.width - w) > 0.5 {
            textContainer.size = CGSize(width: w, height: .greatestFiniteMagnitude)
            invalidateIntrinsicContentSize()
        }
    }
}

/// Drop-in SwiftUI wrapper for `InlineSelectableUITextView` enabling native long-press partial text selection
/// and single-tap link interception (routing both external and intranet URLs to the built-in browser).
struct SelectableAttributedText: UIViewRepresentable {
    let attributedText: NSAttributedString
    let maxWidth: CGFloat
    var shrinkToFitWidth: Bool = false
    let linkTintColor: UIColor
    let onOpenURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenURL: onOpenURL)
    }

    func makeUIView(context: Context) -> InlineSelectableUITextView {
        let tv = InlineSelectableUITextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = .byWordWrapping
        tv.textContainer.widthTracksTextView = true
        tv.dataDetectorTypes = []
        tv.preferredMaxWidth = maxWidth
        tv.shrinkToFitWidth = shrinkToFitWidth
        tv.setContentCompressionResistancePriority(shrinkToFitWidth ? .required : .defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(shrinkToFitWidth ? .required : .defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        tv.linkTextAttributes = [
            .foregroundColor: linkTintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        tv.attributedText = attributedText
        return tv
    }

    func updateUIView(_ uiView: InlineSelectableUITextView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        var needsInvalidate = false
        if abs(uiView.preferredMaxWidth - maxWidth) > 0.5 {
            uiView.preferredMaxWidth = maxWidth
            needsInvalidate = true
        }
        if uiView.shrinkToFitWidth != shrinkToFitWidth {
            uiView.shrinkToFitWidth = shrinkToFitWidth
            needsInvalidate = true
        }
        uiView.linkTextAttributes = [
            .foregroundColor: linkTintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        if !uiView.attributedText.isEqual(to: attributedText) {
            uiView.attributedText = attributedText
            needsInvalidate = true
        }
        if needsInvalidate {
            uiView.invalidateIntrinsicContentSize()
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onOpenURL: (URL) -> Void

        init(onOpenURL: @escaping (URL) -> Void) {
            self.onOpenURL = onOpenURL
        }

        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            if interaction == .invokeDefaultAction {
                onOpenURL(URL)
                return false
            }
            return true
        }
    }
}

// MARK: - Full-Message Cross-Block Free Selection Sheet (AI-HUB `选择文字` Style)

struct FreeTextSelectionPayload: Identifiable {
    let id = UUID()
    let text: String
    let title: String
}

struct SelectableTextSheet: View {
    let payload: FreeTextSelectionPayload
    let theme: AppTheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var copiedAll: Bool = false

    var body: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                FullScreenSelectableTextView(
                    text: payload.text,
                    font: theme.uiFont(16),
                    textColor: UIColor(theme.textPrimary),
                    lineSpacing: theme.lineSpacing(6.5),
                    tintColor: UIColor(theme.accent)
                )
            }
            .navigationTitle(payload.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(copiedAll ? "已复制" : "复制全部") {
                        Haptic.light()
                        UIPasteboard.general.string = payload.text
                        copiedAll = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedAll = false }
                    }
                    .foregroundColor(copiedAll ? theme.onlineGreen : theme.accent)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct FullScreenSelectableTextView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor
    let lineSpacing: CGFloat
    let tintColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.tintColor = tintColor
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 28, right: 18)
        tv.attributedText = makeAttributed()
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        uiView.tintColor = tintColor
        let next = makeAttributed()
        if !uiView.attributedText.isEqual(to: next) {
            uiView.attributedText = next
        }
    }

    private func makeAttributed() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style
        ])
    }
}

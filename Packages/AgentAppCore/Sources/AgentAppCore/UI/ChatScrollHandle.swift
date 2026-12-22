import Foundation
import SwiftUI

/// Imperative scroll handle backed by a native UIKit scroll/collection container.
/// Holds zero `@Published` fields so attaching it as a `@StateObject` never triggers SwiftUI redraws.
@MainActor
public final class ChatScrollHandle: ObservableObject {
    public var onScrollToBottom: ((Bool) -> Void)?
    public var onPreserveAnchorOnNextResize: (() -> Void)?

    public init() {}

    public func scrollToBottom(animated: Bool) {
        onScrollToBottom?(animated)
    }

    /// Instructs the next layout/content-height change to shift `contentOffset.y` by the exact delta,
    /// keeping the tapped summary bar or reading anchor fixed in place (`delta = 0.0`).
    public func preserveAnchorOnNextResize() {
        onPreserveAnchorOnNextResize?()
    }
}

import AgentAppCore
import Foundation
import SwiftUI

enum ComposerOverlay: Equatable {
    case none
    case modelSettings
    case modelPicker
    case actions
    case permissions
}

enum SidebarTab: String, CaseIterable {
    case active = "工作区"
    case archived = "已归档"
}

/// Isolated UI shell navigation, sheet, popover, and toast state domain.
@MainActor
final class AppNavigationStore: ObservableObject {
    @Published var isDrawerOpen: Bool = false
    /// iPad landscape permanent split-column sidebar toggle (regular width >= 768pt).
    @Published var isSplitSidebarVisible: Bool = true
    @Published var isSplitLayoutActive: Bool = false
    @Published var sidebarTab: SidebarTab = .active
    @Published var isSettingsPresented: Bool = false
    @Published var isServerSetupPresented: Bool = false
    @Published var isCronSheetPresented: Bool = false
    @Published var isNetworkReportPresented: Bool = false
    @Published var isBookmarksPresented: Bool = false
    @Published var activeBrowserRequest: BrowserLaunchRequest? = nil
    @Published var activeOverlay: ComposerOverlay = .none
    @Published var toastMessage: String? = nil

    private var toastTask: Task<Void, Never>?

    var isModelOverlayOpen: Bool {
        activeOverlay == .modelSettings || activeOverlay == .modelPicker
    }

    func showToast(_ message: String, duration: Double = 2.8) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}

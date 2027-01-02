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

/// Unified root modal sheet state machine preventing iOS 15 multi-`.sheet` presentation collisions.
enum RootSheetDestination: Identifiable, Equatable {
    case settings
    case serverSetup(ServerProfile?)
    case cron
    case networkReport
    case bookmarks
    case followedSessions
    case browser(BrowserLaunchRequest)
    case filePreview(DownloadedFilePayload)

    var id: String {
        switch self {
        case .settings:
            return "settings"
        case .serverSetup(let profile):
            return "serverSetup-\(profile?.id.uuidString ?? "new")"
        case .cron:
            return "cron"
        case .networkReport:
            return "networkReport"
        case .bookmarks:
            return "bookmarks"
        case .followedSessions:
            return "followedSessions"
        case .browser(let req):
            return "browser-\(req.id.uuidString)"
        case .filePreview(let file):
            return "filePreview-\(file.id.uuidString)"
        }
    }
}

/// Isolated UI shell navigation, sheet state machine, popover, and toast domain.
@MainActor
final class AppNavigationStore: ObservableObject {
    @Published var isDrawerOpen: Bool = false {
        didSet {
            if oldValue != isDrawerOpen { onRealtimeTriggerChanged?() }
        }
    }
    /// iPad landscape permanent split-column sidebar toggle (regular width >= 768pt).
    @Published var isSplitSidebarVisible: Bool = true {
        didSet {
            if oldValue != isSplitSidebarVisible { onRealtimeTriggerChanged?() }
        }
    }
    @Published var isSplitLayoutActive: Bool = false {
        didSet {
            if oldValue != isSplitLayoutActive { onRealtimeTriggerChanged?() }
        }
    }
    @Published var sidebarTab: SidebarTab = .active
    @Published var activeSheet: RootSheetDestination? = nil {
        didSet {
            if oldValue != activeSheet { onRealtimeTriggerChanged?() }
        }
    }
    @Published var activeOverlay: ComposerOverlay = .none
    @Published var toastMessage: String? = nil

    var onRealtimeTriggerChanged: (() -> Void)?

    private var toastTask: Task<Void, Never>?
    private var sheetTransitionTask: Task<Void, Never>?

    var isModelOverlayOpen: Bool {
        activeOverlay == .modelSettings || activeOverlay == .modelPicker
    }

    // MARK: - Modal Sheet Presentation State Machine (Safe iOS 15 Cross-Sheet Handoff)

    func presentSheet(_ destination: RootSheetDestination) {
        sheetTransitionTask?.cancel()
        sheetTransitionTask = nil

        if activeSheet == nil || activeSheet?.id == destination.id {
            activeSheet = destination
            return
        }

        // Dismiss outgoing modal cleanly first so UIKit never drops the incoming presentation on iOS 15
        activeSheet = nil
        sheetTransitionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 340_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.sheetTransitionTask = nil
            self.activeSheet = destination
        }
    }

    func dismissSheetIfMatching(_ predicate: (RootSheetDestination) -> Bool) {
        sheetTransitionTask?.cancel()
        sheetTransitionTask = nil
        if let current = activeSheet, predicate(current) {
            activeSheet = nil
        }
    }

    var isSettingsPresented: Bool {
        get {
            if case .settings = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.settings)
            } else {
                dismissSheetIfMatching { if case .settings = $0 { return true } else { return false } }
            }
        }
    }

    var isServerSetupPresented: Bool {
        get {
            if case .serverSetup = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.serverSetup(nil))
            } else {
                dismissSheetIfMatching { if case .serverSetup = $0 { return true } else { return false } }
            }
        }
    }

    var isCronSheetPresented: Bool {
        get {
            if case .cron = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.cron)
            } else {
                dismissSheetIfMatching { if case .cron = $0 { return true } else { return false } }
            }
        }
    }

    var isNetworkReportPresented: Bool {
        get {
            if case .networkReport = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.networkReport)
            } else {
                dismissSheetIfMatching { if case .networkReport = $0 { return true } else { return false } }
            }
        }
    }

    var isBookmarksPresented: Bool {
        get {
            if case .bookmarks = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.bookmarks)
            } else {
                dismissSheetIfMatching { if case .bookmarks = $0 { return true } else { return false } }
            }
        }
    }

    var isFollowedSessionsPresented: Bool {
        get {
            if case .followedSessions = activeSheet { return true }
            return false
        }
        set {
            if newValue {
                presentSheet(.followedSessions)
            } else {
                dismissSheetIfMatching { if case .followedSessions = $0 { return true } else { return false } }
            }
        }
    }

    var activeBrowserRequest: BrowserLaunchRequest? {
        get {
            if case .browser(let req) = activeSheet { return req }
            return nil
        }
        set {
            if let req = newValue {
                presentSheet(.browser(req))
            } else {
                dismissSheetIfMatching { if case .browser = $0 { return true } else { return false } }
            }
        }
    }

    var activeDownloadedFile: DownloadedFilePayload? {
        get {
            if case .filePreview(let file) = activeSheet { return file }
            return nil
        }
        set {
            if let file = newValue {
                presentSheet(.filePreview(file))
            } else {
                dismissSheetIfMatching { if case .filePreview = $0 { return true } else { return false } }
            }
        }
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

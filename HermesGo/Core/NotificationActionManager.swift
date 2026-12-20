import Foundation
import UIKit
import UserNotifications

/// Backend-agnostic local notification & interactive approval action manager (iOS 15.0+).
/// Works with zero server push infrastructure (zero APNs) by pairing `UIApplication.beginBackgroundTask`
/// (~25–30s background grace window while a turn is active) with interactive `UNNotificationAction` buttons.
@MainActor
final class NotificationActionManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationActionManager()

    static let approvalCategoryId = "HERMES_APPROVAL_CATEGORY"
    static let completionCategoryId = "HERMES_COMPLETION_CATEGORY"

    static let actionAllowOnce = "HERMES_APPROVAL_ONCE"
    static let actionAllowSession = "HERMES_APPROVAL_SESSION"
    static let actionDeny = "HERMES_APPROVAL_DENY"

    var isDemoMode: Bool = false
    var onApprovalAction: ((_ approvalId: String, _ sessionId: String, _ choice: String) async -> Void)?
    var onOpenSession: ((_ sessionId: String) async -> Void)?

    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var hasRegisteredCategories: Bool = false

    private override init() {
        super.init()
    }

    func configure(isDemoMode: Bool) {
        self.isDemoMode = isDemoMode
        guard !isDemoMode, !hasRegisteredCategories else { return }
        hasRegisteredCategories = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let allowOnce = UNNotificationAction(
            identifier: Self.actionAllowOnce,
            title: "允许一次",
            options: []
        )
        let allowSession = UNNotificationAction(
            identifier: Self.actionAllowSession,
            title: "本会话允许",
            options: []
        )
        let deny = UNNotificationAction(
            identifier: Self.actionDeny,
            title: "拒绝",
            options: [.destructive]
        )

        let approvalCategory = UNNotificationCategory(
            identifier: Self.approvalCategoryId,
            actions: [allowOnce, allowSession, deny],
            intentIdentifiers: [],
            options: []
        )
        let completionCategory = UNNotificationCategory(
            identifier: Self.completionCategoryId,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([approvalCategory, completionCategory])
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        guard !isDemoMode else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Background Grace Window (~25-30s while streaming in background)

    func beginBackgroundGraceTask(reason: String) {
        guard !isDemoMode, backgroundTaskId == .invalid else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: reason) { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
            }
        }
        if id != .invalid {
            backgroundTaskId = id
        }
    }

    func endBackgroundGraceTask() {
        guard backgroundTaskId != .invalid else { return }
        let id = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Posting Local Notifications

    func postApprovalNotification(
        approvalId: String,
        sessionId: String,
        sessionTitle: String,
        commandSummary: String
    ) {
        guard !isDemoMode else { return }
        Task {
            let allowed = await isAuthorized()
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = "需要审批 · \(sessionTitle)"
            content.body = commandSummary.isEmpty ? "Agent 请求执行受保护操作，长按或下拉通知可直接处理。" : commandSummary
            content.sound = .default
            content.categoryIdentifier = Self.approvalCategoryId
            content.userInfo = [
                "kind": "approval",
                "approval_id": approvalId,
                "session_id": sessionId
            ]
            let req = UNNotificationRequest(
                identifier: "hermes-approval-\(approvalId)",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    func postCompletionNotification(sessionId: String, sessionTitle: String, preview: String) {
        guard !isDemoMode else { return }
        Task {
            let allowed = await isAuthorized()
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = "回复已完成 · \(sessionTitle)"
            let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = trimmed.isEmpty ? "点击返回 HermesGo 查看完整结果。" : String(trimmed.prefix(120))
            content.sound = .default
            content.categoryIdentifier = Self.completionCategoryId
            content.userInfo = [
                "kind": "complete",
                "session_id": sessionId
            ]
            let req = UNNotificationRequest(
                identifier: "hermes-complete-\(sessionId)",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    func clearPendingApprovalNotification(approvalId: String) {
        guard !isDemoMode else { return }
        let id = "hermes-approval-\(approvalId)"
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    private func isAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Suppress banners while user is actively viewing the app in foreground
        completionHandler([])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let actionId = response.actionIdentifier
        let kind = userInfo["kind"] as? String ?? ""
        let sessionId = userInfo["session_id"] as? String ?? ""
        let approvalId = userInfo["approval_id"] as? String ?? ""

        Task { @MainActor in
            defer { completionHandler() }
            if kind == "approval", !approvalId.isEmpty {
                let choice: String?
                switch actionId {
                case Self.actionAllowOnce: choice = "once"
                case Self.actionAllowSession: choice = "session"
                case Self.actionDeny: choice = "deny"
                default: choice = nil
                }
                if let choice = choice {
                    await self.onApprovalAction?(approvalId, sessionId, choice)
                    return
                }
            }
            if actionId == UNNotificationDefaultActionIdentifier, !sessionId.isEmpty {
                await self.onOpenSession?(sessionId)
            }
        }
    }
}

import Foundation
import UIKit
import UserNotifications

public struct ApprovalNotificationContext: Equatable, Sendable {
    public let serverId: String
    public let profileName: String
    public let sessionId: String
    public let approvalId: String
    public let executionGeneration: Int?
    public let choices: [String]
    public let isCanonical: Bool

    public init(
        serverId: String,
        profileName: String,
        sessionId: String,
        approvalId: String,
        executionGeneration: Int?,
        choices: [String],
        isCanonical: Bool
    ) {
        self.serverId = serverId
        self.profileName = profileName
        self.sessionId = sessionId
        self.approvalId = approvalId
        self.executionGeneration = executionGeneration
        self.choices = choices
        self.isCanonical = isCanonical
    }
}

/// Backend-agnostic local notification & interactive approval action manager (iOS 15.0+).
/// Works with zero server push infrastructure (zero APNs) by pairing `UIApplication.beginBackgroundTask`
/// (~25–30s background grace window while a turn is active) with interactive `UNNotificationAction` buttons.
@MainActor
public final class NotificationActionManager: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationActionManager()

    public static let approvalCategoryId = "AGENT_APPROVAL_CATEGORY"
    public static let clarifyCategoryId = "AGENT_CLARIFY_CATEGORY"
    public static let completionCategoryId = "AGENT_COMPLETION_CATEGORY"

    public static let actionAllowOnce = "AGENT_APPROVAL_ONCE"
    public static let actionAllowSession = "AGENT_APPROVAL_SESSION"
    public static let actionDeny = "AGENT_APPROVAL_DENY"

    public var isDemoMode: Bool = false
    public var onApprovalAction: ((_ context: ApprovalNotificationContext, _ choice: String) async -> Void)?
    public var onOpenSession: ((_ serverId: String?, _ sessionId: String) async -> Void)?

    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var hasRegisteredCategories: Bool = false

    /// `UNUserNotificationCenter.current()` asserts inside standalone `xctest` runners without a host `.app` bundle.
    private var hasAppBundleContext: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private override init() {
        super.init()
    }

    public static func makeApprovalIdentifier(
        prefix: String = AgentAppIdentity.current.notificationPrefix,
        serverId: String,
        sessionId: String,
        approvalId: String
    ) -> String {
        "\(prefix)-approval-\(serverId)-\(sessionId)-\(approvalId)"
    }

    public static func makeClarifyIdentifier(
        prefix: String = AgentAppIdentity.current.notificationPrefix,
        serverId: String,
        sessionId: String,
        clarifyId: String
    ) -> String {
        "\(prefix)-clarify-\(serverId)-\(sessionId)-\(clarifyId)"
    }

    public static func makeClarifyNotificationBody(
        questionSummary: String,
        appName: String = AgentAppIdentity.current.appName
    ) -> String {
        let trimmed = questionSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? "Agent 向你发起提问，点击返回 \(appName) 回答。"
            : String(trimmed.prefix(160))
    }

    public func configure(isDemoMode: Bool) {
        self.isDemoMode = isDemoMode
        guard !isDemoMode, hasAppBundleContext, !hasRegisteredCategories else { return }
        hasRegisteredCategories = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let allowOnce = UNNotificationAction(
            identifier: Self.actionAllowOnce,
            title: "允许一次",
            options: [.authenticationRequired]
        )
        let allowSession = UNNotificationAction(
            identifier: Self.actionAllowSession,
            title: "本会话允许",
            options: [.authenticationRequired]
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
        let clarifyCategory = UNNotificationCategory(
            identifier: Self.clarifyCategoryId,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        let completionCategory = UNNotificationCategory(
            identifier: Self.completionCategoryId,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([approvalCategory, clarifyCategory, completionCategory])
    }

    public func requestAuthorizationIfNeeded() async -> Bool {
        guard !isDemoMode, hasAppBundleContext else { return false }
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

    public func beginBackgroundGraceTask(reason: String) {
        guard !isDemoMode, hasAppBundleContext, backgroundTaskId == .invalid else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: reason) { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
            }
        }
        if id != .invalid {
            backgroundTaskId = id
        }
    }

    public func endBackgroundGraceTask() {
        guard backgroundTaskId != .invalid else { return }
        let id = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Posting Local Notifications

    public func postApprovalNotification(
        context: ApprovalNotificationContext,
        sessionTitle: String,
        commandSummary: String
    ) {
        guard !isDemoMode, hasAppBundleContext else { return }
        let prefix = AgentAppIdentity.current.notificationPrefix
        Task {
            let allowed = await isAuthorized()
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = "需要审批 · \(sessionTitle)"
            content.body = commandSummary.isEmpty ? "Agent 请求执行受保护操作，长按或下拉通知可直接处理。" : commandSummary
            content.sound = .default
            content.categoryIdentifier = Self.approvalCategoryId
            var info: [String: Any] = [
                "kind": "approval",
                "server_id": context.serverId,
                "profile_name": context.profileName,
                "session_id": context.sessionId,
                "approval_id": context.approvalId,
                "choices": context.choices,
                "is_canonical": context.isCanonical
            ]
            if let gen = context.executionGeneration {
                info["execution_generation"] = gen
            }
            content.userInfo = info
            let req = UNNotificationRequest(
                identifier: Self.makeApprovalIdentifier(
                    prefix: prefix,
                    serverId: context.serverId,
                    sessionId: context.sessionId,
                    approvalId: context.approvalId
                ),
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    public func postClarifyNotification(
        serverId: String,
        sessionId: String,
        clarifyId: String,
        sessionTitle: String,
        questionSummary: String
    ) {
        guard !isDemoMode, hasAppBundleContext else { return }
        let identity = AgentAppIdentity.current
        Task {
            let allowed = await isAuthorized()
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = "需要确认 · \(sessionTitle)"
            content.body = Self.makeClarifyNotificationBody(
                questionSummary: questionSummary,
                appName: identity.appName
            )
            content.sound = .default
            content.categoryIdentifier = Self.clarifyCategoryId
            content.userInfo = [
                "kind": "clarify",
                "server_id": serverId,
                "session_id": sessionId,
                "clarify_id": clarifyId
            ]
            let req = UNNotificationRequest(
                identifier: Self.makeClarifyIdentifier(
                    prefix: identity.notificationPrefix,
                    serverId: serverId,
                    sessionId: sessionId,
                    clarifyId: clarifyId
                ),
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    public func postCompletionNotification(serverId: String, sessionId: String, sessionTitle: String, preview: String) {
        guard !isDemoMode, hasAppBundleContext else { return }
        let identity = AgentAppIdentity.current
        Task {
            let allowed = await isAuthorized()
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = "回复已完成 · \(sessionTitle)"
            let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = trimmed.isEmpty ? "点击返回 \(identity.appName) 查看完整结果。" : String(trimmed.prefix(120))
            content.sound = .default
            content.categoryIdentifier = Self.completionCategoryId
            content.userInfo = [
                "kind": "complete",
                "server_id": serverId,
                "session_id": sessionId
            ]
            let req = UNNotificationRequest(
                identifier: "\(identity.notificationPrefix)-complete-\(serverId)-\(sessionId)",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(req)
        }
    }

    public func clearPendingApprovalNotification(
        approvalId: String,
        serverId: String? = nil,
        sessionId: String? = nil
    ) {
        guard !isDemoMode, hasAppBundleContext else { return }
        let prefix = AgentAppIdentity.current.notificationPrefix
        var ids = ["\(prefix)-approval-\(approvalId)"]
        if let srv = serverId, let sid = sessionId {
            ids.append(Self.makeApprovalIdentifier(prefix: prefix, serverId: srv, sessionId: sid, approvalId: approvalId))
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    public func clearPendingClarifyNotification(
        clarifyId: String,
        serverId: String? = nil,
        sessionId: String? = nil,
        alternateSessionIds: [String] = []
    ) {
        guard !isDemoMode, hasAppBundleContext else { return }
        let prefix = AgentAppIdentity.current.notificationPrefix
        var idSet: Set<String> = ["\(prefix)-clarify-\(clarifyId)"]
        if let srv = serverId {
            let candidates = ([sessionId].compactMap { $0 } + alternateSessionIds).filter { !$0.isEmpty }
            for sid in candidates {
                idSet.insert(Self.makeClarifyIdentifier(prefix: prefix, serverId: srv, sessionId: sid, clarifyId: clarifyId))
            }
        }
        let ids = Array(idSet)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    private func isAuthorized() async -> Bool {
        guard hasAppBundleContext else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([])
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let actionId = response.actionIdentifier
        let kind = userInfo["kind"] as? String ?? ""
        let serverId = userInfo["server_id"] as? String ?? ""
        let profileName = userInfo["profile_name"] as? String ?? ""
        let sessionId = userInfo["session_id"] as? String ?? ""
        let approvalId = userInfo["approval_id"] as? String ?? ""
        let execGen = userInfo["execution_generation"] as? Int
        let choices = (userInfo["choices"] as? [String]) ?? []
        let isCanonical = (userInfo["is_canonical"] as? Bool) ?? false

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
                    let ctx = ApprovalNotificationContext(
                        serverId: serverId,
                        profileName: profileName,
                        sessionId: sessionId,
                        approvalId: approvalId,
                        executionGeneration: execGen,
                        choices: choices,
                        isCanonical: isCanonical
                    )
                    await self.onApprovalAction?(ctx, choice)
                    return
                }
            }
            if actionId == UNNotificationDefaultActionIdentifier, !sessionId.isEmpty {
                await self.onOpenSession?(serverId.isEmpty ? nil : serverId, sessionId)
            }
        }
    }
}

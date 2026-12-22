import Foundation
import SwiftUI
import UIKit

// MARK: - Connection & Health

struct HealthResponse: Codable {
    let ok: Bool
    let version: String?
    let displayVersion: String?
    let commit: String?
    let authRequired: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, version, displayVersion, commit
        case authRequired = "auth_required"
    }
}

struct AuthProvidersResponse: Codable {
    let providers: [AuthProviderItem]
}

struct AuthProviderItem: Codable, Identifiable {
    let name: String
    let displayName: String?
    let supportsPassword: Bool?

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case displayName = "display_name"
        case supportsPassword = "supports_password"
    }
}

struct AuthMeResponse: Codable {
    let userId: String?
    let email: String?
    let displayName: String?
    let provider: String?

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case email
        case displayName = "display_name"
        case provider
    }
}

struct WSTicketResponse: Codable {
    let ticket: String
    let ttlSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case ticket
        case ttlSeconds = "ttl_seconds"
    }
}

struct ModelInfoResponse: Codable {
    let model: String?
    let provider: String?
    let effectiveContextLength: Int?

    enum CodingKeys: String, CodingKey {
        case model, provider
        case effectiveContextLength = "effective_context_length"
    }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case reconnecting(attempt: Int)
    case connected(version: String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnectingOrReconnecting: Bool {
        switch self {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }

    var statusText: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .reconnecting(let n): return n > 1 ? "重连中(\(n))..." : "重连中..."
        case .connected(let v): return v.isEmpty ? "已连接" : "Hermes \(v)"
        case .error(let msg): return msg
        }
    }
}

// MARK: - Workspaces

struct WorkspaceOption: Identifiable, Equatable {
    let path: String
    let name: String
    let isDefault: Bool

    var id: String { path.isEmpty ? "__default__" : path }
}

// MARK: - Sessions

struct SessionListResponse: Codable {
    let sessions: [SessionSummary]
    let total: Int?
}

struct SessionSummary: Identifiable, Codable, Equatable {
    let id: String
    var title: String?
    var preview: String?
    var source: String?
    var model: String?
    var startedAt: Double?
    var lastActive: Double?
    var messageCount: Int?
    var toolCallCount: Int?
    var inputTokens: Int?
    var outputTokens: Int?
    var isActive: Bool?
    var cwd: String?
    var gitBranch: String?
    var pinned: Bool?
    var unread: Bool?
    var archived: Bool?
    var running: Bool? = nil
    var parentSessionId: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, preview, source, model, cwd, pinned, unread, archived, running
        case startedAt = "started_at"
        case lastActive = "last_active"
        case messageCount = "message_count"
        case toolCallCount = "tool_call_count"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case isActive = "is_active"
        case gitBranch = "git_branch"
        case parentSessionId = "parent_session_id"
    }

    var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let prev = (preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !prev.isEmpty { return String(prev.prefix(48)) }
        return "新对话"
    }

    var workspaceName: String {
        guard let cwd = cwd, !cwd.isEmpty else { return "默认工作区" }
        let last = (cwd as NSString).lastPathComponent
        return last.isEmpty ? cwd : last
    }

    var sortTimestamp: Double {
        lastActive ?? startedAt ?? 0
    }

    var relativeTimeString: String {
        let ts = sortTimestamp
        guard ts > 0 else { return "" }
        let diff = max(0, Date().timeIntervalSince1970 - ts)
        if diff < 60 { return "刚刚" }
        if diff < 3600 { return "\(Int(diff / 60))分钟" }
        if diff < 86400 { return "\(Int(diff / 3600))小时" }
        if diff < 86400 * 30 { return "\(Int(diff / 86400))天" }
        return SharedDateFormatters.monthDaySlash(Date(timeIntervalSince1970: ts))
    }
}

// MARK: - Images & Attachments

struct StagedImageAttachment: Identifiable, Equatable {
    let id: UUID
    var image: UIImage
    var serverPath: String?
    var mimeType: String
    var compress: Bool
    var isUploading: Bool
    var errorMessage: String?

    init(
        id: UUID = UUID(),
        image: UIImage,
        serverPath: String? = nil,
        mimeType: String = "image/jpeg",
        compress: Bool = true,
        isUploading: Bool = true,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.image = image
        self.serverPath = serverPath
        self.mimeType = mimeType
        self.compress = compress
        self.isUploading = isUploading
        self.errorMessage = errorMessage
    }

    static func == (lhs: StagedImageAttachment, rhs: StagedImageAttachment) -> Bool {
        lhs.id == rhs.id
            && lhs.serverPath == rhs.serverPath
            && lhs.compress == rhs.compress
            && lhs.isUploading == rhs.isUploading
            && lhs.errorMessage == rhs.errorMessage
    }
}

struct ChatImageItem: Identifiable, Equatable, Codable {
    let id: String
    let diskCacheKey: String?
    let imageData: Data?
    let remoteURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case diskCacheKey
        case remoteURL
    }

    init(
        id: String = UUID().uuidString,
        imageData: Data? = nil,
        diskCacheKey: String? = nil,
        remoteURL: String? = nil
    ) {
        self.id = id
        self.diskCacheKey = diskCacheKey
        self.imageData = imageData
        self.remoteURL = remoteURL
        if let data = imageData {
            let memKey = diskCacheKey ?? "mem-\(id)"
            if DiskImageCache.shared.cachedImage(forKey: memKey, maxPixelSize: 320) == nil,
               let thumb = DiskImageCache.downsample(data: data, maxPixelSize: 320) {
                DiskImageCache.shared.storeInMemory(thumb, forKey: memKey, maxPixelSize: 320)
            }
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.diskCacheKey = try c.decodeIfPresent(String.self, forKey: .diskCacheKey)
        self.remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL)
        self.imageData = nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(diskCacheKey, forKey: .diskCacheKey)
        try c.encodeIfPresent(remoteURL, forKey: .remoteURL)
    }

    var uiImage: UIImage? {
        if let key = diskCacheKey {
            if let hit = DiskImageCache.shared.cachedImage(forKey: key, maxPixelSize: 320) {
                return hit
            }
            if let disk = DiskImageCache.shared.loadImageSync(forKey: key, maxPixelSize: 320) {
                return disk
            }
        }
        let memKey = diskCacheKey ?? "mem-\(id)"
        if let cached = DiskImageCache.shared.cachedImage(forKey: memKey, maxPixelSize: 320) {
            return cached
        }
        guard let data = imageData, let img = DiskImageCache.downsample(data: data, maxPixelSize: 320) else { return nil }
        DiskImageCache.shared.storeInMemory(img, forKey: memKey, maxPixelSize: 320)
        return img
    }

    func loadFullResolutionImage() async -> UIImage? {
        if let key = diskCacheKey,
           let full = await DiskImageCache.shared.loadImage(forKey: key, maxPixelSize: nil) {
            return full
        }
        if let data = imageData {
            return await Task.detached(priority: .userInitiated) {
                UIImage(data: data)
            }.value
        }
        return uiImage
    }

    static func == (lhs: ChatImageItem, rhs: ChatImageItem) -> Bool {
        lhs.id == rhs.id && lhs.diskCacheKey == rhs.diskCacheKey && lhs.remoteURL == rhs.remoteURL
    }
}

// MARK: - Chat Messages & Process Steps

enum ChatRole: String, Codable {
    case user
    case assistant
    case system
    case tool
}

enum ToolCallStatus: String, Codable {
    case running
    case completed
    case failed
}

struct ToolCallItem: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var argsSummary: String
    var rawArgs: String
    var status: ToolCallStatus
    var durationSeconds: Double?
    var summary: String?
    var resultText: String?
    var inlineDiff: String?
    var progressPercent: Int?
    var progressMessage: String?

    var categoryLabel: String {
        let lower = name.lowercased()
        if lower.contains("read") || lower.contains("view") { return "读取" }
        if lower.contains("write") || lower.contains("edit") || lower.contains("patch") { return "编辑" }
        if lower.contains("search") || lower.contains("grep") || lower.contains("find") { return "搜索" }
        if lower.contains("web") || lower.contains("fetch") || lower.contains("browser") { return "网页" }
        if lower.contains("terminal") || lower.contains("exec") || lower.contains("shell") || lower.contains("code") { return "代码" }
        if lower.contains("vision") || lower.contains("image") { return "视觉" }
        if lower.contains("memory") { return "记忆" }
        if lower.contains("cron") { return "定时" }
        return "工具调用"
    }

    var categoryPastPhrase: String {
        switch categoryLabel {
        case "读取": return "已读取文件"
        case "编辑": return "已修改文件"
        case "搜索": return "已搜索内容"
        case "网页": return "已查阅网页"
        case "代码": return "已执行代码"
        case "视觉": return "已分析图片"
        case "记忆": return "已检索记忆"
        default: return "已调用工具"
        }
    }

    var categoryIcon: String {
        switch categoryLabel {
        case "读取": return "doc.text"
        case "编辑": return "square.and.pencil"
        case "搜索": return "magnifyingglass"
        case "网页": return "globe"
        case "代码": return "number"
        case "视觉": return "eye"
        case "记忆": return "brain"
        case "定时": return "clock"
        default: return "sparkles"
        }
    }

    var compactDetail: String {
        if let msg = progressMessage, !msg.isEmpty, status == .running { return msg }
        if !argsSummary.isEmpty { return argsSummary }
        if let s = summary, !s.isEmpty { return s }
        return name
    }
}

enum MessageSendStatus: String, Equatable, Codable {
    case sending
    case queued
    case failed
}

struct ChatMessage: Identifiable, Equatable, Codable {
    let id: String
    var role: ChatRole
    var text: String
    var reasoning: String
    var toolCalls: [ToolCallItem]
    var timestamp: Date
    var isStreaming: Bool
    var tokenCount: Int?
    var errorMessage: String?
    var images: [ChatImageItem]
    var durationSeconds: Double?
    var startedAt: Date?
    var sendStatus: MessageSendStatus?
    var sendStatusDetail: String?
    var submissionId: String?
    var admissionId: String?
    var attachmentRefs: [OutboxAttachmentRef]
    /// Authoritative SQLite row ID from Hermes transcript (`/api/sessions/{id}/messages`),
    /// used as `through_message_id` for canonical message-node branching (`session.mutate`).
    var historyRowId: Int?

    enum CodingKeys: String, CodingKey {
        case id, role, text, reasoning, toolCalls, timestamp
        case tokenCount, errorMessage, images, durationSeconds
        case submissionId, admissionId, attachmentRefs, historyRowId
    }

    init(
        id: String = UUID().uuidString,
        role: ChatRole,
        text: String = "",
        reasoning: String = "",
        toolCalls: [ToolCallItem] = [],
        timestamp: Date = Date(),
        isStreaming: Bool = false,
        tokenCount: Int? = nil,
        errorMessage: String? = nil,
        images: [ChatImageItem] = [],
        durationSeconds: Double? = nil,
        startedAt: Date? = nil,
        sendStatus: MessageSendStatus? = nil,
        sendStatusDetail: String? = nil,
        submissionId: String? = nil,
        admissionId: String? = nil,
        attachmentRefs: [OutboxAttachmentRef] = [],
        historyRowId: Int? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.timestamp = timestamp
        self.isStreaming = isStreaming
        self.tokenCount = tokenCount
        self.errorMessage = errorMessage
        self.images = images
        self.durationSeconds = durationSeconds
        self.startedAt = startedAt
        self.sendStatus = sendStatus
        self.sendStatusDetail = sendStatusDetail
        self.submissionId = submissionId
        self.admissionId = admissionId
        self.attachmentRefs = attachmentRefs
        self.historyRowId = historyRowId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.role = try c.decode(ChatRole.self, forKey: .role)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
        self.toolCalls = try c.decodeIfPresent([ToolCallItem].self, forKey: .toolCalls) ?? []
        self.timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        self.isStreaming = false
        self.tokenCount = try c.decodeIfPresent(Int.self, forKey: .tokenCount)
        self.errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        self.images = try c.decodeIfPresent([ChatImageItem].self, forKey: .images) ?? []
        self.durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        self.startedAt = nil
        self.sendStatus = nil
        self.sendStatusDetail = nil
        self.submissionId = try c.decodeIfPresent(String.self, forKey: .submissionId)
        self.admissionId = try c.decodeIfPresent(String.self, forKey: .admissionId)
        self.attachmentRefs = try c.decodeIfPresent([OutboxAttachmentRef].self, forKey: .attachmentRefs) ?? []
        self.historyRowId = try c.decodeIfPresent(Int.self, forKey: .historyRowId)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(text, forKey: .text)
        try c.encode(reasoning, forKey: .reasoning)
        try c.encode(toolCalls, forKey: .toolCalls)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(tokenCount, forKey: .tokenCount)
        try c.encodeIfPresent(errorMessage, forKey: .errorMessage)
        try c.encode(images, forKey: .images)
        try c.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try c.encodeIfPresent(submissionId, forKey: .submissionId)
        try c.encodeIfPresent(admissionId, forKey: .admissionId)
        try c.encode(attachmentRefs, forKey: .attachmentRefs)
        try c.encodeIfPresent(historyRowId, forKey: .historyRowId)
    }

    var hasProcess: Bool {
        !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !toolCalls.isEmpty
    }

    var formattedTime: String {
        SharedDateFormatters.hhmm(timestamp)
    }
}

// MARK: - Pagination & Session Action Results

struct MessagePageResult {
    let messages: [ChatMessage]
    let hasMore: Bool
    let nextBeforeCursor: String?
    let rawRowCount: Int
}

struct SessionForkResult {
    let sessionId: String
    let title: String?
    let cwd: String?
    let parentRevision: Int?
}

struct PromptSubmitResult {
    let status: String
    let admissionId: String?
    let revision: Int?
    let executionGeneration: Int?

    var isQueued: Bool {
        status.lowercased() == "queued"
    }
}

struct QueuedPromptReplaceResult {
    let newAdmissionId: String?
    let text: String
}

// MARK: - Telemetry & Usage (Strictly Backend-Verified Values Only)

struct SessionUsage: Equatable {
    var model: String = ""
    var provider: String = ""
    var turns: Int = 0
    var calls: Int? = nil
    var inputTokens: Int? = nil
    var outputTokens: Int? = nil
    var totalTokens: Int? = nil
    var contextPercent: Int? = nil
    var cacheHitPct: Int? = nil
    var avgTPS: Double? = nil

    var hasAnyMetric: Bool {
        turns > 0 || (calls ?? 0) > 0 || (totalTokens ?? 0) > 0 || contextPercent != nil || avgTPS != nil || cacheHitPct != nil
    }

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%dK", Int((Double(count) / 1_000.0).rounded()))
        }
        return "\(count)"
    }
}

// MARK: - Models & Reasoning Effort

struct ModelCapabilities: Codable, Equatable {
    let fast: Bool?
    let reasoning: Bool?
    let canDisableReasoning: Bool?
    let reasoningEfforts: [String]?
    let contextWindow: Int?

    enum CodingKeys: String, CodingKey {
        case fast, reasoning
        case canDisableReasoning = "can_disable_reasoning"
        case reasoningEfforts = "reasoning_efforts"
        case contextWindow = "context_window"
    }
}

struct ModelOptionsResponse: Codable {
    let providers: [ModelProviderGroup]
    let model: String?
    let provider: String?
}

struct ModelProviderGroup: Identifiable, Codable, Equatable {
    let slug: String
    let name: String
    let models: [String]
    let isCurrent: Bool?
    let isUserDefined: Bool?
    let source: String?
    let authenticated: Bool?
    let freeTier: Bool?
    let featuredModels: [String]?
    let capabilities: [String: ModelCapabilities]?

    var id: String { slug }

    enum CodingKeys: String, CodingKey {
        case slug, name, models, source, authenticated, capabilities
        case isCurrent = "is_current"
        case isUserDefined = "is_user_defined"
        case freeTier = "free_tier"
        case featuredModels = "featured_models"
    }
}

enum ReasoningEffortLevel: String, CaseIterable, Identifiable, Codable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "Off"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "XHigh"
        case .max: return "Max"
        }
    }

    var accentColor: Color {
        switch self {
        case .none: return Color(hex: 0x81858C)
        case .minimal: return Color(hex: 0x679EFE)
        case .low: return Color(hex: 0x4D93F8)
        case .medium: return Color(hex: 0x6366F1)
        case .high: return Color(hex: 0x9333EA)
        case .xhigh: return Color(hex: 0x8B5CF6)
        case .max: return Color(hex: 0xA855F7)
        }
    }

    var trackGradientColors: [Color] {
        switch self {
        case .none:
            return [Color.gray.opacity(0.25), Color.gray.opacity(0.25)]
        case .minimal, .low:
            return [Color(hex: 0x4176E6), Color(hex: 0x4D93F8)]
        case .medium:
            return [Color(hex: 0x4176E6), Color(hex: 0x6D28D9)]
        case .high:
            return [Color(hex: 0x3B1178), Color(hex: 0x6D28D9), Color(hex: 0x9333EA)]
        case .xhigh, .max:
            return [Color(hex: 0x3B1178), Color(hex: 0x6D28D9), Color(hex: 0x9333EA), Color(hex: 0xC084FC)]
        }
    }

    var particleCount: Int {
        switch self {
        case .none, .minimal, .low: return 0
        case .medium: return 8
        case .high: return 18
        case .xhigh, .max: return 32
        }
    }

    var showsGlowBorder: Bool {
        self != .none
    }

    static func parse(_ raw: String?) -> ReasoningEffortLevel? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        if raw == "off" || raw == "false" || raw == "disabled" { return ReasoningEffortLevel.none }
        return ReasoningEffortLevel(rawValue: raw)
    }

    static let standardLadder: [ReasoningEffortLevel] = [.none, .low, .medium, .high, .max]
}

// MARK: - Approval & Clarify (Matches Hermes approvals.mode: manual | smart | off)

enum ApprovalModeOption: String, CaseIterable, Identifiable {
    case manual
    case smart
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return "手动审批"
        case .smart: return "智能审批"
        case .off: return "关闭审批 (Off)"
        }
    }

    var iconName: String {
        switch self {
        case .manual: return "checkmark.shield"
        case .smart: return "shield.lefthalf.filled"
        case .off: return "exclamationmark.shield"
        }
    }
}

struct PendingApprovalRequest: Identifiable, Equatable {
    let id: String
    let rpcId: AnyCodableValue? // non-nil for legacy server_request
    let promptId: String?       // non-nil for canonical approval.request
    let executionGeneration: Int?
    let sessionId: String
    let kind: String // command | access | network
    let command: String
    let description: String
    let path: String?
    let host: String?
    let risk: String?
    let choices: [String]
}

struct ClarifyQuestionItem: Identifiable, Equatable {
    let qid: String
    let question: String
    let choices: [String]
    let multiSelect: Bool

    var id: String { qid }
}

struct PendingClarifyRequest: Identifiable, Equatable {
    let id: String
    let rpcId: AnyCodableValue?
    let promptId: String?
    let executionGeneration: Int?
    let sessionId: String
    let questions: [ClarifyQuestionItem]
}

// MARK: - Cron Jobs

struct CronJobItem: Identifiable, Equatable {
    let id: String
    var name: String
    var schedule: String
    var prompt: String
    var script: String?
    var enabled: Bool
    var paused: Bool
    var state: String
    var nextRunText: String?
    var lastRunText: String?
    var lastStatus: String?
    var repeatInfo: String?
}

// MARK: - Flexible JSON Value for JSON-RPC 2.0

enum AnyCodableValue: Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    var rawFoundation: Any {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .array(let arr): return arr.map { $0.rawFoundation }
        case .object(let dict): return dict.mapValues { $0.rawFoundation }
        case .null: return NSNull()
        }
    }

    static func from(_ any: Any?) -> AnyCodableValue {
        guard let any = any else { return .null }
        if any is NSNull { return .null }
        if let num = any as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if floor(num.doubleValue) == num.doubleValue && abs(num.doubleValue) < Double(Int.max) {
                return .int(num.intValue)
            }
            return .double(num.doubleValue)
        }
        if let s = any as? String { return .string(s) }
        if let arr = any as? [Any] { return .array(arr.map { from($0) }) }
        if let dict = any as? [String: Any] { return .object(dict.mapValues { from($0) }) }
        return .string(String(describing: any))
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        if case .int(let i) = self { return String(i) }
        return nil
    }
}

import Foundation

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

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(version: String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var statusText: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .connected(let v): return v.isEmpty ? "已连接" : "Hermes \(v)"
        case .error(let msg): return msg
        }
    }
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

    enum CodingKeys: String, CodingKey {
        case id, title, preview, source, model, cwd, pinned, unread, archived
        case startedAt = "started_at"
        case lastActive = "last_active"
        case messageCount = "message_count"
        case toolCallCount = "tool_call_count"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case isActive = "is_active"
        case gitBranch = "git_branch"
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
        let fmt = DateFormatter()
        fmt.dateFormat = "MM/dd"
        return fmt.string(from: Date(timeIntervalSince1970: ts))
    }
}

// MARK: - Chat Messages & Streaming Blocks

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

struct ToolCallItem: Identifiable, Equatable {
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
}

struct ChatMessage: Identifiable, Equatable {
    let id: String
    var role: ChatRole
    var text: String
    var reasoning: String
    var toolCalls: [ToolCallItem]
    var timestamp: Date
    var isStreaming: Bool
    var tokenCount: Int?
    var isBookmarked: Bool
    var errorMessage: String?
    var attachments: [String]

    init(
        id: String = UUID().uuidString,
        role: ChatRole,
        text: String = "",
        reasoning: String = "",
        toolCalls: [ToolCallItem] = [],
        timestamp: Date = Date(),
        isStreaming: Bool = false,
        tokenCount: Int? = nil,
        isBookmarked: Bool = false,
        errorMessage: String? = nil,
        attachments: [String] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.timestamp = timestamp
        self.isStreaming = isStreaming
        self.tokenCount = tokenCount
        self.isBookmarked = isBookmarked
        self.errorMessage = errorMessage
        self.attachments = attachments
    }

    var formattedTime: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: timestamp)
    }
}

// MARK: - Telemetry & Usage

struct SessionUsage: Equatable {
    var model: String = ""
    var provider: String = ""
    var turns: Int = 0
    var calls: Int = 0
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var totalTokens: Int = 0
    var contextUsed: Int = 0
    var contextMax: Int = 0
    var contextPercent: Int = 0
    var cacheHitPct: Int? = nil
    var avgTPS: Double? = nil
    var costUSD: Double? = nil

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%dK", Int((Double(count) / 1_000.0).rounded()))
        }
        return "\(count)"
    }
}

// MARK: - Models Picker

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
    let authenticated: Bool?
    let featuredModels: [String]?

    var id: String { slug }

    enum CodingKeys: String, CodingKey {
        case slug, name, models, authenticated
        case isCurrent = "is_current"
        case featuredModels = "featured_models"
    }
}

// MARK: - Approval & Clarify Server Requests

enum ApprovalModeOption: String, CaseIterable, Identifiable {
    case manual
    case smart
    case yolo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return "仅可查看 / 手动审批"
        case .smart: return "工作区内智能放行"
        case .yolo: return "完全权限 (YOLO)"
        }
    }

    var shortLabel: String {
        switch self {
        case .manual: return "手动审批"
        case .smart: return "智能审批"
        case .yolo: return "完全权限"
        }
    }

    var iconName: String {
        switch self {
        case .manual: return "checkmark.shield"
        case .smart: return "shield.lefthalf.filled"
        case .yolo: return "exclamationmark.shield"
        }
    }
}

struct PendingApprovalRequest: Identifiable, Equatable {
    let id: String // JSON-RPC frame id string
    let rpcId: AnyCodableValue
    let sessionId: String
    let requestId: String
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
    let rpcId: AnyCodableValue
    let sessionId: String
    let questions: [ClarifyQuestionItem]
}

// MARK: - Cron Jobs

struct CronJobItem: Identifiable, Equatable {
    let id: String
    var name: String
    var schedule: String
    var prompt: String
    var enabled: Bool
    var paused: Bool
    var lastRunAt: Double?
    var nextRunAt: Double?
    var lastStatus: String?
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

import Foundation
import SwiftUI
import UIKit

// MARK: - Connection State

public enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case reconnecting(attempt: Int)
    case connected(version: String)
    case error(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isConnectingOrReconnecting: Bool {
        switch self {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }

    public var statusText: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .reconnecting(let n): return n > 1 ? "重连中(\(n))..." : "重连中..."
        case .connected(let v): return v.isEmpty ? "已连接" : "v\(v)"
        case .error(let msg): return msg
        }
    }
}

// MARK: - Workspaces

public struct WorkspaceOption: Identifiable, Equatable {
    public let path: String
    public let name: String
    public let isDefault: Bool

    public var id: String { path.isEmpty ? "__default__" : path }

    public init(path: String, name: String, isDefault: Bool) {
        self.path = path
        self.name = name
        self.isDefault = isDefault
    }
}

// MARK: - Sessions

public struct SessionSummary: Identifiable, Codable, Equatable {
    public let id: String
    public var title: String?
    public var preview: String?
    public var source: String?
    public var createdSource: String? = nil
    public var model: String?
    public var startedAt: Double?
    public var lastActive: Double?
    public var messageCount: Int?
    public var toolCallCount: Int?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var isActive: Bool?
    public var cwd: String?
    public var gitBranch: String?
    public var pinned: Bool?
    public var unread: Bool?
    public var archived: Bool?
    public var hidden: Bool? = nil
    public var running: Bool? = nil
    public var parentSessionId: String? = nil
    public var isSubagentFlag: Bool? = nil
    public var subagentId: String? = nil
    public var lineageKind: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, preview, source, model, cwd, pinned, unread, archived, hidden, running
        case createdSource = "created_source"
        case startedAt = "started_at"
        case lastActive = "last_active"
        case messageCount = "message_count"
        case toolCallCount = "tool_call_count"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case isActive = "is_active"
        case gitBranch = "git_branch"
        case parentSessionId = "parent_session_id"
        case isSubagentFlag = "is_subagent"
        case subagentId = "subagent_id"
        case lineageKind = "lineage_kind"
    }

    public init(
        id: String,
        title: String? = nil,
        preview: String? = nil,
        source: String? = nil,
        createdSource: String? = nil,
        model: String? = nil,
        startedAt: Double? = nil,
        lastActive: Double? = nil,
        messageCount: Int? = nil,
        toolCallCount: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        isActive: Bool? = nil,
        cwd: String? = nil,
        gitBranch: String? = nil,
        pinned: Bool? = nil,
        unread: Bool? = nil,
        archived: Bool? = nil,
        hidden: Bool? = nil,
        running: Bool? = nil,
        parentSessionId: String? = nil,
        isSubagentFlag: Bool? = nil,
        subagentId: String? = nil,
        lineageKind: String? = nil
    ) {
        self.id = id
        self.title = title
        self.preview = preview
        self.source = source
        self.createdSource = createdSource
        self.model = model
        self.startedAt = startedAt
        self.lastActive = lastActive
        self.messageCount = messageCount
        self.toolCallCount = toolCallCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.isActive = isActive
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.pinned = pinned
        self.unread = unread
        self.archived = archived
        self.hidden = hidden
        self.running = running
        self.parentSessionId = parentSessionId
        self.isSubagentFlag = isSubagentFlag
        self.subagentId = subagentId
        self.lineageKind = lineageKind
    }

    private static func decodeFlexibleBool(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Bool? {
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) {
            return b
        }
        if let n = try? c.decodeIfPresent(Int.self, forKey: key) {
            return n != 0
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.preview = try c.decodeIfPresent(String.self, forKey: .preview)
        self.source = try c.decodeIfPresent(String.self, forKey: .source)
        self.createdSource = try c.decodeIfPresent(String.self, forKey: .createdSource)
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.startedAt = try c.decodeIfPresent(Double.self, forKey: .startedAt)
        self.lastActive = try c.decodeIfPresent(Double.self, forKey: .lastActive)
        self.messageCount = try c.decodeIfPresent(Int.self, forKey: .messageCount)
        self.toolCallCount = try c.decodeIfPresent(Int.self, forKey: .toolCallCount)
        self.inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens)
        self.outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens)
        self.isActive = Self.decodeFlexibleBool(c, forKey: .isActive)
        self.cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        self.gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch)
        self.pinned = Self.decodeFlexibleBool(c, forKey: .pinned)
        self.unread = Self.decodeFlexibleBool(c, forKey: .unread)
        self.archived = Self.decodeFlexibleBool(c, forKey: .archived)
        self.hidden = Self.decodeFlexibleBool(c, forKey: .hidden)
        self.running = Self.decodeFlexibleBool(c, forKey: .running)
        self.parentSessionId = try c.decodeIfPresent(String.self, forKey: .parentSessionId)
        self.isSubagentFlag = Self.decodeFlexibleBool(c, forKey: .isSubagentFlag)
        self.subagentId = try c.decodeIfPresent(String.self, forKey: .subagentId)
        self.lineageKind = try c.decodeIfPresent(String.self, forKey: .lineageKind)
    }

    /// True when this row represents an internal delegated subagent / tool-worker / hidden run that
    /// should never clutter the user's primary sidebar drawer. User-created conversation branches
    /// (`parentSessionId != nil` with normal chat sources) return `false` and stay visible.
    public var isSubagentSession: Bool {
        if isSubagentFlag == true || hidden == true {
            return true
        }
        if let sid = subagentId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return true
        }
        if let kind = lineageKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           kind == "delegate" || kind == "subagent" {
            return true
        }
        for rawSource in [source, createdSource] {
            guard let s = rawSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !s.isEmpty else { continue }
            if s == "subagent" || s == "tool" || s == "delegate"
                || s.hasPrefix("subagent:") || s.hasPrefix("subagent_") || s.hasPrefix("subagent-") {
                return true
            }
        }
        let lowerId = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerId.hasPrefix("subagent_") || lowerId.hasPrefix("subagent-") || lowerId.hasPrefix("subagent:") {
            return true
        }
        return false
    }

    /// Optional host-injected normalizer for session titles & previews (e.g. turning raw `@file:` /
    /// `MEDIA:/` refs or attached-context scaffolding into clean display filenames).
    public static var displayTitleFormatter: ((String) -> String)? = nil

    public var displayTitle: String {
        let format: (String) -> String = { raw in
            (Self.displayTitleFormatter?(raw) ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let formatted = format(trimmed)
            if !formatted.isEmpty { return formatted }
        }
        let prev = (preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !prev.isEmpty {
            let formatted = format(prev)
            if !formatted.isEmpty { return String(formatted.prefix(48)) }
        }
        return "新对话"
    }

    public var workspaceName: String {
        guard let cwd = cwd, !cwd.isEmpty else { return "默认工作区" }
        let last = (cwd as NSString).lastPathComponent
        return last.isEmpty ? cwd : last
    }

    public var sortTimestamp: Double {
        lastActive ?? startedAt ?? 0
    }

    public var relativeTimeString: String {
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

public struct StagedImageAttachment: Identifiable, Equatable {
    public let id: UUID
    public var image: UIImage
    public var serverPath: String?
    public var mimeType: String
    public var compress: Bool
    public var isUploading: Bool
    public var errorMessage: String?
    public var serverId: String?
    public var draftKey: String?
    public var diskCacheKey: String?

    public init(
        id: UUID = UUID(),
        image: UIImage,
        serverPath: String? = nil,
        mimeType: String = "image/jpeg",
        compress: Bool = true,
        isUploading: Bool = true,
        errorMessage: String? = nil,
        serverId: String? = nil,
        draftKey: String? = nil,
        diskCacheKey: String? = nil
    ) {
        self.id = id
        self.image = image
        self.serverPath = serverPath
        self.mimeType = mimeType
        self.compress = compress
        self.isUploading = isUploading
        self.errorMessage = errorMessage
        self.serverId = serverId
        self.draftKey = draftKey
        self.diskCacheKey = diskCacheKey
    }

    public static func == (lhs: StagedImageAttachment, rhs: StagedImageAttachment) -> Bool {
        lhs.id == rhs.id
            && lhs.serverPath == rhs.serverPath
            && lhs.compress == rhs.compress
            && lhs.isUploading == rhs.isUploading
            && lhs.errorMessage == rhs.errorMessage
            && lhs.serverId == rhs.serverId
            && lhs.draftKey == rhs.draftKey
            && lhs.diskCacheKey == rhs.diskCacheKey
    }
}

public struct StagedFileAttachment: Identifiable, Equatable {
    public let id: UUID
    public var filename: String
    public var fileSize: Int
    public var mimeType: String
    public var localFileURL: URL?
    public var serverPath: String?
    public var stagedUploadJSON: String?
    public var isUploading: Bool
    public var errorMessage: String?
    public var serverId: String?
    public var draftKey: String?

    public init(
        id: UUID = UUID(),
        filename: String,
        fileSize: Int = 0,
        mimeType: String = "application/octet-stream",
        localFileURL: URL? = nil,
        serverPath: String? = nil,
        stagedUploadJSON: String? = nil,
        isUploading: Bool = true,
        errorMessage: String? = nil,
        serverId: String? = nil,
        draftKey: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.fileSize = fileSize
        self.mimeType = mimeType
        self.localFileURL = localFileURL
        self.serverPath = serverPath
        self.stagedUploadJSON = stagedUploadJSON
        self.isUploading = isUploading
        self.errorMessage = errorMessage
        self.serverId = serverId
        self.draftKey = draftKey
    }

    public var formattedSize: String {
        guard fileSize > 0 else { return "" }
        if fileSize >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(fileSize) / (1024.0 * 1024.0))
        } else if fileSize >= 1024 {
            return "\(max(1, fileSize / 1024)) KB"
        }
        return "\(fileSize) B"
    }
}

public struct FileUploadResult: Equatable, Sendable {
    public let path: String
    public let size: Int
    public let stagedUploadJSON: String?

    public init(path: String, size: Int, stagedUploadJSON: String? = nil) {
        self.path = path
        self.size = size
        self.stagedUploadJSON = stagedUploadJSON
    }
}

public struct FileAttachResult: Equatable, Sendable {
    public let path: String
    public let refPath: String
    public let refText: String
    public let name: String

    public init(path: String, refPath: String, refText: String, name: String) {
        self.path = path
        self.refPath = refPath
        self.refText = refText
        self.name = name
    }
}

public struct ChatImageItem: Identifiable, Equatable, Codable {
    public let id: String
    public let diskCacheKey: String?
    public let imageData: Data?
    public let remoteURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case diskCacheKey
        case remoteURL
    }

    public init(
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.diskCacheKey = try c.decodeIfPresent(String.self, forKey: .diskCacheKey)
        self.remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL)
        self.imageData = nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(diskCacheKey, forKey: .diskCacheKey)
        try c.encodeIfPresent(remoteURL, forKey: .remoteURL)
    }

    public var uiImage: UIImage? {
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

    public func loadFullResolutionImage() async -> UIImage? {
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

    public static func == (lhs: ChatImageItem, rhs: ChatImageItem) -> Bool {
        lhs.id == rhs.id && lhs.diskCacheKey == rhs.diskCacheKey && lhs.remoteURL == rhs.remoteURL
    }
}

// MARK: - Chat Messages & Process Steps

public enum ChatRole: String, Codable {
    case user
    case assistant
    case system
    case tool
}

public enum ToolCallStatus: String, Codable {
    case running
    case completed
    case failed
}

public struct ToolCallItem: Identifiable, Equatable, Codable {
    public let id: String
    public var name: String
    public var argsSummary: String
    public var rawArgs: String
    public var status: ToolCallStatus
    public var durationSeconds: Double?
    public var summary: String?
    public var resultText: String?
    public var inlineDiff: String?
    public var progressPercent: Int?
    public var progressMessage: String?

    public init(
        id: String,
        name: String,
        argsSummary: String,
        rawArgs: String,
        status: ToolCallStatus,
        durationSeconds: Double? = nil,
        summary: String? = nil,
        resultText: String? = nil,
        inlineDiff: String? = nil,
        progressPercent: Int? = nil,
        progressMessage: String? = nil
    ) {
        self.id = id
        self.name = name
        self.argsSummary = argsSummary
        self.rawArgs = rawArgs
        self.status = status
        self.durationSeconds = durationSeconds
        self.summary = summary
        self.resultText = resultText
        self.inlineDiff = inlineDiff
        self.progressPercent = progressPercent
        self.progressMessage = progressMessage
    }

    public var categoryLabel: String {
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

    public var categoryPastPhrase: String {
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

    public var categoryIcon: String {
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

    public var compactDetail: String {
        if let msg = progressMessage, !msg.isEmpty, status == .running { return msg }
        if !argsSummary.isEmpty { return argsSummary }
        if let s = summary, !s.isEmpty { return s }
        return name
    }
}

public enum MessageSendStatus: String, Equatable, Codable {
    case sending
    case queued
    case failed
    case unconfirmed
}

public enum QueuedPromptIdKind: String, Codable, Equatable, Sendable {
    case admission = "admission_id"
    case input = "input_id"
    case queue = "queue_id"
}

public struct ChatMessage: Identifiable, Equatable, Codable {
    public let id: String
    public var role: ChatRole
    public var text: String
    public var reasoning: String
    public var toolCalls: [ToolCallItem]
    public var timestamp: Date
    public var isStreaming: Bool
    public var tokenCount: Int?
    public var errorMessage: String?
    public var images: [ChatImageItem]
    public var durationSeconds: Double?
    public var startedAt: Date?
    public var sendStatus: MessageSendStatus?
    public var sendStatusDetail: String?
    public var submissionId: String?
    public var admissionId: String?
    public var admissionIdKind: QueuedPromptIdKind?
    public var pendingEditSubmissionId: String?
    public var pendingEditText: String?
    public var canEditQueued: Bool?
    public var canCancelQueued: Bool?
    public var hasAuthoritativeTimestamp: Bool
    public var attachmentRefs: [OutboxAttachmentRef]
    /// Authoritative remote transcript row ID used for node-level branching when supported by the backend.
    public var historyRowId: Int?
    /// Additional remote row IDs coalesced into this assistant turn (for stable bookmark relocation across multi-row tool merges).
    public var mergedRowIds: [Int]

    enum CodingKeys: String, CodingKey {
        case id, role, text, reasoning, toolCalls, timestamp
        case tokenCount, errorMessage, images, durationSeconds
        case submissionId, admissionId, admissionIdKind
        case pendingEditSubmissionId, pendingEditText, canEditQueued, canCancelQueued
        case hasAuthoritativeTimestamp, attachmentRefs, historyRowId, mergedRowIds
    }

    public init(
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
        admissionIdKind: QueuedPromptIdKind? = nil,
        pendingEditSubmissionId: String? = nil,
        pendingEditText: String? = nil,
        canEditQueued: Bool? = nil,
        canCancelQueued: Bool? = nil,
        hasAuthoritativeTimestamp: Bool = true,
        attachmentRefs: [OutboxAttachmentRef] = [],
        historyRowId: Int? = nil,
        mergedRowIds: [Int] = []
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
        self.admissionIdKind = admissionIdKind
        self.pendingEditSubmissionId = pendingEditSubmissionId
        self.pendingEditText = pendingEditText
        self.canEditQueued = canEditQueued
        self.canCancelQueued = canCancelQueued
        self.hasAuthoritativeTimestamp = hasAuthoritativeTimestamp
        self.attachmentRefs = attachmentRefs
        self.historyRowId = historyRowId
        self.mergedRowIds = mergedRowIds
    }

    public init(from decoder: Decoder) throws {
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
        self.admissionIdKind = try c.decodeIfPresent(QueuedPromptIdKind.self, forKey: .admissionIdKind)
        self.pendingEditSubmissionId = try c.decodeIfPresent(String.self, forKey: .pendingEditSubmissionId)
        self.pendingEditText = try c.decodeIfPresent(String.self, forKey: .pendingEditText)
        self.canEditQueued = try c.decodeIfPresent(Bool.self, forKey: .canEditQueued)
        self.canCancelQueued = try c.decodeIfPresent(Bool.self, forKey: .canCancelQueued)
        self.hasAuthoritativeTimestamp = try c.decodeIfPresent(Bool.self, forKey: .hasAuthoritativeTimestamp) ?? true
        self.attachmentRefs = try c.decodeIfPresent([OutboxAttachmentRef].self, forKey: .attachmentRefs) ?? []
        self.historyRowId = try c.decodeIfPresent(Int.self, forKey: .historyRowId)
        self.mergedRowIds = try c.decodeIfPresent([Int].self, forKey: .mergedRowIds) ?? []
    }

    public func encode(to encoder: Encoder) throws {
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
        try c.encodeIfPresent(admissionIdKind, forKey: .admissionIdKind)
        try c.encodeIfPresent(pendingEditSubmissionId, forKey: .pendingEditSubmissionId)
        try c.encodeIfPresent(pendingEditText, forKey: .pendingEditText)
        try c.encodeIfPresent(canEditQueued, forKey: .canEditQueued)
        try c.encodeIfPresent(canCancelQueued, forKey: .canCancelQueued)
        if !hasAuthoritativeTimestamp {
            try c.encode(hasAuthoritativeTimestamp, forKey: .hasAuthoritativeTimestamp)
        }
        try c.encode(attachmentRefs, forKey: .attachmentRefs)
        try c.encodeIfPresent(historyRowId, forKey: .historyRowId)
        if !mergedRowIds.isEmpty {
            try c.encode(mergedRowIds, forKey: .mergedRowIds)
        }
    }

    public func matchesBookmark(targetMessageId: String, targetHistoryRowId: Int?) -> Bool {
        if id == targetMessageId { return true }
        if let rid = targetHistoryRowId, rid > 0 {
            if historyRowId == rid || id == "row-\(rid)" || mergedRowIds.contains(rid) {
                return true
            }
        }
        if targetMessageId.hasPrefix("row-"), let parsed = Int(targetMessageId.dropFirst(4)), parsed > 0 {
            if historyRowId == parsed || mergedRowIds.contains(parsed) {
                return true
            }
        }
        return false
    }

    public var hasProcess: Bool {
        !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !toolCalls.isEmpty
    }

    public func formattedTime(relativeTo now: Date) -> String {
        if now.timeIntervalSince(timestamp) >= 86_400 {
            return SharedDateFormatters.monthDayChineseTime(timestamp)
        }
        return SharedDateFormatters.hhmm(timestamp)
    }

    public var formattedTime: String {
        formattedTime(relativeTo: Date())
    }
}

// MARK: - Pagination & Session Action Results

public struct MessagePageResult {
    public let messages: [ChatMessage]
    public let hasMore: Bool
    public let nextBeforeCursor: String?
    public let rawRowCount: Int

    public init(messages: [ChatMessage], hasMore: Bool, nextBeforeCursor: String?, rawRowCount: Int) {
        self.messages = messages
        self.hasMore = hasMore
        self.nextBeforeCursor = nextBeforeCursor
        self.rawRowCount = rawRowCount
    }
}

public struct SessionForkResult {
    public let sessionId: String
    public let title: String?
    public let cwd: String?
    public let parentRevision: Int?

    public init(sessionId: String, title: String?, cwd: String?, parentRevision: Int?) {
        self.sessionId = sessionId
        self.title = title
        self.cwd = cwd
        self.parentRevision = parentRevision
    }
}

public struct PromptSubmitResult {
    public let status: String
    public let admissionId: String?
    public let admissionIdKind: QueuedPromptIdKind?
    public let outcome: String?
    public let revision: Int?
    public let executionGeneration: Int?

    public init(
        status: String,
        admissionId: String?,
        admissionIdKind: QueuedPromptIdKind? = nil,
        outcome: String? = nil,
        revision: Int?,
        executionGeneration: Int?
    ) {
        self.status = status
        self.admissionId = admissionId
        self.admissionIdKind = admissionIdKind
        self.outcome = outcome
        self.revision = revision
        self.executionGeneration = executionGeneration
    }

    public var isQueued: Bool {
        status.lowercased() == "queued"
    }

    public var isConfirmedAccepted: Bool {
        let s = status.lowercased()
        if s == "accepted" || s == "started" || s == "running" || s == "completed" || s == "queued" {
            return true
        }
        if s == "terminal" {
            let o = (outcome ?? "").lowercased()
            return o == "completed" || o == "succeeded" || o == "ok"
        }
        return false
    }

    public var isTerminalFailure: Bool {
        let s = status.lowercased()
        if s == "rejected" || s == "failed" || s == "error" {
            return true
        }
        if s == "terminal" {
            let o = (outcome ?? "").lowercased()
            return o == "failed" || o == "rejected" || o == "error" || o == "cancelled" || o == "canceled"
        }
        return false
    }
}

public struct QueuedPromptReplaceResult {
    public let newAdmissionId: String?
    public let newAdmissionIdKind: QueuedPromptIdKind?
    public let submissionId: String?
    public let text: String

    public init(
        newAdmissionId: String?,
        newAdmissionIdKind: QueuedPromptIdKind? = nil,
        submissionId: String? = nil,
        text: String
    ) {
        self.newAdmissionId = newAdmissionId
        self.newAdmissionIdKind = newAdmissionIdKind
        self.submissionId = submissionId
        self.text = text
    }
}

// MARK: - Telemetry & Usage (Strictly Backend-Verified Values Only)

public struct SessionUsage: Equatable {
    public var model: String = ""
    public var provider: String = ""
    public var turns: Int = 0
    public var calls: Int? = nil
    public var inputTokens: Int? = nil
    public var outputTokens: Int? = nil
    public var totalTokens: Int? = nil
    public var contextPercent: Int? = nil
    public var cacheHitPct: Int? = nil
    public var avgTPS: Double? = nil

    public init(
        model: String = "",
        provider: String = "",
        turns: Int = 0,
        calls: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        totalTokens: Int? = nil,
        contextPercent: Int? = nil,
        cacheHitPct: Int? = nil,
        avgTPS: Double? = nil
    ) {
        self.model = model
        self.provider = provider
        self.turns = turns
        self.calls = calls
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.contextPercent = contextPercent
        self.cacheHitPct = cacheHitPct
        self.avgTPS = avgTPS
    }

    public var hasAnyMetric: Bool {
        turns > 0 || (calls ?? 0) > 0 || (totalTokens ?? 0) > 0 || contextPercent != nil || avgTPS != nil || cacheHitPct != nil
    }

    public static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        } else if count >= 1_000 {
            return String(format: "%dK", Int((Double(count) / 1_000.0).rounded()))
        }
        return "\(count)"
    }
}

// MARK: - Models & Reasoning Effort

public struct ModelCapabilities: Codable, Equatable {
    public let fast: Bool?
    public let reasoning: Bool?
    public let canDisableReasoning: Bool?
    public let reasoningEfforts: [String]?
    public let contextWindow: Int?

    enum CodingKeys: String, CodingKey {
        case fast, reasoning
        case canDisableReasoning = "can_disable_reasoning"
        case reasoningEfforts = "reasoning_efforts"
        case contextWindow = "context_window"
    }

    public init(
        fast: Bool? = nil,
        reasoning: Bool? = nil,
        canDisableReasoning: Bool? = nil,
        reasoningEfforts: [String]? = nil,
        contextWindow: Int? = nil
    ) {
        self.fast = fast
        self.reasoning = reasoning
        self.canDisableReasoning = canDisableReasoning
        self.reasoningEfforts = reasoningEfforts
        self.contextWindow = contextWindow
    }
}

public struct ModelOptionsResponse: Codable {
    public let providers: [ModelProviderGroup]
    public let model: String?
    public let provider: String?

    public init(providers: [ModelProviderGroup], model: String? = nil, provider: String? = nil) {
        self.providers = providers
        self.model = model
        self.provider = provider
    }
}

public struct ModelProviderGroup: Identifiable, Codable, Equatable {
    public let slug: String
    public let name: String
    public let models: [String]
    public let isCurrent: Bool?
    public let isUserDefined: Bool?
    public let source: String?
    public let authenticated: Bool?
    public let freeTier: Bool?
    public let featuredModels: [String]?
    public let capabilities: [String: ModelCapabilities]?

    public var id: String { slug }

    enum CodingKeys: String, CodingKey {
        case slug, name, models, source, authenticated, capabilities
        case isCurrent = "is_current"
        case isUserDefined = "is_user_defined"
        case freeTier = "free_tier"
        case featuredModels = "featured_models"
    }

    public init(
        slug: String,
        name: String,
        models: [String],
        isCurrent: Bool? = nil,
        isUserDefined: Bool? = nil,
        source: String? = nil,
        authenticated: Bool? = nil,
        freeTier: Bool? = nil,
        featuredModels: [String]? = nil,
        capabilities: [String: ModelCapabilities]? = nil
    ) {
        self.slug = slug
        self.name = name
        self.models = models
        self.isCurrent = isCurrent
        self.isUserDefined = isUserDefined
        self.source = source
        self.authenticated = authenticated
        self.freeTier = freeTier
        self.featuredModels = featuredModels
        self.capabilities = capabilities
    }
}

public enum ReasoningEffortLevel: String, CaseIterable, Identifiable, Codable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    public var id: String { rawValue }

    public var displayName: String {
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

    public var accentColor: Color {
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

    public var trackGradientColors: [Color] {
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

    public var particleCount: Int {
        switch self {
        case .none, .minimal, .low: return 0
        case .medium: return 8
        case .high: return 18
        case .xhigh, .max: return 32
        }
    }

    public var showsGlowBorder: Bool {
        self != .none
    }

    public static func parse(_ raw: String?) -> ReasoningEffortLevel? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        if raw == "off" || raw == "false" || raw == "disabled" { return ReasoningEffortLevel.none }
        return ReasoningEffortLevel(rawValue: raw)
    }

    public static let standardLadder: [ReasoningEffortLevel] = [.none, .low, .medium, .high, .max]
}

// MARK: - Approval & Clarify

public enum ApprovalModeOption: String, CaseIterable, Identifiable {
    case manual
    case smart
    case off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .manual: return "手动审批"
        case .smart: return "智能审批"
        case .off: return "关闭审批 (Off)"
        }
    }

    public var iconName: String {
        switch self {
        case .manual: return "checkmark.shield"
        case .smart: return "shield.lefthalf.filled"
        case .off: return "exclamationmark.shield"
        }
    }
}

public struct PendingApprovalRequest: Identifiable, Equatable {
    public let id: String
    public let rpcId: AnyCodableValue?
    public let promptId: String?
    public let executionGeneration: Int?
    public let sessionId: String
    public let kind: String
    public let command: String
    public let description: String
    public let path: String?
    public let host: String?
    public let risk: String?
    public let choices: [String]
    public var serverId: String?
    public var profileName: String?
    public var connectionEpoch: UInt64?

    public init(
        id: String,
        rpcId: AnyCodableValue?,
        promptId: String?,
        executionGeneration: Int?,
        sessionId: String,
        kind: String,
        command: String,
        description: String,
        path: String?,
        host: String?,
        risk: String?,
        choices: [String],
        serverId: String? = nil,
        profileName: String? = nil,
        connectionEpoch: UInt64? = nil
    ) {
        self.id = id
        self.rpcId = rpcId
        self.promptId = promptId
        self.executionGeneration = executionGeneration
        self.sessionId = sessionId
        self.kind = kind
        self.command = command
        self.description = description
        self.path = path
        self.host = host
        self.risk = risk
        self.choices = choices
        self.serverId = serverId
        self.profileName = profileName
        self.connectionEpoch = connectionEpoch
    }
}

public struct ClarifyQuestionItem: Identifiable, Equatable {
    public let qid: String
    public let question: String
    public let choices: [String]
    public let multiSelect: Bool

    public var id: String { qid }

    public init(qid: String, question: String, choices: [String], multiSelect: Bool) {
        self.qid = qid
        self.question = question
        self.choices = choices
        self.multiSelect = multiSelect
    }
}

public struct PendingClarifyRequest: Identifiable, Equatable {
    public let id: String
    public let rpcId: AnyCodableValue?
    public let promptId: String?
    public let executionGeneration: Int?
    public let sessionId: String
    public let questions: [ClarifyQuestionItem]
    public var serverId: String?
    public var connectionEpoch: UInt64?

    public init(
        id: String,
        rpcId: AnyCodableValue?,
        promptId: String?,
        executionGeneration: Int?,
        sessionId: String,
        questions: [ClarifyQuestionItem],
        serverId: String? = nil,
        connectionEpoch: UInt64? = nil
    ) {
        self.id = id
        self.rpcId = rpcId
        self.promptId = promptId
        self.executionGeneration = executionGeneration
        self.sessionId = sessionId
        self.questions = questions
        self.serverId = serverId
        self.connectionEpoch = connectionEpoch
    }
}

// MARK: - Cron Jobs

public struct CronJobItem: Identifiable, Equatable {
    public let id: String
    public var name: String
    public var schedule: String
    public var prompt: String
    public var script: String?
    public var enabled: Bool
    public var paused: Bool
    public var state: String
    public var nextRunText: String?
    public var lastRunText: String?
    public var lastStatus: String?
    public var repeatInfo: String?

    public init(
        id: String,
        name: String,
        schedule: String,
        prompt: String,
        script: String? = nil,
        enabled: Bool,
        paused: Bool,
        state: String,
        nextRunText: String? = nil,
        lastRunText: String? = nil,
        lastStatus: String? = nil,
        repeatInfo: String? = nil
    ) {
        self.id = id
        self.name = name
        self.schedule = schedule
        self.prompt = prompt
        self.script = script
        self.enabled = enabled
        self.paused = paused
        self.state = state
        self.nextRunText = nextRunText
        self.lastRunText = lastRunText
        self.lastStatus = lastStatus
        self.repeatInfo = repeatInfo
    }
}

// MARK: - Flexible JSON Value for JSON-RPC 2.0

public enum AnyCodableValue: Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    public var rawFoundation: Any {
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

    public static func from(_ any: Any?) -> AnyCodableValue {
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

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        if case .int(let i) = self { return String(i) }
        return nil
    }
}

import Foundation

// MARK: - Backend-Agnostic Agent Protocol Boundary (`AgentAppCore`)

public struct BackendCapabilities: Equatable, Sendable {
    public let supportsCron: Bool
    public let supportsWorkspaces: Bool
    public let supportsCursorPagination: Bool
    public let supportsSessionFork: Bool
    public let supportsQueuedPromptControl: Bool

    public init(
        supportsCron: Bool,
        supportsWorkspaces: Bool,
        supportsCursorPagination: Bool,
        supportsSessionFork: Bool,
        supportsQueuedPromptControl: Bool
    ) {
        self.supportsCron = supportsCron
        self.supportsWorkspaces = supportsWorkspaces
        self.supportsCursorPagination = supportsCursorPagination
        self.supportsSessionFork = supportsSessionFork
        self.supportsQueuedPromptControl = supportsQueuedPromptControl
    }

    public static let fullFeatured = BackendCapabilities(
        supportsCron: true,
        supportsWorkspaces: true,
        supportsCursorPagination: true,
        supportsSessionFork: true,
        supportsQueuedPromptControl: true
    )

    public static let minimalChat = BackendCapabilities(
        supportsCron: false,
        supportsWorkspaces: false,
        supportsCursorPagination: false,
        supportsSessionFork: false,
        supportsQueuedPromptControl: false
    )
}

public enum AgentBackendError: LocalizedError, Equatable {
    case invalidURL
    case unauthorized(String)
    case httpStatus(Int, String)
    case decodingError(String)
    case networkError(String)
    case unsupported(String)
    case notConnected

    public var isUnauthorized: Bool {
        if case .unauthorized = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务器地址格式无效"
        case .unauthorized(let msg):
            return msg.isEmpty ? "登录已失效或凭据错误，请重新验证" : msg
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "服务器返回错误 (\(code))" : "服务器错误 (\(code)): \(detail)"
        case .decodingError(let msg):
            return "数据解析失败: \(msg)"
        case .networkError(let msg):
            return "网络连接失败: \(msg)"
        case .unsupported(let msg):
            return msg
        case .notConnected:
            return "当前未连接到服务器"
        }
    }
}

public struct UIPreferencesModelConfig: Equatable {
    public let visibleModelKeys: Set<String>?
    public let knownModelKeys: Set<String>?
    public let modelEffortPresets: [String: String]

    public init(
        visibleModelKeys: Set<String>?,
        knownModelKeys: Set<String>?,
        modelEffortPresets: [String: String]
    ) {
        self.visibleModelKeys = visibleModelKeys
        self.knownModelKeys = knownModelKeys
        self.modelEffortPresets = modelEffortPresets
    }
}

public struct BackendConnectionHandshake {
    public let version: String
    public let commit: String
    public let latencyMs: Int
    public let userDisplay: String?
    public let hasAuthCookie: Bool

    public init(
        version: String,
        commit: String,
        latencyMs: Int,
        userDisplay: String?,
        hasAuthCookie: Bool
    ) {
        self.version = version
        self.commit = commit
        self.latencyMs = latencyMs
        self.userDisplay = userDisplay
        self.hasAuthCookie = hasAuthCookie
    }
}

public struct SessionCreateResult {
    public let runtimeSessionId: String
    public let storedSessionId: String
    public let revision: Int?
    public let executionGeneration: Int?
    public let info: [String: Any]?

    public init(
        runtimeSessionId: String,
        storedSessionId: String,
        revision: Int?,
        executionGeneration: Int?,
        info: [String: Any]?
    ) {
        self.runtimeSessionId = runtimeSessionId
        self.storedSessionId = storedSessionId
        self.revision = revision
        self.executionGeneration = executionGeneration
        self.info = info
    }
}

public struct SessionResumeResult {
    public let runtimeSessionId: String
    public let revision: Int?
    public let executionGeneration: Int?
    public let running: Bool?
    public let info: [String: Any]?
    public let prompts: [[String: Any]]

    public init(
        runtimeSessionId: String,
        revision: Int?,
        executionGeneration: Int?,
        running: Bool?,
        info: [String: Any]?,
        prompts: [[String: Any]]
    ) {
        self.runtimeSessionId = runtimeSessionId
        self.revision = revision
        self.executionGeneration = executionGeneration
        self.running = running
        self.info = info
        self.prompts = prompts
    }
}

public protocol AgentBackend: AnyObject {
    var backendKind: AgentBackendKind { get }
    var capabilities: BackendCapabilities { get }
    var isConnected: Bool { get }
    var connectionEpoch: UInt64 { get }
    var authCookies: [HTTPCookie] { get }
    var authBearerToken: String? { get }
    var sameOriginAuthHeaders: [String: String] { get }

    var onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)? { get set }
    var onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)? { get set }
    var onDisconnect: ((_ error: Error?, _ reason: String) -> Void)? { get set }
    var onLatencyMeasured: ((_ ms: Int) -> Void)? { get set }
    var onPingSample: ((_ ok: Bool, _ rttMs: Int?, _ isAppLayer: Bool) -> Void)? { get set }

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool)
    func connect(
        profile: ServerProfile,
        baseURL: URL,
        secret: String,
        reuseAuthCookie: Bool,
        isInBackground: Bool
    ) async throws -> BackendConnectionHandshake
    func disconnect(notify: Bool, clearCookies: Bool)
    func setPausedForBackground(_ paused: Bool)
    func setRealtimePingPreferred(_ preferred: Bool)
    func sendProtocolPing(timeoutSeconds: Double) async throws -> Int
    func advertiseClientCapabilities(appVersion: String) async
    func measureDiagnostics(baseURL: URL?, channel: NetworkChannelKind, isVPNActive: Bool) async -> LiveDiagnosticResult

    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String)
    func fetchSessions(archived: String, limit: Int, offset: Int) async throws -> [SessionSummary]
    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult
    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]?

    func createSession(
        cwd: String?,
        model: String?,
        provider: String?,
        reasoning: String?,
        profileName: String?
    ) async throws -> SessionCreateResult
    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult
    func renameSession(sessionId: String, title: String) async throws
    func deleteSession(sessionId: String) async throws
    func archiveSession(sessionId: String, archived: Bool) async throws
    func branchSession(
        sessionId: String,
        runtimeSessionId: String?,
        throughMessageId: Int?,
        prefixMessageCount: Int?,
        title: String?,
        cwd: String?,
        expectedRevision: Int,
        expectedGeneration: Int,
        profileName: String?
    ) async throws -> SessionForkResult

    func submitPrompt(
        runtimeSessionId: String,
        submissionId: String,
        text: String,
        attachments: [OutboxAttachmentRef],
        profileName: String?
    ) async throws -> PromptSubmitResult
    func cancelQueuedPrompt(
        runtimeSessionId: String,
        admissionId: String?,
        admissionIdKind: QueuedPromptIdKind?,
        submissionId: String?,
        profileName: String?
    ) async throws
    func replaceQueuedPrompt(
        runtimeSessionId: String,
        admissionId: String?,
        admissionIdKind: QueuedPromptIdKind?,
        replacementSubmissionId: String,
        newText: String,
        profileName: String?
    ) async throws -> QueuedPromptReplaceResult
    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int?
    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String

    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String
    func uploadFile(data: Data, filename: String, mimeType: String) async throws -> FileUploadResult
    func attachFileToSession(
        runtimeSessionId: String,
        serverPath: String?,
        stagedUploadJSON: String?,
        filename: String,
        profileName: String?
    ) async throws -> FileAttachResult
    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data

    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse
    func fetchUIPreferences() async throws -> UIPreferencesModelConfig
    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool) async throws
    func mutateSessionModel(
        runtimeSessionId: String,
        provider: String,
        model: String,
        reasoning: String?,
        expectedRevision: Int,
        expectedGeneration: Int,
        profileName: String?
    ) async throws -> (revision: Int, generation: Int)
    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws
    func setApprovalMode(mode: String, profileName: String?) async throws

    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async throws
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async throws
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async

    func fetchCronJobs() async throws -> [CronJobItem]
    func setCronPaused(jobId: String, paused: Bool) async throws
    func triggerCronJob(jobId: String) async throws
}

public extension AgentBackend {
    var connectionEpoch: UInt64 { 0 }

    var sameOriginAuthHeaders: [String: String] {
        guard let token = authBearerToken, !token.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(token)"]
    }

    func setRealtimePingPreferred(_ preferred: Bool) {}

    func uploadFile(data: Data, filename: String, mimeType: String) async throws -> FileUploadResult {
        throw AgentBackendError.unsupported("当前后端暂不支持上传文件")
    }

    func attachFileToSession(
        runtimeSessionId: String,
        serverPath: String?,
        stagedUploadJSON: String?,
        filename: String,
        profileName: String?
    ) async throws -> FileAttachResult {
        guard let path = serverPath, !path.isEmpty else {
            throw AgentBackendError.unsupported("当前后端暂不支持挂载文件")
        }
        let quoted = path.contains(where: { $0.isWhitespace }) ? "\"\(path)\"" : path
        return FileAttachResult(
            path: path,
            refPath: path,
            refText: "@file:\(quoted)",
            name: filename
        )
    }
}

// MARK: - Multi-Agent Backend Registry

/// Factory registry allowing host apps (`HermesGo`, future `Agent-Hub`) to register concrete
/// `AgentBackend` implementations per `AgentBackendKind` without coupling UI/State to any single protocol.
public final class AgentBackendRegistry {
    public typealias Builder = () -> AgentBackend

    private let lock = NSLock()
    private var builders: [AgentBackendKind: Builder] = [:]
    private var defaultKind: AgentBackendKind? = nil

    public init() {}

    public func register(_ kind: AgentBackendKind, isDefault: Bool = false, builder: @escaping Builder) {
        lock.lock()
        builders[kind] = builder
        if isDefault || defaultKind == nil {
            defaultKind = kind
        }
        lock.unlock()
    }

    public func supportedKinds() -> [AgentBackendKind] {
        lock.lock()
        let keys = Array(builders.keys)
        lock.unlock()
        return AgentBackendKind.allCases.filter { keys.contains($0) }
    }

    public func isRegistered(_ kind: AgentBackendKind) -> Bool {
        lock.lock()
        let exists = builders[kind] != nil
        lock.unlock()
        return exists
    }

    public func makeBackend(for kind: AgentBackendKind) -> AgentBackend? {
        lock.lock()
        let builder = builders[kind]
        lock.unlock()
        return builder?()
    }

    public func makeDefaultBackend() -> AgentBackend? {
        lock.lock()
        let builder = defaultKind.flatMap { builders[$0] }
        lock.unlock()
        return builder?()
    }
}

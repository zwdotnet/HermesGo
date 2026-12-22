import Foundation

// MARK: - Backend-Agnostic Agent Protocol Boundary (Foundation for v0.4.0 AgentAppCore)

struct BackendCapabilities: Equatable {
    let supportsCron: Bool
    let supportsWorkspaces: Bool
    let supportsCursorPagination: Bool
    let supportsSessionFork: Bool
    let supportsQueuedPromptControl: Bool

    static let hermesDefault = BackendCapabilities(
        supportsCron: true,
        supportsWorkspaces: true,
        supportsCursorPagination: true,
        supportsSessionFork: true,
        supportsQueuedPromptControl: true
    )
}

enum AgentBackendError: LocalizedError {
    case unsupported(String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .unsupported(let msg): return msg
        case .notConnected: return "当前未连接到服务器"
        }
    }
}

struct BackendConnectionHandshake {
    let version: String
    let commit: String
    let latencyMs: Int
    let userDisplay: String?
    let hasAuthCookie: Bool
}

struct SessionCreateResult {
    let runtimeSessionId: String
    let storedSessionId: String
    let revision: Int?
    let executionGeneration: Int?
    let info: [String: Any]?
}

struct SessionResumeResult {
    let runtimeSessionId: String
    let revision: Int?
    let executionGeneration: Int?
    let running: Bool?
    let info: [String: Any]?
    let prompts: [[String: Any]]
}

protocol AgentBackend: AnyObject {
    var capabilities: BackendCapabilities { get }
    var isConnected: Bool { get }
    var authCookies: [HTTPCookie] { get }
    var authBearerToken: String? { get }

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
        submissionId: String?,
        profileName: String?
    ) async throws
    func replaceQueuedPrompt(
        runtimeSessionId: String,
        admissionId: String?,
        submissionId: String?,
        newText: String,
        profileName: String?
    ) async throws -> QueuedPromptReplaceResult
    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int?
    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String

    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String
    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data

    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse
    func fetchUIPreferences() async throws -> UIPreferencesModelConfig
    func setDefaultModel(provider: String, model: String) async throws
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

    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async
    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async
    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async

    func fetchCronJobs() async throws -> [CronJobItem]
    func setCronPaused(jobId: String, paused: Bool) async throws
    func triggerCronJob(jobId: String) async throws
}

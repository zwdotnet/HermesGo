import AgentAppCore
import Foundation

/// Official Hermes Gateway adapter implementing `AgentBackend` over HTTP + `/api/ws` JSON-RPC 2.0.
/// Zero server plugins required; preserves 100% of Hermes protocol & auth behavior.
final class HermesBackend: AgentBackend {
    private let stateLock = NSLock()
    private var _http: HermesHTTPClient
    private var _ws: HermesWebSocketClient
    private var activeCredentialScope: String?
    private var connectAttemptId: UInt64 = 0
    private var _connectionEpoch: UInt64 = 0
    private var prefersRealtimePing: Bool = false

    private var _onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)?
    private var _onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)?
    private var _onDisconnect: ((_ error: Error?, _ reason: String) -> Void)?
    private var _onLatencyMeasured: ((_ ms: Int) -> Void)?
    private var _onPingSample: ((_ ok: Bool, _ rttMs: Int?, _ isAppLayer: Bool) -> Void)?

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    var http: HermesHTTPClient {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _http
    }

    var ws: HermesWebSocketClient {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _ws
    }

    let backendKind: AgentBackendKind = .hermes
    let capabilities: BackendCapabilities = .fullFeatured

    /// Rewrites a server filesystem path (`MEDIA:/...` or `@image:/...`) into the Hermes Gateway
    /// download endpoint: `<baseURL>/api/fs/download?path=<encoded>&profile=<profile>&session_id=<sid>`.
    static func buildHermesDownloadURL(fsPath: String, context: LinkContext) -> URL? {
        guard let base = context.baseURL else { return nil }
        let cleanPath = fsPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty else { return nil }

        let baseStr = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let allowed = LinkResolver.queryValueAllowed
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanPath
        let profile = context.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProfile = profile.isEmpty ? "default" : profile
        let encodedProfile = effectiveProfile.addingPercentEncoding(withAllowedCharacters: allowed) ?? effectiveProfile

        var query = "path=\(encodedPath)&profile=\(encodedProfile)"
        if let sid = context.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            let encodedSid = sid.addingPercentEncoding(withAllowedCharacters: allowed) ?? sid
            query += "&session_id=\(encodedSid)"
        }
        return URL(string: "\(baseStr)/api/fs/download?\(query)")
    }

    init(http: HermesHTTPClient = HermesHTTPClient(), ws: HermesWebSocketClient = HermesWebSocketClient()) {
        self._http = http
        self._ws = ws
    }

    deinit {
        _ws.invalidate()
        _http.invalidate()
    }

    var isConnected: Bool { ws.isConnected }

    var connectionEpoch: UInt64 { currentConnectionEpoch }

    var currentConnectionEpoch: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _connectionEpoch
    }

    var authCookies: [HTTPCookie] {
        http.session.configuration.httpCookieStorage?.cookies ?? []
    }

    var authBearerToken: String? {
        let token = http.bearerToken
        return token.isEmpty ? nil : token
    }

    var sameOriginAuthHeaders: [String: String] {
        guard let token = authBearerToken, !token.isEmpty else { return [:] }
        return [
            "Authorization": "Bearer \(token)",
            "X-Hermes-Session-Token": token
        ]
    }

    var onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onEvent }
        set {
            stateLock.lock()
            _onEvent = newValue
            let currentWS = _ws
            stateLock.unlock()
            currentWS.onEvent = newValue
        }
    }

    var onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onServerRequest }
        set {
            stateLock.lock()
            _onServerRequest = newValue
            let currentWS = _ws
            stateLock.unlock()
            currentWS.onServerRequest = newValue
        }
    }

    var onDisconnect: ((_ error: Error?, _ reason: String) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onDisconnect }
        set {
            stateLock.lock()
            _onDisconnect = newValue
            let currentWS = _ws
            stateLock.unlock()
            currentWS.onDisconnect = newValue
        }
    }

    var onLatencyMeasured: ((_ ms: Int) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLatencyMeasured }
        set {
            stateLock.lock()
            _onLatencyMeasured = newValue
            let currentWS = _ws
            stateLock.unlock()
            currentWS.onLatencyMeasured = newValue
        }
    }

    var onPingSample: ((_ ok: Bool, _ rttMs: Int?, _ isAppLayer: Bool) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onPingSample }
        set {
            stateLock.lock()
            _onPingSample = newValue
            let currentWS = _ws
            stateLock.unlock()
            currentWS.onPingSample = newValue
        }
    }

    private func claimConnectAttempt() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        connectAttemptId &+= 1
        return connectAttemptId
    }

    private func isCurrentAttempt(_ id: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectAttemptId == id && !Task.isCancelled
    }

    // MARK: - Connection & Diagnostics

    func testConnection(profile: ServerProfile, secret: String) async throws -> (version: String, latencyMs: Int, authRequired: Bool) {
        guard let url = profile.normalizedBaseURL else {
            throw AgentBackendError.invalidURL
        }
        let cfg = HermesHTTPClient.ClientConfig(
            baseURL: url,
            authMode: profile.authMode,
            bearerToken: (profile.authMode == .bearerToken) ? secret : "",
            profileName: profile.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let tempClient = HermesHTTPClient(config: cfg)
        let tempWS = HermesWebSocketClient()
        defer {
            tempWS.invalidate()
            tempClient.invalidate()
        }
        do {
            let (health, ms) = try await tempClient.checkHealth(overrideBaseURL: url)
            let authRequired = health.authRequired ?? false
            var wsTicket: String? = nil
            if authRequired {
                switch profile.authMode {
                case .password:
                    if secret.isEmpty {
                        throw AgentBackendError.unauthorized("请输入登录密码")
                    }
                    let providers = (try? await tempClient.fetchAuthProviders()) ?? []
                    let pwProvider = providers.first(where: { $0.supportsPassword == true })?.name ?? "basic"
                    try await tempClient.loginWithPassword(provider: pwProvider, username: profile.username, password: secret)
                    _ = try await tempClient.checkMe()
                    wsTicket = try await tempClient.mintWSTicket()
                case .bearerToken:
                    if secret.isEmpty {
                        throw AgentBackendError.unauthorized("请输入 Session Token")
                    }
                    _ = try await tempClient.checkMe()
                    wsTicket = try await tempClient.mintWSTicket()
                case .none:
                    throw AgentBackendError.unauthorized("服务器已启用登录验证，请选择账号密码或 Token 认证")
                }
            }
            try await tempWS.connect(
                baseURL: url,
                ticket: wsTicket,
                bearerToken: (profile.authMode == .bearerToken) ? secret : nil,
                handshakeTimeout: 6
            )
            return (health.displayVersion ?? health.version ?? "ok", ms, authRequired)
        } catch let httpErr as HermesHTTPError {
            throw httpErr.asBackendError
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError("HTTP 正常，但 WebSocket 握手失败: \(wsErr.localizedDescription)")
        }
    }

    func connect(
        profile: ServerProfile,
        baseURL: URL,
        secret: String,
        reuseAuthCookie: Bool,
        isInBackground: Bool
    ) async throws -> BackendConnectionHandshake {
        let attemptId = claimConnectAttempt()
        let targetScope = profile.credentialScopeIdentity

        let reusableCookies: [HTTPCookie] = {
            stateLock.lock()
            let sameScope = (targetScope != nil && targetScope == activeCredentialScope)
            let prevHTTP = _http
            stateLock.unlock()
            guard reuseAuthCookie && sameScope else { return [] }
            return prevHTTP.session.configuration.httpCookieStorage?.cookies ?? []
        }()

        let candidateConfig = HermesHTTPClient.ClientConfig(
            baseURL: baseURL,
            authMode: profile.authMode,
            bearerToken: (profile.authMode == .bearerToken) ? secret : "",
            profileName: profile.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let candidateHTTP = HermesHTTPClient(config: candidateConfig, initialCookies: reusableCookies)
        let candidateWS = HermesWebSocketClient()

        var promoted = false
        defer {
            if !promoted {
                candidateWS.invalidate()
                candidateHTTP.invalidate()
            }
        }

        do {
            let (health, ms) = try await candidateHTTP.checkHealth(timeout: 6)
            guard isCurrentAttempt(attemptId) else { throw CancellationError() }

            let version = health.displayVersion ?? health.version ?? ""
            let commit = String((health.commit ?? "").prefix(7))
            let authRequired = health.authRequired ?? false
            var wsTicket: String? = nil
            var userDisplay: String? = nil
            var hasCookie = !reusableCookies.isEmpty

            if authRequired {
                if profile.authMode == .password {
                    if !reusableCookies.isEmpty {
                        if let reused = try? await candidateHTTP.mintWSTicket() {
                            wsTicket = reused
                            AppLogger.shared.net("Conn", "reused existing session cookie for ws-ticket")
                        }
                        guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                    }
                    if wsTicket == nil {
                        if secret.isEmpty {
                            throw HermesHTTPError.unauthorized
                        }
                        let providers = (try? await candidateHTTP.fetchAuthProviders()) ?? []
                        guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                        let pwProvider = providers.first(where: { $0.supportsPassword == true })?.name ?? "basic"
                        try await candidateHTTP.loginWithPassword(provider: pwProvider, username: profile.username, password: secret)
                        guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                        hasCookie = true
                        if let me = try? await candidateHTTP.checkMe() {
                            userDisplay = me.displayName ?? me.userId ?? profile.username
                        }
                        guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                        wsTicket = try await candidateHTTP.mintWSTicket()
                        guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                    }
                } else if profile.authMode == .bearerToken {
                    if secret.isEmpty {
                        throw HermesHTTPError.unauthorized
                    }
                    if let me = try? await candidateHTTP.checkMe() {
                        userDisplay = me.displayName ?? me.userId ?? "Token"
                    }
                    guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                    wsTicket = try await candidateHTTP.mintWSTicket()
                    guard isCurrentAttempt(attemptId) else { throw CancellationError() }
                } else {
                    throw HermesHTTPError.unauthorized
                }
            }

            // Bind non-disconnect callbacks before opening so early `gateway.ready` frames are never missed,
            // gated on this candidate having been promoted or still being the active attempt.
            let (evCB, reqCB, latCB, pingCB, rtPref) = withStateLock {
                (_onEvent, _onServerRequest, _onLatencyMeasured, _onPingSample, prefersRealtimePing)
            }

            candidateWS.onEvent = { [weak self, weak candidateWS] type, sid, gen, payload in
                guard let self = self, let candidateWS = candidateWS else { return }
                let (active, cb) = self.withStateLock {
                    ((self._ws === candidateWS) || (self.connectAttemptId == attemptId), self._onEvent)
                }
                if active { cb?(type, sid, gen, payload) }
            }
            candidateWS.onServerRequest = reqCB
            candidateWS.onLatencyMeasured = latCB
            candidateWS.onPingSample = pingCB
            candidateWS.setRealtimePingPreferred(rtPref)
            candidateWS.setPausedForBackground(isInBackground)

            try await candidateWS.connect(
                baseURL: baseURL,
                ticket: wsTicket,
                bearerToken: (profile.authMode == .bearerToken) ? secret : nil
            )

            let (oldHTTP, oldWS, discCB) = try withStateLock { () -> (HermesHTTPClient, HermesWebSocketClient, ((Error?, String) -> Void)?) in
                guard connectAttemptId == attemptId && !Task.isCancelled else {
                    throw CancellationError()
                }
                let prevHTTP = _http
                let prevWS = _ws
                _http = candidateHTTP
                _ws = candidateWS
                _connectionEpoch &+= 1
                activeCredentialScope = targetScope
                promoted = true
                return (prevHTTP, prevWS, _onDisconnect)
            }

            candidateWS.onEvent = evCB
            candidateWS.onDisconnect = discCB

            oldWS.onDisconnect = nil
            oldWS.invalidate()
            oldHTTP.invalidate()

            return BackendConnectionHandshake(
                version: version,
                commit: commit,
                latencyMs: ms,
                userDisplay: userDisplay,
                hasAuthCookie: hasCookie
            )
        } catch let httpErr as HermesHTTPError {
            throw httpErr.asBackendError
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError(wsErr.localizedDescription)
        }
    }

    func disconnect(notify: Bool, clearCookies: Bool) {
        stateLock.lock()
        connectAttemptId &+= 1
        if clearCookies {
            activeCredentialScope = nil
        }
        let currentHTTP = _http
        let currentWS = _ws
        stateLock.unlock()

        if clearCookies {
            currentHTTP.clearCookies()
        }
        currentWS.disconnect(notify: notify)
    }

    func setPausedForBackground(_ paused: Bool) {
        ws.setPausedForBackground(paused)
    }

    func setRealtimePingPreferred(_ preferred: Bool) {
        stateLock.lock()
        prefersRealtimePing = preferred
        let currentWS = _ws
        stateLock.unlock()
        currentWS.setRealtimePingPreferred(preferred)
    }

    func sendProtocolPing(timeoutSeconds: Double) async throws -> Int {
        try await ws.sendProtocolPing(timeoutSeconds: timeoutSeconds)
    }

    func advertiseClientCapabilities(appVersion: String) async {
        _ = try? await ws.request(method: "client.capabilities", params: [
            "server_requests": true,
            "client": [
                "name": "hermesgo",
                "version": appVersion,
                "kind": "mobile"
            ]
        ], timeoutSeconds: 8)
        _ = try? await ws.request(method: "runtime.describe", params: [:], timeoutSeconds: 8)
    }

    func measureDiagnostics(baseURL: URL?, channel: NetworkChannelKind, isVPNActive: Bool) async -> LiveDiagnosticResult {
        AppLogger.shared.net("Diag", "starting 4-way live network probe (channel=\(channel.rawValue) vpn=\(isVPNActive))")

        var wsSpaced: [Int] = []
        var wsSpacedErr: String? = nil
        var wsBurst: [Int] = []
        var wsBurstErr: String? = nil
        var rpcSpaced: [Int] = []
        var rpcSpacedErr: String? = nil

        if ws.isConnected {
            do {
                wsSpaced = try await ws.measureWSPing(samples: 5, spacingMs: 120, timeoutSeconds: 3.0)
            } catch {
                wsSpacedErr = error.localizedDescription
            }

            do {
                wsBurst = try await ws.measureWSPing(samples: 5, spacingMs: 0, timeoutSeconds: 3.0)
            } catch {
                wsBurstErr = error.localizedDescription
            }

            do {
                rpcSpaced = try await ws.measureRPCPing(samples: 5, spacingMs: 120, timeoutSeconds: 4.0)
            } catch {
                rpcSpacedErr = error.localizedDescription
            }
        } else {
            wsSpacedErr = "未连接"
            wsBurstErr = "未连接"
            rpcSpacedErr = "未连接"
        }

        var tcpDirect: [Int] = []
        var tcpDirectErr: String? = nil
        if let url = baseURL, let host = url.host, !host.isEmpty {
            let port = UInt16(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
            do {
                tcpDirect = try await HermesWebSocketClient.measureDirectTCP(host: host, port: port, samples: 5, spacingMs: 120, timeoutSeconds: 3.0)
            } catch {
                tcpDirectErr = error.localizedDescription
            }
        } else {
            tcpDirectErr = "地址无效"
        }

        let res = LiveDiagnosticResult(
            measuredAt: Date(),
            wsSpacedSamples: wsSpaced,
            wsSpacedError: wsSpacedErr,
            wsBurstSamples: wsBurst,
            wsBurstError: wsBurstErr,
            rpcSpacedSamples: rpcSpaced,
            rpcSpacedError: rpcSpacedErr,
            tcpDirectSamples: tcpDirect,
            tcpDirectError: tcpDirectErr
        )
        AppLogger.shared.net("Diag", "done ws120=\(wsSpaced) ws0=\(wsBurst) rpc120=\(rpcSpaced) tcp120=\(tcpDirect)")
        if let e = wsSpacedErr ?? wsBurstErr ?? rpcSpacedErr ?? tcpDirectErr {
            AppLogger.shared.warn("Diag", "probe error: \(e)")
        }
        return res
    }

    // MARK: - Sessions & Workspaces

    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String) {
        try await http.fetchWorkspaces()
    }

    func fetchSessions(archived: String, limit: Int, offset: Int) async throws -> [SessionSummary] {
        try await http.fetchSessions(archived: archived, limit: limit, offset: offset)
    }

    func fetchMessagesPage(sessionId: String, limit: Int, beforeCursor: String?, offset: Int) async throws -> MessagePageResult {
        try await http.fetchSessionMessagesPage(sessionId: sessionId, limit: limit, beforeCursor: beforeCursor, offset: offset)
    }

    func fetchActiveSessionStatuses(profileName: String?, currentSessionId: String?) async -> [[String: Any]]? {
        guard ws.isConnected else { return nil }
        var params: [String: Any] = [:]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        if let sel = currentSessionId { params["current_session_id"] = sel }
        guard let res = try? await ws.request(method: "session.active_list", params: params, timeoutSeconds: 8, quietLog: true) else {
            return nil
        }
        return res["sessions"] as? [[String: Any]]
    }

    func createSession(
        cwd: String?,
        model: String?,
        provider: String?,
        reasoning: String?,
        profileName: String?
    ) async throws -> SessionCreateResult {
        var params: [String: Any] = [
            "request_id": UUID().uuidString.lowercased(),
            "source": "gui"
        ]
        if let cwd = cwd, !cwd.isEmpty {
            params["cwd"] = cwd
            params["cwd_explicit"] = true
        }
        if let model = model, !model.isEmpty { params["model"] = model }
        if let provider = provider, !provider.isEmpty { params["provider"] = provider }
        if let reasoning = reasoning, !reasoning.isEmpty { params["reasoning"] = reasoning }
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }

        let res = try await ws.request(method: "session.create", params: params, timeoutSeconds: 30)
        guard let runtimeId = res["session_id"] as? String else {
            throw HermesHTTPError.decodingError("创建会话未返回 session_id")
        }
        let storedId = (res["stored_session_id"] as? String) ?? runtimeId
        return SessionCreateResult(
            runtimeSessionId: runtimeId,
            storedSessionId: storedId,
            revision: res["revision"] as? Int,
            executionGeneration: res["execution_generation"] as? Int,
            info: res["info"] as? [String: Any]
        )
    }

    func resumeSession(sessionId: String, profileName: String?, timeoutSeconds: Double) async throws -> SessionResumeResult {
        var params: [String: Any] = [
            "session_id": sessionId,
            "omit_messages": true
        ]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        let res = try await ws.request(method: "session.resume", params: params, timeoutSeconds: timeoutSeconds, quietLog: timeoutSeconds <= 12)
        let runtimeId = (res["session_id"] as? String) ?? sessionId
        var mergedInfo = (res["info"] as? [String: Any]) ?? [:]
        if mergedInfo["pending"] == nil, let pending = res["pending"] {
            mergedInfo["pending"] = pending
        }
        if mergedInfo["queue_held"] == nil, let held = res["queue_held"] {
            mergedInfo["queue_held"] = held
        }
        if mergedInfo["running"] == nil, let running = res["running"] {
            mergedInfo["running"] = running
        }
        return SessionResumeResult(
            runtimeSessionId: runtimeId,
            revision: res["revision"] as? Int,
            executionGeneration: res["execution_generation"] as? Int,
            running: res["running"] as? Bool,
            info: mergedInfo.isEmpty ? nil : mergedInfo,
            prompts: (res["prompts"] as? [[String: Any]]) ?? []
        )
    }

    func renameSession(sessionId: String, title: String) async throws {
        try await http.renameSession(sessionId: sessionId, title: title)
    }

    func deleteSession(sessionId: String) async throws {
        try await http.deleteSession(sessionId: sessionId)
    }

    func archiveSession(sessionId: String, archived: Bool) async throws {
        guard ws.isConnected else { throw AgentBackendError.notConnected }
        _ = try await ws.request(method: "session.archive", params: [
            "session_id": sessionId,
            "archived": archived
        ])
    }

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
    ) async throws -> SessionForkResult {
        guard ws.isConnected else { throw AgentBackendError.notConnected }

        var targetSid = runtimeSessionId ?? ""
        var rev = expectedRevision
        var gen = expectedGeneration

        // Canonical `session.mutate(branch)` requires an attached parent session with a valid revision.
        if targetSid.isEmpty || rev <= 0 {
            if let resumed = try? await resumeSession(sessionId: sessionId, profileName: profileName, timeoutSeconds: 15) {
                targetSid = resumed.runtimeSessionId
                if let r = resumed.revision { rev = r }
                if let g = resumed.executionGeneration { gen = g }
            } else if targetSid.isEmpty {
                targetSid = sessionId
            }
        }

        let requestId = UUID().uuidString.lowercased()
        var payload: [String: Any] = [:]
        if let title = title, !title.isEmpty {
            payload["title"] = title
        }
        if let through = throughMessageId, through > 0 {
            payload["through_message_id"] = through
        }

        var attempt = 0
        while true {
            var params: [String: Any] = [
                "session_id": targetSid,
                "request_id": requestId,
                "expected_revision": rev,
                "expected_generation": gen,
                "operation": "branch",
                "payload": payload
            ]
            if let profile = profileName, !profile.isEmpty { params["profile"] = profile }

            do {
                let res = try await ws.request(method: "session.mutate", params: params, timeoutSeconds: 25)
                let info = res["info"] as? [String: Any]
                let newId = (res["branched_session_id"] as? String)
                    ?? (res["stored_session_id"] as? String)
                    ?? (res["session_id"] as? String)
                    ?? (res["id"] as? String)
                guard let newId = newId, !newId.isEmpty else {
                    throw HermesHTTPError.decodingError("创建分支未返回新会话 ID")
                }
                let newTitle = (res["title"] as? String) ?? (info?["title"] as? String)
                let newCwd = (res["cwd"] as? String) ?? (info?["cwd"] as? String)
                let parentRev = res["revision"] as? Int
                return SessionForkResult(sessionId: newId, title: newTitle, cwd: newCwd, parentRevision: parentRev)
            } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
                // Fallback for legacy standalone `hermes serve` gateway (`session.branch` / `session.branch_whole` / `session.branch_stored`)
                return try await branchSessionLegacy(
                    storedSessionId: sessionId,
                    runtimeSessionId: runtimeSessionId ?? (targetSid.isEmpty ? nil : targetSid),
                    isPartialNode: throughMessageId != nil,
                    prefixMessageCount: prefixMessageCount,
                    title: title,
                    cwd: cwd,
                    idempotencyKey: requestId,
                    profileName: profileName
                )
            } catch let wsErr as HermesWSError where attempt == 0 {
                let reason = wsErr.rpcMeta?.reason ?? ""
                if reason == "revision_conflict" || reason == "stale_generation" {
                    attempt += 1
                    if let freshRev = wsErr.rpcMeta?.revision {
                        rev = freshRev
                        if let freshGen = wsErr.rpcMeta?.executionGeneration { gen = freshGen }
                        continue
                    }
                    if let resumed = try? await resumeSession(sessionId: sessionId, profileName: profileName, timeoutSeconds: 15) {
                        targetSid = resumed.runtimeSessionId
                        if let r = resumed.revision { rev = r }
                        if let g = resumed.executionGeneration { gen = g }
                        continue
                    }
                }
                throw wsErr
            }
        }
    }

    private func branchSessionLegacy(
        storedSessionId: String,
        runtimeSessionId: String?,
        isPartialNode: Bool,
        prefixMessageCount: Int?,
        title: String?,
        cwd: String?,
        idempotencyKey: String,
        profileName: String?
    ) async throws -> SessionForkResult {
        if isPartialNode && (prefixMessageCount == nil || (prefixMessageCount ?? 0) <= 0) {
            throw AgentBackendError.unsupported("当前旧版服务端需先向上加载完整历史消息后，才能从中间节点创建分支")
        }
        func parseLegacyResult(_ res: [String: Any]) throws -> SessionForkResult {
            let info = res["info"] as? [String: Any]
            let newId = (res["stored_session_id"] as? String)
                ?? (res["branched_session_id"] as? String)
                ?? (res["session_id"] as? String)
                ?? (res["id"] as? String)
            guard let newId = newId, !newId.isEmpty else {
                throw HermesHTTPError.decodingError("创建分支未返回新会话 ID")
            }
            let newTitle = (res["title"] as? String) ?? (info?["title"] as? String)
            let newCwd = (res["cwd"] as? String) ?? (info?["cwd"] as? String)
            return SessionForkResult(sessionId: newId, title: newTitle, cwd: newCwd, parentRevision: nil)
        }

        if let liveSid = runtimeSessionId, !liveSid.isEmpty {
            var branchParams: [String: Any] = [
                "session_id": liveSid,
                "idempotency_key": idempotencyKey
            ]
            if let title = title, !title.isEmpty { branchParams["name"] = title }
            if let profile = profileName, !profile.isEmpty { branchParams["profile"] = profile }
            if let count = prefixMessageCount, count > 0 {
                branchParams["count"] = count
                do {
                    let res = try await ws.request(method: "session.branch", params: branchParams, timeoutSeconds: 25)
                    return try parseLegacyResult(res)
                } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
                    throw AgentBackendError.unsupported("当前 Hermes 服务端版本暂不支持分支会话")
                }
            } else {
                do {
                    let res = try await ws.request(method: "session.branch_whole", params: branchParams, timeoutSeconds: 25)
                    return try parseLegacyResult(res)
                } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
                    do {
                        let res = try await ws.request(method: "session.branch", params: branchParams, timeoutSeconds: 25)
                        return try parseLegacyResult(res)
                    } catch let wsErr2 as HermesWSError where wsErr2.rpcCode == -32601 {
                        throw AgentBackendError.unsupported("当前 Hermes 服务端版本暂不支持分支会话")
                    }
                }
            }
        }

        var storedParams: [String: Any] = [
            "parent_session_id": storedSessionId,
            "source": "gui",
            "idempotency_key": idempotencyKey
        ]
        if let cwd = cwd, !cwd.isEmpty { storedParams["cwd"] = cwd }
        if let profile = profileName, !profile.isEmpty { storedParams["profile"] = profile }
        do {
            let res = try await ws.request(method: "session.branch_stored", params: storedParams, timeoutSeconds: 25)
            return try parseLegacyResult(res)
        } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
            throw AgentBackendError.unsupported("当前 Hermes 服务端版本暂不支持分支会话")
        }
    }

    // MARK: - Messaging & Queue Control

    static func parsePromptSubmitResult(_ res: [String: Any]) -> PromptSubmitResult {
        let receipt = res["receipt"] as? [String: Any]

        let admissionId: String?
        let admissionKind: QueuedPromptIdKind?
        if let aid = (res["admission_id"] as? String) ?? (receipt?["admission_id"] as? String), !aid.isEmpty {
            admissionId = aid
            admissionKind = .admission
        } else if let iid = (res["input_id"] as? String) ?? (receipt?["input_id"] as? String), !iid.isEmpty {
            admissionId = iid
            admissionKind = .input
        } else if let qid = (res["queue_id"] as? String) ?? (receipt?["queue_id"] as? String), !qid.isEmpty {
            admissionId = qid
            admissionKind = .queue
        } else {
            admissionId = nil
            admissionKind = nil
        }

        let outcome = (res["outcome"] as? String) ?? (receipt?["outcome"] as? String)
        let status: String
        if let explicit = ((res["status"] as? String) ?? (receipt?["status"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            status = explicit
        } else if (res["queued"] as? Bool) == true || (receipt?["queued"] as? Bool) == true {
            status = "queued"
        } else if (res["ok"] as? Bool) == true || (res["accepted"] as? Bool) == true || admissionId != nil {
            status = "accepted"
        } else {
            status = "unknown"
        }

        return PromptSubmitResult(
            status: status,
            admissionId: admissionId,
            admissionIdKind: admissionKind,
            outcome: outcome,
            revision: res["revision"] as? Int,
            executionGeneration: res["execution_generation"] as? Int
        )
    }

    func submitPrompt(
        runtimeSessionId: String,
        submissionId: String,
        text: String,
        attachments: [OutboxAttachmentRef],
        profileName: String?
    ) async throws -> PromptSubmitResult {
        var params: [String: Any] = [
            "session_id": runtimeSessionId,
            "submission_id": submissionId,
            "text": text
        ]
        if !attachments.isEmpty {
            params["attachments"] = attachments.map { ["path": $0.path, "mime": $0.mime] }
        }
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }

        do {
            let res = try await ws.request(method: "prompt.submit", params: params, timeoutSeconds: 30)
            return Self.parsePromptSubmitResult(res)
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError(wsErr.localizedDescription)
        }
    }

    func cancelQueuedPrompt(
        runtimeSessionId: String,
        admissionId: String?,
        admissionIdKind: QueuedPromptIdKind?,
        submissionId: String?,
        profileName: String?
    ) async throws {
        guard ws.isConnected else { throw AgentBackendError.notConnected }
        var params: [String: Any] = ["session_id": runtimeSessionId]
        // Pass ONLY the authoritative queue locator field accepted by canonical `prompt.cancel`
        if let aid = admissionId, !aid.isEmpty {
            let key = (admissionIdKind == .input) ? "input_id" : "admission_id"
            params[key] = aid
        } else if let sid = submissionId, !sid.isEmpty {
            params["submission_id"] = sid
        } else {
            throw AgentBackendError.decodingError("缺少排队消息标识，请刷新会话后重试")
        }
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        do {
            _ = try await ws.request(method: "prompt.cancel", params: params, timeoutSeconds: 15)
        } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
            throw AgentBackendError.unsupported("当前 Hermes 服务端版本不支持撤回排队消息")
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError(wsErr.localizedDescription)
        }
    }

    func replaceQueuedPrompt(
        runtimeSessionId: String,
        admissionId: String?,
        admissionIdKind: QueuedPromptIdKind?,
        replacementSubmissionId: String,
        newText: String,
        profileName: String?
    ) async throws -> QueuedPromptReplaceResult {
        guard ws.isConnected else { throw AgentBackendError.notConnected }
        var params: [String: Any] = [
            "session_id": runtimeSessionId,
            "submission_id": replacementSubmissionId,
            "text": newText
        ]
        if let aid = admissionId, !aid.isEmpty {
            let key = (admissionIdKind == .input) ? "input_id" : "admission_id"
            params[key] = aid
        } else {
            throw AgentBackendError.decodingError("缺少原排队入队标识，请刷新会话后重试")
        }
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        do {
            let res = try await ws.request(method: "prompt.replace_queued", params: params, timeoutSeconds: 15)
            let nextAid: String?
            let nextKind: QueuedPromptIdKind?
            if let aid = (res["new_admission_id"] as? String) ?? (res["admission_id"] as? String), !aid.isEmpty {
                nextAid = aid
                nextKind = .admission
            } else if let iid = (res["new_input_id"] as? String) ?? (res["input_id"] as? String), !iid.isEmpty {
                nextAid = iid
                nextKind = .input
            } else {
                nextAid = admissionId
                nextKind = admissionIdKind
            }
            return QueuedPromptReplaceResult(
                newAdmissionId: nextAid,
                newAdmissionIdKind: nextKind,
                submissionId: replacementSubmissionId,
                text: newText
            )
        } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
            throw AgentBackendError.unsupported("当前 Hermes 服务端版本不支持编辑排队消息")
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError(wsErr.localizedDescription)
        }
    }

    func interruptSession(runtimeSessionId: String, executionGeneration: Int, profileName: String?) async throws -> Int? {
        var params: [String: Any] = [
            "session_id": runtimeSessionId,
            "execution_generation": executionGeneration
        ]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        let res = try await ws.request(method: "session.interrupt", params: params, timeoutSeconds: 10)
        return res["execution_generation"] as? Int
    }

    func executeSlashCommand(runtimeSessionId: String, command: String, profileName: String?) async throws -> String {
        var params: [String: Any] = [
            "session_id": runtimeSessionId,
            "command": command
        ]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        let res = try await ws.request(method: "slash.exec", params: params, timeoutSeconds: 30)
        return (res["output"] as? String)
            ?? (res["message"] as? String)
            ?? (res["notice"] as? String)
            ?? "指令已执行"
    }

    // MARK: - Media & Files

    func uploadImage(data: Data, filename: String, mimeType: String) async throws -> String {
        do {
            return try await http.uploadChatImage(data: data, filename: filename, mimeType: mimeType)
        } catch let httpErr as HermesHTTPError {
            throw httpErr.asBackendError
        }
    }

    func uploadFile(data: Data, filename: String, mimeType: String) async throws -> FileUploadResult {
        do {
            return try await http.uploadChatFile(data: data, filename: filename, mimeType: mimeType)
        } catch let httpErr as HermesHTTPError {
            throw httpErr.asBackendError
        }
    }

    func attachFileToSession(
        runtimeSessionId: String,
        serverPath: String?,
        stagedUploadJSON: String?,
        filename: String,
        profileName: String?
    ) async throws -> FileAttachResult {
        var params: [String: Any] = [
            "session_id": runtimeSessionId,
            "name": filename
        ]
        if let profile = profileName, !profile.isEmpty {
            params["profile"] = profile
        }
        if let jsonStr = stagedUploadJSON,
           let jsonData = jsonStr.data(using: .utf8),
           let descriptor = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            params["staged_upload"] = descriptor
        } else if let path = serverPath, !path.isEmpty {
            params["path"] = path
        } else {
            throw AgentBackendError.decodingError("缺少已上传文件路径")
        }

        do {
            let res = try await ws.request(method: "file.attach", params: params, timeoutSeconds: 20)
            let path = (res["path"] as? String) ?? serverPath ?? ""
            let refPath = (res["ref_path"] as? String) ?? path
            let name = (res["name"] as? String) ?? filename
            let refText: String
            if let explicit = res["ref_text"] as? String, !explicit.isEmpty {
                refText = explicit
            } else {
                let quoted = refPath.contains(where: { $0.isWhitespace }) ? "\"\(refPath)\"" : refPath
                refText = "@file:\(quoted)"
            }
            return FileAttachResult(path: path, refPath: refPath, refText: refText, name: name)
        } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
            // Fallback for older gateways without `file.attach` WS RPC: emit `@file:<path>` directly
            guard let path = serverPath, !path.isEmpty else {
                throw AgentBackendError.unsupported("当前服务端版本暂不支持 file.attach")
            }
            let quoted = path.contains(where: { $0.isWhitespace }) ? "\"\(path)\"" : path
            return FileAttachResult(path: path, refPath: path, refText: "@file:\(quoted)", name: filename)
        } catch let wsErr as HermesWSError {
            throw AgentBackendError.networkError(wsErr.localizedDescription)
        }
    }

    func fetchImageData(from urlString: String, sessionId: String?) async throws -> Data {
        try await http.fetchImageData(from: urlString, sessionId: sessionId)
    }

    // MARK: - Models & Config

    func fetchModelOptions(refresh: Bool) async throws -> ModelOptionsResponse {
        try await http.fetchModelOptions(refresh: refresh)
    }

    func fetchUIPreferences() async throws -> UIPreferencesModelConfig {
        try await http.fetchUIPreferences()
    }

    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool) async throws {
        do {
            try await http.setDefaultModel(provider: provider, model: model, confirmExpensive: confirmExpensive)
        } catch let httpErr as HermesHTTPError {
            throw httpErr.asBackendError
        }
    }

    func mutateSessionModel(
        runtimeSessionId: String,
        provider: String,
        model: String,
        reasoning: String?,
        expectedRevision: Int,
        expectedGeneration: Int,
        profileName: String?
    ) async throws -> (revision: Int, generation: Int) {
        var payload: [String: Any] = ["model": model]
        if !provider.isEmpty { payload["provider"] = provider }
        if let reasoning = reasoning, !reasoning.isEmpty { payload["reasoning"] = reasoning }

        var attempt = 0
        var rev = expectedRevision
        var gen = expectedGeneration
        while true {
            var params: [String: Any] = [
                "session_id": runtimeSessionId,
                "request_id": UUID().uuidString.lowercased(),
                "expected_revision": rev,
                "expected_generation": gen,
                "operation": "model",
                "payload": payload
            ]
            if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
            do {
                let res = try await ws.request(method: "session.mutate", params: params, timeoutSeconds: 20)
                let newRev = (res["revision"] as? Int) ?? (rev + 1)
                let newGen = (res["execution_generation"] as? Int) ?? gen
                return (newRev, newGen)
            } catch let wsErr as HermesWSError where wsErr.rpcCode == -32601 {
                // Fallback for older standalone serve backends
                var value = model
                if !provider.isEmpty { value += " --provider \(provider)" }
                if let reasoning = reasoning, !reasoning.isEmpty { value += " --reasoning \(reasoning)" }
                var legacyParams: [String: Any] = [
                    "key": "model",
                    "value": value,
                    "session_id": runtimeSessionId,
                    "confirm_expensive_model": true
                ]
                if let profile = profileName, !profile.isEmpty { legacyParams["profile"] = profile }
                _ = try await ws.request(method: "config.set", params: legacyParams, timeoutSeconds: 20)
                return (rev, gen)
            } catch let wsErr as HermesWSError where attempt == 0 {
                let reason = wsErr.rpcMeta?.reason ?? ""
                if (reason == "revision_conflict" || reason == "stale_generation"),
                   let freshRev = wsErr.rpcMeta?.revision {
                    attempt += 1
                    rev = freshRev
                    if let freshGen = wsErr.rpcMeta?.executionGeneration { gen = freshGen }
                    continue
                }
                throw wsErr
            }
        }
    }

    func setReasoningEffort(runtimeSessionId: String, effort: String, profileName: String?) async throws {
        var params: [String: Any] = [
            "key": "reasoning",
            "value": effort,
            "session_id": runtimeSessionId
        ]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        _ = try await ws.request(method: "config.set", params: params, timeoutSeconds: 10)
    }

    func setApprovalMode(mode: String, profileName: String?) async throws {
        var params: [String: Any] = [
            "key": "approvals.mode",
            "value": mode
        ]
        if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
        _ = try await ws.request(method: "config.set", params: params, timeoutSeconds: 10)
    }

    // MARK: - Approvals & Clarify

    func respondApproval(request: PendingApprovalRequest, choice: String, fallbackGeneration: Int, profileName: String?) async throws {
        if let promptId = request.promptId {
            var params: [String: Any] = [
                "session_id": request.sessionId,
                "execution_generation": request.executionGeneration ?? fallbackGeneration,
                "prompt_id": promptId,
                "choice": choice
            ]
            if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
            do {
                _ = try await ws.request(method: "approval.respond", params: params, timeoutSeconds: 15)
            } catch let wsErr as HermesWSError {
                throw AgentBackendError.networkError(wsErr.localizedDescription)
            }
        } else if let rpcId = request.rpcId {
            if let epoch = request.connectionEpoch, epoch != currentConnectionEpoch {
                throw AgentBackendError.notConnected
            }
            do {
                try await ws.respondToServerRequest(rpcId: rpcId, result: ["choice": choice])
            } catch let wsErr as HermesWSError {
                throw AgentBackendError.networkError(wsErr.localizedDescription)
            } catch {
                throw AgentBackendError.networkError(error.localizedDescription)
            }
        } else {
            throw AgentBackendError.decodingError("无效的审批请求标识")
        }
    }

    func respondClarify(request: PendingClarifyRequest, answers: [String: String], fallbackGeneration: Int, profileName: String?) async throws {
        if let promptId = request.promptId {
            let combinedAnswer: String
            if request.questions.count <= 1 {
                let firstQid = request.questions.first?.qid ?? ""
                combinedAnswer = answers[firstQid] ?? answers.values.first ?? ""
            } else {
                combinedAnswer = request.questions.compactMap { q -> String? in
                    guard let val = answers[q.qid]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { return nil }
                    return "\(q.question): \(val)"
                }.joined(separator: "\n")
            }
            // Canonical `clarify.respond` accepts `answer` string only; omit extraneous `answers` dict
            var params: [String: Any] = [
                "session_id": request.sessionId,
                "execution_generation": request.executionGeneration ?? fallbackGeneration,
                "prompt_id": promptId,
                "answer": combinedAnswer
            ]
            if let profile = profileName, !profile.isEmpty { params["profile"] = profile }
            do {
                _ = try await ws.request(method: "clarify.respond", params: params, timeoutSeconds: 15)
            } catch let wsErr as HermesWSError {
                throw AgentBackendError.networkError(wsErr.localizedDescription)
            }
        } else if let rpcId = request.rpcId {
            if let epoch = request.connectionEpoch, epoch != currentConnectionEpoch {
                throw AgentBackendError.notConnected
            }
            do {
                try await ws.respondToServerRequest(rpcId: rpcId, result: [
                    "answers": answers,
                    "outcome": "submitted"
                ])
            } catch let wsErr as HermesWSError {
                throw AgentBackendError.networkError(wsErr.localizedDescription)
            } catch {
                throw AgentBackendError.networkError(error.localizedDescription)
            }
        } else {
            throw AgentBackendError.decodingError("无效的提问请求标识")
        }
    }

    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {
        await ws.respondErrorToServerRequest(rpcId: rpcId, code: code, message: message)
    }

    // MARK: - Cron

    func fetchCronJobs() async throws -> [CronJobItem] {
        try await http.fetchCronJobs()
    }

    func setCronPaused(jobId: String, paused: Bool) async throws {
        try await http.setCronPaused(jobId: jobId, paused: paused)
    }

    func triggerCronJob(jobId: String) async throws {
        try await http.triggerCronJob(jobId: jobId)
    }
}

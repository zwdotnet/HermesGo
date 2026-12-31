import AgentAppCore
import Foundation

enum HermesHTTPError: LocalizedError {
    case invalidURL
    case unauthorized
    case httpStatus(Int, String)
    case decodingError(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "服务器地址格式无效"
        case .unauthorized: return "登录已失效或凭据错误，请重新验证"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "服务器返回错误 (\(code))" : "服务器错误 (\(code)): \(detail)"
        case .decodingError(let msg): return "数据解析失败: \(msg)"
        case .networkError(let msg): return "网络连接失败: \(msg)"
        }
    }

    var asBackendError: AgentBackendError {
        switch self {
        case .invalidURL: return .invalidURL
        case .unauthorized: return .unauthorized(errorDescription ?? "")
        case .httpStatus(let code, let detail): return .httpStatus(code, detail)
        case .decodingError(let msg): return .decodingError(msg)
        case .networkError(let msg): return .networkError(msg)
        }
    }
}

final class HermesHTTPClient {
    struct ClientConfig {
        var baseURL: URL? = nil
        var authMode: ServerAuthMode = .password
        var bearerToken: String = ""
        var profileName: String = ""
    }

    let session: URLSession
    let unauthenticatedSession: URLSession
    private let redirectGuard: DynamicOriginRedirectGuard
    private let configLock = NSLock()
    private var config: ClientConfig

    var baseURL: URL? { snapshotConfig().baseURL }
    var authMode: ServerAuthMode { snapshotConfig().authMode }
    var bearerToken: String { snapshotConfig().bearerToken }
    var profileName: String { snapshotConfig().profileName }

    init(
        config initialConfig: ClientConfig = ClientConfig(),
        initialCookies: [HTTPCookie] = [],
        protocolClasses: [AnyClass]? = nil
    ) {
        self.config = initialConfig
        let guardDelegate = DynamicOriginRedirectGuard(originBaseURL: initialConfig.baseURL)
        self.redirectGuard = guardDelegate

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.networkServiceType = .responsiveData
        sessionConfig.timeoutIntervalForRequest = 20
        sessionConfig.timeoutIntervalForResource = 60
        sessionConfig.httpShouldSetCookies = true
        sessionConfig.httpCookieAcceptPolicy = .always
        if let protocolClasses = protocolClasses {
            sessionConfig.protocolClasses = protocolClasses
        }
        for cookie in initialCookies {
            sessionConfig.httpCookieStorage?.setCookie(cookie)
        }
        self.session = URLSession(configuration: sessionConfig, delegate: guardDelegate, delegateQueue: nil)

        let cleanConfig = URLSessionConfiguration.ephemeral
        cleanConfig.networkServiceType = .responsiveData
        cleanConfig.timeoutIntervalForRequest = 25
        cleanConfig.timeoutIntervalForResource = 60
        cleanConfig.httpShouldSetCookies = false
        cleanConfig.httpCookieAcceptPolicy = .never
        cleanConfig.httpCookieStorage = nil
        if let protocolClasses = protocolClasses {
            cleanConfig.protocolClasses = protocolClasses
        }
        self.unauthenticatedSession = URLSession(configuration: cleanConfig)
    }

    deinit {
        session.finishTasksAndInvalidate()
        unauthenticatedSession.finishTasksAndInvalidate()
    }

    func invalidate() {
        session.invalidateAndCancel()
        unauthenticatedSession.invalidateAndCancel()
    }

    private func snapshotConfig() -> ClientConfig {
        configLock.lock()
        defer { configLock.unlock() }
        return config
    }

    func configure(baseURL: URL, authMode: ServerAuthMode, secret: String, profileName: String) {
        let next = ClientConfig(
            baseURL: baseURL,
            authMode: authMode,
            bearerToken: (authMode == .bearerToken) ? secret : "",
            profileName: profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        configLock.lock()
        self.config = next
        configLock.unlock()
        redirectGuard.updateOrigin(baseURL)
    }

    func clearCookies() {
        if let cookies = session.configuration.httpCookieStorage?.cookies {
            for cookie in cookies {
                session.configuration.httpCookieStorage?.deleteCookie(cookie)
            }
        }
    }

    // MARK: - Core Request Builder

    private func makeURL(path: String, queryItems: [URLQueryItem] = [], includeProfile: Bool = true, config cfg: ClientConfig) throws -> URL {
        guard let base = cfg.baseURL else { throw HermesHTTPError.invalidURL }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        components?.path = basePath + (path.hasPrefix("/") ? path : "/" + path)
        var allItems = queryItems
        if includeProfile && !cfg.profileName.isEmpty && !allItems.contains(where: { $0.name == "profile" }) {
            allItems.append(URLQueryItem(name: "profile", value: cfg.profileName))
        }
        if !allItems.isEmpty {
            components?.queryItems = allItems
        }
        guard let url = components?.url else { throw HermesHTTPError.invalidURL }
        return url
    }

    private func makeRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil,
        timeout: TimeInterval = 20,
        includeProfile: Bool = true
    ) throws -> URLRequest {
        let cfg = snapshotConfig()
        let url = try makeURL(path: path, queryItems: queryItems, includeProfile: includeProfile, config: cfg)
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if method != "GET" && method != "HEAD" && method != "OPTIONS",
           let base = cfg.baseURL, let scheme = base.scheme, let host = base.host {
            let portPart = base.port.map { ":\($0)" } ?? ""
            req.setValue("\(scheme)://\(host)\(portPart)", forHTTPHeaderField: "Origin")
        }
        if cfg.authMode == .bearerToken && !cfg.bearerToken.isEmpty {
            req.setValue("Bearer \(cfg.bearerToken)", forHTTPHeaderField: "Authorization")
            req.setValue(cfg.bearerToken, forHTTPHeaderField: "X-Hermes-Session-Token")
        }
        if let jsonBody = jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? "/"
        let start = DispatchTime.now().uptimeNanoseconds
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let ms = max(1, Int((Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0).rounded()))
            AppLogger.shared.error("HTTP", "\(method) \(path) NET_ERR (\(ms) ms): \(error.localizedDescription)")
            throw HermesHTTPError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw HermesHTTPError.networkError("无效的 HTTP 响应")
        }
        let ms = max(1, Int((Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0).rounded()))
        if http.statusCode == 401 || http.statusCode == 403 {
            AppLogger.shared.warn("HTTP", "\(method) \(path) -> \(http.statusCode) (\(ms) ms)")
            throw HermesHTTPError.unauthorized
        }
        if (300...399).contains(http.statusCode) {
            AppLogger.shared.warn("HTTP", "\(method) \(path) -> blocked cross-origin redirect (\(http.statusCode))")
            throw HermesHTTPError.httpStatus(http.statusCode, "已阻止跨源重定向以保护登录凭据")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.extractErrorDetail(from: data)
            AppLogger.shared.error("HTTP", "\(method) \(path) -> \(http.statusCode) (\(ms) ms): \(detail)")
            throw HermesHTTPError.httpStatus(http.statusCode, detail)
        }
        if path != "/api/health" || ms >= 80 {
            let kb = String(format: "%.1f KB", Double(data.count) / 1024.0)
            AppLogger.shared.net("HTTP", "\(method) \(path) -> \(http.statusCode) (\(ms) ms, \(kb))")
        }
        return (data, http)
    }

    private static func extractErrorDetail(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let detail = obj["detail"] as? String { return detail }
            if let error = obj["error"] as? String { return error }
            if let message = obj["message"] as? String { return message }
        }
        return String(data: data, encoding: .utf8)?.prefix(160).description ?? ""
    }

    // MARK: - Health & Auth

    func checkHealth(overrideBaseURL: URL? = nil, timeout: TimeInterval = 5) async throws -> (HealthResponse, Int) {
        let targetBase = overrideBaseURL ?? baseURL
        guard let base = targetBase else { throw HermesHTTPError.invalidURL }
        let url = base.appendingPathComponent("api/health")
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let start = CFAbsoluteTimeGetCurrent()
        let (data, _) = try await perform(req)
        let elapsedMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded()))
        do {
            let decoded = try JSONDecoder().decode(HealthResponse.self, from: data)
            return (decoded, elapsedMs)
        } catch {
            throw HermesHTTPError.decodingError(error.localizedDescription)
        }
    }

    func fetchAuthProviders() async throws -> [AuthProviderItem] {
        let req = try makeRequest(path: "/api/auth/providers", timeout: 10, includeProfile: false)
        let (data, _) = try await perform(req)
        let decoded = try JSONDecoder().decode(AuthProvidersResponse.self, from: data)
        return decoded.providers
    }

    func loginWithPassword(provider: String = "basic", username: String, password: String) async throws {
        clearCookies()
        let req = try makeRequest(
            path: "/auth/password-login",
            method: "POST",
            jsonBody: [
                "provider": provider,
                "username": username,
                "password": password,
                "next": "/"
            ],
            timeout: 15,
            includeProfile: false
        )
        _ = try await perform(req)
    }

    func checkMe() async throws -> AuthMeResponse {
        let req = try makeRequest(path: "/api/auth/me", timeout: 10, includeProfile: false)
        let (data, _) = try await perform(req)
        return try JSONDecoder().decode(AuthMeResponse.self, from: data)
    }

    func mintWSTicket() async throws -> String {
        let req = try makeRequest(path: "/api/auth/ws-ticket", method: "POST", timeout: 10, includeProfile: false)
        let (data, _) = try await perform(req)
        let decoded = try JSONDecoder().decode(WSTicketResponse.self, from: data)
        return decoded.ticket
    }

    // MARK: - Workspaces

    func fetchWorkspaces() async throws -> (options: [WorkspaceOption], defaultCwd: String) {
        let req = try makeRequest(path: "/api/chat/workspaces", timeout: 10)
        let (data, _) = try await perform(req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], "")
        }
        let defaultCwd = (root["default_cwd"] as? String) ?? (root["home"] as? String) ?? ""
        var seen = Set<String>()
        var options: [WorkspaceOption] = []

        if !defaultCwd.isEmpty {
            let name = (defaultCwd as NSString).lastPathComponent
            options.append(WorkspaceOption(path: defaultCwd, name: name.isEmpty ? "默认目录" : "\(name) (默认)", isDefault: true))
            seen.insert(defaultCwd)
        }

        if let projects = root["projects"] as? [[String: Any]] {
            for p in projects {
                if (p["archived"] as? Bool) == true { continue }
                let path = (p["primary_path"] as? String) ?? ""
                guard !path.isEmpty, !seen.contains(path) else { continue }
                let name = (p["name"] as? String) ?? (path as NSString).lastPathComponent
                options.append(WorkspaceOption(path: path, name: name, isDefault: false))
                seen.insert(path)
            }
        }

        if let repos = root["repos"] as? [[String: Any]] {
            for r in repos {
                let path = (r["root"] as? String) ?? ""
                guard !path.isEmpty, !seen.contains(path) else { continue }
                let name = (r["label"] as? String) ?? (path as NSString).lastPathComponent
                options.append(WorkspaceOption(path: path, name: name, isDefault: false))
                seen.insert(path)
            }
        }

        return (options, defaultCwd)
    }

    // MARK: - UI Preferences (Web/Desktop enabled models & effort presets)

    func fetchUIPreferences() async throws -> UIPreferencesModelConfig {
        let req = try makeRequest(path: "/api/ui-preferences", timeout: 10, includeProfile: false)
        let (data, _) = try await perform(req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return UIPreferencesModelConfig(visibleModelKeys: nil, knownModelKeys: nil, modelEffortPresets: [:])
        }
        let values = (root["values"] as? [String: Any]) ?? root

        func decodeStringArray(_ raw: Any?) -> Set<String>? {
            if let arr = raw as? [String] { return Set(arr) }
            if let str = raw as? String, let d = str.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: d) as? [String] {
                return Set(arr)
            }
            return nil
        }

        let visible = decodeStringArray(values["hermes.desktop.visible-models"])
        let known = decodeStringArray(values["hermes.desktop.known-models"])

        var presets: [String: String] = [:]
        if let rawPresets = values["hermes.desktop.model-presets"] {
            let dict: [String: Any]?
            if let d = rawPresets as? [String: Any] {
                dict = d
            } else if let s = rawPresets as? String, let data = s.data(using: .utf8) {
                dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            } else {
                dict = nil
            }
            if let dict = dict {
                for (key, val) in dict {
                    if let obj = val as? [String: Any], let effort = obj["effort"] as? String {
                        presets[key] = effort
                    }
                }
            }
        }

        return UIPreferencesModelConfig(visibleModelKeys: visible, knownModelKeys: known, modelEffortPresets: presets)
    }

    // MARK: - Sessions

    func fetchSessions(archived: String = "exclude", limit: Int = 100, offset: Int = 0) async throws -> [SessionSummary] {
        // Passing `exclude_sources=tool` (deliberately omitting `subagent` from the query param) aligns
        // with upstream `hermes_cli/session_listing.py::subagent_listing_scope`, forcing `include_subagents=False`
        // in SQL even when the server has `sessions.show_subagents: true`, while client-side `isSubagentSession`
        // also filters any residual `source=subagent` / `created_source=subagent` / `hidden` rows.
        let req = try makeRequest(
            path: "/api/sessions",
            queryItems: [
                URLQueryItem(name: "limit", value: "\(limit)"),
                URLQueryItem(name: "offset", value: "\(offset)"),
                URLQueryItem(name: "archived", value: archived),
                URLQueryItem(name: "order", value: "recent"),
                URLQueryItem(name: "exclude_sources", value: "tool")
            ]
        )
        let (data, _) = try await perform(req)
        let decoded = try JSONDecoder().decode(SessionListResponse.self, from: data)
        return decoded.sessions
    }

    func fetchSessionMessagesPage(
        sessionId: String,
        limit: Int = 60,
        beforeCursor: String? = nil,
        offset: Int = 0
    ) async throws -> MessagePageResult {
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "order", value: "latest"),
            URLQueryItem(name: "inline_images", value: "true")
        ]
        if let cursor = beforeCursor, !cursor.isEmpty {
            // Hermes `_parse_before_cursor` rejects combining `before_cursor` with non-zero `offset`
            queryItems.append(URLQueryItem(name: "before_cursor", value: cursor))
        } else if offset > 0 {
            queryItems.append(URLQueryItem(name: "offset", value: "\(offset)"))
        }

        let req = try makeRequest(
            path: "/api/sessions/\(encodedId)/messages",
            queryItems: queryItems,
            timeout: 30
        )
        let (data, _) = try await perform(req)
        let cfg = snapshotConfig()
        let capturedBase = cfg.baseURL
        let capturedProfile = cfg.profileName.isEmpty ? "default" : cfg.profileName
        let capturedSessionId = sessionId
        let requestedLimit = limit
        // Decode JSON + offload inline base64 images to DiskImageCache off the main actor
        return try await Task.detached(priority: .userInitiated) {
            let ctx = LinkContext(baseURL: capturedBase, profileName: capturedProfile, sessionId: capturedSessionId)
            return try Self.parseMessagesPagePayload(
                data: data,
                requestedLimit: requestedLimit,
                linkContext: ctx
            )
        }.value
    }

    static func parseMessagesPagePayload(
        data: Data,
        requestedLimit: Int,
        linkContext: LinkContext
    ) throws -> MessagePageResult {
        let jsonObj: Any
        do {
            jsonObj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw HermesHTTPError.decodingError("历史消息 JSON 解析失败: \(error.localizedDescription)")
        }
        guard let root = jsonObj as? [String: Any],
              let rawMessages = root["messages"] as? [[String: Any]] else {
            throw HermesHTTPError.decodingError("历史消息响应缺少合法的 messages 数组")
        }

        let parsed = Self.parseTranscriptRows(rawMessages, linkContext: linkContext)

        // Official Hermes `web_routers/sessions.py` nests `has_more` and cursor metadata under `pagination`,
        // while older standalone gateways emit top-level fields. Prefer nested `pagination` with top-level fallback.
        let pagination = root["pagination"] as? [String: Any]
        let rawNextCursor = (pagination?["next_before_cursor"] as? String)
            ?? (pagination?["next_cursor"] as? String)
            ?? (pagination?["before_cursor"] as? String)
            ?? (root["next_before_cursor"] as? String)
            ?? (root["next_cursor"] as? String)
            ?? (root["before_cursor"] as? String)
        let trimmedCursor = rawNextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextCursor = (trimmedCursor?.isEmpty == false) ? trimmedCursor : nil

        let explicitHasMore = (pagination?["has_more"] as? Bool)
            ?? (pagination?["hasMore"] as? Bool)
            ?? (root["has_more"] as? Bool)
            ?? (root["hasMore"] as? Bool)
        let hasMore = explicitHasMore ?? (nextCursor != nil || (requestedLimit > 0 && rawMessages.count >= requestedLimit))

        return MessagePageResult(
            messages: parsed,
            hasMore: hasMore,
            nextBeforeCursor: nextCursor,
            rawRowCount: rawMessages.count
        )
    }

    func fetchSessionMessages(sessionId: String, limit: Int = 60) async throws -> [ChatMessage] {
        try await fetchSessionMessagesPage(sessionId: sessionId, limit: limit).messages
    }

    func renameSession(sessionId: String, title: String) async throws {
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let req = try makeRequest(
            path: "/api/sessions/\(encodedId)",
            method: "PATCH",
            jsonBody: ["title": title]
        )
        _ = try await perform(req)
    }

    func deleteSession(sessionId: String) async throws {
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let req = try makeRequest(path: "/api/sessions/\(encodedId)", method: "DELETE")
        _ = try await perform(req)
    }

    // MARK: - Models

    func fetchModelInfo() async throws -> ModelInfoResponse {
        let req = try makeRequest(path: "/api/model/info", timeout: 12)
        let (data, _) = try await perform(req)
        return try JSONDecoder().decode(ModelInfoResponse.self, from: data)
    }

    func fetchModelOptions(refresh: Bool = false) async throws -> ModelOptionsResponse {
        let req = try makeRequest(
            path: "/api/model/options",
            queryItems: refresh ? [URLQueryItem(name: "refresh", value: "true")] : []
        )
        let (data, _) = try await perform(req)
        return try JSONDecoder().decode(ModelOptionsResponse.self, from: data)
    }

    func setDefaultModel(provider: String, model: String, confirmExpensive: Bool = false) async throws {
        var body: [String: Any] = [
            "scope": "main",
            "provider": provider,
            "model": model
        ]
        if confirmExpensive {
            body["confirm_expensive_model"] = true
        }
        let req = try makeRequest(
            path: "/api/model/set",
            method: "POST",
            jsonBody: body
        )
        _ = try await perform(req)
    }

    // MARK: - Image & File Upload

    static let maxChatFileUploadBytes: Int = 16 * 1024 * 1024

    func uploadChatImage(data: Data, filename: String, mimeType: String) async throws -> String {
        let base64 = data.base64EncodedString()
        let dataURL = "data:\(mimeType);base64,\(base64)"
        let req = try makeRequest(
            path: "/api/chat/image-upload",
            method: "POST",
            jsonBody: [
                "data_url": dataURL,
                "filename": filename
            ],
            timeout: 30
        )
        let (respData, _) = try await perform(req)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let path = obj["path"] as? String else {
            throw HermesHTTPError.decodingError("上传成功但未返回文件路径")
        }
        return path
    }

    /// Uploads a non-image document/file via official Hermes Webapp `POST /api/chat/file-upload`
    /// multipart endpoint (`$HERMES_HOME/uploads`), returning the staged path & optional `staged_upload` receipt.
    func uploadChatFile(data: Data, filename: String, mimeType: String) async throws -> FileUploadResult {
        if data.count > Self.maxChatFileUploadBytes {
            throw HermesHTTPError.httpStatus(413, "文件超过 16 MB 限制")
        }
        let cfg = snapshotConfig()
        var queryItems: [URLQueryItem] = []
        if !cfg.profileName.isEmpty {
            queryItems.append(URLQueryItem(name: "profile", value: cfg.profileName))
        }
        var req = try makeRequest(
            path: "/api/chat/file-upload",
            method: "POST",
            queryItems: queryItems,
            timeout: 60
        )

        let boundary = "Boundary-\(UUID().uuidString)"
        let safeFilename = filename
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        let effectiveName = safeFilename.isEmpty ? "attachment" : safeFilename
        let effectiveMime = mimeType.isEmpty ? "application/octet-stream" : mimeType

        var body = Data()
        body.reserveCapacity(data.count + 256)
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(effectiveName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(effectiveMime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        req.httpBody = body

        let (respData, _) = try await perform(req)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let path = obj["path"] as? String, !path.isEmpty else {
            throw HermesHTTPError.decodingError("文件上传成功但未返回文件路径")
        }
        let size = (obj["size"] as? Int) ?? data.count
        var descriptorJSON: String? = nil
        if let stagedObj = obj["staged_upload"],
           JSONSerialization.isValidJSONObject(stagedObj),
           let stagedData = try? JSONSerialization.data(withJSONObject: stagedObj),
           let stagedStr = String(data: stagedData, encoding: .utf8) {
            descriptorJSON = stagedStr
        }
        return FileUploadResult(path: path, size: size, stagedUploadJSON: descriptorJSON)
    }

    /// Fetches remote image bytes: attaches session cookies and Bearer headers ONLY for strict same-origin
    /// (`scheme + host + effectivePort`) URLs, switching to an isolated credential-free session for external
    /// origins or cross-origin redirects.
    func fetchImageData(from urlString: String, sessionId: String? = nil) async throws -> Data {
        let cfg = snapshotConfig()
        let ctx = LinkContext(
            baseURL: cfg.baseURL,
            profileName: cfg.profileName.isEmpty ? "default" : cfg.profileName,
            sessionId: sessionId
        )
        guard let initialURL = LinkResolver.resolve(urlString, context: ctx) else {
            throw HermesHTTPError.invalidURL
        }

        var currentURL = initialURL
        for _ in 0..<4 {
            let sameOrigin = LinkResolver.isSameOrigin(currentURL, as: cfg.baseURL)
            var req = URLRequest(url: currentURL, timeoutInterval: 25)
            req.httpMethod = "GET"
            req.httpShouldHandleCookies = sameOrigin
            req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
            if sameOrigin {
                if cfg.authMode == .bearerToken && !cfg.bearerToken.isEmpty {
                    req.setValue("Bearer \(cfg.bearerToken)", forHTTPHeaderField: "Authorization")
                    req.setValue(cfg.bearerToken, forHTTPHeaderField: "X-Hermes-Session-Token")
                }
                if let cookies = session.configuration.httpCookieStorage?.cookies(for: currentURL),
                   !cookies.isEmpty {
                    for (header, value) in HTTPCookie.requestHeaderFields(with: cookies) {
                        req.setValue(value, forHTTPHeaderField: header)
                    }
                }
            }

            let activeSession = sameOrigin ? session : unauthenticatedSession
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await activeSession.data(for: req)
            } catch {
                throw HermesHTTPError.networkError(error.localizedDescription)
            }
            guard let http = response as? HTTPURLResponse else {
                throw HermesHTTPError.networkError("无效的 HTTP 响应")
            }
            if (301...308).contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let redirected = URL(string: location, relativeTo: currentURL)?.absoluteURL {
                currentURL = redirected
                continue
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw HermesHTTPError.unauthorized
            }
            guard (200...299).contains(http.statusCode) else {
                throw HermesHTTPError.httpStatus(http.statusCode, Self.extractErrorDetail(from: data))
            }
            return data
        }
        throw HermesHTTPError.networkError("图片重定向次数过多")
    }

    // MARK: - Cron Jobs (GET /api/cron/jobs returns a top-level JSON array)

    func fetchCronJobs() async throws -> [CronJobItem] {
        let req = try makeRequest(path: "/api/cron/jobs", includeProfile: false)
        let (data, _) = try await perform(req)
        let parsed = try JSONSerialization.jsonObject(with: data)
        let arr: [[String: Any]]
        if let list = parsed as? [[String: Any]] {
            arr = list
        } else if let dict = parsed as? [String: Any], let list = dict["jobs"] as? [[String: Any]] {
            arr = list
        } else {
            arr = []
        }

        return arr.compactMap { dict -> CronJobItem? in
            let id = (dict["id"] as? String) ?? (dict["job_id"] as? String)
            guard let id = id, !id.isEmpty else { return nil }
            let name = (dict["name"] as? String) ?? (dict["title"] as? String) ?? id
            let schedule: String = {
                if let disp = dict["schedule_display"] as? String, !disp.isEmpty { return disp }
                if let s = dict["schedule"] as? String, !s.isEmpty { return s }
                if let schedDict = dict["schedule"] as? [String: Any] {
                    if let d = schedDict["display"] as? String, !d.isEmpty { return d }
                    if let e = schedDict["expr"] as? String, !e.isEmpty { return e }
                }
                if let c = dict["cron"] as? String, !c.isEmpty { return c }
                return "定时任务"
            }()
            let prompt = (dict["prompt"] as? String) ?? ""
            let script = dict["script"] as? String
            let state = (dict["state"] as? String) ?? "scheduled"
            let pausedAt = dict["paused_at"]
            let paused = (dict["paused"] as? Bool)
                ?? (state.lowercased() == "paused")
                || (pausedAt != nil && !(pausedAt is NSNull))
            let enabled = (dict["enabled"] as? Bool) ?? !paused
            let lastStatus = dict["last_status"] as? String
            let nextRunText = Self.formatTimestampField(dict["next_run_at"])
            let lastRunText = Self.formatTimestampField(dict["last_run_at"])
            var repeatInfo: String? = nil
            if let rep = dict["repeat"] as? [String: Any], let times = rep["times"] as? Int {
                let completed = (rep["completed"] as? Int) ?? 0
                repeatInfo = "\(completed)/\(times) 次"
            }

            return CronJobItem(
                id: id,
                name: name,
                schedule: schedule,
                prompt: prompt,
                script: (script?.isEmpty == false) ? script : nil,
                enabled: enabled,
                paused: paused,
                state: state,
                nextRunText: nextRunText,
                lastRunText: lastRunText,
                lastStatus: lastStatus,
                repeatInfo: repeatInfo
            )
        }
    }

    func setCronPaused(jobId: String, paused: Bool) async throws {
        let encoded = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let action = paused ? "pause" : "resume"
        let req = try makeRequest(path: "/api/cron/jobs/\(encoded)/\(action)", method: "POST")
        _ = try await perform(req)
    }

    func triggerCronJob(jobId: String) async throws {
        let encoded = jobId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? jobId
        let req = try makeRequest(path: "/api/cron/jobs/\(encoded)/trigger", method: "POST")
        _ = try await perform(req)
    }

    private static func formatTimestampField(_ raw: Any?) -> String? {
        guard let raw = raw, !(raw is NSNull) else { return nil }
        let date: Date?
        if let num = raw as? Double {
            date = Date(timeIntervalSince1970: num)
        } else if let str = raw as? String, !str.isEmpty {
            date = SharedDateFormatters.parseISO8601(str)
        } else {
            date = nil
        }
        guard let date = date else { return raw as? String }
        return SharedDateFormatters.monthDayTime(date)
    }

    // MARK: - Transcript Parser (Honors display_kind=hidden, display_content, inline images)

    static func parseTranscriptRows(_ rows: [[String: Any]], linkContext: LinkContext) -> [ChatMessage] {
        var result: [ChatMessage] = []
        var toolIndexById: [String: (msgIdx: Int, toolIdx: Int)] = [:]
        var lastUserTimestamp: Date? = nil

        for (idx, row) in rows.enumerated() {
            if let displayKind = row["display_kind"] as? String, displayKind == "hidden" {
                continue
            }
            let roleStr = (row["role"] as? String ?? "").lowercased()
            let parsedRowId: Int?
            let rowId: String
            if let idNum = row["id"] as? Int, idNum > 0 {
                parsedRowId = idNum
                rowId = "row-\(idNum)"
            } else if let idStr = row["id"] as? String {
                parsedRowId = Int(idStr).flatMap { $0 > 0 ? $0 : nil }
                rowId = idStr
            } else {
                parsedRowId = nil
                rowId = "row-\(idx)-\(UUID().uuidString.prefix(6))"
            }

            let parsedTimestamp = Self.parseTranscriptTimestamp(
                row["timestamp"] ?? row["created_at"] ?? row["createdAt"]
            )
            let timestamp = parsedTimestamp ?? Date()

            // Guard against JSON `null` (`NSNull`) in `display_content` — in Swift `NSNull() ?? x` keeps `NSNull()` and would silently drop content.
            let rawDisplay = row["display_content"]
            let effectiveContent: Any?
            if let rd = rawDisplay, !(rd is NSNull) {
                effectiveContent = rd
            } else {
                effectiveContent = row["content"]
            }
            let (contentText, extractedImages) = extractContentAndImages(effectiveContent, rowId: rowId, linkContext: linkContext)

            let reasoningCandidates: [String] = [
                row["reasoning"] as? String,
                row["reasoning_content"] as? String,
                row["thinking"] as? String
            ].compactMap { $0 }
            let reasoningText = reasoningCandidates.first {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? ""

            if roleStr == "tool" {
                let callId = (row["tool_call_id"] as? String) ?? ""
                if let loc = toolIndexById[callId], loc.msgIdx < result.count, loc.toolIdx < result[loc.msgIdx].toolCalls.count {
                    result[loc.msgIdx].toolCalls[loc.toolIdx].status = .completed
                    if let explicitDiff = row["inline_diff"] as? String, !explicitDiff.isEmpty {
                        result[loc.msgIdx].toolCalls[loc.toolIdx].inlineDiff = explicitDiff
                        result[loc.msgIdx].toolCalls[loc.toolIdx].resultText = contentText
                    } else if ToolPayloadFormatter.looksLikeUnifiedDiff(contentText) {
                        result[loc.msgIdx].toolCalls[loc.toolIdx].inlineDiff = contentText
                    } else {
                        result[loc.msgIdx].toolCalls[loc.toolIdx].resultText = contentText
                    }
                }
                continue
            }

            if roleStr == "system" {
                continue
            }

            if roleStr == "user" {
                let cleanedUserText = MarkdownParser.stripAttachedContextFooter(contentText)
                if cleanedUserText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && extractedImages.isEmpty {
                    continue
                }
                let rawSubId = (row["submission_id"] as? String)
                    ?? ((row["metadata"] as? [String: Any])?["submission_id"] as? String)
                let cleanSubId = rawSubId?.trimmingCharacters(in: .whitespacesAndNewlines)
                lastUserTimestamp = parsedTimestamp
                result.append(ChatMessage(
                    id: rowId,
                    role: .user,
                    text: cleanedUserText,
                    timestamp: timestamp,
                    images: extractedImages,
                    submissionId: (cleanSubId?.isEmpty == false) ? cleanSubId : nil,
                    hasAuthoritativeTimestamp: parsedTimestamp != nil,
                    historyRowId: parsedRowId
                ))
                continue
            }

            // Assistant message (possibly with tool_calls)
            var tools: [ToolCallItem] = []
            if let rawCalls = row["tool_calls"] as? [[String: Any]] {
                for (cIdx, call) in rawCalls.enumerated() {
                    let callId = (call["id"] as? String) ?? "\(rowId)-tc-\(cIdx)"
                    let fn = call["function"] as? [String: Any]
                    let name = (fn?["name"] as? String) ?? (call["name"] as? String) ?? "tool"
                    let argsStr: String
                    if let s = fn?["arguments"] as? String {
                        argsStr = s
                    } else if let dict = call["arguments"] as? [String: Any],
                              let d = try? JSONSerialization.data(withJSONObject: dict),
                              let s = String(data: d, encoding: .utf8) {
                        argsStr = s
                    } else {
                        argsStr = ""
                    }
                    tools.append(ToolCallItem(
                        id: callId,
                        name: name,
                        argsSummary: ToolPayloadFormatter.compactArgsSummary(argsStr),
                        rawArgs: argsStr,
                        status: .completed,
                        durationSeconds: nil,
                        summary: nil,
                        resultText: nil,
                        inlineDiff: nil,
                        progressPercent: nil,
                        progressMessage: nil
                    ))
                }
            }

            let explicitDuration = (row["duration_s"] as? Double) ?? (row["elapsed_s"] as? Double)
            let computedDuration: Double? = {
                if let exp = explicitDuration, exp >= 0 { return exp }
                if let uTs = lastUserTimestamp, let aTs = parsedTimestamp {
                    let diff = aTs.timeIntervalSince(uTs)
                    if diff >= 0 && diff <= 7200 { return diff }
                }
                return nil
            }()

            // Merge consecutive assistant tool/reasoning-only turns into one unified bubble
            if let last = result.last,
               last.role == .assistant && last.text.isEmpty && (!last.toolCalls.isEmpty || !last.reasoning.isEmpty) && (!tools.isEmpty || !contentText.isEmpty || !reasoningText.isEmpty) {
                let msgIdx = result.count - 1
                if !reasoningText.isEmpty {
                    result[msgIdx].reasoning += (result[msgIdx].reasoning.isEmpty ? "" : "\n\n") + reasoningText
                }
                for tool in tools {
                    let tIdx = result[msgIdx].toolCalls.count
                    result[msgIdx].toolCalls.append(tool)
                    toolIndexById[tool.id] = (msgIdx, tIdx)
                }
                if !contentText.isEmpty {
                    result[msgIdx].text = contentText
                }
                if !extractedImages.isEmpty {
                    result[msgIdx].images.append(contentsOf: extractedImages)
                }
                if parsedTimestamp != nil {
                    result[msgIdx].timestamp = timestamp
                }
                if let dur = computedDuration {
                    result[msgIdx].durationSeconds = dur
                }
                if let prevRid = result[msgIdx].historyRowId, !result[msgIdx].mergedRowIds.contains(prevRid) {
                    result[msgIdx].mergedRowIds.append(prevRid)
                }
                if let rid = parsedRowId {
                    result[msgIdx].historyRowId = rid
                    if !result[msgIdx].mergedRowIds.contains(rid) {
                        result[msgIdx].mergedRowIds.append(rid)
                    }
                }
            } else {
                let msgIdx = result.count
                for (tIdx, tool) in tools.enumerated() {
                    toolIndexById[tool.id] = (msgIdx, tIdx)
                }
                if contentText.isEmpty && tools.isEmpty && reasoningText.isEmpty && extractedImages.isEmpty { continue }
                result.append(ChatMessage(
                    id: rowId,
                    role: .assistant,
                    text: contentText,
                    reasoning: reasoningText,
                    toolCalls: tools,
                    timestamp: timestamp,
                    images: extractedImages,
                    durationSeconds: computedDuration,
                    historyRowId: parsedRowId
                ))
            }
        }

        return result
    }

    private static func parseTranscriptTimestamp(_ raw: Any?) -> Date? {
        guard let raw = raw, !(raw is NSNull) else { return nil }
        if let ts = raw as? Double, ts.isFinite, ts > 0 {
            let seconds = ts > 10_000_000_000 ? (ts / 1000.0) : ts
            return Date(timeIntervalSince1970: seconds)
        }
        if let tsStr = raw as? String {
            let trimmed = tsStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if let num = Double(trimmed), num.isFinite, num > 0 {
                let seconds = num > 10_000_000_000 ? (num / 1000.0) : num
                return Date(timeIntervalSince1970: seconds)
            }
            if let iso = SharedDateFormatters.parseISO8601(trimmed) {
                return iso
            }
        }
        return nil
    }

    private static let atImageRegex = try? NSRegularExpression(pattern: #"@image:([^\s\n]+)"#)

    static func extractContentAndImages(_ raw: Any?, rowId: String, linkContext: LinkContext) -> (String, [ChatImageItem]) {
        if let str = raw as? String {
            return extractInlineAtImages(from: str, rowId: rowId, linkContext: linkContext)
        }
        if let parts = raw as? [[String: Any]] {
            var chunks: [String] = []
            var images: [ChatImageItem] = []
            for (pIdx, part) in parts.enumerated() {
                if let text = part["text"] as? String {
                    let (cleanedText, atImgs) = extractInlineAtImages(from: text, rowId: "\(rowId)-p\(pIdx)", linkContext: linkContext)
                    if !cleanedText.isEmpty {
                        chunks.append(cleanedText)
                    }
                    images.append(contentsOf: atImgs)
                } else if (part["type"] as? String) == "image_url",
                          let imgObj = part["image_url"] as? [String: Any],
                          let urlStr = imgObj["url"] as? String, !urlStr.isEmpty {
                    if urlStr.hasPrefix("data:image"),
                       let commaIdx = urlStr.firstIndex(of: ",") {
                        let b64 = String(urlStr[urlStr.index(after: commaIdx)...])
                        if let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                            let diskKey = DiskImageCache.shared.storeDataSync(data)
                            images.append(ChatImageItem(id: "\(rowId)-img-\(pIdx)", diskCacheKey: diskKey))
                        }
                    } else if let resolved = LinkResolver.resolve(urlStr, context: linkContext) {
                        images.append(ChatImageItem(id: "\(rowId)-img-\(pIdx)", remoteURL: resolved.absoluteString))
                    }
                }
            }
            return (chunks.joined(separator: "\n"), images)
        }
        return ("", [])
    }

    /// Extracts Hermes `@image:/abs/path` directives from historical user messages into authenticated
    /// `/api/fs/download?...` thumbnails so sent images stay rendered after switching sessions.
    private static func extractInlineAtImages(from text: String, rowId: String, linkContext: LinkContext) -> (String, [ChatImageItem]) {
        guard text.contains("@image:"), let regex = atImageRegex else {
            return (text, [])
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, []) }

        var images: [ChatImageItem] = []
        let mutable = NSMutableString(string: text)
        for (idx, m) in matches.enumerated() {
            guard m.numberOfRanges >= 2 else { continue }
            let path = ns.substring(with: m.range(at: 1))
            if let dlURL = HermesBackend.buildHermesDownloadURL(fsPath: path, context: linkContext) {
                images.append(ChatImageItem(id: "\(rowId)-atimg-\(idx)", remoteURL: dlURL.absoluteString))
            }
        }
        for m in matches.reversed() {
            mutable.replaceCharacters(in: m.range, with: "")
        }
        let cleaned = (mutable as String)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return (cleaned, images)
    }
}

/// Prevents `URLSession` from following any HTTP redirect that leaves the configured `(scheme, host, effectivePort)` origin.
private final class DynamicOriginRedirectGuard: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var originBaseURL: URL?

    init(originBaseURL: URL?) {
        self.originBaseURL = originBaseURL
    }

    func updateOrigin(_ url: URL?) {
        lock.lock()
        originBaseURL = url
        lock.unlock()
    }

    private func currentOrigin() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return originBaseURL
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let reference = currentOrigin() ?? task.originalRequest?.url
        guard let nextURL = request.url,
              LinkResolver.isSameOrigin(nextURL, as: reference) else {
            completionHandler(nil)
            return
        }
        // Even within same-origin redirects, never forward POST/non-GET login bodies on 307/308 to unexpected paths
        completionHandler(request)
    }
}

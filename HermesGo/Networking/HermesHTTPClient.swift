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
}

struct UIPreferencesModelConfig {
    let visibleModelKeys: Set<String>?
    let knownModelKeys: Set<String>?
    let modelEffortPresets: [String: String]
}

final class HermesHTTPClient {
    let session: URLSession
    private(set) var baseURL: URL?
    private(set) var authMode: ServerAuthMode = .password
    private(set) var bearerToken: String = ""
    private(set) var profileName: String = ""

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.networkServiceType = .responsiveData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        self.session = URLSession(configuration: config)
    }

    func configure(baseURL: URL, authMode: ServerAuthMode, secret: String, profileName: String) {
        self.baseURL = baseURL
        self.authMode = authMode
        self.bearerToken = (authMode == .bearerToken) ? secret : ""
        self.profileName = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func clearCookies() {
        if let cookies = session.configuration.httpCookieStorage?.cookies {
            for cookie in cookies {
                session.configuration.httpCookieStorage?.deleteCookie(cookie)
            }
        }
    }

    // MARK: - Core Request Builder

    private func makeURL(path: String, queryItems: [URLQueryItem] = [], includeProfile: Bool = true) throws -> URL {
        guard let base = baseURL else { throw HermesHTTPError.invalidURL }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        components?.path = basePath + (path.hasPrefix("/") ? path : "/" + path)
        var allItems = queryItems
        if includeProfile && !profileName.isEmpty && !allItems.contains(where: { $0.name == "profile" }) {
            allItems.append(URLQueryItem(name: "profile", value: profileName))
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
        let url = try makeURL(path: path, queryItems: queryItems, includeProfile: includeProfile)
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if method != "GET" && method != "HEAD" && method != "OPTIONS",
           let base = baseURL, let scheme = base.scheme, let host = base.host {
            let portPart = base.port.map { ":\($0)" } ?? ""
            req.setValue("\(scheme)://\(host)\(portPart)", forHTTPHeaderField: "Origin")
        }
        if authMode == .bearerToken && !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            req.setValue(bearerToken, forHTTPHeaderField: "X-Hermes-Session-Token")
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
        let req = try makeRequest(
            path: "/api/sessions",
            queryItems: [
                URLQueryItem(name: "limit", value: "\(limit)"),
                URLQueryItem(name: "offset", value: "\(offset)"),
                URLQueryItem(name: "archived", value: archived),
                URLQueryItem(name: "order", value: "recent")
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
        let capturedBase = baseURL
        let capturedProfile = profileName.isEmpty ? "default" : profileName
        let capturedSessionId = sessionId
        let requestedLimit = limit
        // Decode JSON + offload inline base64 images to DiskImageCache off the main actor
        return await Task.detached(priority: .userInitiated) {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawMessages = root["messages"] as? [[String: Any]] else {
                return MessagePageResult(messages: [], hasMore: false, nextBeforeCursor: nil, rawRowCount: 0)
            }
            let ctx = LinkContext(baseURL: capturedBase, profileName: capturedProfile, sessionId: capturedSessionId)
            let parsed = Self.parseTranscriptRows(rawMessages, linkContext: ctx)

            let rawNextCursor = (root["next_cursor"] as? String)
                ?? (root["next_before_cursor"] as? String)
                ?? (root["before_cursor"] as? String)
            let nextCursor = (rawNextCursor?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? rawNextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let explicitHasMore = (root["has_more"] as? Bool) ?? (root["hasMore"] as? Bool)
            let hasMore = explicitHasMore ?? (nextCursor != nil || (requestedLimit > 0 && rawMessages.count >= requestedLimit))

            return MessagePageResult(
                messages: parsed,
                hasMore: hasMore,
                nextBeforeCursor: nextCursor,
                rawRowCount: rawMessages.count
            )
        }.value
    }

    func fetchSessionMessages(sessionId: String, limit: Int = 60) async throws -> [ChatMessage] {
        try await fetchSessionMessagesPage(sessionId: sessionId, limit: limit).messages
    }

    func forkSession(sessionId: String, title: String? = nil) async throws -> SessionForkResult {
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var body: [String: Any] = [:]
        if let title = title, !title.isEmpty {
            body["title"] = title
        }
        let req = try makeRequest(
            path: "/api/sessions/\(encodedId)/fork",
            method: "POST",
            jsonBody: body,
            timeout: 20
        )
        let (data, _) = try await perform(req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HermesHTTPError.decodingError("分支会话响应格式无效")
        }
        let sessionObj = root["session"] as? [String: Any]
        let newId = (root["session_id"] as? String)
            ?? (root["id"] as? String)
            ?? (sessionObj?["id"] as? String)
            ?? (sessionObj?["session_id"] as? String)
        guard let newId = newId, !newId.isEmpty else {
            throw HermesHTTPError.decodingError("未返回新分支会话 ID")
        }
        let newTitle = (root["title"] as? String) ?? (sessionObj?["title"] as? String)
        let newCwd = (root["cwd"] as? String) ?? (sessionObj?["cwd"] as? String)
        return SessionForkResult(sessionId: newId, title: newTitle, cwd: newCwd)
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

    func setDefaultModel(provider: String, model: String) async throws {
        let req = try makeRequest(
            path: "/api/model/set",
            method: "POST",
            jsonBody: [
                "scope": "main",
                "provider": provider,
                "model": model,
                "confirm_expensive_model": true
            ]
        )
        _ = try await perform(req)
    }

    // MARK: - Image Upload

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

    /// Fetches remote image bytes via the authenticated ephemeral URLSession (carries login cookies and, for same-host URLs, Bearer headers).
    func fetchImageData(from urlString: String, sessionId: String? = nil) async throws -> Data {
        let ctx = LinkContext(
            baseURL: baseURL,
            profileName: profileName.isEmpty ? "default" : profileName,
            sessionId: sessionId
        )
        guard let resolvedURL = LinkResolver.resolve(urlString, context: ctx) else {
            throw HermesHTTPError.invalidURL
        }

        var req = URLRequest(url: resolvedURL, timeoutInterval: 25)
        req.httpMethod = "GET"
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if authMode == .bearerToken, !bearerToken.isEmpty,
           let baseHost = baseURL?.host?.lowercased(),
           let targetHost = resolvedURL.host?.lowercased(),
           baseHost == targetHost {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            req.setValue(bearerToken, forHTTPHeaderField: "X-Hermes-Session-Token")
        }
        let (data, _) = try await perform(req)
        return data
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
            let rowId: String
            if let idNum = row["id"] as? Int {
                rowId = "row-\(idNum)"
            } else if let idStr = row["id"] as? String {
                rowId = idStr
            } else {
                rowId = "row-\(idx)-\(UUID().uuidString.prefix(6))"
            }

            let parsedTimestamp: Date?
            if let ts = row["timestamp"] as? Double {
                parsedTimestamp = Date(timeIntervalSince1970: ts)
            } else if let tsStr = row["timestamp"] as? String, let ts = Double(tsStr) {
                parsedTimestamp = Date(timeIntervalSince1970: ts)
            } else {
                parsedTimestamp = nil
            }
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
                    } else if Self.looksLikeUnifiedDiff(contentText) {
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
                if contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && extractedImages.isEmpty {
                    continue
                }
                lastUserTimestamp = parsedTimestamp
                result.append(ChatMessage(
                    id: rowId,
                    role: .user,
                    text: contentText,
                    timestamp: timestamp,
                    images: extractedImages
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
                        argsSummary: compactArgsSummary(argsStr),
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
                    durationSeconds: computedDuration
                ))
            }
        }

        return result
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
            if let dlURL = LinkResolver.buildHermesDownloadURL(fsPath: path, context: linkContext) {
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

    static func looksLikeUnifiedDiff(_ text: String) -> Bool {
        guard text.count >= 24 else { return false }
        let hasHunk = text.contains("\n@@ ") || text.hasPrefix("@@ ")
        let hasHeader = (text.contains("--- ") && text.contains("+++ ")) || text.contains("diff --git ")
        return hasHunk && hasHeader
    }

    static func compactArgsSummary(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let data = trimmed.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let preferredKeys = ["command", "description", "path", "file_path", "question", "query", "url", "pattern", "message", "code"]
            for key in preferredKeys {
                if let val = dict[key] as? String, !val.isEmpty {
                    let oneLine = val.replacingOccurrences(of: "\n", with: " ")
                    return String(oneLine.prefix(72))
                }
            }
            let pairs = dict.prefix(2).map { "\($0.key)=\(String(describing: $0.value).prefix(28))" }
            return pairs.joined(separator: ", ")
        }
        return String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(72))
    }
}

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

final class HermesHTTPClient {
    let session: URLSession
    private(set) var baseURL: URL?
    private(set) var authMode: ServerAuthMode = .password
    private(set) var bearerToken: String = ""
    private(set) var profileName: String = ""

    init() {
        let config = URLSessionConfiguration.ephemeral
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

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard let base = baseURL else { throw HermesHTTPError.invalidURL }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        components?.path = basePath + (path.hasPrefix("/") ? path : "/" + path)
        var allItems = queryItems
        if !profileName.isEmpty && !allItems.contains(where: { $0.name == "profile" }) {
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
        timeout: TimeInterval = 20
    ) throws -> URLRequest {
        let url = try makeURL(path: path, queryItems: queryItems)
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
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw HermesHTTPError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw HermesHTTPError.networkError("无效的 HTTP 响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw HermesHTTPError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.extractErrorDetail(from: data)
            throw HermesHTTPError.httpStatus(http.statusCode, detail)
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

    func checkHealth(overrideBaseURL: URL? = nil) async throws -> (HealthResponse, Int) {
        let targetBase = overrideBaseURL ?? baseURL
        guard let base = targetBase else { throw HermesHTTPError.invalidURL }
        let url = base.appendingPathComponent("api/health")
        var req = URLRequest(url: url, timeoutInterval: 8)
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
        let req = try makeRequest(path: "/api/auth/providers", timeout: 10)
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
            timeout: 15
        )
        _ = try await perform(req)
    }

    func checkMe() async throws -> AuthMeResponse {
        let req = try makeRequest(path: "/api/auth/me", timeout: 10)
        let (data, _) = try await perform(req)
        return try JSONDecoder().decode(AuthMeResponse.self, from: data)
    }

    func mintWSTicket() async throws -> String {
        let req = try makeRequest(path: "/api/auth/ws-ticket", method: "POST", timeout: 10)
        let (data, _) = try await perform(req)
        let decoded = try JSONDecoder().decode(WSTicketResponse.self, from: data)
        return decoded.ticket
    }

    // MARK: - Sessions

    func fetchSessions(archived: String = "exclude", limit: Int = 80, offset: Int = 0) async throws -> [SessionSummary] {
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

    func fetchSessionMessages(sessionId: String, limit: Int = 300) async throws -> [ChatMessage] {
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let req = try makeRequest(
            path: "/api/sessions/\(encodedId)/messages",
            queryItems: [
                URLQueryItem(name: "limit", value: "\(limit)"),
                URLQueryItem(name: "order", value: "latest"),
                URLQueryItem(name: "inline_images", value: "false")
            ]
        )
        let (data, _) = try await perform(req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMessages = root["messages"] as? [[String: Any]] else {
            return []
        }
        return Self.parseTranscriptRows(rawMessages)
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

    // MARK: - Cron Jobs

    func fetchCronJobs() async throws -> [CronJobItem] {
        let req = try makeRequest(path: "/api/cron/jobs")
        let (data, _) = try await perform(req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let arr = (root["jobs"] as? [[String: Any]]) ?? []
        return arr.compactMap { dict -> CronJobItem? in
            guard let id = dict["id"] as? String else { return nil }
            let name = (dict["name"] as? String) ?? (dict["title"] as? String) ?? id
            let schedule = (dict["schedule_display"] as? String)
                ?? (dict["schedule"] as? String)
                ?? (dict["cron"] as? String)
                ?? "定时任务"
            let prompt = (dict["prompt"] as? String) ?? ""
            let paused = (dict["paused"] as? Bool) ?? false
            let enabled = (dict["enabled"] as? Bool) ?? !paused
            let lastRun = dict["last_run_at"] as? Double
            let nextRun = dict["next_run_at"] as? Double
            let lastStatus = dict["last_status"] as? String
            return CronJobItem(
                id: id,
                name: name,
                schedule: schedule,
                prompt: prompt,
                enabled: enabled,
                paused: paused,
                lastRunAt: lastRun,
                nextRunAt: nextRun,
                lastStatus: lastStatus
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

    // MARK: - Transcript Parser (Matches Hermes Stored Messages)

    static func parseTranscriptRows(_ rows: [[String: Any]]) -> [ChatMessage] {
        var result: [ChatMessage] = []
        var toolIndexById: [String: (msgIdx: Int, toolIdx: Int)] = [:]

        for (idx, row) in rows.enumerated() {
            let roleStr = (row["role"] as? String ?? "").lowercased()
            let rowId: String
            if let idNum = row["id"] as? Int {
                rowId = "row-\(idNum)"
            } else if let idStr = row["id"] as? String {
                rowId = idStr
            } else {
                rowId = "row-\(idx)-\(UUID().uuidString.prefix(6))"
            }

            let timestamp: Date
            if let ts = row["timestamp"] as? Double {
                timestamp = Date(timeIntervalSince1970: ts)
            } else if let tsStr = row["timestamp"] as? String, let ts = Double(tsStr) {
                timestamp = Date(timeIntervalSince1970: ts)
            } else {
                timestamp = Date()
            }

            let contentText = extractContentText(row["content"])
            let reasoningText = (row["reasoning"] as? String) ?? (row["thinking"] as? String) ?? ""

            if roleStr == "tool" {
                let callId = (row["tool_call_id"] as? String) ?? ""
                if let loc = toolIndexById[callId], loc.msgIdx < result.count, loc.toolIdx < result[loc.msgIdx].toolCalls.count {
                    result[loc.msgIdx].toolCalls[loc.toolIdx].status = .completed
                    result[loc.msgIdx].toolCalls[loc.toolIdx].resultText = contentText
                }
                continue
            }

            if roleStr == "system" {
                continue
            }

            if roleStr == "user" {
                if contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                result.append(ChatMessage(
                    id: rowId,
                    role: .user,
                    text: contentText,
                    timestamp: timestamp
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
                    let summary = compactArgsSummary(argsStr)
                    tools.append(ToolCallItem(
                        id: callId,
                        name: name,
                        argsSummary: summary,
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

            // Merge consecutive assistant tool-only turns cleanly into the same bubble if previous was assistant with tools
            if let last = result.last, last.role == .assistant && last.text.isEmpty && !last.toolCalls.isEmpty && (!tools.isEmpty || !contentText.isEmpty) {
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
            } else {
                let msgIdx = result.count
                for (tIdx, tool) in tools.enumerated() {
                    toolIndexById[tool.id] = (msgIdx, tIdx)
                }
                if contentText.isEmpty && tools.isEmpty && reasoningText.isEmpty { continue }
                result.append(ChatMessage(
                    id: rowId,
                    role: .assistant,
                    text: contentText,
                    reasoning: reasoningText,
                    toolCalls: tools,
                    timestamp: timestamp
                ))
            }
        }

        return result
    }

    static func extractContentText(_ raw: Any?) -> String {
        if let str = raw as? String { return str }
        if let parts = raw as? [[String: Any]] {
            var chunks: [String] = []
            for part in parts {
                if let text = part["text"] as? String {
                    chunks.append(text)
                } else if (part["type"] as? String) == "image_url" {
                    chunks.append("[图片]")
                }
            }
            return chunks.joined(separator: "\n")
        }
        return ""
    }

    static func compactArgsSummary(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let data = trimmed.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let preferredKeys = ["command", "path", "file_path", "query", "url", "pattern", "message"]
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

import Foundation

enum HermesWSError: LocalizedError {
    case notConnected
    case invalidURL
    case rpcError(Int, String)
    case timeout(String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case .notConnected: return "WebSocket 未连接"
        case .invalidURL: return "WebSocket 地址无效"
        case .rpcError(let code, let msg): return "RPC 错误 (\(code)): \(msg)"
        case .timeout(let method): return "请求超时: \(method)"
        case .disconnected: return "连接已断开"
        }
    }
}

final class HermesWebSocketClient: NSObject, URLSessionWebSocketDelegate {
    private var urlSession: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    private var nextRequestId: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private let lock = NSLock()
    private var isPausedForBackground: Bool = false
    private var consecutivePingFailures: Int = 0

    private(set) var isConnected: Bool = false

    // Callbacks
    var onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)?
    var onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)?
    var onDisconnect: ((_ error: Error?) -> Void)?
    var onLatencyMeasured: ((_ ms: Int) -> Void)?

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        // Avoid iOS 60s default idle request timeout dropping long-lived WebSockets
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func connect(baseURL: URL, ticket: String?, bearerToken: String?) throws {
        disconnect(notify: false)

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HermesWSError.invalidURL
        }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        comps.path = comps.path + "/api/ws"
        var q: [URLQueryItem] = []
        if let ticket = ticket, !ticket.isEmpty {
            q.append(URLQueryItem(name: "ticket", value: ticket))
        } else if let token = bearerToken, !token.isEmpty {
            q.append(URLQueryItem(name: "token", value: token))
        }
        if !q.isEmpty {
            comps.queryItems = q
        }
        guard let wsURL = comps.url else {
            throw HermesWSError.invalidURL
        }

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 300
        if let scheme = baseURL.scheme, let host = baseURL.host {
            let portPart = baseURL.port.map { ":\($0)" } ?? ""
            request.setValue("\(scheme)://\(host)\(portPart)", forHTTPHeaderField: "Origin")
        }
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let task = urlSession.webSocketTask(with: request)
        // iOS 15 default is 1 MB; large snapshots/tool outputs overflow and emit close 1005
        task.maximumMessageSize = 32 * 1024 * 1024
        self.webSocketTask = task
        self.consecutivePingFailures = 0
        self.isConnected = true
        task.resume()
        startReceiveLoop(for: task)
        startHeartbeatLoop(for: task)
    }

    func disconnect(notify: Bool = false) {
        let wasActive = isConnected || webSocketTask != nil
        isConnected = false
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        let task = webSocketTask
        webSocketTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        failAllPending(HermesWSError.disconnected)
        if notify && wasActive {
            onDisconnect?(nil)
        }
    }

    func setPausedForBackground(_ paused: Bool) {
        isPausedForBackground = paused
        if paused {
            pingTask?.cancel()
            pingTask = nil
        } else if isConnected, let task = webSocketTask {
            consecutivePingFailures = 0
            startHeartbeatLoop(for: task)
        }
    }

    private func triggerTaskDisconnect(for task: URLSessionWebSocketTask, error: Error?) {
        guard webSocketTask === task else { return }
        isConnected = false
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask = nil
        task.cancel(with: .goingAway, reason: nil)
        failAllPending(error ?? HermesWSError.disconnected)
        onDisconnect?(error)
    }

    // MARK: - JSON-RPC 2.0 Request

    func request(method: String, params: [String: Any] = [:], timeoutSeconds: Double = 30) async throws -> [String: Any] {
        guard isConnected, let task = webSocketTask else {
            throw HermesWSError.notConnected
        }

        let reqId: Int = {
            lock.lock()
            defer { lock.unlock() }
            let current = nextRequestId
            nextRequestId += 1
            return current
        }()

        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": params
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw HermesWSError.rpcError(-32700, "JSON 编码失败")
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pendingRequests[reqId] = continuation
            lock.unlock()

            task.send(.string(text)) { [weak self] error in
                if let error = error {
                    self?.resumePending(id: reqId, with: .failure(error))
                }
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.resumePending(id: reqId, with: .failure(HermesWSError.timeout(method)))
            }
        }
    }

    // MARK: - Reply to Server -> Client Requests

    func respondToServerRequest(rpcId: AnyCodableValue, result: [String: Any]) async {
        guard isConnected, let task = webSocketTask else { return }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId.rawFoundation,
            "result": result
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        try? await task.send(.string(text))
    }

    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {
        guard isConnected, let task = webSocketTask else { return }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId.rawFoundation,
            "error": ["code": code, "message": message]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        try? await task.send(.string(text))
    }

    // MARK: - Receive Loop & 2-Second Continuous Liveness/Latency Probe

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self = self else { return }
                    switch message {
                    case .string(let text):
                        self.handleIncomingText(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleIncomingText(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    self?.triggerTaskDisconnect(for: task, error: error)
                    return
                }
            }
        }
    }

    private func startHeartbeatLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, self.isConnected, self.webSocketTask === task else { return }
                if !self.isPausedForBackground {
                    let start = CFAbsoluteTimeGetCurrent()
                    do {
                        _ = try await self.request(method: "gateway.ping", params: [:], timeoutSeconds: 4)
                        let ms = max(1, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded()))
                        self.consecutivePingFailures = 0
                        self.onLatencyMeasured?(ms)
                    } catch {
                        guard self.webSocketTask === task else { return }
                        self.consecutivePingFailures += 1
                        if self.consecutivePingFailures >= 3 {
                            self.triggerTaskDisconnect(for: task, error: HermesWSError.timeout("gateway.ping"))
                            return
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let hasMethod = json["method"] as? String
        let rawId = json["id"]

        // 1. Server -> Client Request (has BOTH method and id)
        if let method = hasMethod, let rawId = rawId, !(rawId is NSNull) {
            let params = (json["params"] as? [String: Any]) ?? [:]
            onServerRequest?(AnyCodableValue.from(rawId), method, params)
            return
        }

        // 2. Notification / Event (has method, no id)
        if let method = hasMethod {
            if method == "event", let params = json["params"] as? [String: Any] {
                let eventType = (params["type"] as? String) ?? (params["event"] as? String) ?? ""
                let payload = (params["payload"] as? [String: Any]) ?? [:]
                let sessionId = (params["session_id"] as? String) ?? (payload["session_id"] as? String)
                let execGen = (params["execution_generation"] as? Int) ?? (payload["execution_generation"] as? Int)
                if !eventType.isEmpty {
                    onEvent?(eventType, sessionId, execGen, payload)
                }
            }
            return
        }

        // 3. Response to Client -> Server Request (has id, result/error)
        if let idInt = rawId as? Int {
            if let errorObj = json["error"] as? [String: Any] {
                let code = (errorObj["code"] as? Int) ?? -1
                var msg = (errorObj["message"] as? String) ?? "未知错误"
                if let errData = errorObj["data"] as? [String: Any],
                   let detail = errData["detail"] as? String ?? errData["reason"] as? String, !detail.isEmpty {
                    msg += " (\(detail))"
                }
                resumePending(id: idInt, with: .failure(HermesWSError.rpcError(code, msg)))
            } else {
                let result = (json["result"] as? [String: Any]) ?? [:]
                resumePending(id: idInt, with: .success(result))
            }
        }
    }

    private func resumePending(id: Int, with result: Result<[String: Any], Error>) {
        lock.lock()
        let continuation = pendingRequests.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func failAllPending(_ error: Error) {
        lock.lock()
        let all = pendingRequests
        pendingRequests.removeAll()
        lock.unlock()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        triggerTaskDisconnect(for: webSocketTask, error: HermesWSError.disconnected)
    }
}

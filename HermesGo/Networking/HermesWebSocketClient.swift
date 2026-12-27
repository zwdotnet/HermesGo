import AgentAppCore
import Foundation
import Network

struct HermesRPCErrorMeta: Equatable {
    let reason: String?
    let field: String?
    let fields: [String]?
    let detail: String?
    let revision: Int?
    let executionGeneration: Int?
}

enum HermesWSError: LocalizedError {
    case notConnected
    case invalidURL
    case rpcError(Int, String, HermesRPCErrorMeta? = nil)
    case timeout(String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case .notConnected: return "WebSocket 未连接"
        case .invalidURL: return "WebSocket 地址无效"
        case .rpcError(let code, let msg, _): return "RPC 错误 (\(code)): \(msg)"
        case .timeout(let method): return "请求超时: \(method)"
        case .disconnected: return "连接已断开"
        }
    }

    var rpcCode: Int? {
        if case .rpcError(let code, _, _) = self { return code }
        return nil
    }

    var rpcMeta: HermesRPCErrorMeta? {
        if case .rpcError(_, _, let meta) = self { return meta }
        return nil
    }
}

final class HermesWebSocketClient: NSObject, URLSessionWebSocketDelegate {
    private var urlSession: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTimer: DispatchSourceTimer?
    private let heartbeatQueue = DispatchQueue(label: "dev.hermesgo.ws.heartbeat", qos: .userInitiated)
    private let delegateQueue: OperationQueue

    private struct PendingRPC {
        let continuation: CheckedContinuation<[String: Any], Error>
        let timeoutTask: Task<Void, Never>
    }

    private struct PendingHandshake {
        let task: URLSessionWebSocketTask
        let continuation: CheckedContinuation<Void, Error>
        let timeoutTimer: DispatchSourceTimer
    }

    private var nextRequestId: Int = 1
    private var pendingRequests: [Int: PendingRPC] = [:]
    private var pendingHandshake: PendingHandshake?
    private let lock = NSLock()
    private var _isConnected: Bool = false
    private var isPausedForBackground: Bool = false
    private var prefersRealtimePing: Bool = false
    private var activeHeartbeatIntervalSeconds: Int = 12
    private var lastAppKeepaliveUptimeNanos: UInt64 = 0
    private var isPingInFlight: Bool = false
    private var consecutivePingFailures: Int = 0

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isConnected
    }

    // Thread-safe lock-protected callbacks (mutated on MainActor, invoked from WS receive & heartbeat queues)
    private var _onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)?
    private var _onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)?
    private var _onDisconnect: ((_ error: Error?, _ reason: String) -> Void)?
    private var _onLatencyMeasured: ((_ ms: Int) -> Void)?
    private var _onPingSample: ((_ ok: Bool, _ rttMs: Int?, _ isAppLayer: Bool) -> Void)?

    var onEvent: ((_ type: String, _ sessionId: String?, _ executionGeneration: Int?, _ payload: [String: Any]) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEvent }
        set { lock.lock(); _onEvent = newValue; lock.unlock() }
    }

    var onServerRequest: ((_ rpcId: AnyCodableValue, _ method: String, _ params: [String: Any]) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onServerRequest }
        set { lock.lock(); _onServerRequest = newValue; lock.unlock() }
    }

    var onDisconnect: ((_ error: Error?, _ reason: String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onDisconnect }
        set { lock.lock(); _onDisconnect = newValue; lock.unlock() }
    }

    var onLatencyMeasured: ((_ ms: Int) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onLatencyMeasured }
        set { lock.lock(); _onLatencyMeasured = newValue; lock.unlock() }
    }

    var onPingSample: ((_ ok: Bool, _ rttMs: Int?, _ isAppLayer: Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onPingSample }
        set { lock.lock(); _onPingSample = newValue; lock.unlock() }
    }

    override init() {
        let q = OperationQueue()
        q.name = "dev.hermesgo.ws.delegate"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        self.delegateQueue = q
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.networkServiceType = .responsiveData
        // Avoid iOS 60s default idle request timeout dropping long-lived WebSockets
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 0
        self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: q)
    }

    func invalidate() {
        disconnect(notify: false)
        urlSession?.invalidateAndCancel()
    }

    func connect(
        baseURL: URL,
        ticket: String?,
        bearerToken: String?,
        handshakeTimeout: TimeInterval = 10
    ) async throws {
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

        let safeScheme = comps.scheme ?? "ws"
        let safeHost = comps.host ?? "unknown"
        let safePort = comps.port.map { ":\($0)" } ?? ""
        AppLogger.shared.net("WS", "connecting \(safeScheme)://\(safeHost)\(safePort)\(comps.path) auth=\(ticket != nil ? "ticket" : (bearerToken != nil ? "bearer" : "none"))")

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

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    task.cancel(with: .goingAway, reason: nil)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: self.heartbeatQueue)
                timer.schedule(deadline: .now() + max(1.0, handshakeTimeout))
                timer.setEventHandler { [weak self] in
                    self?.failPendingHandshake(for: task, error: HermesWSError.timeout("ws.handshake"))
                }

                self.lock.lock()
                self.webSocketTask = task
                self.consecutivePingFailures = 0
                self.lastAppKeepaliveUptimeNanos = 0
                self.isPingInFlight = false
                self._isConnected = false
                self.pendingHandshake = PendingHandshake(task: task, continuation: continuation, timeoutTimer: timer)
                self.lock.unlock()

                timer.resume()
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.failPendingHandshake(for: task, error: CancellationError())
        }
    }

    private func failPendingHandshake(for task: URLSessionWebSocketTask, error: Error) {
        lock.lock()
        guard let handshake = pendingHandshake, handshake.task === task else {
            lock.unlock()
            return
        }
        pendingHandshake = nil
        if webSocketTask === task {
            webSocketTask = nil
            _isConnected = false
        }
        lock.unlock()

        handshake.timeoutTimer.cancel()
        task.cancel(with: .goingAway, reason: nil)
        handshake.continuation.resume(throwing: error)
    }

    private func stopHeartbeatTimer() {
        lock.lock()
        let timer = heartbeatTimer
        heartbeatTimer = nil
        isPingInFlight = false
        lock.unlock()
        timer?.cancel()
    }

    func disconnect(notify: Bool = false) {
        lock.lock()
        let wasActive = _isConnected || webSocketTask != nil
        _isConnected = false
        let handshake = pendingHandshake
        pendingHandshake = nil
        let timer = heartbeatTimer
        heartbeatTimer = nil
        isPingInFlight = false
        consecutivePingFailures = 0
        let recv = receiveTask
        receiveTask = nil
        let task = webSocketTask
        webSocketTask = nil
        lock.unlock()

        handshake?.timeoutTimer.cancel()
        handshake?.continuation.resume(throwing: HermesWSError.disconnected)
        timer?.cancel()
        recv?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        failAllPending(HermesWSError.disconnected)
        if wasActive {
            AppLogger.shared.net("WS", "disconnected (local, notify=\(notify))")
        }
        if notify && wasActive {
            let cb = onDisconnect
            cb?(nil, "主动断开")
        }
    }

    func setPausedForBackground(_ paused: Bool) {
        lock.lock()
        isPausedForBackground = paused
        let connected = _isConnected
        let task = webSocketTask
        if !paused {
            consecutivePingFailures = 0
        }
        lock.unlock()

        if paused {
            stopHeartbeatTimer()
        } else if connected, let task = task {
            startHeartbeatLoop(for: task)
        }
    }

    /// Switches between 2s real-time ping (sidebar open, network report open, or turn streaming)
    /// and 12s battery-friendly idle ping (cellular radio RRC sleep friendly during quiet reading).
    func setRealtimePingPreferred(_ preferred: Bool) {
        let targetSeconds = preferred ? 2 : 12
        lock.lock()
        let changed = (prefersRealtimePing != preferred) || (activeHeartbeatIntervalSeconds != targetSeconds)
        prefersRealtimePing = preferred
        let shouldReschedule = changed && _isConnected && !isPausedForBackground
        let task = webSocketTask
        lock.unlock()

        if shouldReschedule, let task = task {
            startHeartbeatLoop(for: task)
        }
    }

    private func triggerTaskDisconnect(for task: URLSessionWebSocketTask, error: Error?, reason: String) {
        lock.lock()
        let isCurrent = (webSocketTask === task)
        var timer: DispatchSourceTimer?
        var recv: Task<Void, Never>?
        if isCurrent {
            _isConnected = false
            webSocketTask = nil
            timer = heartbeatTimer
            heartbeatTimer = nil
            isPingInFlight = false
            recv = receiveTask
            receiveTask = nil
        }
        lock.unlock()
        guard isCurrent else { return }

        timer?.cancel()
        recv?.cancel()
        task.cancel(with: .goingAway, reason: nil)
        let suffix: String
        if let desc = error?.localizedDescription, !desc.isEmpty, !reason.contains(desc) {
            suffix = " (\(desc))"
        } else {
            suffix = ""
        }
        AppLogger.shared.warn("WS", "dropped: \(reason)\(suffix)")
        failAllPending(error ?? HermesWSError.disconnected)
        let cb = onDisconnect
        cb?(error, reason)
    }

    // MARK: - Monotonic RTT Measurement (RFC 6455 Ping Control Frame)

    private static func elapsedMilliseconds(since startNanos: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        let diff = now >= startNanos ? (now - startNanos) : 0
        return max(1, Int((Double(diff) / 1_000_000.0).rounded()))
    }

    private func currentConnectedTask() -> URLSessionWebSocketTask? {
        lock.lock()
        defer { lock.unlock() }
        guard _isConnected else { return nil }
        return webSocketTask
    }

    func sendProtocolPing(timeoutSeconds: Double = 3.5) async throws -> Int {
        guard let task = currentConnectedTask() else {
            throw HermesWSError.notConnected
        }
        return try await sendProtocolPing(on: task, timeoutSeconds: timeoutSeconds)
    }

    private func sendProtocolPing(on task: URLSessionWebSocketTask, timeoutSeconds: Double) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            let stateLock = NSLock()
            var finished = false
            let start = DispatchTime.now().uptimeNanoseconds

            func finish(_ result: Result<Int, Error>) {
                stateLock.lock()
                if finished {
                    stateLock.unlock()
                    return
                }
                finished = true
                stateLock.unlock()
                continuation.resume(with: result)
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                timer.cancel()
                finish(.failure(HermesWSError.timeout("ws.ping")))
            }
            timer.resume()

            task.sendPing { error in
                let ms = Self.elapsedMilliseconds(since: start)
                timer.cancel()
                if let error = error {
                    finish(.failure(error))
                } else {
                    finish(.success(ms))
                }
            }
        }
    }

    func measureWSPing(samples: Int = 5, spacingMs: UInt64 = 120, timeoutSeconds: Double = 3.0) async throws -> [Int] {
        var results: [Int] = []
        for i in 0..<max(1, samples) {
            let ms = try await sendProtocolPing(timeoutSeconds: timeoutSeconds)
            results.append(ms)
            if spacingMs > 0 && i + 1 < samples {
                try? await Task.sleep(nanoseconds: spacingMs * 1_000_000)
            }
        }
        return results
    }

    func measureRPCPing(samples: Int = 5, spacingMs: UInt64 = 120, timeoutSeconds: Double = 4.0) async throws -> [Int] {
        var results: [Int] = []
        for i in 0..<max(1, samples) {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try await request(method: "gateway.ping", params: [:], timeoutSeconds: timeoutSeconds, quietLog: true)
            results.append(Self.elapsedMilliseconds(since: start))
            if spacingMs > 0 && i + 1 < samples {
                try? await Task.sleep(nanoseconds: spacingMs * 1_000_000)
            }
        }
        return results
    }

    /// Raw TCP handshake RTT via Network.framework (bypasses URLSession & WebSocket framing).
    static func measureDirectTCP(host: String, port: UInt16, samples: Int = 5, spacingMs: UInt64 = 120, timeoutSeconds: Double = 3.0) async throws -> [Int] {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw HermesWSError.invalidURL
        }
        let nwHost = NWEndpoint.Host(host)
        var results: [Int] = []
        for i in 0..<max(1, samples) {
            let ms = try await singleTCPHandshake(host: nwHost, port: nwPort, timeoutSeconds: timeoutSeconds)
            results.append(ms)
            if spacingMs > 0 && i + 1 < samples {
                try? await Task.sleep(nanoseconds: spacingMs * 1_000_000)
            }
        }
        return results
    }

    private final class ProbeOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private static func singleTCPHandshake(host: NWEndpoint.Host, port: NWEndpoint.Port, timeoutSeconds: Double) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = max(1, Int(ceil(timeoutSeconds)))
            let params = NWParameters(tls: nil, tcp: tcp)
            params.serviceClass = .responsiveData
            let conn = NWConnection(host: host, port: port, using: params)
            let once = ProbeOnceFlag()
            let q = DispatchQueue(label: "dev.hermesgo.tcp.probe", qos: .userInitiated)
            let start = DispatchTime.now().uptimeNanoseconds

            @Sendable func finish(_ result: Result<Int, Error>) {
                guard once.claim() else { return }
                conn.stateUpdateHandler = nil
                conn.cancel()
                continuation.resume(with: result)
            }

            let timer = DispatchSource.makeTimerSource(queue: q)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                timer.cancel()
                finish(.failure(HermesWSError.timeout("tcp.connect")))
            }
            timer.resume()

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let ms = elapsedMilliseconds(since: start)
                    timer.cancel()
                    finish(.success(ms))
                case .failed(let err):
                    timer.cancel()
                    finish(.failure(err))
                case .cancelled:
                    timer.cancel()
                    finish(.failure(HermesWSError.disconnected))
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
    }

    // MARK: - JSON-RPC 2.0 Request

    func request(method: String, params: [String: Any] = [:], timeoutSeconds: Double = 30, quietLog: Bool = false) async throws -> [String: Any] {
        guard let task = currentConnectedTask() else {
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

        let start = DispatchTime.now().uptimeNanoseconds
        if !quietLog {
            AppLogger.shared.rpc("WS", "-> #\(reqId) \(method) \(AppLogger.summarizeParams(params))")
        }

        do {
            let result: [String: Any] = try await withCheckedThrowingContinuation { continuation in
                let timeoutTask = Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.resumePending(id: reqId, with: .failure(HermesWSError.timeout(method)))
                }

                lock.lock()
                let stillConnected = _isConnected && (webSocketTask === task)
                if stillConnected {
                    pendingRequests[reqId] = PendingRPC(continuation: continuation, timeoutTask: timeoutTask)
                }
                lock.unlock()

                guard stillConnected else {
                    timeoutTask.cancel()
                    continuation.resume(throwing: HermesWSError.disconnected)
                    return
                }

                task.send(.string(text)) { [weak self] error in
                    if let error = error {
                        self?.resumePending(id: reqId, with: .failure(error))
                    }
                }
            }
            if !quietLog {
                let ms = Self.elapsedMilliseconds(since: start)
                AppLogger.shared.rpc("WS", "<- #\(reqId) \(method) ok (\(ms) ms) keys=[\(result.keys.sorted().joined(separator: ","))]")
            }
            return result
        } catch {
            let ms = Self.elapsedMilliseconds(since: start)
            if !quietLog {
                AppLogger.shared.error("WS", "<- #\(reqId) \(method) FAIL (\(ms) ms): \(error.localizedDescription)")
            }
            throw error
        }
    }

    // MARK: - Reply to Server -> Client Requests

    func respondToServerRequest(rpcId: AnyCodableValue, result: [String: Any]) async throws {
        guard let task = currentConnectedTask() else {
            throw HermesWSError.notConnected
        }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId.rawFoundation,
            "result": result
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw HermesWSError.rpcError(-32700, "JSON 编码失败")
        }
        AppLogger.shared.rpc("WS", "-> reply serverReq id=\(rpcId.stringValue ?? "?") ok")
        try await task.send(.string(text))
    }

    func respondErrorToServerRequest(rpcId: AnyCodableValue, code: Int, message: String) async {
        guard let task = currentConnectedTask() else { return }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId.rawFoundation,
            "error": ["code": code, "message": message]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        AppLogger.shared.rpc("WS", "-> reply serverReq id=\(rpcId.stringValue ?? "?") err=(\(code)) \(message)")
        try? await task.send(.string(text))
    }

    // MARK: - Receive Loop & 2-Second RFC 6455 Ping Loop (+ 30s App-Layer Keepalive)

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        let newTask = Task.detached(priority: .userInitiated) { [weak self] in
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
                    self?.triggerTaskDisconnect(for: task, error: error, reason: "receive 错误: \(error.localizedDescription)")
                    return
                }
            }
        }
        lock.lock()
        let prev = receiveTask
        receiveTask = newTask
        lock.unlock()
        prev?.cancel()
    }

    /// Adaptive 2.00s (active UI / streaming) or 12.00s (idle reading) DispatchSourceTimer on .userInitiated queue.
    private func startHeartbeatLoop(for task: URLSessionWebSocketTask) {
        stopHeartbeatTimer()
        lock.lock()
        let intervalSeconds = prefersRealtimePing ? 2 : 12
        activeHeartbeatIntervalSeconds = intervalSeconds
        lock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        let initialDelayMs = (intervalSeconds <= 2) ? 350 : 650
        timer.schedule(deadline: .now() + .milliseconds(initialDelayMs), repeating: .seconds(intervalSeconds), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            self?.runHeartbeatTick(for: task)
        }
        lock.lock()
        let prev = heartbeatTimer
        heartbeatTimer = timer
        lock.unlock()
        prev?.cancel()
        timer.resume()
    }

    private func runHeartbeatTick(for task: URLSessionWebSocketTask) {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        var shouldSendAppKeepalive = false
        lock.lock()
        if !_isConnected || isPausedForBackground || webSocketTask !== task || isPingInFlight {
            lock.unlock()
            return
        }
        isPingInFlight = true
        if lastAppKeepaliveUptimeNanos == 0 || (nowNanos >= lastAppKeepaliveUptimeNanos && nowNanos - lastAppKeepaliveUptimeNanos >= 30_000_000_000) {
            lastAppKeepaliveUptimeNanos = nowNanos
            shouldSendAppKeepalive = true
        }
        lock.unlock()

        let start = nowNanos
        let doneLock = NSLock()
        var done = false

        let timeout = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        timeout.schedule(deadline: .now() + 4.0)

        func finishPing(_ error: Error?) {
            doneLock.lock()
            if done {
                doneLock.unlock()
                return
            }
            done = true
            doneLock.unlock()
            timeout.cancel()

            let ms = Self.elapsedMilliseconds(since: start)
            lock.lock()
            isPingInFlight = false
            let stillCurrent = (_isConnected && webSocketTask === task)
            var failures = 0
            let latencyCB = _onLatencyMeasured
            let sampleCB = _onPingSample
            if stillCurrent {
                if error != nil {
                    consecutivePingFailures += 1
                    failures = consecutivePingFailures
                } else {
                    consecutivePingFailures = 0
                }
            }
            lock.unlock()
            guard stillCurrent else { return }

            if let error = error {
                AppLogger.shared.warn("Ping", "WS ping failed (\(failures)/3): \(error.localizedDescription)")
                sampleCB?(false, nil, false)
                if failures >= 3 {
                    triggerTaskDisconnect(for: task, error: HermesWSError.timeout("ws.ping"), reason: "连续 3 次 WS Ping 超时")
                }
            } else {
                if ms >= 120 {
                    AppLogger.shared.warn("Ping", "slow WS ping rtt=\(ms) ms")
                }
                latencyCB?(ms)
                sampleCB?(true, ms, false)
            }
        }

        timeout.setEventHandler { finishPing(HermesWSError.timeout("ws.ping")) }
        timeout.resume()
        task.sendPing { finishPing($0) }

        // Every ~30s elapsed uptime, send lightweight JSON-RPC gateway.ping to refresh app-layer activity
        if shouldSendAppKeepalive {
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self = self else { return }
                let rpcStart = DispatchTime.now().uptimeNanoseconds
                do {
                    _ = try await self.request(method: "gateway.ping", params: [:], timeoutSeconds: 6.0, quietLog: true)
                    let rpcMs = Self.elapsedMilliseconds(since: rpcStart)
                    if rpcMs >= 250 {
                        AppLogger.shared.warn("Ping", "slow gateway.ping rpcRtt=\(rpcMs) ms")
                    }
                    let sampleCB = self.onPingSample
                    sampleCB?(true, rpcMs, true)
                } catch {
                    AppLogger.shared.warn("Ping", "gateway.ping keepalive failed: \(error.localizedDescription)")
                    let sampleCB = self.onPingSample
                    sampleCB?(false, nil, true)
                }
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
            AppLogger.shared.rpc("WS", "<- serverReq \(method) id=\(rawId) \(AppLogger.summarizeParams(params))")
            let cb = onServerRequest
            cb?(AnyCodableValue.from(rawId), method, params)
            return
        }

        // 2. Notification / Event (has method, no id)
        if let method = hasMethod {
            if method == "event", let params = json["params"] as? [String: Any] {
                let eventType = (params["type"] as? String) ?? (params["event"] as? String) ?? ""
                var payload = (params["payload"] as? [String: Any]) ?? [:]
                let sessionId = (params["session_id"] as? String) ?? (payload["session_id"] as? String)
                let execGen = (params["execution_generation"] as? Int) ?? (payload["execution_generation"] as? Int)
                for correlationKey in ["admission_id", "user_submission_id", "submission_id", "input_id"] {
                    if payload[correlationKey] == nil,
                       let val = params[correlationKey] as? String,
                       !val.isEmpty {
                        payload[correlationKey] = val
                    }
                }
                if !eventType.isEmpty {
                    if eventType == "error" || eventType == "gateway.ready" || eventType == "message.start" || eventType == "message.complete" || eventType == "session.updated" {
                        AppLogger.shared.rpc("WS", "<- event \(eventType) sid=\(sessionId ?? "-") gen=\(execGen.map(String.init) ?? "-")")
                    }
                    let cb = onEvent
                    cb?(eventType, sessionId, execGen, payload)
                }
            }
            return
        }

        // 3. Response to Client -> Server Request (has id, result/error)
        if let idInt = rawId as? Int {
            if let errorObj = json["error"] as? [String: Any] {
                let code = (errorObj["code"] as? Int) ?? -1
                var msg = (errorObj["message"] as? String) ?? "未知错误"
                var meta: HermesRPCErrorMeta? = nil
                if let errData = errorObj["data"] as? [String: Any] {
                    let reason = errData["reason"] as? String
                    let field = errData["field"] as? String
                    let fields = errData["fields"] as? [String]
                    let detail = errData["detail"] as? String
                    let revision = errData["revision"] as? Int
                    let execGen = errData["execution_generation"] as? Int
                    meta = HermesRPCErrorMeta(
                        reason: reason,
                        field: field,
                        fields: fields,
                        detail: detail,
                        revision: revision,
                        executionGeneration: execGen
                    )
                    var parts: [String] = []
                    if let fields = fields, !fields.isEmpty {
                        parts.append("fields: \(fields.joined(separator: ", "))")
                    } else if let field = field, !field.isEmpty {
                        parts.append("field: \(field)")
                    }
                    if let detail = detail, !detail.isEmpty {
                        parts.append(detail)
                    } else if let reason = reason, !reason.isEmpty, reason != msg {
                        parts.append(reason)
                    }
                    if !parts.isEmpty {
                        msg += " [\(parts.joined(separator: "; "))]"
                    }
                    if let rawData = try? JSONSerialization.data(withJSONObject: errData),
                       let rawStr = String(data: rawData, encoding: .utf8) {
                        AppLogger.shared.error("WS", "rpc error #\(idInt) code=\(code) data=\(rawStr)")
                    }
                }
                resumePending(id: idInt, with: .failure(HermesWSError.rpcError(code, msg, meta)))
            } else {
                let result = (json["result"] as? [String: Any]) ?? [:]
                resumePending(id: idInt, with: .success(result))
            }
        }
    }

    private func resumePending(id: Int, with result: Result<[String: Any], Error>) {
        lock.lock()
        let pending = pendingRequests.removeValue(forKey: id)
        lock.unlock()
        pending?.timeoutTask.cancel()
        pending?.continuation.resume(with: result)
    }

    private func failAllPending(_ error: Error) {
        lock.lock()
        let all = pendingRequests
        pendingRequests.removeAll()
        lock.unlock()
        for (_, pending) in all {
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    // MARK: - URLSessionWebSocketDelegate & URLSessionTaskDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.lock()
        guard self.webSocketTask === webSocketTask else {
            lock.unlock()
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return
        }
        let handshake = pendingHandshake
        pendingHandshake = nil
        _isConnected = true
        consecutivePingFailures = 0
        lastAppKeepaliveUptimeNanos = 0
        isPingInFlight = false
        let startHeartbeat = !isPausedForBackground
        lock.unlock()

        handshake?.timeoutTimer.cancel()
        AppLogger.shared.net("WS", "opened (protocol=\(`protocol` ?? "none"))")
        startReceiveLoop(for: webSocketTask)
        if startHeartbeat {
            startHeartbeatLoop(for: webSocketTask)
        }
        handshake?.continuation.resume(returning: ())
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        failPendingHandshake(
            for: webSocketTask,
            error: HermesWSError.disconnected
        )
        triggerTaskDisconnect(
            for: webSocketTask,
            error: HermesWSError.disconnected,
            reason: "服务端关闭 code=\(closeCode.rawValue)" + (reasonStr.isEmpty ? "" : " (\(reasonStr))")
        )
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let wsTask = task as? URLSessionWebSocketTask else { return }
        let effectiveError = error ?? HermesWSError.disconnected
        lock.lock()
        let isPending = (pendingHandshake?.task === wsTask)
        lock.unlock()
        if isPending {
            AppLogger.shared.warn("WS", "handshake failed: \(effectiveError.localizedDescription)")
            failPendingHandshake(for: wsTask, error: effectiveError)
        } else {
            triggerTaskDisconnect(
                for: wsTask,
                error: effectiveError,
                reason: "连接中断: \(effectiveError.localizedDescription)"
            )
        }
    }
}

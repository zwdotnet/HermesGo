import Foundation
import SwiftUI

// MARK: - Log Level

public enum AppLogLevel: String, CaseIterable, Identifiable {
    case info = "INFO"
    case net = "NET"
    case rpc = "RPC"
    case warn = "WARN"
    case error = "ERROR"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .info: return "信息"
        case .net: return "网络"
        case .rpc: return "RPC"
        case .warn: return "警告"
        case .error: return "错误"
        }
    }
}

// MARK: - Rotating File-Backed Diagnostic Logger

public final class AppLogger {
    public static let shared = AppLogger()

    private let queue = DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).logger", qos: .utility)
    private let maxFileBytes: UInt64 = 1_024 * 1_024 // 1 MB active + 1 MB backup
    private let fileManager = FileManager.default
    private let timestampFormatter: DateFormatter

    public let logsDirectoryURL: URL
    public let activeLogURL: URL
    public let backupLogURL: URL

    private var memoryLines: [String] = []
    private let maxMemoryLines = 600
    private let demoLock = NSLock()
    private var _isDemoMode: Bool = false
    public var isDemoMode: Bool {
        get {
            demoLock.lock()
            defer { demoLock.unlock() }
            return _isDemoMode
        }
        set {
            demoLock.lock()
            _isDemoMode = newValue
            demoLock.unlock()
        }
    }

    private init() {
        AgentAppIdentity.markStorageInitialized()
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let logFile = AgentAppIdentity.current.logFileName
        self.logsDirectoryURL = docs.appendingPathComponent("Logs", isDirectory: true)
        self.activeLogURL = logsDirectoryURL.appendingPathComponent(logFile)
        self.backupLogURL = logsDirectoryURL.appendingPathComponent("\(logFile).1")

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.timestampFormatter = df

        try? fileManager.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)
        self.memoryLines = Self.readTailLines(from: activeLogURL, maxBytes: 48 * 1024, maxLines: 250)
    }

    public var exactFilePath: String {
        activeLogURL.path
    }

    public var relativeDisplayPath: String {
        "Documents/Logs/\(AgentAppIdentity.current.logFileName)"
    }

    public func log(_ level: AppLogLevel, _ category: String, _ message: String) {
        let sanitized = Self.redactSecrets(message)
        let now = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            let ts = self.timestampFormatter.string(from: now)
            let singleLine = sanitized.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " \\n ")
            let line = "[\(ts)] [\(level.rawValue)] [\(category)] \(singleLine)"

            self.memoryLines.append(line)
            if self.memoryLines.count > self.maxMemoryLines {
                self.memoryLines.removeFirst(self.memoryLines.count - self.maxMemoryLines)
            }

            guard !self.isDemoMode else { return }
            self.appendLineToDisk(line + "\n")
        }
    }

    public func info(_ category: String, _ message: String) { log(.info, category, message) }
    public func net(_ category: String, _ message: String) { log(.net, category, message) }
    public func rpc(_ category: String, _ message: String) { log(.rpc, category, message) }
    public func warn(_ category: String, _ message: String) { log(.warn, category, message) }
    public func error(_ category: String, _ message: String) { log(.error, category, message) }

    private func appendLineToDisk(_ lineWithNewline: String) {
        guard let data = lineWithNewline.data(using: .utf8) else { return }
        if !fileManager.fileExists(atPath: logsDirectoryURL.path) {
            try? fileManager.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: activeLogURL.path),
           let size = attrs[.size] as? UInt64,
           size + UInt64(data.count) > maxFileBytes {
            try? fileManager.removeItem(at: backupLogURL)
            try? fileManager.moveItem(at: activeLogURL, to: backupLogURL)
        }
        if !fileManager.fileExists(atPath: activeLogURL.path) {
            fileManager.createFile(atPath: activeLogURL.path, contents: data)
            return
        }
        if let handle = try? FileHandle(forWritingTo: activeLogURL) {
            defer { try? handle.close() }
            if #available(iOS 13.4, *) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                handle.seekToEndOfFile()
                handle.write(data)
            }
        }
    }

    public func readRecentLines(maxLines: Int = 500) -> [String] {
        queue.sync {
            if isDemoMode || memoryLines.count >= maxLines {
                return Array(memoryLines.suffix(maxLines))
            }
            var combined = Self.readTailLines(from: backupLogURL, maxBytes: 40 * 1024, maxLines: maxLines)
            combined.append(contentsOf: Self.readTailLines(from: activeLogURL, maxBytes: 140 * 1024, maxLines: maxLines))
            if combined.isEmpty {
                return Array(memoryLines.suffix(maxLines))
            }
            return Array(combined.suffix(maxLines))
        }
    }

    public func copyableTailText(maxLines: Int = 400) -> String {
        let header = "=== \(AgentAppIdentity.current.appName) Diagnostic Log (\(relativeDisplayPath)) ==="
        let lines = readRecentLines(maxLines: maxLines)
        return ([header] + lines).joined(separator: "\n")
    }

    public func exportFileURLs() -> [URL] {
        queue.sync {
            var urls: [URL] = []
            if fileManager.fileExists(atPath: activeLogURL.path) {
                urls.append(activeLogURL)
            }
            if fileManager.fileExists(atPath: backupLogURL.path) {
                urls.append(backupLogURL)
            }
            let metricsURL = NetworkMetricsStore.shared.metricsFileURL
            if fileManager.fileExists(atPath: metricsURL.path) {
                urls.append(metricsURL)
            }
            let crashURL = CrashDiagnostics.crashLogURL
            if fileManager.fileExists(atPath: crashURL.path) {
                urls.append(crashURL)
            }
            return urls
        }
    }

    public func totalSizeDescription() -> String {
        queue.sync {
            var total: UInt64 = 0
            for url in [activeLogURL, backupLogURL, NetworkMetricsStore.shared.metricsFileURL, CrashDiagnostics.crashLogURL] {
                if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? UInt64 {
                    total += size
                }
            }
            if total < 1024 { return "\(total) B" }
            if total < 1024 * 1024 { return String(format: "%.1f KB", Double(total) / 1024.0) }
            return String(format: "%.2f MB", Double(total) / (1024.0 * 1024.0))
        }
    }

    public func clearLogs() {
        queue.sync {
            memoryLines.removeAll()
            guard !isDemoMode else { return }
            try? fileManager.removeItem(at: activeLogURL)
            try? fileManager.removeItem(at: backupLogURL)
            try? fileManager.removeItem(at: CrashDiagnostics.crashLogURL)
        }
        info("Logger", "日志已清空")
    }

    public func seedDemoLines() {
        isDemoMode = true
        queue.sync {
            let base = Date()
            let appName = AgentAppIdentity.current.appName
            let items: [(Double, AppLogLevel, String, String)] = [
                (-180, .info, "App", "\(appName) \(AppVersion.fullDisplayString) started"),
                (-179.8, .net, "HTTP", "GET /api/health -> 200 (4 ms)"),
                (-179.6, .net, "HTTP", "POST /api/auth/ws-ticket -> 200 (3 ms)"),
                (-179.5, .net, "WS", "connecting ws://server.local/api/ws"),
                (-179.4, .net, "WS", "connected (protocol=none)"),
                (-179.3, .rpc, "WS", "-> client.capabilities keys=[client, server_requests]"),
                (-179.3, .rpc, "WS", "-> runtime.describe keys=[]"),
                (-179.1, .net, "HTTP", "GET /api/sessions -> 200 (8 ms, 4.2 KB)"),
                (-178.9, .rpc, "WS", "<- session.resume ok sid=local-8a2f... rev=12 gen=4 (210 ms)"),
                (-120.0, .net, "Ping", "WS probe ok rtt=3 ms channel=wifi"),
                (-42.5, .rpc, "WS", "-> prompt.submit sid=local-8a2f... submission_id=9c31... textLen=28"),
                (-42.3, .rpc, "WS", "<- prompt.submit ok status=admitted gen=5 (14 ms)"),
                (-18.2, .warn, "Ping", "slow WS probe rtt=118 ms channel=wifi"),
                (-12.0, .net, "Ping", "WS probe ok rtt=3 ms channel=wifi")
            ]
            memoryLines = items.map { offset, level, cat, msg in
                let ts = timestampFormatter.string(from: base.addingTimeInterval(offset))
                return "[\(ts)] [\(level.rawValue)] [\(cat)] \(msg)"
            }
        }
    }

    // MARK: - Formatting & Redaction

    public static func summarizeParams(_ params: [String: Any]) -> String {
        guard !params.isEmpty else { return "{}" }
        let sensitiveKeys: Set<String> = ["password", "api_key", "token", "secret", "ticket", "authorization", "cookie", "data_base64", "grant"]
        let parts = params.keys.sorted().map { key -> String in
            let lower = key.lowercased()
            if sensitiveKeys.contains(lower) || lower.contains("token") || lower.contains("secret") || lower.contains("password") {
                return "\(key)=[REDACTED]"
            }
            let val = params[key]
            if let s = val as? String {
                if key == "text" || key == "content" || key == "answer" || key == "api_text" {
                    return "\(key)=<\(s.count) chars>"
                }
                if s.hasPrefix("data:image/") {
                    return "\(key)=<data-uri \(s.count) chars>"
                }
                if s.count > 64 {
                    return "\(key)=\"\(s.prefix(48))...(\(s.count))\""
                }
                return "\(key)=\"\(s)\""
            }
            if let b = val as? Bool { return "\(key)=\(b)" }
            if let n = val as? NSNumber { return "\(key)=\(n)" }
            if let arr = val as? [Any] { return "\(key)=[\(arr.count) items]" }
            if let dict = val as? [String: Any] { return "\(key)={\(dict.keys.sorted().joined(separator: ","))}" }
            return "\(key)=<any>"
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    public static func redactSecrets(_ input: String) -> String {
        var text = input
        // 1. Query secrets: ?ticket=... or &token=...
        // 2. Authorization Bearer / Basic headers
        // 3. Quoted JSON / key-value strings (even when password/secret contains spaces or escaped quotes)
        // 4. HTTP header lines (Cookie, Set-Cookie, X-...-Token, Api-Key)
        // 5. Unquoted key=value or key: value pairs
        let patterns: [(pattern: String, template: String)] = [
            (#"(?i)([?&](?:ticket|token|api_key|apikey|key|secret|password|passwd)=)[^&\s\"']+"#, "$1[REDACTED]"),
            (#"(?i)((?:Authorization\s*[:=]\s*)?(?:Bearer|Basic)\s+)[A-Za-z0-9._\-~+/=]+"#, "$1[REDACTED]"),
            (#"(?i)("?(?:[a-z0-9_.\-]*?(?:password|passwd|api_key|apikey|token|secret|ticket|cookie))"?\s*[:=]\s*")([^"\\]*(?:\\.[^"\\]*)*)""#, "$1[REDACTED]\""),
            (#"(?i)(\b(?:Cookie|Set-Cookie|[A-Za-z0-9]+-(?:[A-Za-z0-9\-]*-)?(?:Token|Secret|Key|Ticket))\s*:\s*)[^\r\n\"',}]+"#, "$1[REDACTED]"),
            (#"(?i)("?(?:[a-z0-9_.\-]*?(?:password|passwd|api_key|apikey|token|secret|ticket))"?\s*[:=]\s*)(?!\[REDACTED\])[^",}\s\r\n]+"#, "$1[REDACTED]")
        ]
        for item in patterns {
            if let regex = try? NSRegularExpression(pattern: item.pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: item.template)
            }
        }
        if let dataUriRegex = try? NSRegularExpression(pattern: #"data:image/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]{32,}"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = dataUriRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "[data-uri-redacted]")
        }
        return text
    }

    private static func readTailLines(from url: URL, maxBytes: UInt64, maxLines: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let fileSize: UInt64
        if #available(iOS 13.4, *) {
            fileSize = (try? handle.seekToEnd()) ?? 0
        } else {
            fileSize = handle.seekToEndOfFile()
        }
        guard fileSize > 0 else { return [] }
        let offset = fileSize > maxBytes ? fileSize - maxBytes : 0
        if #available(iOS 13.4, *) {
            try? handle.seek(toOffset: offset)
        } else {
            handle.seek(toFileOffset: offset)
        }
        let data = handle.readDataToEndOfFile()
        guard let content = String(data: data, encoding: .utf8) else { return [] }
        var lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        if offset > 0 && !lines.isEmpty {
            lines.removeFirst() // drop partial leading line
        }
        return Array(lines.suffix(maxLines))
    }
}

// MARK: - Live Telemetry (Isolated ObservableObject so 2s pings never re-render chat views)

public enum NetworkChannelKind: String, Codable, CaseIterable {
    case wifi
    case cellular
    case cellularVPN = "cellular_vpn"
    case wired
    case other

    public var displayName: String {
        switch self {
        case .wifi: return "局域网 Wi-Fi"
        case .cellular: return "蜂窝流量"
        case .cellularVPN: return "蜂窝 (VPN)"
        case .wired: return "有线网络"
        case .other: return "VPN / 其他"
        }
    }

    public var shortName: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .cellular: return "蜂窝"
        case .cellularVPN: return "蜂窝 VPN"
        case .wired: return "有线"
        case .other: return "VPN/其他"
        }
    }

    public var iconName: String {
        switch self {
        case .wifi: return "wifi"
        case .cellular, .cellularVPN: return "antenna.radiowaves.left.and.right"
        case .wired: return "cable.connector"
        case .other: return "network"
        }
    }
}

public struct LiveDiagnosticResult: Equatable {
    public let measuredAt: Date
    public let wsSpacedSamples: [Int]
    public let wsSpacedError: String?
    public let wsBurstSamples: [Int]
    public let wsBurstError: String?
    public let rpcSpacedSamples: [Int]
    public let rpcSpacedError: String?
    public let tcpDirectSamples: [Int]
    public let tcpDirectError: String?

    public init(
        measuredAt: Date,
        wsSpacedSamples: [Int],
        wsSpacedError: String?,
        wsBurstSamples: [Int],
        wsBurstError: String?,
        rpcSpacedSamples: [Int],
        rpcSpacedError: String?,
        tcpDirectSamples: [Int],
        tcpDirectError: String?
    ) {
        self.measuredAt = measuredAt
        self.wsSpacedSamples = wsSpacedSamples
        self.wsSpacedError = wsSpacedError
        self.wsBurstSamples = wsBurstSamples
        self.wsBurstError = wsBurstError
        self.rpcSpacedSamples = rpcSpacedSamples
        self.rpcSpacedError = rpcSpacedError
        self.tcpDirectSamples = tcpDirectSamples
        self.tcpDirectError = tcpDirectError
    }

    public static func summaryStats(for samples: [Int]) -> (avg: Int, min: Int, max: Int, jitter: Int)? {
        guard !samples.isEmpty, let mn = samples.min(), let mx = samples.max() else { return nil }
        let avg = Int((Double(samples.reduce(0, +)) / Double(samples.count)).rounded())
        var jitter = 0
        if samples.count >= 2 {
            var diffSum = 0
            for i in 1..<samples.count { diffSum += abs(samples[i] - samples[i - 1]) }
            jitter = Int((Double(diffSum) / Double(samples.count - 1)).rounded())
        }
        return (avg, mn, mx, jitter)
    }

    public static func formatProbe(_ samples: [Int], error: String?, fallback: String = "未连接") -> String {
        guard let st = summaryStats(for: samples) else { return error ?? fallback }
        return "\(st.avg) ms (\(st.min)–\(st.max), 抖动\(st.jitter))"
    }
}

@MainActor
public final class NetworkTelemetry: ObservableObject {
    @Published public var latencyMs: Int?
    @Published public var lastRpcPingMs: Int?
    @Published public var channel: NetworkChannelKind = .wifi
    @Published public var isVPNActive: Bool = false
    @Published public var isNetworkSatisfied: Bool = true
    @Published public var reconnectCount: Int = 0
    @Published public var lastDisconnectReason: String?
    @Published public var lastErrorSummary: String?
    @Published public var recentSamples: [Int] = []
    @Published public var lastDiagnostic: LiveDiagnosticResult?
    @Published public var isRunningDiagnostic: Bool = false

    public init() {}

    public func recordSuccess(_ ms: Int) {
        if latencyMs != ms {
            latencyMs = ms
        }
        recentSamples.append(ms)
        if recentSamples.count > 30 {
            recentSamples.removeFirst(recentSamples.count - 30)
        }
    }

    public var currentJitterMs: Int? {
        guard recentSamples.count >= 2 else { return nil }
        var diffSum = 0
        for i in 1..<recentSamples.count {
            diffSum += abs(recentSamples[i] - recentSamples[i - 1])
        }
        return Int((Double(diffSum) / Double(recentSamples.count - 1)).rounded())
    }
}

// MARK: - Persistent Network Metrics Store (Status, RTT & Channel Only — No URLs or Content)

public struct NetworkProbeSample: Codable {
    public let ts: TimeInterval
    public let ok: Bool
    public let rttMs: Int?
    public let channel: String

    public init(ts: TimeInterval, ok: Bool, rttMs: Int?, channel: String) {
        self.ts = ts
        self.ok = ok
        self.rttMs = rttMs
        self.channel = channel
    }
}

public enum NetworkHealthGrade {
    case good
    case fluctuating
    case issue
    case empty

    public var label: String {
        switch self {
        case .good: return "正常"
        case .fluctuating: return "有波动"
        case .issue: return "有问题"
        case .empty: return "暂无数据"
        }
    }

    public var color: Color {
        switch self {
        case .good: return Color(hex: 0x22C55E)
        case .fluctuating: return Color(hex: 0xF59E0B)
        case .issue: return Color(hex: 0xEF4444)
        case .empty: return Color(hex: 0x8E8E93)
        }
    }
}

public struct DailyMetricBucket: Identifiable {
    public let id: String
    public let label: String
    public let total: Int
    public let success: Int

    public init(id: String, label: String, total: Int, success: Int) {
        self.id = id
        self.label = label
        self.total = total
        self.success = success
    }

    public var rate: Int {
        guard total > 0 else { return 0 }
        return Int((Double(success) * 100.0 / Double(total)).rounded())
    }
}

public struct ChannelMetricBucket: Identifiable {
    public let id: String
    public let channel: NetworkChannelKind
    public let total: Int
    public let success: Int
    public let avgMs: Int?

    public init(id: String, channel: NetworkChannelKind, total: Int, success: Int, avgMs: Int?) {
        self.id = id
        self.channel = channel
        self.total = total
        self.success = success
        self.avgMs = avgMs
    }

    public var rate: Int {
        guard total > 0 else { return 0 }
        return Int((Double(success) * 100.0 / Double(total)).rounded())
    }
}

public struct NetworkReportSummary {
    public let days: Int
    public let grade: NetworkHealthGrade
    public let headline: String
    public let dateRangeText: String
    public let totalCount: Int
    public let successCount: Int
    public let successRate: Int
    public let avgMs: Int?
    public let p50Ms: Int?
    public let p95Ms: Int?
    public let minMs: Int?
    public let maxMs: Int?
    public let jitterMs: Int?
    public let dailyBuckets: [DailyMetricBucket]
    public let channelBuckets: [ChannelMetricBucket]
    public let insights: [String]

    public init(
        days: Int,
        grade: NetworkHealthGrade,
        headline: String,
        dateRangeText: String,
        totalCount: Int,
        successCount: Int,
        successRate: Int,
        avgMs: Int?,
        p50Ms: Int?,
        p95Ms: Int?,
        minMs: Int?,
        maxMs: Int?,
        jitterMs: Int?,
        dailyBuckets: [DailyMetricBucket],
        channelBuckets: [ChannelMetricBucket],
        insights: [String]
    ) {
        self.days = days
        self.grade = grade
        self.headline = headline
        self.dateRangeText = dateRangeText
        self.totalCount = totalCount
        self.successCount = successCount
        self.successRate = successRate
        self.avgMs = avgMs
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.minMs = minMs
        self.maxMs = maxMs
        self.jitterMs = jitterMs
        self.dailyBuckets = dailyBuckets
        self.channelBuckets = channelBuckets
        self.insights = insights
    }
}

public final class NetworkMetricsStore {
    public static let shared = NetworkMetricsStore()

    private let queue = DispatchQueue(label: "\(AgentAppIdentity.current.subsystemPrefix).netmetrics", qos: .utility)
    private let fileManager = FileManager.default
    private let maxSamples = 12_000
    private let retentionSeconds: TimeInterval = 30 * 24 * 3600
    private var samples: [NetworkProbeSample] = []
    private var isDirty = false
    private var lastFlush: Date = .distantPast
    private let demoLock = NSLock()
    private var _isDemoMode: Bool = false
    public var isDemoMode: Bool {
        get {
            demoLock.lock()
            defer { demoLock.unlock() }
            return _isDemoMode
        }
        set {
            demoLock.lock()
            _isDemoMode = newValue
            demoLock.unlock()
        }
    }

    public let metricsFileURL: URL

    private init() {
        AgentAppIdentity.markStorageInitialized()
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.metricsFileURL = dir.appendingPathComponent("network-metrics.json")

        if let data = try? Data(contentsOf: metricsFileURL),
           let decoded = try? JSONDecoder().decode([NetworkProbeSample].self, from: data) {
            let cutoff = Date().timeIntervalSince1970 - retentionSeconds
            self.samples = decoded.filter { $0.ts >= cutoff }
        }
    }

    public func record(ok: Bool, rttMs: Int?, channel: NetworkChannelKind) {
        let now = Date()
        queue.async { [weak self] in
            guard let self = self, !self.isDemoMode else { return }
            self.samples.append(NetworkProbeSample(ts: now.timeIntervalSince1970, ok: ok, rttMs: rttMs, channel: channel.rawValue))
            if self.samples.count > self.maxSamples {
                let cutoff = now.timeIntervalSince1970 - self.retentionSeconds
                self.samples.removeAll(where: { $0.ts < cutoff })
                if self.samples.count > self.maxSamples {
                    // Thin out oldest half to keep both recent detail and 30-day span
                    let keepRecent = self.maxSamples / 2
                    let oldPart = self.samples.prefix(self.samples.count - keepRecent)
                    let thinnedOld = oldPart.enumerated().compactMap { $0.offset % 2 == 0 ? $0.element : nil }
                    self.samples = thinnedOld + self.samples.suffix(keepRecent)
                }
            }
            self.isDirty = true
            let elapsedSinceFlush = now.timeIntervalSince(self.lastFlush)
            if (!ok && elapsedSinceFlush >= 10) || elapsedSinceFlush >= 60 {
                self.flushLocked(now: now)
            }
        }
    }

    public func flush() {
        queue.async { [weak self] in
            guard let self = self, !self.isDemoMode, self.isDirty else { return }
            self.flushLocked(now: Date())
        }
    }

    private func flushLocked(now: Date) {
        guard let data = try? JSONEncoder().encode(samples) else { return }
        try? data.write(to: metricsFileURL, options: .atomic)
        isDirty = false
        lastFlush = now
    }

    public func clear() {
        queue.sync {
            samples.removeAll()
            isDirty = false
            guard !isDemoMode else { return }
            try? fileManager.removeItem(at: metricsFileURL)
        }
    }

    public func seedDemoSamples() {
        isDemoMode = true
        queue.sync {
            let now = Date().timeIntervalSince1970
            var seeded: [NetworkProbeSample] = []
            // Yesterday: 310 wifi samples, 100% ok, 2-8ms
            let yesterday = now - 20 * 3600
            for i in 0..<310 {
                let rtt = 2 + ((i * 7) % 6)
                seeded.append(NetworkProbeSample(ts: yesterday + Double(i * 10), ok: true, rttMs: rtt, channel: "wifi"))
            }
            // Today: 295 wifi + 10 cellular samples, 1 timeout + 1 spike
            let today = now - 3600
            for i in 0..<295 {
                if i == 142 {
                    seeded.append(NetworkProbeSample(ts: today + Double(i * 10), ok: false, rttMs: nil, channel: "wifi"))
                } else if i == 200 {
                    seeded.append(NetworkProbeSample(ts: today + Double(i * 10), ok: true, rttMs: 112, channel: "wifi"))
                } else {
                    let rtt = 2 + ((i * 5) % 5)
                    seeded.append(NetworkProbeSample(ts: today + Double(i * 10), ok: true, rttMs: rtt, channel: "wifi"))
                }
            }
            for i in 0..<10 {
                seeded.append(NetworkProbeSample(ts: today + 3000 + Double(i * 12), ok: true, rttMs: 36 + (i % 9), channel: "cellular_vpn"))
            }
            samples = seeded
        }
    }

    public func summary(days: Int) -> NetworkReportSummary {
        let now = Date()
        let cutoff = now.timeIntervalSince1970 - TimeInterval(days * 24 * 3600)
        let filtered: [NetworkProbeSample] = queue.sync {
            samples.filter { $0.ts >= cutoff }.sorted { $0.ts < $1.ts }
        }

        guard !filtered.isEmpty else {
            return NetworkReportSummary(
                days: days,
                grade: .empty,
                headline: "还没有足够的连接采样数据。",
                dateRangeText: "连接服务器后自动按需记录连接质量",
                totalCount: 0,
                successCount: 0,
                successRate: 0,
                avgMs: nil,
                p50Ms: nil,
                p95Ms: nil,
                minMs: nil,
                maxMs: nil,
                jitterMs: nil,
                dailyBuckets: [],
                channelBuckets: [],
                insights: ["保持 App 连接到 Agent 服务几秒后，即可查看成功率、延迟和抖动统计。"]
            )
        }

        let total = filtered.count
        let successes = filtered.filter { $0.ok }
        let successCount = successes.count
        let failCount = total - successCount
        let rate = Int((Double(successCount) * 100.0 / Double(total)).rounded())
        let rtts = successes.compactMap { $0.rttMs }
        let sortedRtts = rtts.sorted()
        let avgMs = rtts.isEmpty ? nil : Int((Double(rtts.reduce(0, +)) / Double(rtts.count)).rounded())
        let p50Ms: Int? = sortedRtts.isEmpty ? nil : sortedRtts[min(sortedRtts.count - 1, Int(Double(sortedRtts.count - 1) * 0.50))]
        let p95Ms: Int? = sortedRtts.isEmpty ? nil : sortedRtts[min(sortedRtts.count - 1, Int(Double(sortedRtts.count - 1) * 0.95))]
        let minMs = sortedRtts.first
        let maxMs = sortedRtts.last

        var jitterMs: Int? = nil
        if rtts.count >= 2 {
            var diffSum = 0
            for i in 1..<rtts.count {
                diffSum += abs(rtts[i] - rtts[i - 1])
            }
            jitterMs = Int((Double(diffSum) / Double(rtts.count - 1)).rounded())
        }

        // Daily buckets (cached thread-safe formatters)
        var dayMap: [String: (label: String, total: Int, success: Int)] = [:]
        var dayOrder: [String] = []
        for s in filtered {
            let d = Date(timeIntervalSince1970: s.ts)
            let key = SharedDateFormatters.dayKey(d)
            if dayMap[key] == nil {
                dayOrder.append(key)
                dayMap[key] = (SharedDateFormatters.monthDaySlash(d), 0, 0)
            }
            dayMap[key]?.total += 1
            if s.ok { dayMap[key]?.success += 1 }
        }
        let dailyBuckets = dayOrder.compactMap { key -> DailyMetricBucket? in
            guard let item = dayMap[key] else { return nil }
            return DailyMetricBucket(id: key, label: item.label, total: item.total, success: item.success)
        }

        // Channel buckets
        var chMap: [NetworkChannelKind: (total: Int, success: Int, rttSum: Int, rttCount: Int)] = [:]
        for s in filtered {
            let ch = NetworkChannelKind(rawValue: s.channel) ?? .other
            var cur = chMap[ch] ?? (0, 0, 0, 0)
            cur.total += 1
            if s.ok {
                cur.success += 1
                if let r = s.rttMs {
                    cur.rttSum += r
                    cur.rttCount += 1
                }
            }
            chMap[ch] = cur
        }
        let channelBuckets = NetworkChannelKind.allCases.compactMap { ch -> ChannelMetricBucket? in
            guard let cur = chMap[ch], cur.total > 0 else { return nil }
            let avg = cur.rttCount > 0 ? Int((Double(cur.rttSum) / Double(cur.rttCount)).rounded()) : nil
            return ChannelMetricBucket(id: ch.rawValue, channel: ch, total: cur.total, success: cur.success, avgMs: avg)
        }.sorted { $0.total > $1.total }

        let firstDate = Date(timeIntervalSince1970: filtered.first!.ts)
        let lastDate = Date(timeIntervalSince1970: filtered.last!.ts)
        let firstLabel = SharedDateFormatters.monthDaySlash(firstDate)
        let lastLabel = SharedDateFormatters.monthDaySlash(lastDate)
        let dateRange = firstLabel == lastLabel
            ? "数据范围 \(firstLabel) · 只统计 App 连接服务器时的采样"
            : "数据范围 \(firstLabel)–\(lastLabel) · 只统计 App 连接服务器时的采样"

        // Grade & headline
        let highSpikes = rtts.filter { $0 >= 100 }.count
        let grade: NetworkHealthGrade
        let headline: String
        if failCount >= 3 || (total >= 20 && rate < 97) {
            grade = .issue
            headline = "有 \(failCount) 次探测未应答，先确认服务器在线、网关服务运行正常或 VPN 连通。"
        } else if failCount > 0 || (jitterMs ?? 0) >= 25 || (avgMs ?? 0) >= 120 {
            grade = .fluctuating
            headline = failCount > 0
                ? "偶发 \(failCount) 次超时或波动，整体链路仍可用。"
                : "连接在线，但延迟存在一定波动（抖动 \(jitterMs ?? 0) ms）。"
        } else {
            grade = .good
            headline = "连接稳定顺畅，平均延迟 \(avgMs ?? 0) ms。"
        }

        // Insights
        var insights: [String] = []
        let cellCount = (chMap[.cellular]?.total ?? 0) + (chMap[.cellularVPN]?.total ?? 0)
        if cellCount > 0 {
            let cellSum = (chMap[.cellular]?.rttSum ?? 0) + (chMap[.cellularVPN]?.rttSum ?? 0)
            let cellRttN = (chMap[.cellular]?.rttCount ?? 0) + (chMap[.cellularVPN]?.rttCount ?? 0)
            let cellAvg = cellRttN > 0 ? Int((Double(cellSum) / Double(cellRttN)).rounded()) : 0
            insights.append("这段时间有 \(cellCount) 次在蜂窝流量下采样（平均 \(cellAvg) ms），外网走 VPN 回连延迟通常高于局域网。")
        }
        if highSpikes > 0 {
            insights.append("共有 \(highSpikes) 次探测延迟超过 100 ms（最高 \(maxMs ?? 0) ms），可点下方「立即探测」对比 WS 底层、RPC 与直连 TCP 耗时。")
        }
        if failCount > 0 {
            insights.append("出现 \(failCount) 次探测失败，多数与切后台挂起、Wi-Fi/流量切换或服务端瞬时繁忙有关。")
        }
        if insights.isEmpty {
            insights.append("近 \(days) 天采样全部正常，未检测到明显丢包或高延迟抖动。")
        }

        return NetworkReportSummary(
            days: days,
            grade: grade,
            headline: headline,
            dateRangeText: dateRange,
            totalCount: total,
            successCount: successCount,
            successRate: rate,
            avgMs: avgMs,
            p50Ms: p50Ms,
            p95Ms: p95Ms,
            minMs: minMs,
            maxMs: maxMs,
            jitterMs: jitterMs,
            dailyBuckets: dailyBuckets,
            channelBuckets: channelBuckets,
            insights: insights
        )
    }
}

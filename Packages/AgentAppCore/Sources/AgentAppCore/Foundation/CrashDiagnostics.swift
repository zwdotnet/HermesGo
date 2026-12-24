import Foundation
import MetricKit

// MARK: - Native Crash & Hang Diagnostics Collector (Documents/Logs/crash.log)

private var previousUncaughtExceptionHandler: NSUncaughtExceptionHandler?

private func agentCoreUncaughtExceptionHandler(_ exception: NSException) {
    let ts = SharedDateFormatters.monthDayTime(Date())
    let stack = exception.callStackSymbols.joined(separator: "\n")
    let appName = AgentAppIdentity.current.appName
    let report = """
    ========== UNCAUGHT EXCEPTION [\(ts)] ==========
    App: \(appName) \(AppVersion.fullDisplayString)
    Name: \(exception.name.rawValue)
    Reason: \(exception.reason ?? "unknown")
    Stack:
    \(stack)
    ================================================

    """
    CrashDiagnostics.appendSynchronously(report)
    previousUncaughtExceptionHandler?(exception)
}

/// Captures native NSException stacks and MetricKit crash/hang diagnostic payloads into `Documents/Logs/crash.log`,
/// automatically included when exporting logs from Settings or the Files app.
public final class CrashDiagnostics: NSObject, MXMetricManagerSubscriber {
    public static let shared = CrashDiagnostics()

    private static let maxCrashLogBytes: UInt64 = 512 * 1024
    private var installed: Bool = false

    public static var crashLogURL: URL {
        AppLogger.shared.logsDirectoryURL.appendingPathComponent("crash.log")
    }

    private override init() {
        super.init()
    }

    public func install(isDemoMode: Bool) {
        guard !isDemoMode, !installed else { return }
        installed = true

        previousUncaughtExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(agentCoreUncaughtExceptionHandler)
        MXMetricManager.shared.add(self)
        AppLogger.shared.info("Diagnostics", "Crash & MetricKit guard installed")
    }

    public static func appendSynchronously(_ text: String) {
        let sanitized = AppLogger.redactSecrets(text)
        guard let data = sanitized.data(using: .utf8) else { return }
        let fm = FileManager.default
        let dir = AppLogger.shared.logsDirectoryURL
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let url = crashLogURL
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64,
           size + UInt64(data.count) > maxCrashLogBytes {
            try? fm.removeItem(at: url)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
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

    // MARK: - MXMetricManagerSubscriber

    public func didReceive(_ payloads: [MXMetricPayload]) {
        // Metric summaries are not persisted to keep logs lean; diagnostic payloads carry crashes/hangs.
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        let ts = SharedDateFormatters.monthDayTime(Date())
        let appName = AgentAppIdentity.current.appName
        var chunks: [String] = []
        for payload in payloads {
            let crashCount = payload.crashDiagnostics?.count ?? 0
            let hangCount = payload.hangDiagnostics?.count ?? 0
            let cpuCount = payload.cpuExceptionDiagnostics?.count ?? 0
            let diskCount = payload.diskWriteExceptionDiagnostics?.count ?? 0
            guard crashCount + hangCount + cpuCount + diskCount > 0 else { continue }

            let jsonString = String(data: payload.jsonRepresentation(), encoding: .utf8) ?? "{}"
            let truncated = String(jsonString.prefix(16_000))
            chunks.append("""
            ========== METRICKIT DIAGNOSTIC [\(ts)] ==========
            App: \(appName) \(AppVersion.fullDisplayString)
            Counts: crash=\(crashCount) hang=\(hangCount) cpu=\(cpuCount) disk=\(diskCount)
            Payload:
            \(truncated)
            ==================================================

            """)
            AppLogger.shared.warn("Crash", "MetricKit captured diagnostics: crash=\(crashCount) hang=\(hangCount) cpu=\(cpuCount)")
        }
        if !chunks.isEmpty {
            Self.appendSynchronously(chunks.joined())
        }
    }
}

import AgentAppCore
import SwiftUI
import UIKit

private struct FileSharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

// MARK: - Modal Wrapper (opened by tapping the ping indicator in the sidebar drawer)

struct NetworkReportView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var telemetry: NetworkTelemetry
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentationMode) private var presentationMode

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
    }

    var body: some View {
        NavigationView {
            NetworkReportContentView()
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            Haptic.light()
                            presentationMode.wrappedValue.dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(theme.accent)
                        }
                        .accessibilityIdentifier("network_report_close")
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - Network Report Content (reused in Settings NavigationLink & modal sheet)

struct NetworkReportContentView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var telemetry: NetworkTelemetry
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedDays: Int = 7
    @State private var summary: NetworkReportSummary = NetworkMetricsStore.shared.summary(days: 7)
    @State private var sharePayload: FileSharePayload?

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
    }

    private var cardBackground: Color {
        theme.isDark ? Color(hex: 0x1A1B1F) : Color.white
    }

    var body: some View {
        ZStack {
            theme.groupedBackground.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    statusHeaderCard
                    overallStatsCard
                    insightsCard
                    if !summary.dailyBuckets.isEmpty {
                        dailyBreakdownCard
                    }
                    channelsCard
                    liveDiagnosticsCard

                    Text("这份报告只记状态、耗时与通道类型，不记地址与对话内容。")
                        .font(.system(size: 12.5))
                        .foregroundColor(theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle("网络报告")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadSummary() }
        .onChange(of: selectedDays) { _ in reloadSummary() }
        .onChange(of: telemetry.recentSamples.count) { _ in reloadSummary() }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.items)
        }
    }

    private func reloadSummary() {
        summary = NetworkMetricsStore.shared.summary(days: selectedDays)
    }

    // 1. Top Status Summary Card
    private var statusHeaderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(summary.grade.color)
                    .frame(width: 9, height: 9)
                Text(summary.grade.label)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(summary.grade.color)
                Spacer()
                HStack(spacing: 2) {
                    rangePill(title: "近 7 天", days: 7)
                    rangePill(title: "近 30 天", days: 30)
                }
                .padding(3)
                .background(
                    Capsule().fill(theme.isDark ? Color.white.opacity(0.08) : Color(hex: 0xF0F1F4))
                )
            }

            Text(summary.headline)
                .font(.system(size: 17.5, weight: .bold))
                .foregroundColor(theme.textPrimary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)

            Text(summary.dateRangeText)
                .font(.system(size: 13))
                .foregroundColor(theme.textSecondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    private func rangePill(title: String, days: Int) -> some View {
        let active = selectedDays == days
        return Button {
            Haptic.selection()
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedDays = days
            }
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                .foregroundColor(active ? theme.textPrimary : theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(active ? (theme.isDark ? Color(hex: 0x2C2D35) : Color.white) : Color.clear)
                )
                .shadow(color: active && !theme.isDark ? Color.black.opacity(0.06) : .clear, radius: 2, y: 1)
        }
        .buttonStyle(.plain)
    }

    // 2. Overall Success Rate & Latency Card
    private var overallStatsCard: some View {
        let rateColor = barColor(for: summary.successRate, hasData: summary.totalCount > 0)
        return VStack(alignment: .leading, spacing: 14) {
            Text("这段时间")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundColor(theme.textPrimary)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(summary.totalCount > 0 ? "\(summary.successRate)%" : "—")
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                    .foregroundColor(rateColor)
                Text("成功率")
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)
            }

            GeometryReader { geo in
                let fraction = summary.totalCount > 0 ? CGFloat(summary.successRate) / 100.0 : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(theme.isDark ? Color.white.opacity(0.08) : Color(hex: 0xECEEF2))
                    Capsule()
                        .fill(rateColor)
                        .frame(width: max(fraction > 0 ? 6 : 0, geo.size.width * fraction))
                }
            }
            .frame(height: 8)

            VStack(alignment: .leading, spacing: 8) {
                Text("成功 \(summary.successCount)/\(summary.totalCount) 次" + (summary.totalCount > 0 ? "（\(summary.successRate)%）" : ""))
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)

                let avgStr = summary.avgMs.map { "\($0) ms" } ?? "—"
                let minStr = summary.minMs.map { "\($0) ms" } ?? "—"
                let maxStr = summary.maxMs.map { "\($0) ms" } ?? "—"
                Text("平均 \(avgStr) · 最快 \(minStr) · 最慢 \(maxStr)")
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)

                let p50Str = summary.p50Ms.map { "\($0) ms" } ?? "—"
                let p95Str = summary.p95Ms.map { "\($0) ms" } ?? "—"
                Text("中位数(P50) \(p50Str) · P95 \(p95Str)")
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)

                let jitterStr = summary.jitterMs.map { "\($0) ms" } ?? "—"
                Text("抖动 \(jitterStr) · 本次启动重连 \(telemetry.reconnectCount) 次")
                    .font(.system(size: 14.5))
                    .foregroundColor(theme.textSecondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    // 3. Insights Card
    private var insightsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("从数据看")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundColor(theme.textPrimary)

            ForEach(Array(summary.insights.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 8) {
                    Text("·")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(theme.textSecondary)
                    Text(line)
                        .font(.system(size: 14.5))
                        .foregroundColor(theme.textPrimary.opacity(0.9))
                        .lineSpacing(4.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let reason = telemetry.lastDisconnectReason, !reason.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Text("·")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(theme.warningAmber)
                    Text("最近一次断开：\(reason)")
                        .font(.system(size: 13.5))
                        .foregroundColor(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    // 4. Daily Breakdown Card
    private var dailyBreakdownCard: some View {
        let rows = Array(summary.dailyBuckets.suffix(14))
        return VStack(alignment: .leading, spacing: 14) {
            Text("按天")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundColor(theme.textPrimary)

            ForEach(rows) { day in
                let color = barColor(for: day.rate, hasData: true)
                HStack(spacing: 12) {
                    Text(day.label)
                        .font(.system(size: 13.5, design: .monospaced))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: 44, alignment: .leading)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(theme.isDark ? Color.white.opacity(0.08) : Color(hex: 0xECEEF2))
                            Capsule()
                                .fill(color)
                                .frame(width: max(4, geo.size.width * CGFloat(day.rate) / 100.0))
                        }
                    }
                    .frame(height: 8)

                    Text("\(day.rate)%")
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(color)
                        .frame(width: 42, alignment: .trailing)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    // 5. Real Channel Breakdown Card (no fake relay/P2P/MQTT badges)
    private var channelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("连接通道")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: telemetry.channel.iconName)
                        .font(.system(size: 11.5))
                    let channelLabel = (telemetry.isVPNActive && telemetry.channel == .wifi)
                        ? "Wi-Fi · VPN"
                        : telemetry.channel.shortName
                    Text("当前：\(channelLabel)")
                        .font(.system(size: 12.5))
                }
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(theme.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF2F3F6))
                )
            }

            if summary.channelBuckets.isEmpty {
                Text("尚无通道采样记录。")
                    .font(.system(size: 14))
                    .foregroundColor(theme.textSecondary)
            } else {
                ForEach(summary.channelBuckets) { ch in
                    let avg = ch.avgMs.map { "\($0) ms" } ?? "—"
                    HStack(spacing: 8) {
                        Text(ch.channel.displayName)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundColor(theme.textPrimary)
                        Text("· \(ch.total) 次 · 成功 \(ch.rate)% · 平均 \(avg)")
                            .font(.system(size: 14))
                            .foregroundColor(theme.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }

            Text("注：2.0 秒延迟监测使用 DispatchSourceTimer（.responsiveData）发送 RFC 6455 Ping/Pong 帧，侧边栏显示原始单次 RTT 不做平滑；每 30 秒额外发一次 gateway.ping 保活。")
                .font(.system(size: 12.5))
                .foregroundColor(theme.textTertiary)
                .lineSpacing(3.5)
                .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    // 6. Live Diagnostics & Logs Card
    private var liveDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("实时测速与日志")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                Spacer()
                Button {
                    Haptic.light()
                    Task {
                        _ = await store.runLiveNetworkDiagnostics()
                        reloadSummary()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if telemetry.isRunningDiagnostic {
                            ProgressView().scaleEffect(0.65)
                        } else {
                            Image(systemName: "bolt.horizontal.circle.fill")
                                .font(.system(size: 13.5))
                        }
                        Text(telemetry.isRunningDiagnostic ? "探测中..." : "立即探测")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(theme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(theme.accentSoft))
                }
                .buttonStyle(.plain)
                .disabled(telemetry.isRunningDiagnostic)
                .accessibilityIdentifier("network_run_probe_button")
            }

            if let diag = telemetry.lastDiagnostic {
                VStack(alignment: .leading, spacing: 8) {
                    diagRow(
                        label: "WS (120ms×5)",
                        value: LiveDiagnosticResult.formatProbe(diag.wsSpacedSamples, error: diag.wsSpacedError),
                        ok: !diag.wsSpacedSamples.isEmpty
                    )
                    diagRow(
                        label: "WS 连续 (0ms×5)",
                        value: LiveDiagnosticResult.formatProbe(diag.wsBurstSamples, error: diag.wsBurstError),
                        ok: !diag.wsBurstSamples.isEmpty
                    )
                    diagRow(
                        label: "RPC (120ms×5)",
                        value: LiveDiagnosticResult.formatProbe(diag.rpcSpacedSamples, error: diag.rpcSpacedError),
                        ok: !diag.rpcSpacedSamples.isEmpty
                    )
                    diagRow(
                        label: "直连 TCP (5次)",
                        value: LiveDiagnosticResult.formatProbe(diag.tcpDirectSamples, error: diag.tcpDirectError, fallback: "地址无效"),
                        ok: !diag.tcpDirectSamples.isEmpty
                    )
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.isDark ? Color.white.opacity(0.04) : Color(hex: 0xF6F7F9))
                )
            } else {
                Text("点击「立即探测」可同时对比 WS 间隔/连续帧、Gateway RPC 与直连 TCP 握手耗时，原始数组会同步写入日志，便于快速定位抖动来源。")
                    .font(.system(size: 13.5))
                    .foregroundColor(theme.textSecondary)
                    .lineSpacing(3.5)
            }

            HStack(spacing: 10) {
                NavigationLink(destination: DiagnosticLogView()) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 13.5))
                        Text("查看连接日志")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundColor(theme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF1F2F5))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("network_open_logs_button")

                Button {
                    Haptic.light()
                    let urls = AppLogger.shared.exportFileURLs()
                    if urls.isEmpty {
                        sharePayload = FileSharePayload(items: [AppLogger.shared.copyableTailText()])
                    } else {
                        sharePayload = FileSharePayload(items: urls)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13.5))
                        Text("导出日志")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundColor(theme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF1F2F5))
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardShape)
    }

    private func diagRow(label: String, value: String, ok: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundColor(theme.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundColor(ok ? theme.textPrimary : theme.dangerRed)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
    }

    private var cardShape: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(theme.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04), lineWidth: 0.7)
            )
    }

    private func barColor(for rate: Int, hasData: Bool) -> Color {
        guard hasData else { return theme.textTertiary }
        if rate >= 98 { return theme.isDark ? Color(hex: 0x34C759) : Color(hex: 0x2F7D32) }
        if rate >= 90 { return theme.warningAmber }
        return theme.dangerRed
    }
}

// MARK: - In-App Diagnostic Log Viewer & Exporter

struct DiagnosticLogView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case errors = "错误/警告"
        case rpc = "RPC"
        case net = "网络"
        var id: String { rawValue }
    }

    @State private var filter: Filter = .all
    @State private var lines: [String] = []
    @State private var sizeText: String = ""
    @State private var sharePayload: FileSharePayload?
    @State private var copiedHint: Bool = false

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
    }

    private var filteredLines: [String] {
        switch filter {
        case .all:
            return lines
        case .errors:
            return lines.filter { $0.contains("[ERROR]") || $0.contains("[WARN]") }
        case .rpc:
            return lines.filter { $0.contains("[RPC]") || $0.contains("[ERROR]") }
        case .net:
            return lines.filter { $0.contains("[NET]") || $0.contains("[WARN]") || $0.contains("[ERROR]") }
        }
    }

    var body: some View {
        ZStack {
            theme.groupedBackground.ignoresSafeArea()
            VStack(spacing: 0) {
                // Path & file location banner (Files app + TrollStore/Filza sandbox path)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("已自动脱敏密码与 Token", systemImage: "lock.shield")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.onlineGreen)
                        Spacer()
                        Text("占用 \(sizeText)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(theme.textSecondary)
                    }
                    Text("「文件」App → 我的 iPhone → HermesGo → Logs")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                    HStack(spacing: 6) {
                        Text(AppLogger.shared.exactFilePath)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(theme.textTertiary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            Haptic.light()
                            UIPasteboard.general.string = AppLogger.shared.exactFilePath
                            store.showToast("已复制沙盒路径")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12))
                                .foregroundColor(theme.accent)
                                .padding(5)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(theme.isDark ? Color(hex: 0x1A1B1F) : Color.white)

                Divider().background(theme.divider)

                // Filter pills
                HStack(spacing: 8) {
                    ForEach(Filter.allCases) { f in
                        let active = (filter == f)
                        Button {
                            Haptic.selection()
                            filter = f
                        } label: {
                            Text(f.rawValue)
                                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                .foregroundColor(active ? .white : theme.textSecondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(active ? theme.accent : (theme.isDark ? Color.white.opacity(0.08) : Color(hex: 0xE6E8ED)))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                // Monospace log body
                ScrollViewReader { proxy in
                    ScrollView([.vertical], showsIndicators: true) {
                        if filteredLines.isEmpty {
                            Text("当前筛选条件下暂无日志")
                                .font(.system(size: 13.5))
                                .foregroundColor(theme.textTertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 48)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(filteredLines.enumerated()), id: \.offset) { idx, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(lineColor(line))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                        .id(idx)
                                }
                                Color.clear.frame(height: 8).id("LOG_BOTTOM")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                    }
                    .background(theme.isDark ? Color(hex: 0x101114) : Color(hex: 0xFAFAFB))
                    .onChange(of: lines.count) { _ in
                        proxy.scrollTo("LOG_BOTTOM", anchor: .bottom)
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            proxy.scrollTo("LOG_BOTTOM", anchor: .bottom)
                        }
                    }
                }
            }
        }
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    Haptic.light()
                    UIPasteboard.general.string = filteredLines.joined(separator: "\n")
                    copiedHint = true
                    store.showToast("已复制 \(filteredLines.count) 条日志")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedHint = false }
                } label: {
                    Image(systemName: copiedHint ? "checkmark" : "doc.on.doc")
                }
                Button {
                    Haptic.light()
                    let urls = AppLogger.shared.exportFileURLs()
                    if urls.isEmpty {
                        sharePayload = FileSharePayload(items: [AppLogger.shared.copyableTailText()])
                    } else {
                        sharePayload = FileSharePayload(items: urls)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                Menu {
                    Button {
                        reload()
                    } label: {
                        Label("刷新日志", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        AppLogger.shared.clearLogs()
                        reload()
                        store.showToast("已清空日志")
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear { reload() }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.items)
        }
    }

    private func reload() {
        lines = AppLogger.shared.readRecentLines(maxLines: 500)
        sizeText = AppLogger.shared.totalSizeDescription()
    }

    private func lineColor(_ line: String) -> Color {
        if line.contains("[ERROR]") { return theme.dangerRed }
        if line.contains("[WARN]") { return theme.warningAmber }
        if line.contains("[RPC]") { return theme.isDark ? Color(hex: 0x93C5FD) : Color(hex: 0x1D4ED8) }
        return theme.textPrimary.opacity(0.88)
    }
}

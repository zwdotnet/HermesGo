import QuickLook
import SwiftUI
import UIKit
import WebKit

// MARK: - Link Resolution (Handles MEDIA: Paths, @image: Paths, Intranet HTTP/IP, Relative NAS Paths, and CJK/Space URLs)

public struct LinkContext: Equatable {
    public var baseURL: URL?
    public var profileName: String
    public var sessionId: String?

    public init(baseURL: URL?, profileName: String = "default", sessionId: String? = nil) {
        self.baseURL = baseURL
        self.profileName = profileName
        self.sessionId = sessionId
    }

    public static let empty = LinkContext(baseURL: nil, profileName: "default", sessionId: nil)
}

public struct BrowserLaunchRequest: Identifiable, Equatable {
    public let id = UUID()
    public let url: URL
    public let title: String?

    public init(url: URL, title: String? = nil) {
        self.url = url
        self.title = title
    }
}

public enum LinkResolver {
    /// Pluggable server file-download URL rewriter for `MEDIA:`, `@image:`, `@file:`, and `file://` links.
    /// Defaults to the standard `/api/fs/download` query format; other backends may register their own builder.
    public static var fileDownloadURLBuilder: (_ fsPath: String, _ context: LinkContext) -> URL? = { fsPath, context in
        buildStandardDownloadURL(fsPath: fsPath, context: context)
    }

    private static let trailingTrimChars = CharacterSet(charactersIn: ".,;!?)]}>\"'，。！？；：、】）》」』")

    /// Strict RFC 3986 query-value character set (matching JS `encodeURIComponent`, encoding `/` as `%2F`).
    private static let queryValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.!~*'()")
        return cs
    }()

    /// Rewrites a server filesystem path (from `MEDIA:/...` or `@image:/...`) into the standard
    /// download endpoint: `<baseURL>/api/fs/download?path=<encoded>&profile=<profile>&session_id=<sid>`.
    public static func buildStandardDownloadURL(fsPath: String, context: LinkContext) -> URL? {
        guard let base = context.baseURL else { return nil }
        let cleanPath = fsPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty else { return nil }

        let baseStr = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? cleanPath
        let profile = context.profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProfile = profile.isEmpty ? "default" : profile
        let encodedProfile = effectiveProfile.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? effectiveProfile

        var query = "path=\(encodedPath)&profile=\(encodedProfile)"
        if let sid = context.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            let encodedSid = sid.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? sid
            query += "&session_id=\(encodedSid)"
        }
        return URL(string: "\(baseStr)/api/fs/download?\(query)")
    }

    public static func resolve(_ raw: String, baseURL: URL?) -> URL? {
        resolve(raw, context: LinkContext(baseURL: baseURL))
    }

    public static func resolve(_ raw: String, context: LinkContext) -> URL? {
        let baseURL = context.baseURL
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.unicodeScalars.last, trailingTrimChars.contains(last) {
            // Preserve balanced closing parentheses in Wikipedia/doc links like foo_(bar)
            if last == ")" {
                let opens = trimmed.filter { $0 == "(" }.count
                let closes = trimmed.filter { $0 == ")" }.count
                if closes <= opens { break }
            }
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()

        if lower.hasPrefix("media:") {
            let fsPath = String(trimmed.dropFirst(6))
            return fileDownloadURLBuilder(fsPath, context)
        }

        if lower.hasPrefix("@image:") {
            let fsPath = String(trimmed.dropFirst(7))
            return fileDownloadURLBuilder(fsPath, context)
        }
        if lower.hasPrefix("@file:") {
            let fsPath = String(trimmed.dropFirst(6))
            return fileDownloadURLBuilder(fsPath, context)
        }

        if lower.hasPrefix("file://") {
            let fsPath = String(trimmed.dropFirst(7))
            if let dl = fileDownloadURLBuilder(fsPath, context) {
                return dl
            }
        }

        // Protocol-relative `//host/path`
        if trimmed.hasPrefix("//") {
            let scheme = baseURL?.scheme ?? "http"
            trimmed = "\(scheme):\(trimmed)"
        }

        // Bare LAN IPv4 / .local address without explicit scheme (e.g. `192.168.124.14:8080/file.pdf`)
        if !trimmed.contains("://") && !trimmed.hasPrefix("/") && !trimmed.hasPrefix("mailto:") && !trimmed.hasPrefix("tel:") {
            if looksLikeBareHostURL(trimmed) {
                trimmed = "http://\(trimmed)"
            }
        }

        // Relative path against active gateway server (e.g. `/api/fs/download?...` or `/downloads/...`)
        if trimmed.hasPrefix("/"), let base = baseURL {
            if let rel = URL(string: trimmed, relativeTo: base)?.absoluteURL {
                return rel
            }
            if let encoded = encodePathOrURL(trimmed),
               let rel = URL(string: encoded, relativeTo: base)?.absoluteURL {
                return rel
            }
        }

        if let direct = URL(string: trimmed), direct.scheme != nil {
            return direct
        }
        if let encoded = encodePathOrURL(trimmed), let url = URL(string: encoded), url.scheme != nil {
            return url
        }
        return nil
    }

    public static func isWebURL(_ url: URL) -> Bool {
        let s = (url.scheme ?? "").lowercased()
        return s == "http" || s == "https"
    }

    public static func isIntranetHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if h == "localhost" || h.hasSuffix(".local") || h.hasSuffix(".lan") || h.hasSuffix(".internal") || h.hasSuffix(".home") {
            return true
        }
        if h.hasPrefix("127.") || h.hasPrefix("10.") || h.hasPrefix("192.168.") {
            return true
        }
        if h.hasPrefix("172.") {
            let parts = h.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        if h.hasPrefix("100.") {
            let parts = h.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (64...127).contains(second) {
                return true
            }
        }
        return false
    }

    private static func looksLikeBareHostURL(_ str: String) -> Bool {
        let firstSeg = str.split(separator: "/").first.map(String.init) ?? str
        let hostOnly = firstSeg.split(separator: ":").first.map(String.init) ?? firstSeg
        if isIntranetHost(hostOnly) {
            return str.contains("/") || firstSeg.contains(":")
        }
        return false
    }

    private static func encodePathOrURL(_ str: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "#%[]@!$&'()*+,;=:/?")
        return str.addingPercentEncoding(withAllowedCharacters: allowed)
    }
}

// MARK: - Built-In WebKit Browser (Prevents iOS Jetsam Reload + Supports Intranet Cookies & File Downloads)

public struct InAppBrowserSheet: View {
    public let request: BrowserLaunchRequest
    public let theme: AppTheme
    public var authServerBaseURL: URL?
    public var authCookies: [HTTPCookie]
    public var authHeaders: [String: String]

    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var controller = InAppBrowserController()
    @State private var shareURLPayload: BrowserSharePayload?
    @State private var quickLookPayload: DownloadedFilePayload?

    public init(
        request: BrowserLaunchRequest,
        theme: AppTheme,
        authServerBaseURL: URL? = nil,
        authCookies: [HTTPCookie] = [],
        authHeaders: [String: String] = [:],
        authBearerToken: String? = nil
    ) {
        self.request = request
        self.theme = theme
        self.authServerBaseURL = authServerBaseURL
        self.authCookies = authCookies
        var merged = authHeaders
        if let token = authBearerToken, !token.isEmpty, merged["Authorization"] == nil {
            merged["Authorization"] = "Bearer \(token)"
        }
        self.authHeaders = merged
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBar

            // Sleek 2pt loading progress bar
            GeometryReader { geo in
                if controller.isLoading && controller.progress < 0.99 {
                    Rectangle()
                        .fill(theme.accent)
                        .frame(width: max(24, geo.size.width * CGFloat(controller.progress)), height: 2)
                        .animation(.easeOut(duration: 0.18), value: controller.progress)
                }
            }
            .frame(height: 2)
            .background(theme.divider.opacity(0.6))

            ZStack(alignment: .bottom) {
                InAppWebViewRepresentable(
                    initialURL: request.url,
                    controller: controller,
                    authServerBaseURL: authServerBaseURL,
                    authCookies: authCookies,
                    authHeaders: authHeaders
                )
                .background(theme.background)

                if let errorMsg = controller.errorMessage {
                    errorOverlay(errorMsg)
                }

                if let downloaded = controller.downloadedFile {
                    downloadCompleteBanner(downloaded)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(MotionCurves.panel, value: controller.downloadedFile?.id)

            Divider().background(theme.divider)
            bottomToolbar
        }
        .background(theme.background.ignoresSafeArea())
        .sheet(item: $shareURLPayload) { payload in
            ShareSheet(items: payload.items)
        }
        .sheet(item: $quickLookPayload) { payload in
            QuickLookPreviewSheet(fileURL: payload.url)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                Haptic.light()
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(theme.surfaceElevated))
            }
            .buttonStyle(PressScaleButtonStyle(pressedScale: 0.92))
            .accessibilityIdentifier("inapp_browser_close")

            VStack(alignment: .leading, spacing: 1.5) {
                let titleText = controller.pageTitle.isEmpty
                    ? (request.title ?? controller.currentURL.host ?? "网页浏览")
                    : controller.pageTitle
                Text(titleText)
                    .font(theme.font(14.5, weight: .semibold, scalable: false))
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    let isHTTPS = controller.currentURL.scheme?.lowercased() == "https"
                    let isLAN = LinkResolver.isIntranetHost(controller.currentURL.host)
                    let isCleartextPublic = !isHTTPS && !isLAN && LinkResolver.isWebURL(controller.currentURL)
                    Image(systemName: isHTTPS ? "lock.fill" : (isLAN ? "network" : (isCleartextPublic ? "exclamationmark.triangle.fill" : "globe")))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(isHTTPS ? theme.onlineGreen : (isLAN ? theme.accent : (isCleartextPublic ? theme.warningAmber : theme.textTertiary)))
                    if isLAN {
                        Text("内网")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(theme.accent)
                    } else if isCleartextPublic {
                        Text("明文HTTP")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(theme.warningAmber)
                    }
                    Text(controller.currentURL.host ?? controller.currentURL.absoluteString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Haptic.light()
                if controller.isLoading {
                    controller.stopLoading()
                } else {
                    controller.reload()
                }
            } label: {
                Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(PressScaleButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(theme.surface)
    }

    private var bottomToolbar: some View {
        HStack {
            Button {
                Haptic.light()
                controller.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(controller.canGoBack ? theme.textPrimary : theme.textTertiary.opacity(0.4))
                    .frame(width: 44, height: 38)
            }
            .buttonStyle(.plain)
            .disabled(!controller.canGoBack)

            Spacer()

            Button {
                Haptic.light()
                controller.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(controller.canGoForward ? theme.textPrimary : theme.textTertiary.opacity(0.4))
                    .frame(width: 44, height: 38)
            }
            .buttonStyle(.plain)
            .disabled(!controller.canGoForward)

            Spacer()

            Button {
                Haptic.light()
                Task {
                    await controller.downloadCurrentURL(
                        authServerBaseURL: authServerBaseURL,
                        authCookies: authCookies,
                        authHeaders: authHeaders
                    )
                }
            } label: {
                if controller.isDownloadingManual {
                    ProgressView()
                        .scaleEffect(0.72)
                        .frame(width: 44, height: 38)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 16.5, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .frame(width: 44, height: 38)
                }
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel("下载保存文件")

            Spacer()

            Button {
                Haptic.light()
                UIPasteboard.general.string = controller.currentURL.absoluteString
                shareURLPayload = BrowserSharePayload(items: [controller.currentURL])
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 44, height: 38)
            }
            .buttonStyle(PressScaleButtonStyle())

            Spacer()

            Button {
                Haptic.light()
                UIApplication.shared.open(controller.currentURL)
            } label: {
                Image(systemName: "safari")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 44, height: 38)
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel("在 Safari 中打开")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .background(theme.surface)
    }

    private func errorOverlay(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 28))
                .foregroundColor(theme.warningAmber)
            Text("页面加载失败")
                .font(theme.font(15.5, weight: .semibold, scalable: false))
                .foregroundColor(theme.textPrimary)
            Text(msg)
                .font(.system(size: 13))
                .foregroundColor(theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 10) {
                Button {
                    Haptic.light()
                    controller.reload()
                } label: {
                    Text("重新加载")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(theme.accent))
                }
                .buttonStyle(PressScaleButtonStyle())

                Button {
                    Haptic.light()
                    UIApplication.shared.open(controller.currentURL)
                } label: {
                    Text("用 Safari 打开")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(theme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(theme.surfaceElevated))
                }
                .buttonStyle(PressScaleButtonStyle())
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }

    private func downloadCompleteBanner(_ file: DownloadedFilePayload) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.fill")
                .font(.system(size: 16))
                .foregroundColor(theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("文件已下载")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(theme.onlineGreen)
                Text(file.filename)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                Haptic.light()
                quickLookPayload = file
            } label: {
                Text("预览")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(theme.accent))
            }
            .buttonStyle(PressScaleButtonStyle())

            Button {
                Haptic.light()
                shareURLPayload = BrowserSharePayload(items: [file.url])
            } label: {
                Text("保存")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(theme.textPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(theme.surfaceElevated))
            }
            .buttonStyle(PressScaleButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.floatSurface)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.menuBorder, lineWidth: 0.8))
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }
}

public struct BrowserSharePayload: Identifiable {
    public let id = UUID()
    public let items: [Any]

    public init(items: [Any]) {
        self.items = items
    }
}

public struct DownloadedFilePayload: Identifiable, Equatable {
    public let id = UUID()
    public let url: URL
    public let filename: String

    public init(url: URL, filename: String) {
        self.url = url
        self.filename = filename
    }
}

@MainActor
public final class InAppBrowserController: ObservableObject {
    @Published public var currentURL: URL = URL(string: "about:blank")!
    @Published public var pageTitle: String = ""
    @Published public var isLoading: Bool = false
    @Published public var progress: Double = 0
    @Published public var canGoBack: Bool = false
    @Published public var canGoForward: Bool = false
    @Published public var errorMessage: String?
    @Published public var downloadedFile: DownloadedFilePayload?
    @Published public var isDownloadingManual: Bool = false

    public weak var webView: WKWebView?

    public init() {
        Self.pruneStaleTempDownloads()
    }

    nonisolated public static var downloadsDirectoryURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(AgentAppIdentity.current.storageDirectoryName)Downloads", isDirectory: true)
    }

    nonisolated public static func sanitizeDownloadFilename(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (base.isEmpty || base == "." || base == "_") ? "download.bin" : base
    }

    nonisolated public static func pruneStaleTempDownloads(maxAgeSeconds: TimeInterval = 24 * 3600) {
        let dir = downloadsDirectoryURL
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
            for url in files {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    public func goBack() { webView?.goBack() }
    public func goForward() { webView?.goForward() }
    public func stopLoading() { webView?.stopLoading() }
    public func reload() {
        errorMessage = nil
        if let wv = webView {
            if wv.url != nil {
                wv.reload()
            } else {
                wv.load(URLRequest(url: currentURL))
            }
        }
    }

    /// Streams the current URL directly to disk via `URLSession.download(for:)` (zero heap spike for large archives/media)
    /// so the user can preview via QuickLook or save to the iOS Files app with one tap.
    public func downloadCurrentURL(
        authServerBaseURL: URL?,
        authCookies: [HTTPCookie],
        authHeaders: [String: String]
    ) async {
        guard !isDownloadingManual else { return }
        isDownloadingManual = true
        defer { isDownloadingManual = false }

        let targetURL = currentURL
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        for cookie in authCookies {
            config.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: targetURL, timeoutInterval: 60)
        req.httpMethod = "GET"
        if !authHeaders.isEmpty,
           let serverHost = authServerBaseURL?.host?.lowercased(),
           targetURL.host?.lowercased() == serverHost {
            for (header, value) in authHeaders {
                req.setValue(value, forHTTPHeaderField: header)
            }
        }

        do {
            let (tempFileURL, resp) = try await session.download(for: req)
            if let httpResp = resp as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
                try? FileManager.default.removeItem(at: tempFileURL)
                errorMessage = "下载失败：服务器返回 HTTP \(httpResp.statusCode)"
                return
            }
            let suggested: String = {
                if let comps = URLComponents(url: targetURL, resolvingAgainstBaseURL: false),
                   let p = comps.queryItems?.first(where: { $0.name == "path" })?.value,
                   !p.isEmpty {
                    return URL(fileURLWithPath: p).lastPathComponent
                }
                if let name = resp.suggestedFilename, !name.isEmpty, name != "download" {
                    return name
                }
                let last = targetURL.lastPathComponent
                return last.isEmpty ? "download.bin" : last
            }()
            let safeName = Self.sanitizeDownloadFilename(suggested)
            let fm = FileManager.default
            let dir = Self.downloadsDirectoryURL
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(safeName)")
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tempFileURL, to: dest)
            Haptic.success()
            downloadedFile = DownloadedFilePayload(url: dest, filename: safeName)
        } catch {
            errorMessage = "下载失败：\(error.localizedDescription)"
        }
    }
}

private struct InAppWebViewRepresentable: UIViewRepresentable {
    let initialURL: URL
    @ObservedObject var controller: InAppBrowserController
    var authServerBaseURL: URL?
    var authCookies: [HTTPCookie]
    var authHeaders: [String: String]

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller, authServerBaseURL: authServerBaseURL, authHeaders: authHeaders)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.websiteDataStore = .default()

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = .clear

        controller.webView = wv
        controller.currentURL = initialURL
        context.coordinator.observe(webView: wv)

        // Sync session cookies before issuing initial request for matching LAN/server host
        let matchingCookies = authCookies.filter { cookie in
            guard let targetHost = initialURL.host?.lowercased() else { return false }
            let cDomain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return targetHost == cDomain || targetHost.hasSuffix("." + cDomain)
        }

        let startLoad: () -> Void = {
            var req = URLRequest(url: initialURL)
            if !authHeaders.isEmpty,
               let serverHost = authServerBaseURL?.host?.lowercased(),
               initialURL.host?.lowercased() == serverHost {
                for (header, value) in authHeaders {
                    req.setValue(value, forHTTPHeaderField: header)
                }
            }
            wv.load(req)
        }

        if matchingCookies.isEmpty {
            startLoad()
        } else {
            let group = DispatchGroup()
            for c in matchingCookies {
                group.enter()
                config.websiteDataStore.httpCookieStore.setCookie(c) {
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                startLoad()
            }
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let controller: InAppBrowserController
        let authServerBaseURL: URL?
        let authHeaders: [String: String]
        private var observations: [NSKeyValueObservation] = []
        private var activeDownloadDestinations: [ObjectIdentifier: URL] = [:]

        init(controller: InAppBrowserController, authServerBaseURL: URL?, authHeaders: [String: String]) {
            self.controller = controller
            self.authServerBaseURL = authServerBaseURL
            self.authHeaders = authHeaders
        }

        func observe(webView: WKWebView) {
            observations = [
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.progress = wv.estimatedProgress }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.isLoading = wv.isLoading }
                },
                webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.pageTitle = wv.title ?? "" }
                },
                webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                    guard let u = wv.url else { return }
                    Task { @MainActor in self?.controller.currentURL = u }
                },
                webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.canGoBack = wv.canGoBack }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.canGoForward = wv.canGoForward }
                }
            ]
        }

        // Open `target="_blank"` links inside the same in-app WebView
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(applyingSameOriginAuthIfNeeded(to: navigationAction.request, targetURL: url))
            }
            return nil
        }

        private func applyingSameOriginAuthIfNeeded(to request: URLRequest, targetURL: URL) -> URLRequest {
            guard !authHeaders.isEmpty,
                  let serverHost = authServerBaseURL?.host?.lowercased(),
                  targetURL.host?.lowercased() == serverHost else {
                return request
            }
            var copy = request
            for (header, value) in authHeaders {
                copy.setValue(value, forHTTPHeaderField: header)
            }
            return copy
        }

        private func isMissingSameOriginAuthHeaders(on request: URLRequest, targetURL: URL) -> Bool {
            guard !authHeaders.isEmpty,
                  let serverHost = authServerBaseURL?.host?.lowercased(),
                  targetURL.host?.lowercased() == serverHost else {
                return false
            }
            for (header, value) in authHeaders {
                if request.value(forHTTPHeaderField: header) != value {
                    return true
                }
            }
            return false
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }
            if let url = navigationAction.request.url, !LinkResolver.isWebURL(url), url.scheme != "about", url.scheme != "blob", url.scheme != "data" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            // Re-inject same-origin auth headers on in-WebView secondary GET navigations / redirects in bearer-token mode
            let method = (navigationAction.request.httpMethod ?? "GET").uppercased()
            if method == "GET",
               navigationAction.targetFrame?.isMainFrame == true,
               let url = navigationAction.request.url,
               isMissingSameOriginAuthHeaders(on: navigationAction.request, targetURL: url) {
                decisionHandler(.cancel)
                webView.load(applyingSameOriginAuthIfNeeded(to: navigationAction.request, targetURL: url))
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let httpResp = navigationResponse.response as? HTTPURLResponse,
               let disp = httpResp.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
               disp.contains("attachment") {
                decisionHandler(.download)
                return
            }
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in controller.errorMessage = nil }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            // Ignore benign cancellation / frame load interrupted by download handoff
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            if nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102 { return }
            Task { @MainActor in
                controller.errorMessage = error.localizedDescription
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            Task { @MainActor in
                controller.errorMessage = error.localizedDescription
            }
        }

        // MARK: - WKDownloadDelegate

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            let fm = FileManager.default
            let dir = InAppBrowserController.downloadsDirectoryURL
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let base = InAppBrowserController.sanitizeDownloadFilename(suggestedFilename)
            let dest = dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(base)")
            try? fm.removeItem(at: dest)
            activeDownloadDestinations[ObjectIdentifier(download)] = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            let key = ObjectIdentifier(download)
            guard let dest = activeDownloadDestinations.removeValue(forKey: key) else { return }
            let rawName = dest.lastPathComponent
            let cleanName: String = {
                if let idx = rawName.firstIndex(of: "_") {
                    return String(rawName[rawName.index(after: idx)...])
                }
                return rawName
            }()
            Task { @MainActor in
                Haptic.success()
                controller.downloadedFile = DownloadedFilePayload(url: dest, filename: cleanName)
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            activeDownloadDestinations.removeValue(forKey: ObjectIdentifier(download))
            Task { @MainActor in
                controller.errorMessage = "下载失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Native iOS QuickLook Preview Sheet (Zero-Dependency PDF/Office/Media/Text Preview)

public struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    public let fileURL: URL
    @Environment(\.presentationMode) private var presentationMode

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL, onDismiss: {
            presentationMode.wrappedValue.dismiss()
        })
    }

    public func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        ql.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: context.coordinator,
            action: #selector(Coordinator.dismissTapped)
        )
        let nav = UINavigationController(rootViewController: ql)
        return nav
    }

    public func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    public final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let fileURL: URL
        let onDismiss: () -> Void
        init(fileURL: URL, onDismiss: @escaping () -> Void) {
            self.fileURL = fileURL
            self.onDismiss = onDismiss
        }

        @objc func dismissTapped() {
            onDismiss()
        }

        public func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        public func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            fileURL as NSURL
        }
    }
}

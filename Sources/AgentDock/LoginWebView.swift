import AppKit
import WebKit
import SwiftUI

/// App 内登录窗口：走 WorkBuddy / CodeBuddy 的官方「插件登录」握手
/// （与桌面端、CodeBuddy CLI 完全一致的链路）：
///
/// 1. `PluginAuthClient.requestState` → `POST /v2/plugin/auth/state?platform=CLI`
///    拿到一次性 `state` 和登录页地址 `authUrl`（`/login?platform=CLI&state=<state>`）。
/// 2. 用干净的 WKWebView 打开 `authUrl`：`platform=CLI` 会命中登录页的 PluginService，
///    用户正常完成手机号 / 邮箱 / 微信登录后，页面自己
///    `POST /console/login/enterprise?state=<state>` 把登录结果绑定到该 state。
/// 3. 原生侧轮询 `GET /v2/plugin/auth/token?state=<state>`（未完成时业务码 11217），
///    拿到正式登录态（access + refresh token）。
///
/// 旧实现用 `platform=agents&state=0` 的 Web 控制台入口并改写 `/signin/finalize`
/// 截取访问令牌；新登录（OneID 写入 `device_id` 之后）签发的 Web 控制台令牌
/// 被 CodeBuddy CLI 使用时会被网关注销会话（401 Session has been revoked）。
/// 因此这里不再干预登录页，也不再自己解析 finalize 响应。
@MainActor
final class LoginWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!

    /// 登录成功：官方插件登录握手返回的完整登录态。
    var onToken: ((PluginAuthClient.TokenPayload) -> Void)?
    /// 失败或用户取消。
    var onCancel: (() -> Void)?
    /// 登录失败原因（写入执行日志）。
    var onFailure: ((String) -> Void)?

    private let edition: WorkBuddyEdition
    private var stateTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var currentState: String?
    private var finished = false

    init(edition: WorkBuddyEdition = .china) {
        self.edition = edition
        super.init()
    }

    func show() {
        Self.resetLog()
        if window == nil { buildWindow() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 先清掉上一次登录留下的 cookie/缓存，否则登录页会认为已登录，
        // 直接跳过登录表单。
        clearWebsiteData { [weak self] in
            guard let self else { return }
            Self.debugLog("已清空登录会话，请求插件登录 state")
            self.beginPluginLogin()
        }
    }

    private func clearWebsiteData(_ completion: @escaping () -> Void) {
        webView.configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) {
            DispatchQueue.main.async { completion() }
        }
    }

    private func buildWindow() {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        w.title = edition == .international ? "登录 WorkBuddy 国际版" : "登录 WorkBuddy"
        w.center()
        w.delegate = self
        w.isReleasedWhenClosed = false

        let config = WKWebViewConfiguration()
        // 一次性会话：登录窗口不和 App 其他 WebView、也不和下一次登录共享 cookie。
        config.websiteDataStore = .nonPersistent()

        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false

        let content = w.contentView!
        content.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.topAnchor.constraint(equalTo: content.topAnchor),
            web.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window = w
        webView = web
    }

    // MARK: - 官方插件登录

    /// 申请 state → 加载 authUrl → 轮询 token。
    private func beginPluginLogin() {
        cancelTasks()
        finished = false
        currentState = nil
        showNotice("正在准备登录…", detail: "正在向 \(edition.host) 申请登录会话")
        Self.debugLog("请求插件登录 state：\(edition.host)")

        stateTask = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = try await PluginAuthClient.requestState(
                    edition: self.edition,
                    platform: self.edition.pluginLoginPlatform
                )
                guard !Task.isCancelled, !self.finished else { return }
                self.currentState = ticket.state
                Self.debugLog("插件登录 state 就绪，加载登录页 \(Self.safeURLSummary(ticket.authURL))")
                self.webView.load(URLRequest(url: ticket.authURL))
                self.startTokenPolling(state: ticket.state)
            } catch is CancellationError {
                // 窗口已关闭或重新发起登录。
            } catch {
                Self.debugLog("获取登录 state 失败：\(error.localizedDescription)")
                self.fail("获取登录状态失败：\(error.localizedDescription)")
            }
        }
    }

    private func startTokenPolling(state: String) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            do {
                let payload = try await PluginAuthClient.pollToken(
                    edition: self.edition,
                    state: state
                )
                guard !Task.isCancelled, !self.finished else { return }
                self.handle(payload: payload)
            } catch is CancellationError {
                // 窗口已关闭。
            } catch {
                Self.debugLog("轮询登录令牌失败：\(error.localizedDescription)")
                self.fail("获取登录令牌失败：\(error.localizedDescription)")
            }
        }
    }

    private func cancelTasks() {
        stateTask?.cancel()
        stateTask = nil
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        Self.debugLog("导航: \(Self.safeURLSummary(url))")
        decisionHandler(.allow)
    }

    /// 登录页内的占位提示（申请 state 之前 / 失败说明）。
    private func showNotice(_ title: String, detail: String) {
        let html = """
        <html><head><meta charset="utf-8"><style>
        body{font:13px/1.6 -apple-system,BlinkMacSystemFont,sans-serif;margin:0;height:100vh;
             display:flex;align-items:center;justify-content:center;background:#f6f6f7;color:#222}
        .box{max-width:320px;text-align:center;padding:24px}
        h3{font-size:14px;margin:0 0 8px}
        p{margin:0;color:#666}
        </style></head><body><div class="box">
        <h3>\(title)</h3>
        <p>\(detail)</p>
        </div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    /// 失败：通知调用方并保留窗口（方便截图/查看当前页面）。
    private func fail(_ message: String) {
        guard !finished else { return }
        showNotice("登录未完成", detail: message)
        onFailure?(message)
    }

    // MARK: - 完成

    /// 拿到正式登录态后只触发一次。
    private func handle(payload: PluginAuthClient.TokenPayload) {
        guard !finished else { return }
        finished = true
        cancelTasks()
        Self.debugLog("插件登录完成：accessToken 长度 \(payload.accessToken.count)，"
                      + "refreshToken=\(payload.refreshToken == nil ? "无" : "有")，"
                      + "domain=\(payload.domain ?? "-")")
        guard let callback = onToken else { return }
        onToken = nil
        onCancel = nil
        onFailure = nil
        callback(payload)
        close()
    }

    // MARK: - 调试日志（0600，不含查询串与令牌）

    nonisolated static var debugLogURL: URL {
        AccountFileStore.supportDirectory.appending(path: "login-debug.log")
    }

    nonisolated static func resetLog() {
        let url = debugLogURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? Data().write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated static func safeURLSummary(_ url: URL) -> String {
        var parts = "\(url.scheme ?? "")://\(url.host ?? "")"
        if !url.path.isEmpty { parts += url.path }
        if url.query != nil { parts += "?<redacted>" }
        return parts
    }

    nonisolated static func sanitizedLogLine(_ line: String) -> String {
        var text = line
        // 去掉 URL 查询参数（可能含 ticket / code / token）。
        text = text.replacingOccurrences(
            of: #"(https?://[^\s?]+)\?[^\s]*"#,
            with: "$1?<redacted>",
            options: .regularExpression
        )
        // 去掉形如 access_token=... / token=... 的片段。
        text = text.replacingOccurrences(
            of: #"(?i)(access_token|refresh_token|token|code|ticket)=[^&\s]+"#,
            with: "$1=<redacted>",
            options: .regularExpression
        )
        return text
    }

    nonisolated static func debugLog(_ line: String) {
        let url = debugLogURL
        let text = "\(Date()) \(sanitizedLogLine(line))\n"
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            handle.closeFile()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        cancelTasks()
        if !finished { onCancel?() }
        onCancel = nil
        onToken = nil
        onFailure = nil
        window = nil
        webView = nil
    }

    private func close() {
        onToken = nil
        onCancel = nil
        onFailure = nil
        window?.close()
    }
}

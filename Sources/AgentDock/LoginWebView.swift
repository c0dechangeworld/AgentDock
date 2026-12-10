import AppKit
import WebKit
import SwiftUI

/// App 内登录窗口：加载 WorkBuddy / OneID 登录页，用户在其中完成登录，
/// 登录回调 URL 里的 authorization code 通过回调交给调用方换取访问令牌。
///
/// 为什么不读桌面端 auth 文件：桌面端新登录账号（workbuddy 域）的令牌以
/// `$wbEncrypted` 信封落盘，protector key 由构建期 payload 注入，运行期取不到；
/// 明文文件只保留旧账号（codebuddy 域）。因此改为在 App 内自行完成 OAuth 登录。
///
/// 为什么用 nonPersistent 数据存储并且每次打开都清空：登录页会检测 cookie 里
/// 已有的会话，一旦命中就直接跳到 redirect_uri（`/console/accounts` 是接口，
/// 返回账号 JSON），窗口里就只剩一段裸 JSON、看不到登录表单。每次登录都从
/// 干净会话开始，登录页才会真正渲染二维码/手机号登录。
@MainActor
final class LoginWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var tokenHandler: TokenMessageHandler?

    /// 登录成功：直接从官方登录页的 /signin/finalize 响应里取到 access_token。
    var onToken: ((String) -> Void)?
    /// 失败或用户取消。
    var onCancel: (() -> Void)?

    private let loginURL = "https://www.workbuddy.cn/login?platform=agents&state=0&redirect_uri=https%3A%2F%2Fwww.workbuddy.cn%2Fconsole%2Faccounts"

    func show() {
        Self.resetLog()
        if window == nil { buildWindow() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 先清掉上一次登录留下的 cookie/缓存，否则登录页会认为已登录，
        // 直接重定向到 redirect_uri 并渲染成接口 JSON。
        clearWebsiteData { [weak self] in
            guard let self else { return }
            Self.debugLog("已清空登录会话，加载登录页")
            self.loadLogin()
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
        w.title = "登录 WorkBuddy"
        w.center()
        w.delegate = self
        w.isReleasedWhenClosed = false

        let config = WKWebViewConfiguration()
        // 一次性会话：登录窗口不和 App 其他 WebView、也不和下一次登录共享 cookie。
        config.websiteDataStore = .nonPersistent()

        // 官方登录页自己会完成 code 兑换。这里只 hook 网络响应，在
        // /signin/finalize 的 body 里拿到 access_token，不再自行复刻换码链
        // （微信扫码返回的是 wx code，不是企微 code，走 wecom 换码必然失败）。
        let hook = WKUserScript(source: """
        (function () {
          function send(payload) {
            try { window.webkit.messageHandlers.wbToken.postMessage(JSON.stringify(payload)); } catch (e) {}
          }
          function abs(url) {
            try { return new URL(String(url || ''), window.location.href).href; } catch (e) { return String(url || ''); }
          }
          function isFinalize(u) { return /\\/signin\\/finalize/.test(u); }
          // 登录页自己的 finalize 用的是 response_type=code，只回一段 code，
          // 我们拿不到 token。这里把它改写成 response_type=token，让服务端
          // 直接返回 access_token；ticket 单次有效，必须由这一次请求换到。
          function forceToken(u) {
            try {
              if (!isFinalize(u)) return u;
              var url = new URL(u);
              if (url.searchParams.get('response_type') === 'token') return u;
              url.searchParams.set('response_type', 'token');
              url.searchParams.set('require_seat', 'true');
              url.searchParams.delete('redirect_uri');
              return url.href;
            } catch (e) { return u; }
          }
          function dig(body) {
            if (!body || typeof body !== 'object') return null;
            if (body.access_token) return body.access_token;
            return body.data ? dig(body.data) : null;
          }
          function inspect(url, text) {
            var u = abs(url);
            if (!/signin\\/(finalize|verify|oneid\\/exchange)/.test(u)) return;
            try {
              var body = typeof text === 'string' ? JSON.parse(text) : text;
              var token = dig(body);
              if (token) send({ token: token });
              else send({ debug: '未取到 token: ' + u + ' -> ' + String(text).slice(0, 120) });
            } catch (e) {}
          }
          function notice(original, target) {
            send({ request: original });
            if (target !== original) send({ debug: 'finalize 已改写为 token: ' + target });
          }
          var nativeFetch = window.fetch;
          if (nativeFetch) {
            window.fetch = function () {
              var args = Array.prototype.slice.call(arguments);
              var original = abs((args[0] && args[0].url) || args[0]);
              var target = forceToken(original);
              if (isFinalize(original)) {
                notice(original, target);
                if (target !== original) {
                  try { args[0] = typeof args[0] === 'string' ? target : new Request(target, args[0]); } catch (e) {}
                }
              }
              return nativeFetch.apply(this, args).then(function (response) {
                try {
                  response.clone().text().then(function (t) { inspect(target, t); }).catch(function () {});
                } catch (e) {}
                return response;
              });
            };
          }
          var XHR = window.XMLHttpRequest;
          if (XHR) {
            var open = XHR.prototype.open, sendXHR = XHR.prototype.send;
            XHR.prototype.open = function (method, url) {
              var original = abs(url);
              var target = forceToken(original);
              if (isFinalize(original)) {
                notice(original, target);
                if (target !== original) arguments[1] = target;
              }
              this.__wbURL = target;
              return open.apply(this, arguments);
            };
            XHR.prototype.send = function () {
              var self = this;
              this.addEventListener('load', function () { inspect(self.__wbURL, self.responseText); });
              return sendXHR.apply(this, arguments);
            };
          }
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(hook)
        let handler = TokenMessageHandler()
        handler.onToken = { [weak self] token in
            guard let self else { return }
            Self.debugLog("捕获 access_token: \(token.prefix(12))…")
            self.handle(token: token)
        }
        handler.onRequest = { [weak self] url in
            guard let self else { return }
            Self.debugLog("捕获 finalize 请求: \(url)")
            Task { @MainActor in
                do {
                    // 重放要带上登录窗口自己的 cookie，否则 finalize 视为未登录。
                    let cookies = await Self.cookieHeader(from: self.webView.configuration.websiteDataStore)
                    let token = try await TokenReplay.token(from: url, cookies: cookies)
                    self.handle(token: token)
                } catch {
                    Self.debugLog("finalize 重放失败: \(error.localizedDescription)")
                }
            }
        }
        handler.onDebug = { line in Self.debugLog("JS: \(line)") }
        config.userContentController.add(handler, name: "wbToken")
        self.tokenHandler = handler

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

    private func loadLogin() {
        guard let url = URL(string: loginURL) else { return }
        webView.load(URLRequest(url: url))
    }

    // MARK: - WKNavigationDelegate

    /// 不再拦截回调导航：必须让官方页面自己完成换码，我们只监听响应拿 token。
    /// 唯一例外是 redirect_uri：`/console/accounts` 是接口而不是页面，登录完成后
    /// 导航过去只会看到一段裸 JSON，这里拦下来换成提示页。
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        Self.debugLog("导航: \(url.absoluteString)")
        if navigationAction.targetFrame?.isMainFrame == true, Self.isConsoleAPI(url) {
            Self.debugLog("拦截 console 接口导航，避免渲染裸 JSON: \(url.absoluteString)")
            decisionHandler(.cancel)
            DispatchQueue.main.async { self.showCallbackNotice() }
            return
        }
        decisionHandler(.allow)
    }

    /// redirect_uri 落在 `/console/*` 时服务端直接返回接口 JSON（accounts 列表）。
    private static func isConsoleAPI(_ url: URL) -> Bool {
        guard url.host == "www.workbuddy.cn" else { return false }
        return url.path == "/console" || url.path.hasPrefix("/console/")
    }

    /// 拦截回调后的占位页：不显示接口 JSON，只说明正在收尾。
    private func showCallbackNotice() {
        let html = """
        <html><head><meta charset="utf-8"><style>
        body{font:13px/1.6 -apple-system,BlinkMacSystemFont,sans-serif;margin:0;height:100vh;
             display:flex;align-items:center;justify-content:center;background:#f6f6f7;color:#222}
        .box{max-width:320px;text-align:center;padding:24px}
        h3{font-size:14px;margin:0 0 8px}
        p{margin:0;color:#666}
        </style></head><body><div class="box">
        <h3>登录已完成</h3>
        <p>正在获取访问令牌，拿到后窗口会自动关闭。若长时间没有反应，请关闭本窗口后重试。</p>
        </div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private static func cookieHeader(from store: WKWebsiteDataStore) async -> String {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { cookies in
                let header = cookies
                    .filter { $0.domain.hasSuffix("workbuddy.cn") || $0.domain.hasSuffix("codebuddy.cn") }
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                continuation.resume(returning: header)
            }
        }
    }

    /// 拿到 token 后只触发一次。
    private func handle(token: String) {
        guard let callback = onToken else { return }
        onToken = nil
        onCancel = nil
        callback(token)
        close()
    }

    nonisolated static func resetLog() {
        try? "".write(toFile: "/tmp/wb_login_debug.log", atomically: true, encoding: .utf8)
    }

    nonisolated static func debugLog(_ line: String) {
        let path = "/tmp/wb_login_debug.log"
        let text = "\(Date()) \(line)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            handle.closeFile()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        onCancel?()
        onCancel = nil
        onToken = nil
    }

    private func close() {
        onToken = nil
        onCancel = nil
        window.close()
    }
}

/// 接收注入脚本捕获的 access_token。
private final class TokenMessageHandler: NSObject, WKScriptMessageHandler {
    var onToken: ((String) -> Void)?
    var onRequest: ((String) -> Void)?
    var onDebug: ((String) -> Void)?
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let text = message.body as? String,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let token = json["token"] as? String, !token.isEmpty {
            onToken?(token)
        } else if let request = json["request"] as? String, !request.isEmpty {
            onRequest?(request)
        } else if let line = json["debug"] as? String {
            onDebug?(line)
        }
    }
}

/// 官方 Web 登录用 response_type=code 收尾；把捕获到的 finalize 请求改成
/// response_type=token 重放一次，直接拿到桌面端可用的 Bearer。
enum TokenReplay {
    enum ReplayError: LocalizedError {
        case invalidURL
        case http(Int)
        case noToken

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "登录回调地址无效"
            case let .http(code): return "令牌请求返回 HTTP \(code)"
            case .noToken: return "登录响应中没有 access_token"
            }
        }
    }

    static func token(from finalizeURL: String, cookies: String = "") async throws -> String {
        guard var components = URLComponents(string: finalizeURL) else { throw ReplayError.invalidURL }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "response_type" || $0.name == "require_seat" }
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "token"),
            URLQueryItem(name: "require_seat", value: "true")
        ])
        components.queryItems = items
        guard let url = components.url else { throw ReplayError.invalidURL }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ReplayError.noToken
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ReplayError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = findToken(in: json) else { throw ReplayError.noToken }
        return token
    }

    private static func findToken(in json: [String: Any]) -> String? {
        if let token = json["access_token"] as? String, !token.isEmpty { return token }
        if let nested = json["data"] as? [String: Any] { return findToken(in: nested) }
        return nil
    }
}

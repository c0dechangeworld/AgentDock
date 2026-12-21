import Foundation

/// WorkBuddy / CodeBuddy 官方「插件登录」握手（桌面端与 CLI 共用）。
///
/// 旧实现直接在 `platform=agents&state=0` 的 Web 控制台登录页里改写
/// `/signin/finalize` 的 `response_type=token` 截取访问令牌；这条路的令牌属于
/// Web 控制台会话。新登录（OneID 开始写入 `device_id` 之后）签发的令牌一旦被
/// CodeBuddy CLI 拿去调用模型接口，WorkBuddy 网关会立刻注销会话：
/// `401 invalid_token, Session has been revoked, please login again`，
/// 并且只有这种新令牌会中招（12-10 之前的老令牌没有 `device_id`，照常可用）。
///
/// 正式链路（与 CodeBuddy CLI `ExternalLinkAuth.createSession` 完全一致）：
/// 1. `POST {origin}/v2/plugin/auth/state?platform=CLI` → `{state, authUrl}`；
/// 2. 登录窗口打开 `authUrl`：`platform=CLI` 命中登录页 PluginService，
///    登录成功后页面 `POST /console/login/enterprise?state=<state>` 绑定登录结果；
/// 3. `GET {origin}/v2/plugin/auth/token?state=<state>` 轮询，未完成时业务码
///    11217（`login ing...`），完成后 `data` 即正式登录态
///    （`accessToken` / `refreshToken` / `expiresIn` / `refreshExpiresIn` / `domain`）。
enum PluginAuthClient {
    /// `/v2/plugin/auth/token` 在登录尚未完成时返回的业务码。
    static let pendingCode = 11217
    /// 登录态里没有拿到 accessToken 时也按待定处理，继续轮询。
    static let malformedCode = -1

    /// 一次登录握手的 state 与对应登录页地址。
    struct LoginState: Equatable, Sendable {
        var state: String
        var authURL: URL
    }

    /// `/v2/plugin/auth/token` 完成后 `data` 里的登录态。
    struct TokenPayload: Equatable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresIn: Int?
        var refreshExpiresIn: Int?
        var tokenType: String?
        var domain: String?
        var enterpriseId: String?

        var expiresAt: Date? {
            guard let expiresIn, expiresIn > 0 else { return nil }
            return Date().addingTimeInterval(TimeInterval(expiresIn))
        }

        var refreshExpiresAt: Date? {
            guard let refreshExpiresIn, refreshExpiresIn > 0 else { return nil }
            return Date().addingTimeInterval(TimeInterval(refreshExpiresIn))
        }
    }

    /// 轮询一次的结果（纯解析，便于离线验证）。
    enum PollResult: Equatable, Sendable {
        case pending
        case ready(TokenPayload)
        case rejected(code: Int, message: String)
    }

    enum ClientError: LocalizedError {
        case state(String)
        case http(Int)
        case transport(String)
        case rejected(code: Int, message: String)
        case timeout
        case noToken

        var errorDescription: String? {
            switch self {
            case let .state(msg): return "获取登录状态失败：\(msg)"
            case let .http(code): return "登录服务返回 HTTP \(code)"
            case let .transport(msg): return "登录网络错误：\(msg)"
            case let .rejected(code, message):
                return "登录失败（code=\(code)\(message.isEmpty ? "" : " \(message)")）"
            case .timeout: return "等待登录结果超时，请重新打开登录窗口"
            case .noToken: return "登录响应中没有可用的 accessToken"
            }
        }
    }

    // MARK: - 解析（纯函数）

    /// 解析 `POST /v2/plugin/auth/state` 的响应：
    /// `{"code":0,"data":{"state":"<uuid>","authUrl":"https://.../login?platform=CLI&state=<uuid>"}}`。
    static func parseState(_ data: Data) -> LoginState? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["code"] as? NSNumber)?.intValue == 0,
              let payload = root["data"] as? [String: Any],
              let state = text(payload["state"]),
              !state.isEmpty,
              let urlText = text(payload["authUrl"]),
              let url = URL(string: urlText),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return LoginState(state: state, authURL: url)
    }

    /// 解析 `GET /v2/plugin/auth/token?state=` 的响应。
    ///
    /// - `data.accessToken` 非空 → `.ready`
    /// - `code == 11217`（`login ing...`）→ `.pending`
    /// - 其它业务码 → `.rejected`
    static func parseToken(_ data: Data) -> PollResult? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let code = (root["code"] as? NSNumber)?.intValue ?? 0
        let message = text(root["msg"]) ?? ""

        if let payload = root["data"] as? [String: Any],
           let token = firstText(in: payload, keys: ["accessToken", "access_token"]),
           !token.isEmpty {
            return .ready(TokenPayload(
                accessToken: token,
                refreshToken: firstText(in: payload, keys: ["refreshToken", "refresh_token"]),
                expiresIn: firstInt(in: payload, keys: ["expiresIn", "expires_in"]),
                refreshExpiresIn: firstInt(in: payload, keys: ["refreshExpiresIn", "refresh_expires_in"]),
                tokenType: firstText(in: payload, keys: ["tokenType", "token_type"]),
                domain: firstText(in: payload, keys: ["domain"]),
                enterpriseId: firstText(in: payload, keys: ["enterpriseId", "enterprise_id"])
            ))
        }
        if code == pendingCode {
            return .pending
        }
        if code == 0 {
            // 业务成功但 data 里还没有 accessToken：按待定处理，继续轮询。
            return .pending
        }
        return .rejected(code: code, message: message)
    }

    // MARK: - 网络

    /// 申请一次性的插件登录 state。
    static func requestState(
        edition: WorkBuddyEdition,
        platform: String = "CLI",
        session: URLSession = .shared
    ) async throws -> LoginState {
        var components = URLComponents(url: edition.pluginAuthState, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "platform", value: platform)]
        guard let url = components?.url else { throw ClientError.state("state 地址无效") }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyNoAuthHeaders(&request, edition: edition)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ClientError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ClientError.transport("无 HTTP 响应") }
        guard (200..<300).contains(http.statusCode) else { throw ClientError.http(http.statusCode) }
        guard let state = parseState(data) else {
            let preview = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw ClientError.state("响应无法解析 \(preview)")
        }
        return state
    }

    /// 轮询一次登录令牌。
    static func fetchToken(
        edition: WorkBuddyEdition,
        state: String,
        session: URLSession = .shared
    ) async throws -> PollResult {
        var request = URLRequest(url: edition.pluginAuthTokenURL(state: state), timeoutInterval: 20)
        request.httpMethod = "GET"
        applyNoAuthHeaders(&request, edition: edition)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ClientError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ClientError.transport("无 HTTP 响应") }
        guard (200..<300).contains(http.statusCode) else { throw ClientError.http(http.statusCode) }
        guard let result = parseToken(data) else {
            let preview = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw ClientError.transport("令牌响应无法解析 \(preview)")
        }
        return result
    }

    /// 轮询直到用户完成登录（或超时）。
    static func pollToken(
        edition: WorkBuddyEdition,
        state: String,
        timeout: TimeInterval = 300,
        interval: TimeInterval = 0.8,
        session: URLSession = .shared
    ) async throws -> TokenPayload {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let result = try await fetchToken(edition: edition, state: state, session: session)
            switch result {
            case let .ready(payload):
                return payload
            case .pending:
                break
            case let .rejected(code, message):
                throw ClientError.rejected(code: code, message: message)
            }
            let wait = UInt64(max(0.05, interval) * 1_000_000_000)
            try await Task.sleep(nanoseconds: wait)
        }
        throw ClientError.timeout
    }

    // MARK: - 请求头

    /// 插件登录的 state / token 接口都是匿名接口：显式屏蔽鉴权与账号头，
    /// 与服务端 `X-No-Authorization` 约定一致。
    static func applyNoAuthHeaders(_ request: inout URLRequest, edition: WorkBuddyEdition) {
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(edition.host, forHTTPHeaderField: "X-Domain")
        request.setValue("true", forHTTPHeaderField: "X-No-Authorization")
        request.setValue("true", forHTTPHeaderField: "X-No-User-Id")
        request.setValue("true", forHTTPHeaderField: "X-No-Enterprise-Id")
        request.setValue("true", forHTTPHeaderField: "X-No-Department-Info")
        request.setValue("true", forHTTPHeaderField: "X-No-Tenant-Id")
        request.setValue(edition.origin.absoluteString + "/", forHTTPHeaderField: "Referer")
    }

    // MARK: - 文本取值

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstText(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = text(dict[key]) { return value }
        }
        return nil
    }

    private static func firstInt(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let number = dict[key] as? NSNumber { return number.intValue }
            if let string = dict[key] as? String, let value = Int(string) { return value }
        }
        return nil
    }
}

import Foundation

/// 读取 WorkBuddy 桌面端的登录令牌（Bearer）。
///
/// 桌面端把会话存在
/// `~/Library/Application Support/CodeBuddyExtension/Data/Public/auth/*.info`。
/// 其中 `workbuddy-desktop.info` 的 `auth.accessToken` 是 `$wbEncrypted`
/// 信封（密钥在 `~/.workbuddy/keyblob`，protector key 由构建期 payload 注入，
/// 运行期取不到），无法直接解密；同目录的
/// `Tencent-Cloud.coding-copilot.info` 则是明文 JWT。
///
/// 签到接口 `/v2/billing/meter/*` 走 `AuthenticationHttpInterceptor` 注入的
/// `Authorization: Bearer <accessToken>`，cookie 不参与鉴权。
struct AuthReader {
    struct Session: Sendable {
        var token: String
        var source: URL
        var expiresAt: Date?
        var domain: String?
        var userId: String?
        /// 账号备注名（来自 `account.nickname` / `phoneNumber` / `uin`），可能取不到。
        var displayName: String? = nil
        /// 官方插件登录握手拿到的刷新令牌；桌面端认证文件里也可能带（加密或明文）。
        var refreshToken: String? = nil
    }

    enum ReadError: LocalizedError {
        case notFound
        case encryptedOnly
        case noToken(String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "未找到 WorkBuddy 桌面端登录令牌（请先登录 WorkBuddy）"
            case .encryptedOnly:
                return "登录令牌为加密信封且缺少可读的明文令牌，请在 WorkBuddy 中重新登录或重新打开桌面端"
            case let .noToken(path):
                return "\(path) 中没有可用的 accessToken"
            case let .invalid(msg):
                return "读取登录令牌失败：\(msg)"
            }
        }
    }

    /// 桌面端共享认证目录。
    static var authDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support")
            .appending(path: "CodeBuddyExtension/Data/Public/auth")
    }

    /// 候选文件：目录内全部 `.info`，按固定优先级排序。
    ///
    /// 优先级：workbuddy 域明文令牌 > codebuddy 明文令牌 > 其余；同级按到期时间倒序。
    static var candidateURLs: [URL] {
        let dir = authDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else { return [] }
        struct Entry {
            let url: URL
            let priority: Int
            let expiry: Date
        }
        let candidates = entries
            .filter { $0.pathExtension == "info" }
            .map { Entry(url: $0, priority: priority(of: $0), expiry: expiry(of: $0)) }
        return candidates
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                if lhs.expiry != rhs.expiry { return lhs.expiry > rhs.expiry }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }
            .map(\.url)
    }

    /// 读取认证文件里的到期时间，仅用于候选排序；读不到按最早处理。
    private static func expiry(of url: URL) -> Date {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any],
              let date = date(fromMilliseconds: auth["expiresAt"]) else { return .distantPast }
        return date
    }

    private static func priority(of url: URL) -> Int {
        let name = url.lastPathComponent
        if name.hasPrefix("workbuddy-desktop") { return 0 }
        if name.hasPrefix("Tencent-Cloud.coding-copilot") { return 1 }
        return 2
    }

    /// 读取指定的认证文件（桌面端账号绑定文件后使用）。
    func read(fileURL: URL) throws -> Session {
        do {
            if let session = try readOne(fileURL) { return session }
        } catch ReadError.encryptedOnly {
            throw ReadError.encryptedOnly
        }
        throw ReadError.noToken(fileURL.lastPathComponent)
    }

    func read() throws -> Session {
        var encryptedSeen = false
        var lastError: String?
        var usable: [Session] = []

        for url in Self.candidateURLs {
            do {
                switch try readOne(url) {
                case .some(let session):
                    usable.append(session)
                case .none:
                    continue
                }
            } catch ReadError.encryptedOnly {
                encryptedSeen = true
            } catch {
                lastError = error.localizedDescription
            }
        }

        // 同一账号可能同时存在多个域下的明文令牌：优先桌面端域，其次到期更晚者。
        if let best = usable.sorted(by: { lhs, rhs in
            let lDesktop = (lhs.domain ?? "").contains("workbuddy") ? 0 : 1
            let rDesktop = (rhs.domain ?? "").contains("workbuddy") ? 0 : 1
            if lDesktop != rDesktop { return lDesktop < rDesktop }
            return (lhs.expiresAt ?? .distantPast) > (rhs.expiresAt ?? .distantPast)
        }).first {
            return best
        }

        if let lastError { throw ReadError.invalid(lastError) }
        if encryptedSeen { throw ReadError.encryptedOnly }
        throw ReadError.notFound
    }

    /// 读取单个认证文件；没有明文令牌时返回 nil，遇到加密信封抛出 encryptedOnly。
    func readOne(_ url: URL) throws -> Session? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ReadError.invalid("\(url.lastPathComponent): \(error.localizedDescription)")
        }

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any] else {
            throw ReadError.noToken(url.lastPathComponent)
        }

        // 明文令牌是字符串；`$wbEncrypted` 信封是对象。
        if let token = auth["accessToken"] as? String, !token.isEmpty {
            let account = root["account"] as? [String: Any]
            let session = Session(
                token: token,
                source: url,
                expiresAt: Self.date(fromMilliseconds: auth["expiresAt"]),
                domain: auth["domain"] as? String,
                userId: account?["uid"] as? String,
                displayName: Self.displayName(in: root)
            )
            guard Self.looksLikeToken(token) else {
                throw ReadError.invalid("\(url.lastPathComponent) 的 accessToken 格式异常")
            }
            return session
        }

        if auth["accessToken"] is [String: Any] {
            throw ReadError.encryptedOnly
        }
        throw ReadError.noToken(url.lastPathComponent)
    }

    /// 解析 JWT 载荷（不校验签名，仅用于展示到期时间与账号名）。
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
        payload = payload.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// 从 JWT 的 `exp` 声明解析到期时间（不校验签名，仅用于界面展示）。
    static func tokenExpiry(_ token: String) -> Date? {
        guard let json = jwtClaims(token),
              let exp = json["exp"] as? NSNumber, exp.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    /// 从 JWT 声明里取一个可读的账号名：nickname > preferred_username > email > phone_number。
    /// 手机号会打码成 WorkBuddy 控制台的展示形态（187****3054）。
    static func displayName(fromToken token: String) -> String? {
        guard let claims = jwtClaims(token) else { return nil }
        func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let nickname = text(claims["nickname"]) { return nickname }
        if let name = text(claims["name"]) { return name }
        if let username = text(claims["preferred_username"]) { return maskPhone(username) }
        if let email = text(claims["email"]) { return email }
        if let phone = text(claims["phone_number"]) { return maskPhone(phone) }
        return nil
    }

    /// 11 位手机号中间四位打码；其他字符串原样返回。
    static func maskPhone(_ value: String) -> String {
        let digits = value.filter(\.isNumber)
        guard digits.count == value.count, digits.count == 11 else { return value }
        return "\(digits.prefix(3))****\(digits.suffix(4))"
    }

    /// `/console/accounts` 返回的账号资料，用于构建 OpenIDEA/CodeBuddy 登录态。
    struct Profile {
        var uid: String
        var nickname: String?
        var phoneNumber: String?
        var email: String?
        var uin: String?
        var type: String?
        var enterpriseId: String?
        var enterpriseName: String?
        var avatarUrl: String?
        var editionType: String?
        var oneidAccountId: String?
        var accountType: String?

        var displayName: String? {
            nickname ?? phoneNumber ?? email
        }
    }

    /// 用访问令牌查询 `/console/accounts`，取当前账号资料。
    /// 多账号时优先用令牌的 sub 对齐 uid，避免取成另一个账号。
    static func fetchProfile(token: String, edition: WorkBuddyEdition = .china) async -> Profile? {
        let url = edition.accounts
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(edition.origin.absoluteString + "/", forHTTPHeaderField: "Referer")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let accounts = payload["accounts"] as? [[String: Any]],
              !accounts.isEmpty else { return nil }

        let subject = jwtClaims(token)?["sub"] as? String
        let account = accounts.first { subject != nil && ($0["uid"] as? String) == subject }
            ?? accounts.first { ($0["lastLogin"] as? Bool) == true }
            ?? accounts[0]

        func text(_ key: String) -> String? {
            guard let value = account[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let uid = text("uid") ?? subject else { return nil }
        return Profile(
            uid: uid,
            nickname: text("nickname"),
            phoneNumber: text("phoneNumber"),
            email: text("email"),
            uin: text("uin"),
            type: text("type"),
            enterpriseId: text("enterpriseId"),
            enterpriseName: text("enterpriseName"),
            avatarUrl: text("avatarUrl"),
            editionType: text("editionType"),
            oneidAccountId: text("oneidAccountId"),
            accountType: text("accountType")
        )
    }

    /// 登录添加时只需显示名。
    static func fetchProfileName(token: String, edition: WorkBuddyEdition = .china) async -> String? {
        await fetchProfile(token: token, edition: edition)?.displayName
    }

    /// 网络不可用时的最小资料：从 JWT 声明取 uid / 昵称。
    static func profileFromToken(_ token: String) -> Profile? {
        guard let claims = jwtClaims(token),
              let uid = claims["sub"] as? String, !uid.isEmpty else { return nil }
        func text(_ key: String) -> String? {
            guard let value = claims[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let name = displayName(fromToken: token)
        return Profile(
            uid: uid,
            nickname: name,
            phoneNumber: text("phone_number").map(maskPhone),
            email: text("email"),
            uin: text("uin"),
            type: text("sub_type"),
            enterpriseId: nil,
            enterpriseName: nil,
            avatarUrl: nil,
            editionType: nil,
            oneidAccountId: nil,
            accountType: nil
        )
    }

    /// 枚举目录内所有可读的明文登录态，用于「导入桌面端账号」。
    /// 加密信封的文件会被跳过，不影响其他账号。
    func readableSessions() -> [Session] {
        Self.candidateURLs.compactMap { try? readOne($0) }
    }

    // MARK: - 解析辅助

    /// 从认证文件里取一个可读的账号名：nickname > phoneNumber > uin > uid 前 8 位。
    static func displayName(in root: [String: Any]) -> String? {
        func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        var candidates: [[String: Any]] = []
        if let account = root["account"] as? [String: Any] { candidates.append(account) }
        if let accounts = root["accounts"] as? [[String: Any]] { candidates.append(contentsOf: accounts) }

        for account in candidates {
            if let name = text(account["nickname"]) { return name }
            if let phone = text(account["phoneNumber"]) { return maskPhone(phone) }
            if let uin = text(account["uin"]) { return "账号 \(uin.suffix(6))" }
            if let uid = text(account["uid"]) { return "账号 \(uid.prefix(8))" }
        }
        return nil
    }

    /// 令牌至少应是三段式 JWT；不强制校验签名，签名由服务端负责。
    static func looksLikeToken(_ token: String) -> Bool {
        token.split(separator: ".").count >= 2 && token.count >= 32
    }

    static func date(fromMilliseconds value: Any?) -> Date? {
        guard let number = value as? NSNumber, number.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: number.doubleValue / 1000)
    }
}

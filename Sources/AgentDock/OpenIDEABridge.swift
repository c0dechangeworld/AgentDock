import CryptoKit
import Foundation

/// 把 AgentDock 里的 WorkBuddy 账号投递给 OpenIDEA 的 CodeBuddy CLI。
///
/// CodeBuddy CLI 从
/// `~/Library/Application Support/CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info`
/// 读取登录态，并监听该目录：文件被原子替换后会在运行中重新加载账号、重新拉取模型列表。
/// 写入的必须是与官方登录一致的 `{ account, auth, accounts }` 结构，令牌保持明文。
enum OpenIDEABridge {
    enum BridgeError: LocalizedError {
        case unsupportedProvider
        case missingToken
        case encryptedSession
        case invalidSession(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedProvider:
                return "只有 WorkBuddy 账号可以切换给 OpenIDEA 使用（Qoder 的 PAT 不适用于 CodeBuddy）"
            case .missingToken:
                return "该账号没有可用的访问令牌，请重新登录或更新令牌"
            case .encryptedSession:
                return "该桌面端登录态是加密信封，无法投递给 OpenIDEA；请改用「登录添加」或手动令牌"
            case let .invalidSession(msg):
                return "账号登录态不完整：\(msg)"
            case let .writeFailed(msg):
                return "写入 OpenIDEA 登录态失败：\(msg)"
            }
        }
    }

    /// CodeBuddy CLI / OpenIDEA 共用的登录态文件。
    static var authFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support")
            .appending(path: "CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info")
    }

    /// 当前登录态文件里的访问令牌，用于判断哪个账号正在被 OpenIDEA 使用。
    static func currentToken() -> String? {
        guard let data = try? Data(contentsOf: authFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any],
              let token = auth["accessToken"] as? String,
              !token.isEmpty else { return nil }
        return AccessToken.normalize(token)
    }

    /// 当前登录态文件里的账号 uid；令牌刷新后仍能识别同一账号。
    static func currentUID() -> String? {
        guard let data = try? Data(contentsOf: authFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["account"] as? [String: Any],
              let uid = account["uid"] as? String, !uid.isEmpty else { return nil }
        return uid
    }

    /// 桌面端账号的认证文件：指定路径优先；`nil` 表示按优先级自动选择（与签到口径一致）。
    static func desktopAuthURL(for account: CheckinAccount) -> URL? {
        switch account.credential {
        case .manual:
            return nil
        case let .localDesktop(path):
            if let path { return URL(fileURLWithPath: path) }
            return try? AuthReader().read().source
        }
    }

    /// 账号的 uid：手动账号取自 JWT sub，桌面端账号取自绑定文件（或自动选中的文件）。
    static func uid(for account: CheckinAccount) -> String? {
        switch account.credential {
        case let .manual(token):
            return AuthReader.jwtClaims(AccessToken.normalize(token))?["sub"] as? String
        case let .localDesktop(path):
            if let path { return uid(fromFile: URL(fileURLWithPath: path)) }
            guard let session = try? AuthReader().read() else { return nil }
            if let userId = session.userId, !userId.isEmpty { return userId }
            return uid(fromFile: session.source)
        }
    }

    private static func uid(fromFile url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dict = root["account"] as? [String: Any],
              let uid = dict["uid"] as? String else { return nil }
        return uid
    }

    /// 账号当前可投递的访问令牌：桌面端账号读取绑定文件（或自动选中文件），手动账号用保存的令牌。
    static func token(for account: CheckinAccount) -> String? {
        switch account.credential {
        case let .manual(token):
            return AccessToken.normalize(token)
        case let .localDesktop(path):
            if path == nil, let session = try? AuthReader().read() {
                return AccessToken.normalize(session.token)
            }
            guard let url = desktopAuthURL(for: account),
                  let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let auth = root["auth"] as? [String: Any],
                  let token = auth["accessToken"] as? String,
                  !token.isEmpty else { return nil }
            return AccessToken.normalize(token)
        }
    }

    /// 把账号写入 CodeBuddy CLI 的登录态文件。OpenIDEA 每个会话使用独立的 CLI 进程，
    /// 新开会话会读取新登录态与环境缓存；不结束旧会话进程，避免打断当前对话。
    static func activate(_ account: CheckinAccount) async throws {
        let data = try await sessionData(for: account)
        let edition = account.provider.workBuddyEdition
        if let edition {
            clearProductCache()
            try syncEnvironmentCache(for: edition)
            if edition == .international {
                applyInternationalMaxContextDefault()
            } else {
                revertInternationalMaxContextDefault()
            }
        }
        try write(data, to: authFileURL)
        guard let edition else { return }
        // 已运行的旧版本 CLI 进程监听到登录态变化后，会用旧环境重写共享的
        // 环境缓存与产品配置缓存（约 0.2s 内），这里等它写完后重新校准，
        // 否则新任务会继续读到旧环境并命中 401。
        for delay in [800_000_000, 2_000_000_000] as [UInt64] {
            try? await Task.sleep(nanoseconds: delay)
            guard currentEdition() == edition else { return }
            clearProductCache()
            try? syncEnvironmentCache(for: edition)
        }
    }

    /// 当前登录态文件所属版本（按 auth.domain 判断）。
    static func currentEdition() -> WorkBuddyEdition? {
        guard let data = try? Data(contentsOf: authFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any],
              let domain = auth["domain"] as? String, !domain.isEmpty else { return nil }
        return domain.contains("workbuddy.ai") || domain.contains("codebuddy.ai")
            ? .international
            : .china
    }

    /// CodeBuddy CLI 会把解析出的网络环境缓存在
    /// `~/.codebuddy/local_storage/entry_<md5("CodeBuddy-Environment-Cache")>.info`。
    /// 国内环境写入 `internal` 后，即使登录态文件换成国际版令牌，CLI 仍会请求
    /// copilot.tencent.com 并返回 401（界面提示 Authentication required）。
    static func environmentCacheURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: ".codebuddy/local_storage")
            .appending(path: "entry_3bab4ce61838088127d444e4cc042d6d.info")
    }

    static func environmentCacheValue(for edition: WorkBuddyEdition) -> String {
        switch edition {
        case .china: return "internal"
        case .international: return "external"
        }
    }

    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// CLI 的本地安装版本，用于定位 `CodeBuddy-Product-Cache:<版本>` 缓存条目。
    static var cliPackageVersion: String? {
        let pkg = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/ai.l0ng.openidea/agents/cli/codebuddy")
            .appending(path: "lib/node_modules/@tencent-ai/codebuddy-code/package.json")
        guard let data = try? Data(contentsOf: pkg),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["version"] as? String, !version.isEmpty else { return nil }
        return version
    }

    /// CLI 把上一环境拉取到的产品配置（含模型目录）缓存在 `local_storage`；
    /// 该缓存不区分账号版本，切到国际版后仍会生成国内版模型列表，需要清掉重拉。
    static func productCacheURLs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let directory = home.appending(path: ".codebuddy/local_storage")
        var keys = ["CodeBuddy-Product-Cache"]
        if let version = cliPackageVersion {
            keys.append("CodeBuddy-Product-Cache:\(version)")
        }
        return keys.map { directory.appending(path: "entry_\(md5Hex($0)).info") }
    }

    /// 清除 CLI 缓存的产品配置，确保下次启动按当前环境重新拉取模型目录。
    static func clearProductCache(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        for url in productCacheURLs(home: home) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 国际版多档上下文模型的默认档位解析（原逻辑优先取远端 defaultLength，如 300K）。
    /// 把多档模型的默认档改为支持档位中的最大值（如 1M）；显式会话选择仍然优先。
    static func maxContextDefaultPatched(_ source: String) -> String? {
        let old = "if(isBudget(eA.contextWindow?.defaultLength))return eA.contextWindow.defaultLength;if(el.length>=2)return el[0];"
        let new = "if(el.length>=2)return Math.max(...el);if(isBudget(eA.contextWindow?.defaultLength))return eA.contextWindow.defaultLength;"
        guard source.contains(old), !source.contains(new) else { return nil }
        return source.replacingOccurrences(of: old, with: new)
    }

    /// 切回国内版时还原上面的补丁，避免国内版也被改成最大上下文默认档。
    static func maxContextDefaultReverted(_ source: String) -> String? {
        let old = "if(isBudget(eA.contextWindow?.defaultLength))return eA.contextWindow.defaultLength;if(el.length>=2)return el[0];"
        let new = "if(el.length>=2)return Math.max(...el);if(isBudget(eA.contextWindow?.defaultLength))return eA.contextWindow.defaultLength;"
        guard source.contains(new), !source.contains(old) else { return nil }
        return source.replacingOccurrences(of: new, with: old)
    }

    /// OpenIDEA 作为外部 ACP 宿主不读取 CLI 的 settings/env 上下文设置，
    /// 默认档来自远端模型配置，因此直接修正 CLI 安装包里的默认档解析。
    static func applyInternationalMaxContextDefault() {
        patchContextDefault(forward: true)
    }

    /// 切回国内版时撤销国际版补丁。
    static func revertInternationalMaxContextDefault() {
        patchContextDefault(forward: false)
    }

    private static func patchContextDefault(forward: Bool) {
        let dist = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/ai.l0ng.openidea/agents/cli/codebuddy")
            .appending(path: "lib/node_modules/@tencent-ai/codebuddy-code/dist")
        let fm = FileManager.default
        for name in ["codebuddy.js", "codebuddy-headless.js"] {
            let url = dist.appending(path: name)
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let backup = URL(fileURLWithPath: url.path + ".agentdock-orig")
            if forward {
                guard let patched = maxContextDefaultPatched(source) else { continue }
                // 首次打补丁前保留原始文件，切回国内版时按原样还原。
                if !fm.fileExists(atPath: backup.path) {
                    try? fm.copyItem(at: url, to: backup)
                    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: backup.path)
                }
                writeCLIFile(patched, to: url)
            } else {
                // 优先用备份精确还原；备份不存在或已被 CLI 更新覆盖时退回字符串逆向还原。
                if let original = try? String(contentsOf: backup, encoding: .utf8),
                   maxContextDefaultPatched(original) == source {
                    writeCLIFile(original, to: url)
                    try? fm.removeItem(at: backup)
                } else if let reverted = maxContextDefaultReverted(source) {
                    writeCLIFile(reverted, to: url)
                }
            }
        }
    }

    private static func writeCLIFile(_ text: String, to url: URL) {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: url.path
            )
        } catch {
            // 写失败不影响切换主流程，下次切换会重试。
        }
    }

    /// 停止使用当前 CodeBuddy 登录态：优先恢复首次切换前的备份，没有备份则移除。
    static func deactivate() {
        let fm = FileManager.default
        let backups = [
            URL(fileURLWithPath: authFileURL.path + ".agentdock-orig"),
            URL(fileURLWithPath: authFileURL.path + ".workbuddybar-orig")
        ]
        if let backup = backups.first(where: { fm.fileExists(atPath: $0.path) }),
           let data = try? Data(contentsOf: backup) {
            try? write(data, to: authFileURL)
            // 恢复出的备份可能属于另一个发行版，同步 CLI 环境缓存避免 401。
            if let edition = edition(from: data) {
                try? syncEnvironmentCache(for: edition)
            }
        } else if fm.fileExists(atPath: authFileURL.path) {
            try? fm.removeItem(at: authFileURL)
        }
        clearProductCache()
    }

    private static func edition(from data: Data) -> WorkBuddyEdition? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = root["auth"] as? [String: Any],
              let domain = auth["domain"] as? String, !domain.isEmpty else { return nil }
        return domain.contains("workbuddy.ai") || domain.contains("codebuddy.ai")
            ? .international
            : .china
    }

    /// 写入登录态前先把 CLI 的环境缓存同步到账号所属版本，保证新会话走对应端点。
    static func syncEnvironmentCache(
        for edition: WorkBuddyEdition,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let fileURL = environmentCacheURL(home: home)
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let value = "\"\(environmentCacheValue(for: edition))\""
            try Data(value.utf8).write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw BridgeError.writeFailed("同步 CodeBuddy 环境缓存失败：\(error.localizedDescription)")
        }
    }

    /// 原子替换登录态文件并移除登出标记；CLI 监听目录，写入后会自动重载。
    static func write(_ data: Data, to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw BridgeError.writeFailed(error.localizedDescription)
        }

        // 首次切换前保留一份原始登录态，便于手动回滚。改名前的备份也算已有备份。
        let backup = URL(fileURLWithPath: fileURL.path + ".agentdock-orig")
        let legacyBackup = URL(fileURLWithPath: fileURL.path + ".workbuddybar-orig")
        if FileManager.default.fileExists(atPath: fileURL.path),
           !FileManager.default.fileExists(atPath: backup.path),
           !FileManager.default.fileExists(atPath: legacyBackup.path) {
            try? FileManager.default.copyItem(at: fileURL, to: backup)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: backup.path
            )
        }

        // 先移除登出标记，否则 CLI 会把登录态文件视为已登出。
        let marker = URL(fileURLWithPath: fileURL.path + ".logged-out")
        if FileManager.default.fileExists(atPath: marker.path) {
            try? FileManager.default.removeItem(at: marker)
        }

        let temp = directory.appending(path: ".\(fileURL.lastPathComponent).wb-\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: temp.path
            )
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: fileURL)
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw BridgeError.writeFailed(error.localizedDescription)
        }
    }

    /// 生成官方登录态结构，保留桌面端文件里的刷新令牌等字段。
    static func sessionData(for account: CheckinAccount) async throws -> Data {
        switch account.credential {
        case .localDesktop:
            guard let url = desktopAuthURL(for: account) else { throw BridgeError.missingToken }
            return try makeLocalSessionData(fileURL: url)

        case let .manual(token):
            guard let edition = account.provider.workBuddyEdition else {
                throw BridgeError.unsupportedProvider
            }
            let normalized = AccessToken.normalize(token)
            guard AccessToken.isUsable(normalized, provider: account.provider) else {
                throw BridgeError.missingToken
            }
            let profile = await AuthReader.fetchProfile(token: normalized, edition: edition)
                ?? AuthReader.profileFromToken(normalized)
            guard let profile else {
                throw BridgeError.invalidSession("无法解析账号信息")
            }
            return try manualSessionData(
                token: normalized,
                profile: profile,
                name: account.name,
                edition: edition,
                refreshToken: account.refreshToken,
                refreshExpiresAt: account.refreshExpiresAt
            )
        }
    }

    // MARK: - 结构生成

    static func makeLocalSessionData(fileURL: URL) throws -> Data {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw BridgeError.missingToken
        }
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeError.invalidSession("不是有效的 JSON")
        }
        guard var auth = root["auth"] as? [String: Any],
              let token = auth["accessToken"] as? String, !token.isEmpty else {
            if let value = (root["auth"] as? [String: Any])?["accessToken"], value is [String: Any] {
                throw BridgeError.encryptedSession
            }
            throw BridgeError.missingToken
        }
        guard var account = root["account"] as? [String: Any],
              let uid = account["uid"] as? String, !uid.isEmpty else {
            throw BridgeError.invalidSession("缺少 account.uid")
        }

        account["lastLogin"] = true
        root["account"] = account

        // 账号列表也保持同一账号为 lastLogin，避免 CLI 选中别的账号。
        if var accounts = root["accounts"] as? [[String: Any]] {
            for index in accounts.indices {
                accounts[index]["lastLogin"] = (accounts[index]["uid"] as? String) == uid
            }
            root["accounts"] = accounts
        } else {
            root["accounts"] = [account]
        }
        auth["accessToken"] = token
        root["auth"] = auth

        guard JSONSerialization.isValidJSONObject(root) else {
            throw BridgeError.invalidSession("登录态包含无法序列化的字段")
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    static func manualSessionData(
        token: String,
        profile: AuthReader.Profile,
        name: String,
        edition: WorkBuddyEdition = .china,
        refreshToken: String? = nil,
        refreshExpiresAt: Date? = nil
    ) throws -> Data {
        let claims = AuthReader.jwtClaims(token) ?? [:]
        let now = Date().timeIntervalSince1970
        let expiry = (claims["exp"] as? NSNumber)?.doubleValue
        let issuer = claims["iss"] as? String
        let domain = issuer.flatMap { URL(string: $0)?.host } ?? edition.host

        var account: [String: Any] = [
            "uid": profile.uid,
            "lastLogin": true,
            "type": profile.type ?? "personal",
        ]
        func put(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { account[key] = value }
        }
        put("nickname", profile.nickname ?? (name.isEmpty ? nil : name))
        put("phoneNumber", profile.phoneNumber)
        put("email", profile.email)
        put("uin", profile.uin)
        put("enterpriseId", profile.enterpriseId)
        put("enterpriseName", profile.enterpriseName)
        put("avatarUrl", profile.avatarUrl)
        put("editionType", profile.editionType)
        put("oneidAccountId", profile.oneidAccountId)
        put("accountType", profile.accountType)

        let normalizedRefresh = refreshToken?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRefresh = !(normalizedRefresh?.isEmpty ?? true)
        var auth: [String: Any] = [
            "accessToken": token,
            "tokenType": "Bearer",
            "refreshToken": hasRefresh ? normalizedRefresh! : "",
            "refreshExpiresIn": 0,
            "domain": domain,
            "lastRefreshTime": Int(now * 1000),
        ]
        if let expiry, expiry > 0 {
            auth["expiresAt"] = Int(expiry * 1000)
            auth["expiresIn"] = max(0, Int(expiry - now))
        }
        if hasRefresh, let refreshExpiresAt {
            auth["refreshExpiresAt"] = Int(refreshExpiresAt.timeIntervalSince1970 * 1000)
            auth["refreshExpiresIn"] = max(0, Int(refreshExpiresAt.timeIntervalSinceNow))
        }

        let root: [String: Any] = [
            "account": account,
            "auth": auth,
            "accounts": [account],
        ]
        guard JSONSerialization.isValidJSONObject(root) else {
            throw BridgeError.invalidSession("字段无法序列化")
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }
}

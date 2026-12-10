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

    /// 账号的 uid：手动账号取自 JWT sub，桌面端账号取自绑定文件。
    static func uid(for account: CheckinAccount) -> String? {
        switch account.credential {
        case let .manual(token):
            return AuthReader.jwtClaims(AccessToken.normalize(token))?["sub"] as? String
        case let .localDesktop(path):
            guard let path,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dict = root["account"] as? [String: Any],
                  let uid = dict["uid"] as? String else { return nil }
            return uid
        }
    }

    /// 账号当前可投递的访问令牌：桌面端账号读取绑定文件，手动账号用保存的令牌。
    static func token(for account: CheckinAccount) -> String? {
        switch account.credential {
        case let .manual(token):
            return AccessToken.normalize(token)
        case let .localDesktop(path):
            guard let path else { return nil }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let auth = root["auth"] as? [String: Any],
                  let token = auth["accessToken"] as? String,
                  !token.isEmpty else { return nil }
            return AccessToken.normalize(token)
        }
    }

    /// 把账号写入 CodeBuddy CLI 的登录态文件。运行中的 CLI 会自动感知变化。
    static func activate(_ account: CheckinAccount) async throws {
        let data = try await sessionData(for: account)
        try write(data, to: authFileURL)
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
        case let .localDesktop(path):
            guard let path else { throw BridgeError.missingToken }
            return try makeLocalSessionData(fileURL: URL(fileURLWithPath: path))

        case let .manual(token):
            guard account.provider == .workbuddy else { throw BridgeError.unsupportedProvider }
            let normalized = AccessToken.normalize(token)
            guard AccessToken.isUsable(normalized, provider: .workbuddy) else {
                throw BridgeError.missingToken
            }
            let profile = await AuthReader.fetchProfile(token: normalized)
                ?? AuthReader.profileFromToken(normalized)
            guard let profile else {
                throw BridgeError.invalidSession("无法解析账号信息")
            }
            return try manualSessionData(token: normalized, profile: profile, name: account.name)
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

    private static func manualSessionData(
        token: String,
        profile: AuthReader.Profile,
        name: String
    ) throws -> Data {
        let claims = AuthReader.jwtClaims(token) ?? [:]
        let now = Date().timeIntervalSince1970
        let expiry = (claims["exp"] as? NSNumber)?.doubleValue
        let issuer = claims["iss"] as? String
        let domain = issuer.flatMap { URL(string: $0)?.host } ?? "www.workbuddy.cn"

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

        var auth: [String: Any] = [
            "accessToken": token,
            "tokenType": "Bearer",
            "refreshToken": "",
            "refreshExpiresIn": 0,
            "domain": domain,
            "lastRefreshTime": Int(now * 1000),
        ]
        if let expiry, expiry > 0 {
            auth["expiresAt"] = Int(expiry * 1000)
            auth["expiresIn"] = max(0, Int(expiry - now))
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

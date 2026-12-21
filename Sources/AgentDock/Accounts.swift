import Foundation

/// Bearer 令牌规范化：容忍 `Bearer ` 前缀、`Authorization:` 头、换行与引号。
enum AccessToken {
    static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.hasPrefix("authorization:") {
            text = String(text.dropFirst("authorization:".count))
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("bearer ") {
            text = String(text.dropFirst("bearer ".count))
        }
        return text
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
    }

    static func isUsable(_ token: String, provider: CheckinProvider = .workbuddy) -> Bool {
        let normalized = normalize(token)
        switch provider {
        case .workbuddy, .workbuddyIntl:
            return AuthReader.looksLikeToken(normalized)
        case .qoder:
            // Qoder PAT 以 pt- 开头；服务端也可能下发 jt-/drt-/jrt- 短期令牌。
            let prefixes = ["pt-", "jt-", "drt-", "jrt-"]
            if prefixes.contains(where: { normalized.hasPrefix($0) }) {
                return normalized.count >= 16
            }
            return AuthReader.looksLikeToken(normalized)
        }
    }
}

enum AccountError: LocalizedError {
    case emptyName
    case invalidToken
    case duplicate(name: String)
    case notFound
    case localSessionUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .emptyName:
            return "请填写账号备注名"
        case .invalidToken:
            return "访问令牌格式无效：WorkBuddy / WorkBuddy 国际版请粘贴 Bearer 后的 JWT；Qoder 请粘贴 pt- 开头的 PAT"
        case let .duplicate(name):
            return "该登录态已属于账号「\(name)」"
        case .notFound:
            return "账号不存在"
        case let .localSessionUnavailable(msg):
            return "读取 WorkBuddy 桌面端登录态失败：\(msg)"
        }
    }
}

/// 签到平台。新增平台时在此扩展，Store 按此字段分发到对应的签到客户端。
enum CheckinProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case workbuddy
    case workbuddyIntl
    case qoder

    var id: String { rawValue }

    var label: String {
        switch self {
        case .workbuddy: return "WorkBuddy"
        case .workbuddyIntl: return "WorkBuddy 国际版"
        case .qoder: return "Qoder CN"
        }
    }

    /// WorkBuddy 账号对应的发行版；Qoder 返回 nil。
    var workBuddyEdition: WorkBuddyEdition? {
        switch self {
        case .workbuddy: return .china
        case .workbuddyIntl: return .international
        case .qoder: return nil
        }
    }

    var isWorkBuddy: Bool { workBuddyEdition != nil }
}

/// 一个可签到的账号（WorkBuddy 或 Qoder CN）。
///
/// 凭据有两种来源：
/// - `localDesktop(path:)`：绑定某个桌面端认证文件，每次执行时重新读取其 Bearer 令牌，
///   自动跟随该账号在桌面端的登录/刷新。仅 WorkBuddy 使用；`path == nil` 表示按优先级自动挑选。
/// - `manual(token:)`：用户粘贴的访问令牌，持久化在本机账号配置中。Qoder 使用 PAT。
///
/// 两个平台的签到接口都以 `Authorization: Bearer` 鉴权，因此凭据只保存令牌，不保存 cookie。
struct CheckinAccount: Identifiable, Codable, Equatable, Sendable {
    enum Credential: Codable, Equatable, Sendable {
        case localDesktop(path: String?)
        case manual(token: String)
    }

    var id: UUID
    var name: String
    /// 旧版 accounts.json 无此字段，解码时默认 WorkBuddy。
    var provider: CheckinProvider
    var credential: Credential
    var isEnabled: Bool
    var createdAt: Date
    var lastRunAt: Date?
    /// 官方插件登录握手返回的刷新令牌；旧账号/手动粘贴的令牌为 nil。
    /// 切给 OpenIDEA 时一并写入登录态文件，CodeBuddy CLI 才能走官方刷新链路。
    var refreshToken: String?
    /// 刷新令牌到期时间（来自登录握手的 refreshExpiresIn）。
    var refreshExpiresAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        provider: CheckinProvider = .workbuddy,
        credential: Credential,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        lastRunAt: Date? = nil,
        refreshToken: String? = nil,
        refreshExpiresAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.credential = credential
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.lastRunAt = lastRunAt
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, provider, credential, isEnabled, createdAt, lastRunAt
        case refreshToken, refreshExpiresAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        provider = try container.decodeIfPresent(CheckinProvider.self, forKey: .provider) ?? .workbuddy
        credential = try container.decode(Credential.self, forKey: .credential)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastRunAt = try container.decodeIfPresent(Date.self, forKey: .lastRunAt)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        refreshExpiresAt = try container.decodeIfPresent(Date.self, forKey: .refreshExpiresAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(provider, forKey: .provider)
        try container.encode(credential, forKey: .credential)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try container.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try container.encodeIfPresent(refreshExpiresAt, forKey: .refreshExpiresAt)
    }

    var isLocal: Bool {
        if case .localDesktop = credential { return true }
        return false
    }

    /// 绑定的桌面端认证文件路径；nil 表示自动选择。
    var desktopPath: String? {
        if case let .localDesktop(path) = credential { return path }
        return nil
    }

    var manualToken: String? {
        if case let .manual(token) = credential { return token }
        return nil
    }

    var sourceLabel: String {
        switch provider {
        case .workbuddy, .workbuddyIntl:
            return isLocal ? "桌面端登录态" : "登录添加"
        case .qoder:
            return "PAT 令牌"
        }
    }
}

/// 账号列表的纯校验逻辑，独立于 UI / 网络，便于离线验证。
enum AccountPolicy {
    /// 保证备注名唯一；为空时按现有账号数量生成默认名。
    static func uniqueName(_ preferred: String, existing: [CheckinAccount], excluding: UUID? = nil) -> String {
        let base = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = base.isEmpty ? "账号 \(existing.count + 1)" : base
        let taken = Set(existing.filter { $0.id != excluding }.map(\.name))

        if !taken.contains(name) { return name }
        var index = 2
        while taken.contains("\(name) (\(index))") { index += 1 }
        return "\(name) (\(index))"
    }

    /// 校验手动令牌并返回规范化结果。
    /// 同一个登录态不允许重复添加，避免定时任务对同一账号重复请求。
    static func validateManualToken(
        _ rawToken: String,
        provider: CheckinProvider = .workbuddy,
        existing: [CheckinAccount],
        excluding: UUID? = nil
    ) throws -> String {
        let normalized = AccessToken.normalize(rawToken)
        guard AccessToken.isUsable(normalized, provider: provider) else { throw AccountError.invalidToken }
        let duplicate = existing.first { account in
            guard account.id != excluding, account.provider == provider else { return false }
            if let token = account.manualToken,
               AccessToken.normalize(token) == normalized { return true }
            if account.isLocal,
               let token = OpenIDEABridge.token(for: account),
               AccessToken.normalize(token) == normalized { return true }
            return false
        }
        if let duplicate { throw AccountError.duplicate(name: duplicate.name) }
        return normalized
    }

    /// 校验并规范化新账号；返回可直接落盘的备注名与令牌。
    static func validateNewAccount(
        name: String,
        token: String,
        provider: CheckinProvider = .workbuddy,
        existing: [CheckinAccount]
    ) throws -> (name: String, token: String) {
        (uniqueName(name, existing: existing),
         try validateManualToken(token, provider: provider, existing: existing))
    }

    /// 本地桌面端登录态的默认备注名（`fallback` 仅在读不到账号名时使用）。
    static func localAccountName(
        session: AuthReader.Session,
        existing: [CheckinAccount]
    ) -> String {
        uniqueName(session.displayName ?? "桌面端账号", existing: existing)
    }

    /// 该认证文件是否已被某个桌面端账号引用。
    static func isDesktopFileTaken(_ url: URL, existing: [CheckinAccount]) -> Bool {
        let path = url.standardizedFileURL.path
        return existing.contains { $0.desktopPath == path }
    }
}

/// 账号配置落盘位置与读写。
///
/// 文件默认位于 `~/Library/Application Support/AgentDock/accounts.json`，
/// 目录权限 0700、文件权限 0600，仅当前用户可读。
/// 首次启动会把改名前的 `WorkBuddyBar/accounts.json` 复制过来。
struct AccountFileStore {
    enum StoreError: LocalizedError {
        case decode(String)
        case io(String)

        var errorDescription: String? {
            switch self {
            case let .decode(msg): return "账号配置解析失败：\(msg)"
            case let .io(msg): return "账号配置读写失败：\(msg)"
            }
        }
    }

    struct FileContents: Codable {
        var version: Int
        var accounts: [CheckinAccount]
    }

    var fileURL: URL

    init(fileURL: URL = AccountFileStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support")
        return base.appending(path: "AgentDock")
    }

    static var defaultFileURL: URL {
        supportDirectory.appending(path: "accounts.json")
    }

    private static var legacyFileURL: URL {
        supportDirectory.deletingLastPathComponent()
            .appending(path: "WorkBuddyBar/accounts.json")
    }

    func load() throws -> [CheckinAccount] {
        migrateLegacyIfNeeded()
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let contents = try decoder.decode(FileContents.self, from: data)
            guard contents.version <= 1 else {
                throw StoreError.decode("不支持的配置版本 \(contents.version)")
            }
            return contents.accounts
        } catch let error as StoreError {
            backupCorruptFileIfNeeded()
            throw error
        } catch {
            backupCorruptFileIfNeeded()
            throw StoreError.decode(error.localizedDescription)
        }
    }

    /// 解码失败时把坏配置另存一份，避免后续保存覆盖后无法找回。
    private func backupCorruptFileIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backup = URL(fileURLWithPath: fileURL.path + ".corrupt-\(stamp)")
        guard !fm.fileExists(atPath: backup.path) else { return }
        try? fm.copyItem(at: fileURL, to: backup)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    }

    /// 只在默认配置路径上迁移，避免影响 SelfTest 使用的临时文件。
    private func migrateLegacyIfNeeded() {
        guard fileURL.standardizedFileURL == Self.defaultFileURL.standardizedFileURL else { return }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: fileURL.path),
              fm.fileExists(atPath: Self.legacyFileURL.path) else { return }

        do {
            try fm.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.copyItem(at: Self.legacyFileURL, to: fileURL)
            try fm.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            // 迁移失败不阻塞启动：旧文件仍可读，保存时会写新路径。
        }
    }

    func save(_ accounts: [CheckinAccount]) throws {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(FileContents(version: 1, accounts: accounts))
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw StoreError.io(error.localizedDescription)
        }
    }
}

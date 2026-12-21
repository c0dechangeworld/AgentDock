import Foundation

/// 执行日志分类：登录、签到、刷新、OpenIDEA 切换及账号管理。
enum ExecutionLogKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case login
    case checkin
    case refresh
    case accountSwitch = "switch"
    case account

    var id: String { rawValue }

    var label: String {
        switch self {
        case .login: return "登录"
        case .checkin: return "签到"
        case .refresh: return "刷新"
        case .accountSwitch: return "切换"
        case .account: return "账号"
        }
    }

    var systemImage: String {
        switch self {
        case .login: return "person.badge.key"
        case .checkin: return "checkmark.circle"
        case .refresh: return "arrow.clockwise"
        case .accountSwitch: return "arrow.left.arrow.right"
        case .account: return "person.crop.circle"
        }
    }
}

/// 一条执行日志。不记录令牌、Cookie 等敏感信息。
struct ExecutionLogEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var date: Date
    var kind: ExecutionLogKind
    var accountName: String
    var providerLabel: String?
    var success: Bool
    /// 中性跳过（已签到 / 不在活动范围 / 活动结束）。
    var skipped: Bool?
    var message: String

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        kind: ExecutionLogKind,
        accountName: String = "",
        providerLabel: String? = nil,
        success: Bool = true,
        skipped: Bool = false,
        message: String
    ) {
        self.id = id
        self.date = date
        self.kind = kind
        self.accountName = accountName
        self.providerLabel = providerLabel
        self.success = success
        self.skipped = skipped
        self.message = message
    }
}

/// 执行日志落盘：`~/Library/Application Support/AgentDock/execution-log.json`（0600）。
/// 新日志在前，最多保留 `maxEntries` 条。
struct ExecutionLogFileStore {
    static let maxEntries = 300

    var fileURL: URL

    init(fileURL: URL = ExecutionLogFileStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    static var defaultFileURL: URL {
        AccountFileStore.supportDirectory.appending(path: "execution-log.json")
    }

    static func trimmed(_ entries: [ExecutionLogEntry]) -> [ExecutionLogEntry] {
        entries.count > maxEntries ? Array(entries.prefix(maxEntries)) : entries
    }

    func load() -> [ExecutionLogEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode([ExecutionLogEntry].self, from: data)
        } catch {
            backupCorruptFileIfNeeded()
            return []
        }
    }

    /// 日志文件损坏时另存备份，避免下一次写入直接覆盖原文件。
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

    func save(_ entries: [ExecutionLogEntry]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(Self.trimmed(entries))
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}

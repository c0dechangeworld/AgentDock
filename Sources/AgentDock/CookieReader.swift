import Foundation
import SQLite3

/// 从已登录的 WorkBuddy 桌面端本地 cookie 库读取会话。
///
/// **仅用于诊断**：签到接口以 `Authorization: Bearer` 鉴权（见 `AuthReader`），
/// 这里的 cookie 不参与鉴权，只用来判断桌面端会话库是否存在、cookie 何时到期。
///
/// 桌面端把 cookie 存在 `~/.workbuddy/app/session/Cookies`（Chromium/Electron
/// 的 SQLite 格式），当前版本写入的 `value` 列为明文（`encrypted_value` 为空），
/// 因此无需解密 Keychain 即可读取。
struct CookieReader {
    struct Session: Sendable {
        var cookie: String
        var source: URL
        var expiresAt: Date?
    }

    enum ReadError: LocalizedError {
        case notFound
        case noCookies
        case sqlite(String)

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "未找到 WorkBuddy 本地会话（请先登录 WorkBuddy 桌面端）"
            case .noCookies:
                return "WorkBuddy 会话库存在但没有 workbuddy.cn 的 cookie"
            case let .sqlite(msg):
                return "读取 cookie 库失败：\(msg)"
            }
        }
    }

    /// 候选路径：默认 session，其次各 WebView partition。
    static var candidateURLs: [URL] {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".workbuddy/app/session")
        var urls = [base.appending(path: "Cookies")]
        let partitions = base.appending(path: "Partitions")
        if let entries = try? FileManager.default.contentsOfDirectory(at: partitions,
                                                                      includingPropertiesForKeys: nil) {
            urls.append(contentsOf: entries
                .filter { $0.hasDirectoryPath }
                .map { $0.appending(path: "Cookies") })
        }
        return urls
    }

    func read() throws -> Session {
        var lastError: String?
        for url in Self.candidateURLs {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                if let session = try readOne(url) { return session }
            } catch {
                lastError = error.localizedDescription
            }
        }
        if let lastError { throw ReadError.sqlite(lastError) }
        throw ReadError.notFound
    }

    /// 读取单个 cookie 库，返回拼接好的 Cookie 头；没有可用 cookie 时返回 nil。
    func readOne(_ url: URL) throws -> Session? {
        // 复制到临时文件再读，避免与正在运行的 WorkBuddy 抢 WAL 锁。
        let tmp = FileManager.default.temporaryDirectory
            .appending(path: "wb-cookies-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try? FileManager.default.copyItem(at: url, to: tmp)
        if !FileManager.default.fileExists(atPath: tmp.path) {
            throw ReadError.sqlite("无法读取 \(url.path)")
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw ReadError.sqlite("sqlite open 失败")
        }
        defer { sqlite3_close(db) }

        let sql = """
            SELECT name, value, expires_utc FROM cookies
            WHERE (host_key = 'www.workbuddy.cn' OR host_key = '.workbuddy.cn'
                   OR host_key = 'www.codebuddy.cn' OR host_key = '.codebuddy.cn')
              AND value IS NOT NULL AND length(value) > 0
            ORDER BY name
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw ReadError.sqlite(msg)
        }
        defer { sqlite3_finalize(stmt) }

        var pairs: [String] = []
        var expiry: Date?
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = String(cString: sqlite3_column_text(stmt, 0))
            let value = String(cString: sqlite3_column_text(stmt, 1))
            let expires = sqlite3_column_int64(stmt, 2)
            pairs.append("\(name)=\(value)")
            // Chromium 时间基准：1601-01-01 起的微秒。
            if expires > 0 {
                let seconds = Double(expires) / 1_000_000 - 11_644_473_600
                let date = Date(timeIntervalSince1970: seconds)
                if expiry == nil || date < (expiry ?? .distantFuture) { expiry = date }
            }
        }

        guard !pairs.isEmpty else { return nil }
        return Session(cookie: pairs.joined(separator: "; "), source: url, expiresAt: expiry)
    }
}

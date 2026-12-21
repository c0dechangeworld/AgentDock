import Foundation

/// 把 AgentDock 里的 Qoder CN 账号投递给 OpenIDEA 的 Qoder CN 智能体。
///
/// Qoder CLICN 只从 `QODERCN_PERSONAL_ACCESS_TOKEN` 读取 PAT，且不会持久化。
/// 因此这里不写 OpenIDEA 的登录态文件，而是覆盖内置 `qodercn` 智能体的启动命令：
/// 用一个包装脚本在每次启动时读取当前账号的 PAT，再 exec `qoderclicn --acp`。
/// 切换账号只改 token 文件，新任务启动的 Qoder 进程自然使用新账号与模型。
enum OpenIDEAQoderBridge {
    enum BridgeError: LocalizedError {
        case unsupportedProvider
        case missingToken
        case invalidToken
        case installFailed(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedProvider:
                return "只有 Qoder CN 账号可以切换给 Qoder CN 智能体使用"
            case .missingToken:
                return "该 Qoder 账号没有 PAT，请重新添加"
            case .invalidToken:
                return "Qoder PAT 格式无效，请重新生成 pt- 开头的 PAT"
            case let .installFailed(msg):
                return "安装 OpenIDEA Qoder CN 集成失败：\(msg)"
            case let .writeFailed(msg):
                return "写入 Qoder 当前账号失败：\(msg)"
            }
        }
    }

    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/AgentDock")
    }

    private static var legacySupportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/WorkBuddyBar")
    }

    /// 当前 Qoder CN 账号的 PAT；包装脚本每次启动都读它。
    static var tokenFileURL: URL {
        supportDirectory.appending(path: "qoder-active-token")
    }

    /// OpenIDEA 调用的包装脚本。
    static var wrapperURL: URL {
        supportDirectory.appending(path: "bin/qoder-cn-agent")
    }

    /// 覆盖 OpenIDEA 内置 Qoder CN 智能体的启动命令。
    static var agentConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/ai.l0ng.openidea/agents/qodercn.toml")
    }

    static func currentToken() -> String? {
        guard let data = try? Data(contentsOf: tokenFileURL),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// 从改名前的 WorkBuddyBar 目录接管 token，并把旧的 agent 配置改指向新包装脚本。
    static func migrateLegacyIfNeeded() {
        let fm = FileManager.default
        let legacyToken = legacySupportDirectory.appending(path: "qoder-active-token")
        var migratedLegacy = false
        if !fm.fileExists(atPath: tokenFileURL.path),
           fm.fileExists(atPath: legacyToken.path) {
            try? fm.createDirectory(
                at: supportDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.copyItem(at: legacyToken, to: tokenFileURL)
            try? fm.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: tokenFileURL.path
            )
            migratedLegacy = true
        }

        // 只刷新我们自己写过的配置；用户手动改过的 qodercn.toml 不再自动覆盖。
        let existing = try? String(contentsOf: agentConfigURL, encoding: .utf8)
        let managed = existing?.contains("Managed by AgentDock") == true
            || existing?.contains("Managed by WorkBuddyBar") == true
        if managed || migratedLegacy {
            try? installIntegration()
        }
    }

    /// 切换 Qoder CN 智能体使用的账号。
    static func activate(_ account: CheckinAccount) throws {
        guard account.provider == .qoder else { throw BridgeError.unsupportedProvider }
        guard let raw = account.manualToken else { throw BridgeError.missingToken }
        let token = AccessToken.normalize(raw)
        guard AccessToken.isUsable(token, provider: .qoder) else { throw BridgeError.invalidToken }

        try installIntegration()
        try writeToken(token)
    }

    /// 移除当前账号时清空 token，避免包装脚本继续使用已删除账号的 PAT。
    static func clearToken() {
        try? FileManager.default.removeItem(at: tokenFileURL)
    }

    // MARK: - 安装

    /// 写入包装脚本和 `agents/qodercn.toml`；内容未变化时不重复落盘。
    static func installIntegration() throws {
        do {
            try FileManager.default.createDirectory(
                at: wrapperURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try writeIfChanged(wrapperScript, to: wrapperURL, permissions: 0o700)

            let directory = agentConfigURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )

            // 只备份一次用户原有的 qodercn.toml；旧版 WorkBuddyBar 写入的文件视为自有配置。
            let backup = URL(fileURLWithPath: agentConfigURL.path + ".agentdock-orig")
            if FileManager.default.fileExists(atPath: agentConfigURL.path),
               !FileManager.default.fileExists(atPath: backup.path) {
                let existing = try? String(contentsOf: agentConfigURL, encoding: .utf8)
                let managed = existing?.contains("Managed by AgentDock") == true
                    || existing?.contains("Managed by WorkBuddyBar") == true
                if !managed {
                    try? FileManager.default.copyItem(at: agentConfigURL, to: backup)
                }
            }

            try writeIfChanged(
                agentConfig(command: wrapperURL.path),
                to: agentConfigURL,
                permissions: 0o600
            )
        } catch let error as BridgeError {
            throw error
        } catch {
            throw BridgeError.installFailed(error.localizedDescription)
        }
    }

    static func writeToken(_ token: String) throws {
        do {
            try FileManager.default.createDirectory(
                at: tokenFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try writeIfChanged(token + "\n", to: tokenFileURL, permissions: 0o600)
        } catch {
            throw BridgeError.writeFailed(error.localizedDescription)
        }
    }

    private static func writeIfChanged(_ text: String, to url: URL, permissions: Int) throws {
        let data = Data(text.utf8)
        if let existing = try? Data(contentsOf: url), existing == data { return }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )
    }

    // MARK: - 生成内容（离线可测）

    static func agentConfig(command: String) -> String {
        """
        # Managed by AgentDock. Overrides the built-in Qoder CN agent so it
        # authenticates with the account selected in AgentDock.
        name = "Qoder CN"
        driver = "acp"
        command = "\(command)"
        args = ["--acp"]
        """ + "\n"
    }

    static let wrapperScript = """
    #!/bin/bash
    # Managed by AgentDock: inject the selected Qoder CN PAT before starting ACP.
    set -euo pipefail

    TOKEN_FILE="$HOME/Library/Application Support/AgentDock/qoder-active-token"
    if [ -r "$TOKEN_FILE" ]; then
      TOKEN="$(cat "$TOKEN_FILE" 2>/dev/null || true)"
      if [ -n "$TOKEN" ]; then
        export QODERCN_PERSONAL_ACCESS_TOKEN="$TOKEN"
      fi
    fi

    CLI=""
    for candidate in "$HOME/.local/bin/qoderclicn" "$HOME/.qoder-cn/bin/qoderclicn/qoderclicn"; do
      if [ -x "$candidate" ]; then
        CLI="$candidate"
        break
      fi
    done
    if [ -z "$CLI" ]; then
      for candidate in "$HOME"/.qoder-cn/bin/qoderclicn/qoderclicn-*; do
        if [ -x "$candidate" ]; then
          CLI="$candidate"
          break
        fi
      done
    fi
    if [ -z "$CLI" ]; then
      CLI="$(command -v qoderclicn || true)"
    fi
    if [ -z "$CLI" ]; then
      echo "AgentDock: qoderclicn not found" >&2
      exit 127
    fi

    exec "$CLI" "$@"
    """
}

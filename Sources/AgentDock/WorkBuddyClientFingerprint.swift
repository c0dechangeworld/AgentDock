import Foundation

/// 还原官方 WorkBuddy 桌面端在 `daily-checkin` / `checkin-activity-status` 上的客户端指纹。
///
/// 逆向 `WorkBuddy AI.app`（5.12.5，国际版）与 `WorkBuddy.app`（5.13.1，国内版）得到：
/// - 签到请求的 UA 不是浏览器 UA，而是 `getCheckinUserAgent()` 返回的
///   `buildWorkbuddyBrandUserAgent(version)` → `WorkBuddy/<version>`；
/// - `postCheckin` 在请求上注入 `X-Device-Token`（`getTuringDeviceTokenResult()`），
///   即 Turing 风控 SDK 生成的设备令牌（v3: 前缀，约 1KB）；
/// - 常规鉴权头里还有 `X-User-Id`（`AuthenticationManager.buildAuthHeaders`）。
///
/// 国际版 Turing 配置（product config `config.turingSdk`）：
/// `channelId=400111`、`tmfServerUrl=https://www.turingfraud.net`、SDK variant=overseas。
/// 桌面端安装包内 `Contents/Resources/app.asar.unpacked/cli/vendor/turing/<arch>/turing_sdk.node`
/// 提供了带 `pumpMainQueue` 的原生绑定，可以直接在 Electron 的 Node 模式
/// （`ELECTRON_RUN_AS_NODE=1`）下采集设备令牌；采集期间必须持续调用
/// `pumpMainQueue`，否则请求会以 `-1001` 超时。
enum WorkBuddyClientFingerprint {
    /// 子进程输出里设备令牌行的前缀，避免与 SDK 其它日志混淆。
    static let tokenLinePrefix = "AGENTDOCK_DEVICE_TOKEN:"
    /// 设备令牌缓存时长（官方桌面端 `refreshIntervalMs` 为 5 分钟）。
    static let tokenTTL: TimeInterval = 240
    /// 失败结果缓存时长，避免网络/SDK 异常时每次签到都拉起子进程。
    static let failureTTL: TimeInterval = 30
    /// 采集超时。
    static let captureTimeout: TimeInterval = 20

    private struct CacheEntry {
        var token: String?
        var expiresAt: Date
    }

    private static let lock = NSLock()
    private static var cache: [WorkBuddyEdition: CacheEntry] = [:]

    // MARK: - User-Agent

    /// 官方 `buildWorkbuddyBrandUserAgent`: `${brand}/${version || "unknown"}`。
    static func userAgent(version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return "WorkBuddy/\(trimmed.isEmpty ? "unknown" : trimmed)"
    }

    static func userAgent(for edition: WorkBuddyEdition) -> String {
        userAgent(version: clientVersion(for: edition))
    }

    /// 本机已安装的桌面端版本（Info.plist `CFBundleShortVersionString`），
    /// 应用不存在时退回该发行版的已知版本。
    static func clientVersion(for edition: WorkBuddyEdition) -> String {
        if let app = appBundleURL(for: edition),
           let plist = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")),
           let version = plist["CFBundleShortVersionString"] as? String,
           !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return version.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return edition.fallbackClientVersion
    }

    // MARK: - 路径

    static func appBundleURL(for edition: WorkBuddyEdition) -> URL? {
        let fm = FileManager.default
        let candidates = [
            URL(fileURLWithPath: "/Applications").appending(path: edition.desktopAppName),
            fm.homeDirectoryForCurrentUser
                .appending(path: "Applications")
                .appending(path: edition.desktopAppName),
        ]
        return candidates.first { fm.fileExists(atPath: $0.appending(path: "Contents/Info.plist").path) }
    }

    /// Electron 可执行文件；设置 `ELECTRON_RUN_AS_NODE=1` 后就是 Node 运行时。
    static func nodeRuntimeURL(for edition: WorkBuddyEdition) -> URL? {
        guard let app = appBundleURL(for: edition) else { return nil }
        let macos = app.appending(path: "Contents/MacOS")
        for name in ["Electron", edition.desktopAppName.replacingOccurrences(of: ".app", with: "")] {
            let url = macos.appending(path: name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// 带 `pumpMainQueue` 的 Turing 原生绑定（应用内置 CLI 的 vendor 目录）。
    static func turingAddonURL(for edition: WorkBuddyEdition) -> URL? {
        let fm = FileManager.default
        let archDir = turingArchDirectory()
        var candidates: [URL] = []
        if let app = appBundleURL(for: edition) {
            let unpacked = app.appending(path: "Contents/Resources/app.asar.unpacked")
            candidates.append(unpacked.appending(path: "cli/vendor/turing/\(archDir)/turing_sdk.node"))
            candidates.append(unpacked.appending(path: "node_modules/@genie/agent-harness/cli/vendor/turing/\(archDir)/turing_sdk.node"))
            candidates.append(unpacked.appending(path: "native/turing-sdk/build/Release/turing_sdk.node"))
        }
        // OpenIDEA 内置 CodeBuddy CLI 的 vendor 目录（国内环境常见）。
        candidates.append(
            fm.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/ai.l0ng.openidea/agents/cli/codebuddy")
                .appending(path: "lib/node_modules/@tencent-ai/codebuddy-code/vendor/turing/\(archDir)/turing_sdk.node")
        )
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    static func turingArchDirectory() -> String {
        #if arch(arm64)
        return "darwin-arm64"
        #else
        return "darwin-x64"
        #endif
    }

    // MARK: - 设备令牌

    /// 取 Turing 设备令牌（带缓存）。采集失败返回 nil，调用方应继续发签到请求。
    static func deviceToken(for edition: WorkBuddyEdition) -> String? {
        lock.lock()
        if let entry = cache[edition], entry.expiresAt > Date() {
            lock.unlock()
            return entry.token
        }
        lock.unlock()

        let token = captureDeviceToken(for: edition)

        lock.lock()
        cache[edition] = CacheEntry(
            token: token,
            expiresAt: Date().addingTimeInterval(token == nil ? failureTTL : tokenTTL)
        )
        lock.unlock()
        return token
    }

    /// 清空缓存（测试/切账号用）。
    static func resetCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    static func captureDeviceToken(for edition: WorkBuddyEdition) -> String? {
        guard let runtime = nodeRuntimeURL(for: edition),
              let addon = turingAddonURL(for: edition) else { return nil }

        let config: [String: Any] = [
            "addonPath": addon.path,
            "channelId": edition.turingChannelID,
            "productName": edition.turingProductName,
            "productVersion": clientVersion(for: edition),
            "tmfServerURL": edition.turingTMFServerURL ?? "",
            "keychainStorageEnabled": edition.turingTMFServerURL != nil,
            "timeoutMs": 15000,
        ]
        guard let configData = try? JSONSerialization.data(withJSONObject: config),
              let configText = String(data: configData, encoding: .utf8) else { return nil }

        let process = Process()
        process.executableURL = runtime
        process.arguments = ["-e", workerScript]
        var env = ProcessInfo.processInfo.environment
        env["ELECTRON_RUN_AS_NODE"] = "1"
        env["AGENTDOCK_TURING_CONFIG"] = configText
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        if finished.wait(timeout: .now() + captureTimeout) == .timedOut {
            process.terminate()
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return parseDeviceToken(from: output)
    }

    /// 从子进程 stdout 中解析设备令牌（纯函数，便于离线自检）。
    static func parseDeviceToken(from output: String) -> String? {
        for rawLine in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(tokenLinePrefix) else { continue }
            let token = line.dropFirst(tokenLinePrefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.count >= 64, token.hasPrefix("v3:") else { continue }
            return token
        }
        return nil
    }

    /// 在 Electron Node 模式下运行的采集脚本：
    /// configure → 定时 pumpMainQueue → fetchDeviceToken → 输出令牌。
    static let workerScript = """
    (function () {
      var cfg = JSON.parse(process.env.AGENTDOCK_TURING_CONFIG || '{}');
      var binding = require(cfg.addonPath);
      if (cfg.tmfServerURL) {
        binding.configure(cfg.channelId, cfg.productName, cfg.productVersion,
                          cfg.keychainStorageEnabled === true, cfg.tmfServerURL);
      } else {
        binding.configure(cfg.channelId, cfg.productName, cfg.productVersion,
                          cfg.keychainStorageEnabled === true);
      }
      var pump = setInterval(function () {
        try { if (binding.pumpMainQueue) binding.pumpMainQueue(); } catch (e) {}
      }, 10);
      Promise.resolve()
        .then(function () {
          return binding.fetchDeviceToken({
            usingCachedMessage: true,
            includesOutdatedMessage: true,
            includesDeviceInfo: true,
            timeoutMs: cfg.timeoutMs || 15000
          });
        })
        .then(function (token) {
          clearInterval(pump);
          process.stdout.write('AGENTDOCK_DEVICE_TOKEN:' + String(token || '') + '\\n');
          process.exit(0);
        })
        .catch(function (err) {
          clearInterval(pump);
          process.stderr.write(String((err && err.message) || err) + '\\n');
          process.exit(3);
        });
    })();
    """
}

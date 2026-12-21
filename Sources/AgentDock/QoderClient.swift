import Foundation

/// Qoder CN 签到接口配置（逆向自桌面端活动页，非官方公开 API）。
///
/// 国内版与国际版凭据、设备身份互不通用；这里只实现国内版。
/// - 活动列表：`GET /sash/api/v1/me/campaigns?clientType=10`
/// - 领取：`POST /sash/api/v1/me/campaigns/{campaignId}/claim`（空 body）
/// - 额度：`GET /sash/api/v2/me/usage`，签到 Credits 落在 `addOnQuota`
enum QoderEndpoints {
    static let origin = URL(string: "https://openapi.qoder.com.cn")!

    static func campaigns(clientType: Int = 10) -> URL {
        let base = origin.appending(path: "/sash/api/v1/me/campaigns")
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "clientType", value: String(clientType))]
        return components.url!
    }

    static func claim(campaignID: String) -> URL {
        origin.appending(path: "/sash/api/v1/me/campaigns/\(campaignID)/claim")
    }

    static let usage = origin.appending(path: "/sash/api/v2/me/usage")
    /// PAT 兑换短期 job token；此接口不需要 Cosy 头。
    static let jobTokenExchange = origin.appending(path: "/api/v1/jobToken/exchange")
}

/// Qoder 桌面端写入的设备身份；`token` / `type` 必须成对发送，缺一则活动列表
/// 只返回 VIEW_DETAILS 横幅，看不到每日签到项。
struct QoderMachine: Sendable {
    var token: String
    var type: String
    var code: String?
    var hostname: String?
    var id: String?
    var os: String?
    var version: String?

    /// 国内版与国际版设备身份不同，先 CN 后国际版兜底。
    static var cacheURLs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appending(path: ".qoder-cn/umid-cache.json"),
            home.appending(path: ".qoder-cn/shared_client/cache/machine_token.json"),
            home.appending(path: ".qoder/shared_client/cache/machine_token.json")
        ]
    }

    /// 桌面端拉活动前会调用自带的 umid/runtime-info 取真值；缓存文件可能滞后。
    static var runtimeInfoURLs: [URL] {
        let paths = [
            "/Applications/Qoder CN.app/Contents/Resources/umid/runtime-info",
            "\(NSHomeDirectory())/Applications/Qoder CN.app/Contents/Resources/umid/runtime-info"
        ]
        return paths.map { URL(fileURLWithPath: $0) }
    }

    /// 每次执行都重新读取，跟随桌面端刷新后的设备身份。
    static func load() -> QoderMachine? {
        for url in runtimeInfoURLs where FileManager.default.fileExists(atPath: url.path) {
            let process = Process()
            process.executableURL = url
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            do {
                try process.run()
            } catch {
                continue
            }
            let semaphore = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in semaphore.signal() }
            if semaphore.wait(timeout: .now() + 5) == .timedOut {
                process.terminate()
                _ = semaphore.wait(timeout: .now() + 1)
                continue
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if process.terminationStatus == 0, let machine = parse(data) { return machine }
        }
        for url in cacheURLs {
            guard let data = try? Data(contentsOf: url), let machine = parse(data) else { continue }
            return machine
        }
        return nil
    }

    /// 兼容三套键名：machine_token.json 的 token/type、runtime-info 与 umid-cache 的驼峰风格。
    static func parse(_ data: Data) -> QoderMachine? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let info = root["info"] as? [String: Any] ?? root
        let token = (info["token"] as? String) ?? (info["machineToken"] as? String)
        let type = (info["type"] as? String) ?? (info["machineType"] as? String)
        guard let token, !token.isEmpty, let type, !type.isEmpty else { return nil }
        return QoderMachine(
            token: token,
            type: type,
            code: (info["code"] as? String) ?? (info["machineCode"] as? String),
            hostname: root["hostname"] as? String,
            id: root["id"] as? String,
            os: root["os"] as? String,
            version: root["version"] as? String
        )
    }
}

/// PAT（`pt-`）换取 24 小时的 job token（`jt-`）；兑换失败时上层回退为 PAT 直传。
enum QoderTokenExchange {
    static func parseJobToken(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (root["token"] as? String) ?? (root["accessToken"] as? String),
              !token.isEmpty else { return nil }
        return token
    }

    static func exchange(pat: String) async throws -> String {
        var request = URLRequest(url: QoderEndpoints.jobTokenExchange, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Qoder", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["personal_token": pat])

        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await URLSession.shared.data(for: request)
        } catch {
            throw QoderClient.ClientError.transport(error.localizedDescription)
        }
        guard let http = rawResponse as? HTTPURLResponse else {
            throw QoderClient.ClientError.transport("无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw QoderClient.ClientError.http(http.statusCode)
        }
        guard let token = parseJobToken(data) else {
            throw QoderClient.ClientError.badPayload("jobToken/exchange 未返回 jt- 令牌")
        }
        return token
    }
}

/// 直接对 openapi.qoder.com.cn 发起签到请求。
struct QoderClient {
    struct Benefit: Decodable, Sendable {
        var kind: String?
        var amount: Int?
    }

    struct Campaign: Decodable, Sendable {
        var campaignId: String?
        var campaignKey: String?
        var claimStatus: String?
        var actionType: String?
        var benefit: Benefit?
    }

    struct CampaignsPayload: Decodable, Sendable {
        /// 顶层 `claimable` 在「已领过」与「没有活动」时都是 false，不可当判据。
        var claimable: Bool?
        var campaigns: [Campaign]?
    }

    struct ClaimPayload: Decodable, Sendable {
        var grantId: String?
        var status: String?
        /// 幂等判据：重复领取仍是 HTTP 200，但 replayed=true 且不发放新权益。
        var replayed: Bool?
        var benefit: Benefit?
        var claimedAt: String?
        var grantedAt: String?
        var expiresAt: String?
    }

    enum ClientError: LocalizedError {
        case unauthorized
        case missingMachineIdentity
        case http(Int)
        case transport(String)
        case badPayload(String)

        var errorDescription: String? {
            switch self {
            case .unauthorized:
                return "Qoder 令牌失效，请在 qoder.cn 重新生成 PAT 后更新账号"
            case .missingMachineIdentity:
                return "未找到 Qoder 设备身份，请先启动并登录 Qoder CN 桌面端或 qoderclicn"
            case let .http(code):
                return "Qoder 服务端返回 HTTP \(code)"
            case let .transport(msg):
                return "网络错误：\(msg)"
            case let .badPayload(msg):
                return "Qoder 响应解析失败：\(msg)"
            }
        }
    }

    let token: String
    let machine: QoderMachine?
    var userAgent = "Qoder"
    /// 一次签到流程只兑换一次 PAT；null 表示还未解析。
    private var resolvedToken: String?

    init(token: String, machine: QoderMachine? = QoderMachine.load()) {
        self.token = token
        self.machine = machine
    }

    /// PAT 先换成 jt-；兑换失败则回退 PAT 直传，由签到接口判定是否可用。
    private mutating func bearer() async throws -> String {
        if let resolvedToken { return resolvedToken }
        let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("pt-") {
            resolvedToken = (try? await QoderTokenExchange.exchange(pat: raw)) ?? raw
        } else {
            resolvedToken = raw
        }
        return resolvedToken!
    }

    mutating func fetchStatus() async throws -> CheckinStatus {
        let payload = try await getCampaigns()
        let benefitCampaigns = payload.campaigns?.filter { $0.actionType?.uppercased() == "CLAIM_BENEFIT" } ?? []
        let claimable = Self.claimableCampaign(in: payload)
        let claimed = benefitCampaigns.filter { $0.claimStatus?.uppercased() == "CLAIMED" }
        let checkedIn = !benefitCampaigns.isEmpty && claimable == nil
        let quota = try? await fetchQuota()
        let todayCredit = claimable?.benefit?.amount
            ?? claimed.last?.benefit?.amount
            ?? benefitCampaigns.last?.benefit?.amount
            ?? 0

        return CheckinStatus(
            active: !benefitCampaigns.isEmpty,
            todayCheckedIn: checkedIn,
            streakDays: 0,
            dailyCredit: claimable?.benefit?.amount ?? 0,
            todayCredit: checkedIn ? todayCredit : 0,
            isStreakDay: false,
            nextStreakDay: 0,
            activityName: claimable?.campaignKey ?? benefitCampaigns.first?.campaignKey ?? "",
            claimButtonText: claimable == nil ? "" : "领取",
            checkinDates: [],
            quota: quota
        )
    }

    /// 领取今日签到。每次都重新读取活动列表取当轮 campaignId，不复用旧 id。
    mutating func claim() async throws -> CheckinOutcome {
        let payload = try await getCampaigns()
        guard let campaign = Self.claimableCampaign(in: payload) else {
            let hasBenefit = payload.campaigns?.contains {
                $0.actionType?.uppercased() == "CLAIM_BENEFIT"
            } ?? false
            return hasBenefit ? .alreadyClaimed : .notEligible
        }
        guard let campaignID = campaign.campaignId else { return .notEligible }

        let data: Data
        let status: Int
        (data, status) = try await send(
            QoderEndpoints.claim(campaignID: campaignID),
            method: "POST",
            body: Data("{}".utf8)
        )
        if status == 401 { throw ClientError.unauthorized }
        if status == 403 { return .notEligible }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }

        let claim: ClaimPayload
        do {
            claim = try JSONDecoder().decode(ClaimPayload.self, from: data)
        } catch {
            throw ClientError.badPayload(error.localizedDescription)
        }
        if claim.replayed == true { return .alreadyClaimed }
        let successStatuses: Set<String> = ["SUCCESS", "SUCCEEDED", "OK", "GRANTED", "CLAIMED"]
        if let status = claim.status?.uppercased(), !successStatuses.contains(status) {
            return .unknown(code: 0, message: "领取状态异常：\(claim.status ?? "")")
        }
        guard let credit = claim.benefit?.amount ?? campaign.benefit?.amount, credit > 0 else {
            return .unknown(code: 0, message: "领取响应缺少权益信息")
        }
        return .claimed(credit: credit, streakDays: 0, isStreakDay: false)
    }

    // MARK: - 纯逻辑（离线可测）

    /// 判据必须是列表项的 claimStatus + actionType，不能用顶层 claimable。
    static func claimableCampaign(in payload: CampaignsPayload) -> Campaign? {
        payload.campaigns?.first { campaign in
            campaign.claimStatus?.uppercased() == "CLAIMABLE"
                && campaign.actionType?.uppercased() == "CLAIM_BENEFIT"
                && !(campaign.campaignId ?? "").isEmpty
        }
    }

    /// 从额度响应中取出资源包剩余量；失败由调用方忽略，不影响签到主流程。
    static func quota(from data: Data) -> CreditQuota? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = root["qoderUsage"] as? [String: Any],
              let addOn = usage["addOnQuota"] as? [String: Any],
              let remaining = addOn["remaining"] as? NSNumber,
              let total = addOn["total"] as? NSNumber,
              total.doubleValue > 0 || remaining.doubleValue > 0 else { return nil }
        return CreditQuota(remaining: remaining.doubleValue, total: total.doubleValue)
    }

    // MARK: - 传输

    private mutating func getCampaigns() async throws -> CampaignsPayload {
        let data: Data
        let status: Int
        (data, status) = try await send(QoderEndpoints.campaigns(), method: "GET", body: nil)
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }
        do {
            let payload = try JSONDecoder().decode(CampaignsPayload.self, from: data)
            guard payload.campaigns != nil else {
                throw ClientError.badPayload("campaigns 字段缺失")
            }
            return payload
        } catch let error as ClientError {
            throw error
        } catch {
            let preview = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw ClientError.badPayload("\(error.localizedDescription) preview=\(preview)")
        }
    }

    private mutating func fetchQuota() async throws -> CreditQuota {
        let data: Data
        let status: Int
        (data, status) = try await send(QoderEndpoints.usage, method: "GET", body: nil)
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }
        guard let quota = Self.quota(from: data) else {
            throw ClientError.badPayload("addOnQuota 字段缺失")
        }
        return quota
    }

    private mutating func send(_ url: URL, method: String, body: Data?) async throws -> (Data, Int) {
        guard let machine else { throw ClientError.missingMachineIdentity }
        let bearer = try await bearer()

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("10", forHTTPHeaderField: "Cosy-ClientType")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        // 成对必需；其余仅用于风控完整性，桌面端实际会带但服务端非强依赖。
        request.setValue(machine.token, forHTTPHeaderField: "Cosy-MachineToken")
        request.setValue(machine.type, forHTTPHeaderField: "Cosy-MachineType")
        if let code = machine.code { request.setValue(code, forHTTPHeaderField: "Cosy-MachineCode") }
        if let id = machine.id { request.setValue(id, forHTTPHeaderField: "Cosy-MachineId") }
        if let hostname = machine.hostname { request.setValue(hostname, forHTTPHeaderField: "Cosy-MachineHostname") }
        if let os = machine.os { request.setValue(os, forHTTPHeaderField: "Cosy-MachineOS") }
        if let version = machine.version { request.setValue(version, forHTTPHeaderField: "Cosy-Version") }

        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await URLSession.shared.data(for: request)
        } catch {
            throw ClientError.transport(error.localizedDescription)
        }
        guard let http = rawResponse as? HTTPURLResponse else {
            throw ClientError.transport("无 HTTP 响应")
        }
        return (data, http.statusCode)
    }
}

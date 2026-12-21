import Foundation

/// 直接对 WorkBuddy（国内版 workbuddy.cn / 国际版 workbuddy.ai）发起签到请求。
///
/// 鉴权形态按桌面端 5.12.3 复刻：
/// - `POST {origin}/v2/billing/meter/checkin-activity-status`，空 body `{}`
/// - `POST {origin}/v2/billing/meter/daily-checkin`，空 body `{}`
/// - `Authorization: Bearer <accessToken>`（`AuthenticationHttpInterceptor` 注入）
/// - 携带登录态 Cookie、`Content-Type: application/json`、`Accept: application/json`
/// - 可选 `User-Agent`（客户端 5.12+ 会带 WorkBuddy 专属 UA）
///
/// 注意：签到以 Bearer 为准，cookie 不参与鉴权。仅有 cookie 时会得到
/// HTTP 401 `invalid_token`；cookie 过期不影响 bearer 生效。
struct CheckinClient {
    struct Response<Payload: Decodable>: Decodable {
        var code: Int?
        var msg: String?
        var credit: Int?
        var streak_days: Int?
        var is_streak_day: Bool?
        var data: Payload?
    }

    struct StatusPayload: Decodable {
        var active: Bool?
        var today_checked_in: Bool?
        var streak_days: Int?
        var daily_credit: Int?
        var today_credit: Int?
        var is_streak_day: Bool?
        var next_streak_day: Int?
        var activity_name: String?
        var claim_button_text: String?
        var checkin_dates: [String]?
    }

    struct EmptyPayload: Decodable {}

    /// 签到接口的明细字段；实测可能在顶层，也可能包在 `data` 里，两种都兼容。
    struct ClaimPayload: Decodable {
        var credit: Int?
        var streakDays: Int?
        var isStreakDay: Bool?

        private enum CodingKeys: String, CodingKey {
            case credit
            case streakDays = "streak_days"
            case streakDaysCamel = "streakDays"
            case isStreakDay = "is_streak_day"
            case isStreakDayCamel = "isStreakDay"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            credit = try c.decodeIfPresent(Int.self, forKey: .credit)
            streakDays = try c.decodeIfPresent(Int.self, forKey: .streakDays)
                ?? c.decodeIfPresent(Int.self, forKey: .streakDaysCamel)
            isStreakDay = try c.decodeIfPresent(Bool.self, forKey: .isStreakDay)
                ?? c.decodeIfPresent(Bool.self, forKey: .isStreakDayCamel)
        }
    }

    enum ClientError: LocalizedError {
        case unauthorized
        case http(Int)
        case transport(String)
        case badPayload(String)

        var errorDescription: String? {
            switch self {
            case .unauthorized:
                return "登录态失效，请在 WorkBuddy 桌面端重新登录后重试"
            case let .http(code):
                return "服务端返回 HTTP \(code)"
            case let .transport(msg):
                return "网络错误：\(msg)"
            case let .badPayload(msg):
                return "响应解析失败：\(msg)"
            }
        }
    }

    let session: AuthReader.Session
    let edition: WorkBuddyEdition
    var userAgent: String

    init(session: AuthReader.Session, edition: WorkBuddyEdition = .china) {
        self.session = session
        self.edition = edition
        self.userAgent = ProcessInfo.processInfo.environment["WORKBUDDY_CLIENT_USER_AGENT"]
            ?? (edition == .international
                // 国际版签到风控要求与桌面端一致的品牌 UA（`WorkBuddy/<version>`）。
                ? WorkBuddyClientFingerprint.userAgent(for: edition)
                : "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                  + "(KHTML, like Gecko) workbuddy/5.12.3 Chrome/126.0.6478.234 "
                  + "Electron/31.7.7 Safari/537.36")
    }

    func fetchStatus() async throws -> CheckinStatus {
        let result: (payload: Response<StatusPayload>, status: Int) = try await post(
            edition.checkinStatus,
            as: Response<StatusPayload>.self
        )
        if result.status == 401 { throw ClientError.unauthorized }
        guard let payload = result.payload.data else {
            throw ClientError.badPayload(
                "status http=\(result.status) code=\(result.payload.code ?? -1) msg=\(result.payload.msg ?? "")"
            )
        }
        guard result.payload.code == 0 || result.payload.code == nil else {
            throw ClientError.badPayload(
                "status code=\(result.payload.code ?? -1) msg=\(result.payload.msg ?? "")"
            )
        }
        let quota = try? await fetchQuota()
        return CheckinStatus(
            active: payload.active ?? false,
            todayCheckedIn: payload.today_checked_in ?? false,
            streakDays: payload.streak_days ?? 0,
            dailyCredit: payload.daily_credit ?? 0,
            todayCredit: payload.today_credit ?? 0,
            isStreakDay: payload.is_streak_day ?? false,
            nextStreakDay: payload.next_streak_day ?? 0,
            activityName: payload.activity_name ?? "",
            claimButtonText: payload.claim_button_text ?? "",
            checkinDates: payload.checkin_dates ?? [],
            quota: quota
        )
    }

    /// 当前账号剩余/总额度。接口失败不应影响签到状态展示，由调用方用 `try?` 忽略。
    func fetchQuota() async throws -> CreditQuota {
        let (data, status) = try await postRaw(edition.resourceSummary)
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }
        guard let quota = Self.quota(from: data) else {
            throw ClientError.badPayload("get-user-resource-summary 中没有额度字段")
        }
        return quota
    }

    /// 汇总 `Packages[].CycleTotalCapacity / CycleRemainCapacity`。
    /// 接口返回的是字符串数字（如 "1257.57000045"），按 Double 解析后累加。
    static func quota(from data: Data) -> CreditQuota? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let packages = payload["Packages"] as? [[String: Any]] else { return nil }

        func number(_ value: Any?) -> Double {
            if let string = value as? String { return Double(string) ?? 0 }
            if let number = value as? NSNumber { return number.doubleValue }
            return 0
        }

        var total = 0.0
        var remaining = 0.0
        for package in packages {
            total += max(0, number(package["CycleTotalCapacity"]))
            remaining += max(0, number(package["CycleRemainCapacity"]))
        }
        guard total > 0 || remaining > 0 else { return nil }
        return CreditQuota(remaining: remaining, total: total)
    }

    /// 领取今日签到。
    ///
    /// 业务码可能出现在非 2xx 响应里（实测「今天已签到」是 HTTP 400 + `code=10001`），
    /// 因此这里先看 body 的业务码，再看 HTTP 状态。
    func claim() async throws -> CheckinOutcome {
        let result: (payload: Response<ClaimPayload>, status: Int) = try await post(
            edition.dailyCheckin,
            as: Response<ClaimPayload>.self
        )

        if result.status == 401 { throw ClientError.unauthorized }

        if let code = result.payload.code, code != 0 {
            if let biz = CheckinBizCode(rawValue: code) {
                return biz.outcome
            }
            return .unknown(code: code, message: result.payload.msg ?? "")
        }

        guard (200..<300).contains(result.status) else {
            throw ClientError.http(result.status)
        }

        let detail = result.payload.data
        return .claimed(
            credit: detail?.credit ?? result.payload.credit ?? 0,
            streakDays: detail?.streakDays ?? result.payload.streak_days ?? 0,
            isStreakDay: detail?.isStreakDay ?? result.payload.is_streak_day ?? false
        )
    }

    // MARK: - 传输

    /// 发请求并解码，**不**因为非 2xx 状态就丢弃 body。
    /// 401 由调用方判断；body 无法解码时才抛 badPayload。
    private func post<T: Decodable>(_ url: URL, as: T.Type) async throws -> (payload: T, status: Int) {
        let (data, status) = try await postRaw(url)
        do {
            return (try JSONDecoder().decode(T.self, from: data), status)
        } catch {
            if status == 401 { throw ClientError.unauthorized }
            let preview = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw ClientError.badPayload(
                "http=\(status) \(error.localizedDescription) preview=\(preview)"
            )
        }
    }

    /// 只发请求、返回原始 body；额度接口的字段是字符串数字，单独解析更稳。
    private func postRaw(_ url: URL) async throws -> (data: Data, status: Int) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        if let subject = session.userId ?? AuthReader.jwtClaims(session.token)?["sub"] as? String,
           !subject.isEmpty {
            // 官方桌面端 `AuthenticationManager.buildAuthHeaders` 固定带 X-User-Id。
            request.setValue(subject, forHTTPHeaderField: "X-User-Id")
        }
        if edition == .international,
           let deviceToken = WorkBuddyClientFingerprint.deviceToken(for: edition) {
            // 国际版签到走 Turing 风控：桌面端 `getCheckinRequestHeaders` 注入设备令牌。
            request.setValue(deviceToken, forHTTPHeaderField: "X-Device-Token")
        }
        request.setValue(edition.origin.absoluteString + "/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let domain = session.domain, !domain.isEmpty {
            request.setValue(domain, forHTTPHeaderField: "X-Domain")
        }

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

import Foundation

/// WorkBuddy 发行版：国内版使用 workbuddy.cn，国际版使用 workbuddy.ai。
/// 两套账号与令牌互不通用；接口路径一致，仅域名不同。
enum WorkBuddyEdition: String, Sendable {
    case china
    case international

    var origin: URL {
        switch self {
        case .china:
            return URL(string: "https://www.workbuddy.cn")!
        case .international:
            return URL(string: "https://www.workbuddy.ai")!
        }
    }

    var host: String { origin.host ?? "" }

    /// 内嵌登录窗口加载的官方登录页；redirect_uri 指向控制台账号接口，
    /// 与 WorkBuddy 桌面端的登录入口保持一致。
    var loginURL: URL {
        switch self {
        case .china:
            return URL(string: "https://www.workbuddy.cn/login?platform=agents&state=0&redirect_uri=https%3A%2F%2Fwww.workbuddy.cn%2Fconsole%2Faccounts")!
        case .international:
            return URL(string: "https://www.workbuddy.ai/login?platform=agents&state=0&redirect_uri=https%3A%2F%2Fwww.workbuddy.ai%2Fconsole%2Faccounts")!
        }
    }

    /// 主机与路径来自 WorkBuddy 桌面端的 `main/account.js`
    /// （`billingPrefix = "/v2"`，`/billing/meter/daily-checkin`）。
    var checkinStatus: URL {
        origin.appending(path: "/v2/billing/meter/checkin-activity-status")
    }
    var dailyCheckin: URL {
        origin.appending(path: "/v2/billing/meter/daily-checkin")
    }
    var accounts: URL {
        origin.appending(path: "/console/accounts")
    }

    /// 官方「插件登录」握手：取一次性的登录 state 与登录页地址。
    ///
    /// 桌面端与 CodeBuddy CLI 都走这条链路：
    /// 1. `POST {origin}/v2/plugin/auth/state?platform=CLI` → `{state, authUrl}`
    /// 2. 登录页 `authUrl` 带 `platform=CLI&state=<state>`，命中登录页的 PluginService；
    ///    登录成功后页面 `POST /console/login/enterprise?state=<state>` 绑定登录结果。
    /// 3. 客户端 `GET {origin}/v2/plugin/auth/token?state=<state>` 轮询取回登录态
    ///    （未完成时业务码 11217 `login ing...`）。
    var pluginAuthState: URL {
        origin.appending(path: "/v2/plugin/auth/state")
    }

    func pluginAuthTokenURL(state: String) -> URL {
        var components = URLComponents(
            url: origin.appending(path: "/v2/plugin/auth/token"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "state", value: state)]
        return components?.url ?? origin.appending(path: "/v2/plugin/auth/token")
    }

    /// 登录页 `platform` 参数：CLI 会命中登录页的 PluginService（与 CodeBuddy CLI 一致）。
    /// 旧的 `platform=agents&state=0` Web 控制台登录得到的会话，被 CLI 使用会被判为失效。
    var pluginLoginPlatform: String { "CLI" }

    // MARK: - 桌面端客户端指纹（签到用）

    /// 桌面端安装包名：用来读本机客户端版本（官方 `WorkBuddy/<version>` UA）
    /// 以及应用内自带的 Turing SDK（`X-Device-Token`）。
    var desktopAppName: String {
        switch self {
        case .china: return "WorkBuddy.app"
        case .international: return "WorkBuddy AI.app"
        }
    }

    /// 桌面端 product config 里的 Turing 风控 channel（`config.turingSdk.channelId`）。
    /// 国内版 `WorkBuddy.app`：109144；国际版 `WorkBuddy AI.app`：400111。
    var turingChannelID: Int {
        switch self {
        case .china: return 109144
        case .international: return 400111
        }
    }

    /// Turing `configure(channelId, productName, productVersion, ...)` 里的 productName
    /// （对应 product config 的 `applicationName`）。
    var turingProductName: String {
        switch self {
        case .china: return "WorkBuddy"
        case .international: return "workbuddy-ai"
        }
    }

    /// 国际版 Turing 走海外服务（product config `config.turingSdk.tmfServerUrl`）。
    var turingTMFServerURL: String? {
        switch self {
        case .china: return nil
        case .international: return "https://www.turingfraud.net"
        }
    }

    /// 未安装桌面端时官方 UA 的版本回退值。
    var fallbackClientVersion: String {
        switch self {
        case .china: return "5.13.1"
        case .international: return "5.12.5"
        }
    }
    /// 个人额度汇总（剩余/总额度）；桌面端同样使用该路径，不带 /v2 前缀。
    var resourceSummary: URL {
        origin.appending(path: "/billing/meter/get-user-resource-summary")
    }
}

/// 签到业务码。
///
/// 这里有两套码面，必须都认：
/// - `mapCheckinStatus(e)`：1001/1002/1003，桌面端在非 2xx 之外的另一层映射。
/// - 签到接口直接返回的 body 码：HTTP 400 + `{"code":10001,"msg":"今天已签到，请明天再来"}`。
///
/// 实测（2026-12-09）：`/v2/billing/meter/daily-checkin` 对已领过的账号返回
/// HTTP 400 且 body 为 `code=10001`，与 1001 同义。
enum CheckinBizCode: Int {
    case alreadyClaimed     = 1001   // 已领取（旧映射层）
    case notEligible        = 1002   // 不在活动范围（旧映射层）
    case eventEnded         = 1003   // 活动已结束（旧映射层）

    case alreadyClaimedV2   = 10001  // 已签到（接口直出 body 码）
    case notEligibleV2      = 10002  // 不在活动范围（接口直出 body 码）
    case eventEndedV2       = 10003  // 活动已结束（接口直出 body 码）

    /// 签到被风控拦截：HTTP 403 + `code=11140`
    /// （国际版文案 "This check-in was blocked for security reasons. Please try again later."，
    /// 客户端错误码表把它归为「账号存在异常行为，已被限制使用」）。
    case riskBlocked        = 11140

    /// 归一化到结果，屏蔽两套码面的差异。
    var outcome: CheckinOutcome {
        switch self {
        case .alreadyClaimed, .alreadyClaimedV2:
            return .alreadyClaimed
        case .notEligible, .notEligibleV2:
            return .notEligible
        case .eventEnded, .eventEndedV2:
            return .eventEnded
        case .riskBlocked:
            return .riskBlocked
        }
    }
}

enum CheckinOutcome: Equatable, Sendable {
    case claimed(credit: Int, streakDays: Int, isStreakDay: Bool)
    case alreadyClaimed
    case notEligible
    case eventEnded
    /// 账号被风控限制（code 11140），客户端无法自解，只能申诉或等待。
    case riskBlocked
    case unknown(code: Int, message: String)

    var summary: String {
        switch self {
        case let .claimed(credit, streak, isStreak):
            return "领取成功 +\(credit) 积分（连续 \(streak) 天\(isStreak ? "，连签奖励" : "")）"
        case .alreadyClaimed: return "今天已签到"
        case .notEligible:    return "当前账号不在活动范围"
        case .eventEnded:     return "活动已结束"
        case .riskBlocked:    return "签到被风控限制（账号存在异常行为，请在 WorkBuddy 客户端内提交反馈申诉）"
        case let .unknown(code, msg): return "签到失败 code=\(code) \(msg)"
        }
    }
}

/// 账号当前可用额度。`total` 为 0 时只展示剩余量。
struct CreditQuota: Equatable, Sendable {
    var remaining: Double
    var total: Double
    var unit: String = "Credits"

    var remainingText: String { Self.format(remaining) }
    var totalText: String { Self.format(total) }
    var summary: String { "剩余额度 \(remainingText) / \(totalText) \(unit)" }

    static func format(_ value: Double) -> String {
        if value.rounded() == value {
            return String(format: "%.0f", value)
        }
        return String(format: "%.2f", value)
    }
}

struct CheckinStatus: Equatable, Sendable {
    var active: Bool
    var todayCheckedIn: Bool
    var streakDays: Int
    var dailyCredit: Int
    var todayCredit: Int
    var isStreakDay: Bool
    var nextStreakDay: Int
    var activityName: String
    var claimButtonText: String
    var checkinDates: [String]
    /// 账号额度；取不到时为空，不影响签到主流程。
    var quota: CreditQuota? = nil

    var summary: String {
        if !active { return "签到活动未开启" }
        var text = todayCheckedIn ? "今日已签到 ✓" : "今日未签到"
        if streakDays > 0 { text += " · 连续 \(streakDays) 天" }
        text += " · 今日可得 \(todayCheckedIn ? todayCredit : dailyCredit) 积分"
        return text
    }
}

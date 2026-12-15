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

    /// 归一化到结果，屏蔽两套码面的差异。
    var outcome: CheckinOutcome {
        switch self {
        case .alreadyClaimed, .alreadyClaimedV2:
            return .alreadyClaimed
        case .notEligible, .notEligibleV2:
            return .notEligible
        case .eventEnded, .eventEndedV2:
            return .eventEnded
        }
    }
}

enum CheckinOutcome: Equatable, Sendable {
    case claimed(credit: Int, streakDays: Int, isStreakDay: Bool)
    case alreadyClaimed
    case notEligible
    case eventEnded
    case unknown(code: Int, message: String)

    var summary: String {
        switch self {
        case let .claimed(credit, streak, isStreak):
            return "领取成功 +\(credit) 积分（连续 \(streak) 天\(isStreak ? "，连签奖励" : "")）"
        case .alreadyClaimed: return "今天已签到"
        case .notEligible:    return "当前账号不在活动范围"
        case .eventEnded:     return "活动已结束"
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

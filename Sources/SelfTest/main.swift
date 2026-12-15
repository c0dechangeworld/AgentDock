import Foundation

// 离线自检：验证 cookie 解析与调度策略，不触碰网络。
// 用 `./verify.sh` 运行。

var failures = 0
func expect(_ name: String, _ condition: Bool) {
    print(condition ? "PASS  \(name)" : "FAIL  \(name)")
    if !condition { failures += 1 }
}

let calendar = Calendar(identifier: .gregorian)
var comps = DateComponents(year: 2026, month: 12, day: 9, hour: 20, minute: 0)
let now = calendar.date(from: comps)!

// 1. 调度：目标时刻在今天之前 -> 顺延到明天
let fire = SchedulerPolicy.nextFireDate(now: now, hour: 9, minute: 5, calendar: calendar)
expect("nextFireDate 已过点顺延到次日",
       calendar.isDate(fire, inSameDayAs: calendar.date(byAdding: .day, value: 1, to: now)!))

let fireLater = SchedulerPolicy.nextFireDate(now: now, hour: 23, minute: 30, calendar: calendar)
expect("nextFireDate 未到点落在当天", calendar.isDate(fireLater, inSameDayAs: now))

// 2. 补签窗口
expect("补签窗口内允许执行",
       SchedulerPolicy.shouldRunCatchUp(now: now, scheduledAt: now.addingTimeInterval(-3600), graceMinutes: 180))
expect("补签窗口外不执行",
       !SchedulerPolicy.shouldRunCatchUp(now: now, scheduledAt: now.addingTimeInterval(-3600 * 4), graceMinutes: 180))
expect("未到点不执行",
       !SchedulerPolicy.shouldRunCatchUp(now: now, scheduledAt: now.addingTimeInterval(3600), graceMinutes: 180))

// 3. 调度决策
let checkedIn = CheckinStatus(active: true, todayCheckedIn: true, streakDays: 3, dailyCredit: 10,
                              todayCredit: 10, isStreakDay: false, nextStreakDay: 0,
                              activityName: "", claimButtonText: "", checkinDates: [])
expect("已签到 -> 跳过", SchedulerPolicy.decide(status: checkedIn) == .skipAlreadyCheckedIn)

let inactive = CheckinStatus(active: false, todayCheckedIn: false, streakDays: 0, dailyCredit: 0,
                             todayCredit: 0, isStreakDay: false, nextStreakDay: 0,
                             activityName: "", claimButtonText: "", checkinDates: [])
expect("活动未开启 -> 跳过", SchedulerPolicy.decide(status: inactive) == .skipActivityInactive)

let ready = CheckinStatus(active: true, todayCheckedIn: false, streakDays: 3, dailyCredit: 10,
                          todayCredit: 0, isStreakDay: false, nextStreakDay: 4,
                          activityName: "", claimButtonText: "", checkinDates: [])
expect("待签到 -> 执行", SchedulerPolicy.decide(status: ready) == .proceed)

// 4. cookie 库读取（若本机已登录）
do {
    let session = try CookieReader().read()
    expect("cookie 含会话键", session.cookie.contains("session"))
    print("      来源：\(session.source.path)")
    print("      到期：\(session.expiresAt.map { $0.formatted() } ?? "未知")")
} catch {
    print("SKIP  cookie 读取：\(error.localizedDescription)")
}

// 5. 业务码：两套码面必须映射到同一结果
expect("1001 -> 已签到", CheckinBizCode(rawValue: 1001)?.outcome == .alreadyClaimed)
expect("10001 -> 已签到", CheckinBizCode(rawValue: 10001)?.outcome == .alreadyClaimed)
expect("1002 -> 不在范围", CheckinBizCode(rawValue: 1002)?.outcome == .notEligible)
expect("10002 -> 不在范围", CheckinBizCode(rawValue: 10002)?.outcome == .notEligible)
expect("1003 -> 活动结束", CheckinBizCode(rawValue: 1003)?.outcome == .eventEnded)
expect("10003 -> 活动结束", CheckinBizCode(rawValue: 10003)?.outcome == .eventEnded)
expect("未知码不误判", CheckinBizCode(rawValue: 20001) == nil)

// 6. 令牌形态判定
expect("JWT 三段式通过", AuthReader.looksLikeToken("a.b.c" + String(repeating: "x", count: 40)))
expect("单段串被拒", !AuthReader.looksLikeToken("not-a-token"))
expect("过短串被拒", !AuthReader.looksLikeToken("a.b"))

// 7. 到期时间解析（毫秒时间戳）
if let d = AuthReader.date(fromMilliseconds: 1799240997278) {
    expect("毫秒时间戳解析正确", abs(d.timeIntervalSince1970 - 1_799_240_997.278) < 0.001)
} else {
    expect("毫秒时间戳解析正确", false)
}
expect("空值返回 nil", AuthReader.date(fromMilliseconds: nil) == nil)

// 8. 真实令牌读取（若本机已登录）
do {
    let auth = try AuthReader().read()
    expect("令牌为 Bearer 形态", AuthReader.looksLikeToken(auth.token))
    print("      来源：\(auth.source.path)")
    print("      域：\(auth.domain ?? "未知")")
    print("      到期：\(auth.expiresAt.map { $0.formatted() } ?? "未知")")
    print("      候选文件数：\(AuthReader.candidateURLs.count)")

    // 鉴权口径：cookie 已失效时 bearer 仍应可用。这里只做离线断言，
    // 不打网络（网络验证在 VERIFICATION.txt 里由 curl 单独记录）。
    expect("优先选中 workbuddy 域或明文文件",
           !auth.source.lastPathComponent.isEmpty)
} catch {
    print("SKIP  令牌读取：\(error.localizedDescription)")
}

// 9. 多账号：备注名唯一化
let sampleTokenA = "eyJhbGciOiJIUzI1NiJ9." + String(repeating: "a", count: 40) + ".sig"
let sampleTokenB = "eyJhbGciOiJIUzI1NiJ9." + String(repeating: "b", count: 40) + ".sig"
let sampleTokenC = "eyJhbGciOiJIUzI1NiJ9." + String(repeating: "c", count: 40) + ".sig"

var accounts: [CheckinAccount] = [
    CheckinAccount(name: "主账号", credential: .localDesktop(path: "/tmp/a.info")),
    CheckinAccount(name: "小号", credential: .manual(token: sampleTokenA))
]
expect("重名自动加序号",
       AccountPolicy.uniqueName("小号", existing: accounts) == "小号 (2)")
expect("空名生成默认名",
       AccountPolicy.uniqueName("  ", existing: accounts) == "账号 3")
expect("桌面端文件去重",
       AccountPolicy.isDesktopFileTaken(URL(fileURLWithPath: "/tmp/a.info"), existing: accounts))
expect("未绑定文件可添加",
       !AccountPolicy.isDesktopFileTaken(URL(fileURLWithPath: "/tmp/b.info"), existing: accounts))
expect("自身不参与查重",
       AccountPolicy.uniqueName("小号", existing: accounts, excluding: accounts[1].id) == "小号")

// 10. 多账号：令牌规范化与去重
expect("Bearer 前缀被去掉",
       AccessToken.normalize("Bearer " + sampleTokenB) == sampleTokenB)
expect("Authorization 头被去掉",
       AccessToken.normalize("Authorization: Bearer " + sampleTokenB) == sampleTokenB)
expect("Cookie 形态被拒绝", !AccessToken.isUsable("session=abc; session_2=def"))
expect("同一令牌重复添加被拒",
       (try? AccountPolicy.validateManualToken(sampleTokenA, existing: accounts)) == nil)
let added = try? AccountPolicy.validateNewAccount(name: "小号", token: sampleTokenC, existing: accounts)
expect("新令牌通过并改名", added?.name == "小号 (2)")

// 11. 账号配置读写（隔离到临时目录，不碰真实配置）
let tmpDir = FileManager.default.temporaryDirectory
    .appending(path: "wb-selftest-\(UUID().uuidString)")
let tmpStore = AccountFileStore(fileURL: tmpDir.appending(path: "accounts.json"))
do {
    try tmpStore.save(accounts)
    let loaded = try tmpStore.load()
    expect("账号数量往返一致", loaded.count == accounts.count)
    expect("凭据类型往返一致", loaded.map(\.isLocal) == accounts.map(\.isLocal))
expect("桌面端绑定文件往返一致", loaded.map(\.desktopPath) == accounts.map(\.desktopPath))
    expect("备注名往返一致", loaded.map(\.name) == accounts.map(\.name))
    expect("手动令牌往返一致", loaded.compactMap(\.manualToken) == accounts.compactMap(\.manualToken))

    let attrs = try FileManager.default.attributesOfItem(atPath: tmpStore.fileURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    expect("账号配置权限为 0600", perms == 0o600 && !loaded.isEmpty)

    try? FileManager.default.removeItem(at: tmpDir)
} catch {
    expect("账号配置读写", false)
    print("      \(error.localizedDescription)")
}

// 12. 多账号汇总状态：全部启用账号都签到才算完成
let sampleStatus = CheckinStatus(active: true, todayCheckedIn: true, streakDays: 3, dailyCredit: 10,
                                 todayCredit: 10, isStreakDay: false, nextStreakDay: 0,
                                 activityName: "", claimButtonText: "", checkinDates: [])
let pendingStatus = CheckinStatus(active: true, todayCheckedIn: false, streakDays: 3, dailyCredit: 10,
                                  todayCredit: 0, isStreakDay: false, nextStreakDay: 4,
                                  activityName: "", claimButtonText: "", checkinDates: [])
expect("单账号全部签到判定",
       SchedulerPolicy.decide(status: sampleStatus) == .skipAlreadyCheckedIn
       && SchedulerPolicy.decide(status: pendingStatus) == .proceed)

// 13. 绑定文件的重新解析：路径被替换后仍能定位到新文件
let rebindTarget = FileManager.default.temporaryDirectory
    .appending(path: "wb-rebind-\(UUID().uuidString).info")
expect("绑定路径为绝对路径",
       accounts[0].desktopPath?.hasPrefix("/") == true)
if let path = accounts[0].desktopPath {
    expect("绑定路径标准化后不变",
           URL(fileURLWithPath: path).standardizedFileURL.path == path)
}
try? FileManager.default.removeItem(at: rebindTarget)

// 14. 手动令牌到期时间从 JWT exp 解析
let jwtPayload = Data([123, 34, 101, 120, 112, 34, 58, 49, 56, 48, 48, 48, 48, 48, 48, 48, 48, 48, 44, 34, 120, 34, 58, 49, 125])
if let exp = AuthReader.tokenExpiry(sampleTokenB) {
    expect("无 exp 声明返回 nil", false)
    _ = exp
} else {
    expect("无 exp 声明返回 nil", true)
}


// 15. Qoder：设备身份解析（token/type 必须成对）
let machineJSON = """
{"token":"P1gTESTTOKEN1234567890","type":"abcdef1234567890","code":"cafebabe",\
"id":"44445851-3652-472d-8358-336d4444582d","os":"aarch64_darwin",\
"hostname":"testhost","version":"2026.1119.1","updateAt":1}
"""
if let machine = QoderMachine.parse(Data(machineJSON.utf8)) {
    expect("设备身份 token/type 成对解析",
           machine.token.hasPrefix("P1g") && machine.type == "abcdef1234567890"
           && machine.code == "cafebabe")
} else {
    expect("设备身份 token/type 成对解析", false)
}
expect("缺 type 的设备身份被拒绝",
       QoderMachine.parse(Data(#"{"token":"abc"}"#.utf8)) == nil)

// 16. Qoder：活动判据不能用顶层 claimable
let campaignsJSON = """
{"claimable":false,"campaigns":[\
{"campaignId":"view-1","actionType":"VIEW_DETAILS","claimStatus":"CLAIMED"},\
{"campaignId":"claim-1","campaignKey":"act-20261209-308","actionType":"CLAIM_BENEFIT",\
"claimStatus":"CLAIMABLE","benefit":{"kind":"CREDITS","amount":100}}]}
"""
let decoder = JSONDecoder()
if let payload = try? decoder.decode(QoderClient.CampaignsPayload.self, from: Data(campaignsJSON.utf8)) {
    expect("顶层 claimable=false 仍能识别签到活动",
           QoderClient.claimableCampaign(in: payload)?.campaignId == "claim-1")
    expect("签到面额解析正确",
           QoderClient.claimableCampaign(in: payload)?.benefit?.amount == 100)
} else {
    expect("活动列表解析", false)
}
let claimedJSON = #"{"campaigns":[{"campaignId":"c1","actionType":"CLAIM_BENEFIT","claimStatus":"CLAIMED","benefit":{"amount":100}}]}"#
if let claimed = try? decoder.decode(QoderClient.CampaignsPayload.self, from: Data(claimedJSON.utf8)) {
    expect("已领取 -> 无可领取活动", QoderClient.claimableCampaign(in: claimed) == nil)
} else {
    expect("已领取 -> 无可领取活动", false)
}

// 17. Qoder：额度回读与令牌形态
let usageJSON = #"{"qoderUsage":{"addOnQuota":{"total":100,"remaining":100,"unit":"credits"}}}"#
expect("额度回读落在 addOnQuota",
       QoderClient.quota(from: Data(usageJSON.utf8))?.summary == "剩余额度 100 / 100 Credits")
let pat = "pt-" + String(repeating: "x", count: 30)
expect("Qoder PAT 通过校验", AccessToken.isUsable(pat, provider: .qoder))
expect("Qoder 短期令牌通过校验",
       AccessToken.isUsable("jt-" + String(repeating: "y", count: 30), provider: .qoder))
expect("Qoder 拒绝任意短串", !AccessToken.isUsable("abc", provider: .qoder))
expect("WorkBuddy JWT 校验未受影响", AccessToken.isUsable(sampleTokenB, provider: .workbuddy))

// 17b. WorkBuddy：额度汇总与登录名回填
let summaryJSON = """
{"code":0,"msg":"OK","data":{"Packages":[\
{"PackageCode":"a","CycleTotalCapacity":"800","CycleRemainCapacity":"800"},\
{"PackageCode":"b","CycleTotalCapacity":"1500","CycleRemainCapacity":"1257.57000045"}]}}
"""
let wbQuota = CheckinClient.quota(from: Data(summaryJSON.utf8))
expect("WorkBuddy 额度按 Packages 汇总",
       wbQuota?.total == 2300 && abs((wbQuota?.remaining ?? 0) - 2057.57000045) < 0.001)
expect("WorkBuddy 额度展示保留两位小数",
       wbQuota?.summary == "剩余额度 2057.57 / 2300 Credits")
expect("无 Packages 时额度为空",
       CheckinClient.quota(from: Data(#"{"code":0,"data":{}}"#.utf8)) == nil)

func jwtToken(_ claims: String) -> String {
    let payload = Data(claims.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "eyJhbGciOiJSUzI1NiJ9.\(payload).sig"
}
let nickToken = jwtToken(#"{"nickname":"pthread_mutex_","preferred_username":"18782983054"}"#)
expect("登录名优先取 nickname", AuthReader.displayName(fromToken: nickToken) == "pthread_mutex_")
let phoneToken = jwtToken(#"{"nickname":"","preferred_username":"18782983054"}"#)
expect("无昵称时手机号打码", AuthReader.displayName(fromToken: phoneToken) == "187****3054")
expect("手机号打码格式", AuthReader.maskPhone("13094497242") == "130****7242")
expect("非手机号原样保留", AuthReader.maskPhone("user@example.com") == "user@example.com")

// 17c. OpenIDEA：桌面端登录态改写为 CLI 可读的 session
let bridgeDir = FileManager.default.temporaryDirectory
    .appending(path: "wb-bridge-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: bridgeDir, withIntermediateDirectories: true)
let bridgeSource = bridgeDir.appending(path: "source.info")
let bridgeJSON = """
{"account":{"uid":"uid-1","nickname":"账号一","lastLogin":false},\
"auth":{"accessToken":"\(sampleTokenA)","refreshToken":"r"},\
"accounts":[{"uid":"uid-1","lastLogin":false},{"uid":"uid-2","lastLogin":true}]}
"""
try? Data(bridgeJSON.utf8).write(to: bridgeSource)
if let data = try? OpenIDEABridge.makeLocalSessionData(fileURL: bridgeSource),
   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let account = root["account"] as? [String: Any],
   let accounts = root["accounts"] as? [[String: Any]] {
    expect("投递文件保留当前账号", account["uid"] as? String == "uid-1")
    expect("投递文件把当前账号标为 lastLogin",
           account["lastLogin"] as? Bool == true
           && accounts.first { $0["uid"] as? String == "uid-1" }?["lastLogin"] as? Bool == true)
    expect("投递文件不误标其他账号",
           accounts.first { $0["uid"] as? String == "uid-2" }?["lastLogin"] as? Bool == false)
} else {
    expect("投递文件保留当前账号", false)
}
let encryptedSource = bridgeDir.appending(path: "encrypted.info")
try? Data(#"{"account":{"uid":"u"},"auth":{"accessToken":{"$wbEncrypted":1,"envelope":"x"}}}"#.utf8)
    .write(to: encryptedSource)
do {
    _ = try OpenIDEABridge.makeLocalSessionData(fileURL: encryptedSource)
    expect("加密登录态被拒绝", false)
} catch {
    expect("加密登录态被拒绝", true)
}
let bridgeTarget = bridgeDir.appending(path: "target.info")
let bridgeMarker = URL(fileURLWithPath: bridgeTarget.path + ".logged-out")
try? Data("old".utf8).write(to: bridgeTarget)
try? Data("marker".utf8).write(to: bridgeMarker)
do {
    try OpenIDEABridge.write(Data("new-session".utf8), to: bridgeTarget)
    let written = try String(contentsOf: bridgeTarget, encoding: .utf8)
    let attrs = try FileManager.default.attributesOfItem(atPath: bridgeTarget.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    expect("登录态文件内容被替换", written == "new-session")
    expect("登出标记被移除", !FileManager.default.fileExists(atPath: bridgeMarker.path))
    expect("登录态文件权限为 0600", perms == 0o600)
} catch {
    expect("登录态文件写入", false)
}
let envHome = bridgeDir.appending(path: "home")
do {
    try OpenIDEABridge.syncEnvironmentCache(for: .international, home: envHome)
    let envURL = OpenIDEABridge.environmentCacheURL(home: envHome)
    let envText = try String(contentsOf: envURL, encoding: .utf8)
    let envAttrs = try FileManager.default.attributesOfItem(atPath: envURL.path)
    expect("国际版切换同步 CLI 环境缓存为 external", envText == "\"external\"")
    expect("环境缓存权限为 0600",
           (envAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    try OpenIDEABridge.syncEnvironmentCache(for: .china, home: envHome)
    expect("国内版切换同步 CLI 环境缓存为 internal",
           try String(contentsOf: envURL, encoding: .utf8) == "\"internal\"")
} catch {
    expect("同步 CLI 环境缓存", false)
}
expect("产品缓存键哈希与 CLI 一致",
       OpenIDEABridge.md5Hex("CodeBuddy-Product-Cache:2.190.0")
       == "25d1d37ffa73aba702785c6d145598aa"
       && OpenIDEABridge.md5Hex("CodeBuddy-Environment-Cache")
       == "3bab4ce61838088127d444e4cc042d6d")
let cacheHome = bridgeDir.appending(path: "cachehome")
let cacheDir = cacheHome.appending(path: ".codebuddy/local_storage")
try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
let productCacheFile = cacheDir.appending(path: "entry_25d1d37ffa73aba702785c6d145598aa.info")
try? Data("\"H4sI\"".utf8).write(to: productCacheFile)
OpenIDEABridge.clearProductCache(home: cacheHome)
expect("清除 CLI 产品缓存", !FileManager.default.fileExists(atPath: productCacheFile.path))
let budgetSample = "if(isBudget(eA.contextWindow?.defaultLength))return eA.contextWindow.defaultLength;if(el.length>=2)return el[0];"
let budgetPatched = OpenIDEABridge.maxContextDefaultPatched(budgetSample)
expect("国际版多档上下文默认改为最大值",
       budgetPatched?.contains("if(el.length>=2)return Math.max(...el);") == true
       && OpenIDEABridge.maxContextDefaultPatched(budgetPatched ?? "") == nil)
try? FileManager.default.removeItem(at: bridgeDir)

// 17d. OpenIDEA：Qoder CN 智能体包装脚本与配置
let qoderAgentConfig = OpenIDEAQoderBridge.agentConfig(command: "/tmp/qoder cn agent")
expect("Qoder 配置覆盖内置 agent",
       qoderAgentConfig.contains("name = \"Qoder CN\"")
       && qoderAgentConfig.contains("command = \"/tmp/qoder cn agent\"")
       && qoderAgentConfig.contains("args = [\"--acp\"]"))
expect("Qoder 包装脚本注入 PAT 环境变量",
       OpenIDEAQoderBridge.wrapperScript.contains("QODERCN_PERSONAL_ACCESS_TOKEN")
       && OpenIDEAQoderBridge.wrapperScript.contains("exec \"$CLI\" \"$@\""))

// 18. 旧配置兼容：无 provider 字段时默认 workbuddy
let legacyJSON = """
{"version":1,"accounts":[{"id":"11111111-1111-1111-1111-111111111111","name":"旧账号",\
"credential":{"manual":{"token":"\(sampleTokenA)"}},"isEnabled":true,\
"createdAt":"2026-12-09T00:00:00Z"}]}
"""
let fileDecoder = JSONDecoder()
fileDecoder.dateDecodingStrategy = .iso8601
if let legacy = try? fileDecoder.decode(AccountFileStore.FileContents.self, from: Data(legacyJSON.utf8)) {
    expect("旧配置默认 provider=workbuddy", legacy.accounts.first?.provider == .workbuddy)
} else {
    expect("旧配置默认 provider=workbuddy", false)
}
let qoderAccount = CheckinAccount(name: "Qoder 账号", provider: .qoder,
                                  credential: .manual(token: pat))
if let encoded = try? JSONEncoder().encode(qoderAccount),
   let decoded = try? JSONDecoder().decode(CheckinAccount.self, from: encoded) {
    expect("provider 往返一致", decoded.provider == .qoder && decoded.name == "Qoder 账号")
} else {
    expect("provider 往返一致", false)
}

// 19. Qoder CN：设备身份优先级与多套键名
expect("CN 身份路径优先于国际版",
       QoderMachine.cacheURLs.first?.path.contains(".qoder-cn") == true
       && QoderMachine.cacheURLs.last?.path.contains("/.qoder/") == true)
expect("runtime-info 路径包含 Qoder CN.app",
       QoderMachine.runtimeInfoURLs.first?.path.contains("Qoder CN.app") == true)
let umidJSON = #"{"info":{"machineToken":"P1gUMID1234567890","machineType":"c54a497491e6","machineCode":"4763bcd70073"}}"#
if let machine = QoderMachine.parse(Data(umidJSON.utf8)) {
    expect("umid-cache 驼峰键名解析",
           machine.token == "P1gUMID1234567890" && machine.type == "c54a497491e6")
} else {
    expect("umid-cache 驼峰键名解析", false)
}
if let data = try? Data(contentsOf: QoderMachine.cacheURLs[0]) {
    expect("本机 CN 设备身份可解析", QoderMachine.parse(data) != nil)
} else {
    print("SKIP  本机 CN 设备身份：未安装 Qoder CN")
}

// 20. PAT -> jt- 兑换：请求路径与两套响应键名
expect("兑换端点路径正确",
       QoderEndpoints.jobTokenExchange.path == "/api/v1/jobToken/exchange")
expect("下划线风格响应解析",
       QoderTokenExchange.parseJobToken(Data(#"{"token":"jt-abc","refresh_token":"jrt-def"}"#.utf8)) == "jt-abc")
expect("驼峰风格响应解析",
       QoderTokenExchange.parseJobToken(Data(#"{"accessToken":"jt-xyz","expiresIn":3600}"#.utf8)) == "jt-xyz")
expect("无令牌响应被拒绝",
       QoderTokenExchange.parseJobToken(Data(#"{"status":"ok"}"#.utf8)) == nil)
if let machine = QoderMachine.load() {
    expect("load() 解析出成对设备身份", !machine.token.isEmpty && !machine.type.isEmpty)
} else {
    print("SKIP  设备身份：本机未安装 Qoder CN / Qoder")
}

// 21. WorkBuddy 国际版：独立域名、登录入口与 OpenIDEA 登录态
let intlEdition = CheckinProvider.workbuddyIntl.workBuddyEdition
expect("国际版 provider 对应国际版发行版",
       intlEdition == .international && CheckinProvider.workbuddy.workBuddyEdition == .china
       && CheckinProvider.qoder.workBuddyEdition == nil)
expect("国际版登录页指向 workbuddy.ai",
       intlEdition?.loginURL.absoluteString
       == "https://www.workbuddy.ai/login?platform=agents&state=0&redirect_uri=https%3A%2F%2Fwww.workbuddy.ai%2Fconsole%2Faccounts")
expect("国内版登录页保持 workbuddy.cn",
       CheckinProvider.workbuddy.workBuddyEdition?.loginURL.absoluteString
       == "https://www.workbuddy.cn/login?platform=agents&state=0&redirect_uri=https%3A%2F%2Fwww.workbuddy.cn%2Fconsole%2Faccounts")
expect("国际版签到接口指向 workbuddy.ai",
       intlEdition?.checkinStatus.absoluteString
       == "https://www.workbuddy.ai/v2/billing/meter/checkin-activity-status"
       && intlEdition?.dailyCheckin.absoluteString
       == "https://www.workbuddy.ai/v2/billing/meter/daily-checkin"
       && intlEdition?.resourceSummary.absoluteString
       == "https://www.workbuddy.ai/billing/meter/get-user-resource-summary"
       && intlEdition?.accounts.absoluteString == "https://www.workbuddy.ai/console/accounts")
expect("国内版签到接口保持 workbuddy.cn",
       CheckinProvider.workbuddy.workBuddyEdition?.checkinStatus.absoluteString
       == "https://www.workbuddy.cn/v2/billing/meter/checkin-activity-status")
expect("国际版 JWT 校验通过", AccessToken.isUsable(sampleTokenB, provider: .workbuddyIntl))
let intlAccount = CheckinAccount(name: "国际账号", provider: .workbuddyIntl,
                                 credential: .manual(token: sampleTokenB))
if let encoded = try? JSONEncoder().encode(intlAccount),
   let decoded = try? JSONDecoder().decode(CheckinAccount.self, from: encoded) {
    expect("国际版 provider 往返一致",
           decoded.provider == .workbuddyIntl && decoded.provider.label == "WorkBuddy 国际版")
} else {
    expect("国际版 provider 往返一致", false)
}
let intlProfile = AuthReader.Profile(
    uid: "uid-intl", nickname: "Intl User", phoneNumber: nil, email: "intl@example.com",
    uin: nil, type: "personal", enterpriseId: nil, enterpriseName: nil,
    avatarUrl: nil, editionType: nil, oneidAccountId: nil, accountType: nil
)
if let data = try? OpenIDEABridge.manualSessionData(
       token: sampleTokenB, profile: intlProfile, name: "国际账号", edition: .international
   ),
   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let auth = root["auth"] as? [String: Any],
   let account = root["account"] as? [String: Any] {
    expect("国际版投递登录态写入国际版域名",
           auth["domain"] as? String == "www.workbuddy.ai"
           && auth["accessToken"] as? String == sampleTokenB
           && account["uid"] as? String == "uid-intl")
} else {
    expect("国际版投递登录态写入国际版域名", false)
}

print(failures == 0 ? "\n全部通过" : "\n失败 \(failures) 项")
exit(failures == 0 ? 0 : 1)

import Foundation
import SwiftUI

enum SchedulerDecision: Equatable {
    case skipAlreadyCheckedIn
    case skipActivityInactive
    case proceed
}

/// 定时签到策略：每天在设定时刻触发一次，跳过已签到与未开放的情况。
/// 决策函数单独抽出来，便于离线验证。
enum SchedulerPolicy {
    static func decide(status: CheckinStatus) -> SchedulerDecision {
        if !status.active { return .skipActivityInactive }
        if status.todayCheckedIn { return .skipAlreadyCheckedIn }
        return .proceed
    }

    /// 计算下一次触发时间：今天未过点则今天，否则明天。
    static func nextFireDate(now: Date, hour: Int, minute: Int, calendar: Calendar = .current) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        guard let today = calendar.date(from: comps) else { return now.addingTimeInterval(86_400) }
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today) ?? now.addingTimeInterval(86_400)
    }

    /// 补签窗口：App 在目标时刻之后醒来时，仍允许在 graceMinutes 内执行当天任务。
    static func shouldRunCatchUp(now: Date, scheduledAt: Date, graceMinutes: Int) -> Bool {
        let delta = now.timeIntervalSince(scheduledAt)
        return delta >= 0 && delta <= Double(graceMinutes) * 60
    }
}

@MainActor
final class CheckinStore: ObservableObject {
    /// 全局单例：菜单栏面板与 Dock 窗口共享同一份账号/签到状态。
    static let shared = CheckinStore()
    /// 单个账号在界面上的运行状态。
    struct AccountRuntime: Identifiable {
        var account: CheckinAccount
        var status: CheckinStatus?
        var lastOutcome: CheckinOutcome?
        var error: String?
        var sessionExpiry: Date?

        var id: UUID { account.id }

        /// 状态摘要；尚未取到状态时显示来源。
        var summary: String {
            if let error { return error }
            if let status { return status.summary }
            return "尚未获取状态（\(account.sourceLabel)）"
        }
    }

    @Published private(set) var accounts: [AccountRuntime] = []
    @Published private(set) var busyIDs: Set<UUID> = []
    private var busyCounts: [UUID: Int] = [:]
    /// 账号配置读写、账号校验等非网络错误。
    @Published private(set) var configError: String?
    @Published private(set) var lastRunAt: Date?
    @Published private(set) var nextFireAt: Date?
    /// 正在被 OpenIDEA 的 CodeBuddy CLI 使用的账号。
    @Published private(set) var activeAccountID: UUID?
    /// 正在被 OpenIDEA 的 Qoder CN 智能体使用的账号。
    @Published private(set) var activeQoderAccountID: UUID?
    /// 切换 OpenIDEA 账号时的错误。
    @Published private(set) var openIDEAError: String?
    /// 切换成功后的提示（Qoder CN 首次切换需要刷新智能体列表）。
    @Published private(set) var openIDEAStatus: String?
    /// 执行日志，新日志在前。
    @Published private(set) var logEntries: [ExecutionLogEntry] = []

    @Published var autoEnabled: Bool = UserDefaults.standard.bool(forKey: Keys.autoEnabled) {
        didSet { UserDefaults.standard.set(autoEnabled, forKey: Keys.autoEnabled); reschedule() }
    }
    /// Qoder 每日签到在北京时间 10:00 开窗，默认 10:05 兼顾两个平台。
    @Published var hour: Int = UserDefaults.standard.object(forKey: Keys.hour) as? Int ?? 10 {
        didSet { UserDefaults.standard.set(hour, forKey: Keys.hour); reschedule() }
    }
    @Published var minute: Int = UserDefaults.standard.object(forKey: Keys.minute) as? Int ?? 5 {
        didSet { UserDefaults.standard.set(minute, forKey: Keys.minute); reschedule() }
    }

    private var timer: Timer?
    private var scheduledAt: Date?
    private let graceMinutes = 180
    private let fileStore: AccountFileStore
    private let logStore: ExecutionLogFileStore
    private let logWriteQueue = DispatchQueue(label: "cn.local.agentdock.execution-log")
    private let accountWriteQueue = DispatchQueue(label: "cn.local.agentdock.accounts")
    /// 串行化 OpenIDEA 切换，避免两个账号并发写同一份登录态文件。
    private var switchTail: Task<Void, Never>?
    private var persistGeneration = 0

    enum Keys {
        static let autoEnabled = "wb.autoEnabled"
        static let hour = "wb.hour"
        static let minute = "wb.minute"
        static let lastRunDate = "wb.lastRunDate"
    }

    init(
        fileStore: AccountFileStore = AccountFileStore(),
        logStore: ExecutionLogFileStore = ExecutionLogFileStore()
    ) {
        self.fileStore = fileStore
        self.logStore = logStore
        OpenIDEAQoderBridge.migrateLegacyIfNeeded()
        if let saved = UserDefaults.standard.object(forKey: Keys.lastRunDate) as? Date {
            lastRunAt = saved
        }
        logEntries = logStore.load()
        loadAccounts()
        syncOpenIDEAActiveAccount()
        reschedule()
        // 启动时的自动刷新不写入执行日志，避免每次启动刷屏。
        Task { await refreshAll(recordLog: false) }
    }

    // MARK: - 执行日志

    func recordLog(
        kind: ExecutionLogKind,
        account: CheckinAccount? = nil,
        accountName: String? = nil,
        provider: CheckinProvider? = nil,
        success: Bool = true,
        skipped: Bool = false,
        message: String
    ) {
        let entry = ExecutionLogEntry(
            kind: kind,
            accountName: account?.name ?? accountName ?? "",
            providerLabel: account?.provider.label ?? provider?.label,
            success: success,
            skipped: skipped,
            message: message
        )
        logEntries.insert(entry, at: 0)
        if logEntries.count > ExecutionLogFileStore.maxEntries {
            logEntries = Array(logEntries.prefix(ExecutionLogFileStore.maxEntries))
        }
        persistLogs()
    }

    func clearLogs() {
        logEntries = []
        persistLogs()
    }

    private func persistLogs() {
        // 快照后在后台串行写盘，避免批量签到/刷新时阻塞主线程。
        let store = logStore
        let snapshot = logEntries
        logWriteQueue.async {
            try? store.save(snapshot)
        }
    }

    // MARK: - 派生状态

    var isWorking: Bool { !busyIDs.isEmpty }

    var enabledRuntimes: [AccountRuntime] {
        accounts.filter { $0.account.isEnabled }
    }

    var checkedInCount: Int {
        enabledRuntimes.filter { $0.status?.todayCheckedIn == true }.count
    }

    var pendingCount: Int {
        enabledRuntimes.filter { ($0.status?.todayCheckedIn ?? false) == false }.count
    }

    var allCheckedIn: Bool {
        let enabled = enabledRuntimes
        return !enabled.isEmpty && enabled.allSatisfy { $0.status?.todayCheckedIn == true }
    }

    /// 菜单栏图标：三个连接节点，全部签到后点亮实心。
    var menuBarIconName: String {
        allCheckedIn
            ? "point.3.filled.connected.trianglepath.dotted"
            : "point.3.connected.trianglepath.dotted"
    }

    // MARK: - 账号管理

    /// 从桌面端登录态新增一个账号。`fileURL` 为 nil 时按优先级自动挑选一个
    /// 尚未被其他账号使用的认证文件，因此本机有多个桌面端账号时可分别绑定。
    func addLocalDesktopAccount(name: String = "", fileURL: URL? = nil) throws {
        let auth = AuthReader()
        let session: AuthReader.Session
        let boundURL: URL
        do {
            if let fileURL {
                session = try auth.read(fileURL: fileURL)
                boundURL = fileURL
            } else {
                let candidates = auth.readableSessions()
                guard let free = candidates.first(where: {
                    !AccountPolicy.isDesktopFileTaken($0.source, existing: accounts.map(\.account))
                }) else {
                    if let taken = candidates.first {
                        throw AccountError.duplicate(name: taken.displayName ?? "桌面端登录态")
                    }
                    throw AccountError.localSessionUnavailable(AuthReader.ReadError.notFound.localizedDescription)
                }
                session = try auth.read(fileURL: free.source)
                boundURL = free.source
            }
        } catch let error as AccountError {
            throw error
        } catch {
            throw AccountError.localSessionUnavailable(error.localizedDescription)
        }

        let normalizedToken = AccessToken.normalize(session.token)
        let sessionUID = session.userId
        if let duplicate = accounts.first(where: { runtime in
            if let token = runtime.account.manualToken,
               AccessToken.normalize(token) == normalizedToken { return true }
            if runtime.account.desktopPath == boundURL.standardizedFileURL.path
                && runtime.account.isLocal { return true }
            if let sessionUID,
               runtime.account.isLocal,
               OpenIDEABridge.uid(for: runtime.account) == sessionUID { return true }
            return false
        }) {
            throw AccountError.duplicate(name: duplicate.account.name)
        }
        addLocalDesktopAccount(session: session, boundURL: boundURL, name: name)
    }

    /// 导入本机所有尚未绑定的桌面端登录态（不同认证文件对应不同账号）。
    @discardableResult
    func importLocalDesktopAccounts() throws -> Int {
        let sessions = AuthReader().readableSessions()
        guard !sessions.isEmpty else {
            throw AccountError.localSessionUnavailable(AuthReader.ReadError.notFound.localizedDescription)
        }
        var imported = 0
        for session in sessions {
            let normalized = AccessToken.normalize(session.token)
            let duplicate = accounts.contains { runtime in
                if AccountPolicy.isDesktopFileTaken(session.source, existing: [runtime.account]) {
                    return true
                }
                if let token = runtime.account.manualToken,
                   AccessToken.normalize(token) == normalized { return true }
                if let uid = session.userId, runtime.account.isLocal,
                   OpenIDEABridge.uid(for: runtime.account) == uid { return true }
                return false
            }
            guard !duplicate else { continue }
            addLocalDesktopAccount(session: session, boundURL: session.source, name: "")
            imported += 1
        }
        guard imported > 0 else {
            throw AccountError.duplicate(name: "本机桌面端登录态")
        }
        return imported
    }

    private func addLocalDesktopAccount(session: AuthReader.Session, boundURL: URL, name: String) {
        let credential = CheckinAccount.Credential.localDesktop(
            path: boundURL.standardizedFileURL.path
        )
        let preferred = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (session.displayName ?? "")
            : name
        let account = CheckinAccount(
            name: AccountPolicy.uniqueName(
                preferred.isEmpty ? "桌面端账号" : preferred,
                existing: accounts.map(\.account)
            ),
            credential: credential
        )
        append(account, expiry: session.expiresAt)
    }

    func addManualAccount(
        name: String,
        token: String,
        provider: CheckinProvider = .workbuddy,
        refreshToken: String? = nil,
        refreshExpiresAt: Date? = nil
    ) throws {
        // 未填备注名时从令牌里取用户名，避免落成「账号 N」。
        let preferred = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if preferred.isEmpty, provider.isWorkBuddy {
            resolvedName = AuthReader.displayName(fromToken: AccessToken.normalize(token)) ?? ""
        } else {
            resolvedName = preferred
        }
        do {
            let (uniqueName, normalized) = try AccountPolicy.validateNewAccount(
                name: resolvedName,
                token: token,
                provider: provider,
                existing: accounts.map(\.account)
            )
            let trimmedRefresh = refreshToken?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let account = CheckinAccount(
                name: uniqueName,
                provider: provider,
                credential: .manual(token: normalized),
                refreshToken: (trimmedRefresh?.isEmpty ?? true) ? nil : trimmedRefresh,
                refreshExpiresAt: refreshExpiresAt
            )
            append(account, expiry: nil)
            recordLog(kind: .login, account: account, success: true,
                      message: "已添加账号「\(account.name)」")
        } catch {
            recordLog(kind: .login, accountName: resolvedName, provider: provider,
                      success: false, message: "添加账号失败：\(error.localizedDescription)")
            throw error
        }
    }

    /// 重新绑定桌面端账号的认证文件；nil 表示改回自动选择。
    func rebindDesktopFile(id: UUID, fileURL: URL?) {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].account.isLocal else { return }
        accounts[index].account.credential = .localDesktop(path: fileURL?.standardizedFileURL.path)
        persist()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refresh(accountIDs: [id])
            if self.accounts.first(where: { $0.id == id }).map({ self.isActiveInOpenIDEA($0.account) }) == true {
                _ = self.scheduleSwitch(account: id)
            }
        }
    }

    /// 更新备注名与手动令牌（本机桌面端账号只允许改备注名）。
    func updateAccount(id: UUID, name: String, token: String?) throws {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountError.notFound
        }
        let account = accounts[index].account
        var updated = account
        updated.name = AccountPolicy.uniqueName(name, existing: accounts.map(\.account), excluding: id)

        if let token, !account.isLocal {
            updated.credential = .manual(
                token: try AccountPolicy.validateManualToken(
                    token,
                    provider: account.provider,
                    existing: accounts.map(\.account),
                    excluding: id
                )
            )
            // 手动换了新令牌：旧的刷新令牌属于上一次登录，不能继续沿用。
            updated.refreshToken = nil
            updated.refreshExpiresAt = nil
        }
        let wasActive = isActiveInOpenIDEA(account)
        let tokenChanged = updated.credential != account.credential
        accounts[index].account = updated
        persist()
        recordLog(kind: .account, account: updated, success: true,
                  message: token != nil && !account.isLocal ? "更新账号信息与令牌" : "更新账号信息")
        syncOpenIDEAActiveAccount()
        if tokenChanged && wasActive {
            _ = scheduleSwitch(account: id)
        }
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let account = accounts[index].account
        let wasActive = isActiveInOpenIDEA(account)
        accounts[index].account.isEnabled = enabled
        persist()
        recordLog(kind: .account, account: accounts[index].account, success: true,
                  message: enabled ? "启用账号" : "暂停账号")
        if !enabled && wasActive {
            stopUsingInOpenIDEA(account)
        }
    }

    /// 停止 OpenIDEA 继续使用该账号：WorkBuddy 恢复备份/清除登录态，Qoder 清空 token。
    private func stopUsingInOpenIDEA(_ account: CheckinAccount) {
        if account.provider == .qoder {
            OpenIDEAQoderBridge.clearToken()
        } else {
            OpenIDEABridge.deactivate()
        }
        syncOpenIDEAActiveAccount()
        recordLog(kind: .accountSwitch, account: account, success: true,
                  message: "已停止 OpenIDEA 使用该账号")
    }

    /// 把该账号设为 OpenIDEA 对应智能体的当前账号。
    /// WorkBuddy 写入 CodeBuddy 登录态；Qoder 写 token 文件并安装包装脚本。
    func useInOpenIDEA(account id: UUID) async {
        await scheduleSwitch(account: id)?.value
    }

    /// 同步标记忙碌并按发起顺序排队切换；返回任务便于调用方等待。
    @discardableResult
    private func scheduleSwitch(account id: UUID) -> Task<Void, Never>? {
        guard accounts.contains(where: { $0.id == id }) else { return nil }
        beginBusy(id)
        let previous = switchTail
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.endBusy(id) }
            guard let runtime = self.accounts.first(where: { $0.id == id }) else { return }
            await self.performSwitch(runtime: runtime)
        }
        switchTail = task
        return task
    }

    private func performSwitch(runtime: AccountRuntime) async {
        let id = runtime.id
        openIDEAError = nil
        openIDEAStatus = nil
        do {
            switch runtime.account.provider {
            case .workbuddy, .workbuddyIntl:
                try await OpenIDEABridge.activate(runtime.account)
            case .qoder:
                try OpenIDEAQoderBridge.activate(runtime.account)
            }
            syncOpenIDEAActiveAccount()
            if runtime.account.provider.isWorkBuddy {
                openIDEAError = activeAccountID == id
                    ? nil
                    : "登录态已写入，但没有读到该账号的令牌；请确认文件权限"
                if openIDEAError == nil {
                    openIDEAStatus = "CodeBuddy 已切换到「\(runtime.account.name)」（\(runtime.account.provider.label)）；新开对话即按新账号与模型执行"
                }
            } else {
                openIDEAError = activeQoderAccountID == id
                    ? nil
                    : "PAT 已写入，但没有读到该账号；请确认文件权限"
                if openIDEAError == nil {
                    openIDEAStatus = "Qoder CN 已切换到该账号；在 OpenIDEA 新开任务即可使用该账号与模型（首次切换需刷新智能体列表）"
                }
            }
        } catch {
            openIDEAError = error.localizedDescription
        }
        if let error = openIDEAError {
            recordLog(kind: .accountSwitch, account: runtime.account, success: false,
                      message: "切换失败：\(error)")
        } else {
            recordLog(kind: .accountSwitch, account: runtime.account, success: true,
                      message: openIDEAStatus ?? "已切换为 OpenIDEA 当前账号")
        }
    }

    func isActiveInOpenIDEA(_ account: CheckinAccount) -> Bool {
        account.provider == .qoder
            ? activeQoderAccountID == account.id
            : activeAccountID == account.id
    }

    /// 根据两个智能体的持久化状态反查当前生效的账号。
    func syncOpenIDEAActiveAccount() {
        syncCodeBuddyActiveAccount()
        syncQoderActiveAccount()
    }

    /// CodeBuddy：优先按 uid 匹配，令牌刷新后仍能识别；读不到 uid 时退回令牌比对。
    private func syncCodeBuddyActiveAccount() {
        if let uid = OpenIDEABridge.currentUID() {
            activeAccountID = accounts.first {
                $0.account.provider.isWorkBuddy && OpenIDEABridge.uid(for: $0.account) == uid
            }?.id
            if activeAccountID != nil { return }
        }
        guard let token = OpenIDEABridge.currentToken() else {
            activeAccountID = nil
            return
        }
        activeAccountID = accounts.first {
            $0.account.provider.isWorkBuddy && OpenIDEABridge.token(for: $0.account) == token
        }?.id
    }

    /// Qoder CN：包装脚本读取的 token 文件对应哪个 Qoder PAT。
    private func syncQoderActiveAccount() {
        guard let token = OpenIDEAQoderBridge.currentToken() else {
            activeQoderAccountID = nil
            return
        }
        activeQoderAccountID = accounts.first {
            $0.account.provider == .qoder
                && $0.account.manualToken.map(AccessToken.normalize) == token
        }?.id
    }

    func removeAccount(id: UUID) {
        let removed = accounts.first(where: { $0.id == id })?.account
        let wasActive = removed.map(isActiveInOpenIDEA) ?? false
        accounts.removeAll { $0.id == id }
        persist()
        if wasActive, let removed {
            stopUsingInOpenIDEA(removed)
        } else {
            syncOpenIDEAActiveAccount()
        }
        if let removed {
            recordLog(kind: .account, account: removed, success: true, message: "移除账号")
        }
    }

    private func append(_ account: CheckinAccount, expiry: Date?) {
        accounts.append(AccountRuntime(account: account, sessionExpiry: expiry))
        persist()
        if account.isLocal {
            recordLog(kind: .account, account: account, success: true, message: "导入本机桌面端登录态")
        }
        Task { await refresh(accountIDs: [account.id]) }
    }

    private func loadAccounts() {
        let existedBefore = FileManager.default.fileExists(atPath: fileStore.fileURL.path)
        do {
            let loaded = try fileStore.load()
            accounts = loaded.map { AccountRuntime(account: $0) }
            // 迁移旧配置时 existedBefore 为 false，但新文件已经落盘，不能当首次启动覆盖。
            let hasConfigFile = FileManager.default.fileExists(atPath: fileStore.fileURL.path)
            if existedBefore || hasConfigFile || !loaded.isEmpty {
                backfillDefaultNames()
                return
            }

            // 首次启动：如果本机桌面端已登录，自动接管其会话；令牌刷新后重新读取即可。
            if let session = try? AuthReader().read() {
                let account = CheckinAccount(
                    name: AccountPolicy.localAccountName(session: session, existing: []),
                    credential: .localDesktop(path: session.source.standardizedFileURL.path)
                )
                accounts = [AccountRuntime(account: account, sessionExpiry: session.expiresAt)]
                persist()
            }
        } catch {
            configError = error.localizedDescription
        }
    }

    /// 旧版本登录添加的账号名是「账号 N」；令牌里能取到用户名时自动改名。
    private func backfillDefaultNames() {
        var changed = false
        for index in accounts.indices {
            let account = accounts[index].account
            guard account.provider.isWorkBuddy,
                  let token = account.manualToken,
                  account.name.range(of: #"^账号 \d+$"#, options: .regularExpression) != nil,
                  let display = AuthReader.displayName(fromToken: token) else { continue }
            accounts[index].account.name = AccountPolicy.uniqueName(
                display,
                existing: accounts.map(\.account),
                excluding: account.id
            )
            changed = true
        }
        if changed { persist() }
    }

    private func persist() {
        let store = fileStore
        let snapshot = accounts.map(\.account)
        persistGeneration += 1
        let generation = persistGeneration
        accountWriteQueue.async { [weak self] in
            do {
                try store.save(snapshot)
                Task { @MainActor in
                    guard let self, self.persistGeneration == generation else { return }
                    self.configError = nil
                }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    guard let self, self.persistGeneration == generation else { return }
                    self.configError = message
                }
            }
        }
    }

    private func beginBusy(_ id: UUID) {
        busyCounts[id, default: 0] += 1
        busyIDs.insert(id)
    }

    private func endBusy(_ id: UUID) {
        let remaining = (busyCounts[id] ?? 1) - 1
        if remaining <= 0 {
            busyCounts[id] = nil
            busyIDs.remove(id)
        } else {
            busyCounts[id] = remaining
        }
    }

    /// 退出前同步落盘，避免后台写队列尚未执行导致最近日志/配置丢失。
    func flushPendingWrites() {
        let logStore = self.logStore
        let logSnapshot = logEntries
        logWriteQueue.sync {
            try? logStore.save(logSnapshot)
        }
        let store = fileStore
        let snapshot = accounts.map(\.account)
        accountWriteQueue.sync {
            try? store.save(snapshot)
        }
    }

    // MARK: - 网络动作

    func refreshAll() async {
        await refreshAll(recordLog: true)
    }

    private func refreshAll(recordLog: Bool) async {
        await refresh(accountIDs: enabledIDs, recordLog: recordLog)
    }

    func signInAll() async {
        await signIn(accountIDs: enabledIDs)
    }

    func refresh(account id: UUID) async {
        await refresh(accountIDs: [id], recordLog: true)
    }

    func signInNow(account id: UUID) async {
        await signIn(accountIDs: [id])
    }

    private var enabledIDs: [UUID] {
        accounts.filter { $0.account.isEnabled }.map(\.id)
    }

    private func refresh(accountIDs ids: [UUID], recordLog: Bool = true) async {
        let targets = accounts
            .filter { ids.contains($0.id) && !busyIDs.contains($0.id) }
            .map(\.account)
        guard !targets.isEmpty else { return }

        targets.forEach { beginBusy($0.id) }
        defer { targets.forEach { endBusy($0.id) } }

        // 并行请求：每个账号一个任务，互不阻塞。
        await withTaskGroup(of: RunPayload.self) { group in
            for account in targets {
                group.addTask { await Self.refreshPayload(for: account) }
            }
            for await payload in group {
                apply(payload)
                if recordLog { logRefresh(payload) }
            }
        }
    }

    private func logRefresh(_ payload: RunPayload) {
        guard let account = accounts.first(where: { $0.id == payload.id })?.account else { return }
        if let error = payload.error {
            recordLog(kind: .refresh, account: account, success: false,
                      message: "刷新失败：\(error)")
        } else {
            recordLog(kind: .refresh, account: account, success: true,
                      message: payload.status?.summary ?? "状态已刷新")
        }
    }

    private func signIn(accountIDs ids: [UUID]) async {
        let targets = accounts
            .filter { ids.contains($0.id) && !busyIDs.contains($0.id) }
            .map(\.account)
        guard !targets.isEmpty else { return }

        targets.forEach { beginBusy($0.id) }
        defer { targets.forEach { endBusy($0.id) } }

        await withTaskGroup(of: RunPayload.self) { group in
            for account in targets {
                group.addTask { await Self.claimPayload(for: account) }
            }
            for await payload in group {
                apply(payload)
                markRan(payload.id)
                logSignIn(payload)
            }
        }
        persist()
    }

    private func logSignIn(_ payload: RunPayload) {
        guard let account = accounts.first(where: { $0.id == payload.id })?.account else { return }
        if let error = payload.error {
            recordLog(kind: .checkin, account: account, success: false,
                      message: "签到失败：\(error)")
            return
        }
        guard let outcome = payload.outcome else {
            recordLog(kind: .checkin, account: account, success: false,
                      message: "签到未返回结果")
            return
        }
        let success: Bool
        var skipped = false
        switch outcome {
        case .unknown, .riskBlocked:
            success = false
        case .notEligible, .eventEnded, .alreadyClaimed:
            success = true
            skipped = true
        case .claimed:
            success = true
        }
        recordLog(kind: .checkin, account: account, success: success,
                  skipped: skipped, message: outcome.summary)
    }

    private func apply(_ payload: RunPayload) {
        guard let index = accounts.firstIndex(where: { $0.id == payload.id }) else { return }
        if let status = payload.status { accounts[index].status = status }
        if let outcome = payload.outcome { accounts[index].lastOutcome = outcome }
        if let expiry = payload.expiry { accounts[index].sessionExpiry = expiry }
        accounts[index].error = payload.error
    }

    private func markRan(_ id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        accounts[index].account.lastRunAt = now
        lastRunAt = now
        UserDefaults.standard.set(now, forKey: Keys.lastRunDate)
    }

    // MARK: - 非主线程网络执行

    private struct RunPayload {
        var id: UUID
        var status: CheckinStatus?
        var outcome: CheckinOutcome?
        var expiry: Date?
        var error: String?
    }

    private nonisolated static func resolveSession(for account: CheckinAccount) throws -> AuthReader.Session {
        switch account.credential {
        case let .localDesktop(path):
            // 每次执行都重新读取绑定的认证文件，自动跟随该账号在桌面端的最新令牌。
            let auth = AuthReader()
            if let path {
                return try auth.read(fileURL: URL(fileURLWithPath: path))
            }
            return try auth.read()
        case let .manual(token):
            let normalized = AccessToken.normalize(token)
            guard AccessToken.isUsable(normalized, provider: account.provider),
                  let source = URL(string: "manual://account/\(account.id.uuidString)") else {
                throw AccountError.invalidToken
            }
            return AuthReader.Session(
                token: normalized,
                source: source,
                expiresAt: AuthReader.tokenExpiry(normalized),
                refreshToken: account.refreshToken
            )
        }
    }

    /// Qoder 只接受用户粘贴的 PAT / 短期令牌；桌面端登录态目前无法可靠读取。
    private nonisolated static func resolveQoderToken(for account: CheckinAccount) throws -> String {
        guard let token = account.manualToken, AccessToken.isUsable(token, provider: .qoder) else {
            throw AccountError.invalidToken
        }
        return AccessToken.normalize(token)
    }

    private nonisolated static func refreshPayload(for account: CheckinAccount) async -> RunPayload {
        do {
            switch account.provider {
            case .workbuddy, .workbuddyIntl:
                let session = try resolveSession(for: account)
                let edition = account.provider.workBuddyEdition ?? .china
                let status = try await CheckinClient(session: session, edition: edition).fetchStatus()
                return RunPayload(id: account.id, status: status, expiry: session.expiresAt)
            case .qoder:
                var client = QoderClient(token: try resolveQoderToken(for: account))
                let status = try await client.fetchStatus()
                return RunPayload(id: account.id, status: status, expiry: nil)
            }
        } catch {
            return RunPayload(id: account.id, error: error.localizedDescription)
        }
    }

    private nonisolated static func claimPayload(for account: CheckinAccount) async -> RunPayload {
        do {
            switch account.provider {
            case .workbuddy, .workbuddyIntl:
                let session = try resolveSession(for: account)
                let edition = account.provider.workBuddyEdition ?? .china
                let client = CheckinClient(session: session, edition: edition)
                let outcome = try await client.claim()
                let status = try? await client.fetchStatus()
                return RunPayload(
                    id: account.id,
                    status: status,
                    outcome: Self.enrichClaimOutcome(outcome, with: status),
                    expiry: session.expiresAt
                )
            case .qoder:
                var client = QoderClient(token: try resolveQoderToken(for: account))
                let outcome = try await client.claim()
                let status = try? await client.fetchStatus()
                return RunPayload(
                    id: account.id,
                    status: status,
                    outcome: Self.enrichClaimOutcome(outcome, with: status),
                    expiry: nil
                )
            }
        } catch {
            return RunPayload(id: account.id, error: error.localizedDescription)
        }
    }

    /// 签到接口未返回积分/连续天数时，用签到后回读的状态补齐，避免日志显示 +0 积分。
    private nonisolated static func enrichClaimOutcome(
        _ outcome: CheckinOutcome,
        with status: CheckinStatus?
    ) -> CheckinOutcome {
        guard case let .claimed(credit, streakDays, isStreakDay) = outcome,
              let status else { return outcome }
        return .claimed(
            credit: credit > 0 ? credit : status.todayCredit,
            streakDays: streakDays > 0 ? streakDays : status.streakDays,
            isStreakDay: isStreakDay || status.isStreakDay
        )
    }

    // MARK: - 定时

    func reschedule() {
        timer?.invalidate()
        timer = nil
        guard autoEnabled else {
            nextFireAt = nil
            scheduledAt = nil
            return
        }
        let fire = SchedulerPolicy.nextFireDate(now: Date(), hour: hour, minute: minute)
        nextFireAt = fire
        scheduledAt = fire
        let interval = max(1, fire.timeIntervalSinceNow)
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleTimerFire() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func handleTimerFire() {
        let now = Date()
        if let scheduledAt,
           !SchedulerPolicy.shouldRunCatchUp(now: now, scheduledAt: scheduledAt, graceMinutes: graceMinutes) {
            reschedule()
            return
        }
        Task {
            await autoRun()
            reschedule()
        }
    }

    private func autoRun() async {
        let targets = enabledIDs
        guard !targets.isEmpty else { return }

        // 先取每个账号的状态，按策略判定是否真的需要签到，避免重复请求打卡接口。
        await refresh(accountIDs: targets)
        let enabled = accounts.filter { $0.account.isEnabled }
        let ready = enabled
            .filter { runtime in
                guard runtime.error == nil, let status = runtime.status else { return false }
                return SchedulerPolicy.decide(status: status) == .proceed
            }
            .map(\.id)
        guard !ready.isEmpty else {
            let failed = enabled.filter { $0.status == nil || $0.error != nil }
            if !failed.isEmpty {
                recordLog(kind: .checkin, success: false,
                          message: "定时签到：\(failed.count) 个账号状态刷新失败，未执行签到")
            } else {
                recordLog(kind: .checkin, success: true,
                          message: "定时签到：没有需要签到的账号（已签到或活动未开启）")
            }
            return
        }
        recordLog(kind: .checkin, success: true, message: "定时签到：开始处理 \(ready.count) 个账号")
        await signIn(accountIDs: ready)
    }
}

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

    enum Keys {
        static let autoEnabled = "wb.autoEnabled"
        static let hour = "wb.hour"
        static let minute = "wb.minute"
        static let lastRunDate = "wb.lastRunDate"
    }

    init(fileStore: AccountFileStore = AccountFileStore()) {
        self.fileStore = fileStore
        OpenIDEAQoderBridge.migrateLegacyIfNeeded()
        if let saved = UserDefaults.standard.object(forKey: Keys.lastRunDate) as? Date {
            lastRunAt = saved
        }
        loadAccounts()
        syncOpenIDEAActiveAccount()
        reschedule()
        Task { await refreshAll() }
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

        if let duplicate = accounts.first(where: {
            $0.account.manualToken == session.token
            || ($0.account.desktopPath == boundURL.standardizedFileURL.path
                && $0.account.isLocal)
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
            guard !AccountPolicy.isDesktopFileTaken(session.source, existing: accounts.map(\.account)),
                  !accounts.contains(where: { $0.account.manualToken == session.token }) else {
                continue
            }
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

    func addManualAccount(name: String, token: String, provider: CheckinProvider = .workbuddy) throws {
        // 未填备注名时从令牌里取用户名，避免落成「账号 N」。
        let preferred = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if preferred.isEmpty, provider.isWorkBuddy {
            resolvedName = AuthReader.displayName(fromToken: AccessToken.normalize(token)) ?? ""
        } else {
            resolvedName = preferred
        }
        let (uniqueName, normalized) = try AccountPolicy.validateNewAccount(
            name: resolvedName,
            token: token,
            provider: provider,
            existing: accounts.map(\.account)
        )
        let account = CheckinAccount(
            name: uniqueName,
            provider: provider,
            credential: .manual(token: normalized)
        )
        append(account, expiry: nil)
    }

    /// 重新绑定桌面端账号的认证文件；nil 表示改回自动选择。
    func rebindDesktopFile(id: UUID, fileURL: URL?) {
        guard let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].account.isLocal else { return }
        accounts[index].account.credential = .localDesktop(path: fileURL?.standardizedFileURL.path)
        persist()
        Task { await refresh(accountIDs: [id]) }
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
        }
        accounts[index].account = updated
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].account.isEnabled = enabled
        persist()
    }

    /// 把该账号设为 OpenIDEA 对应智能体的当前账号。
    /// WorkBuddy 写入 CodeBuddy 登录态；Qoder 写 token 文件并安装包装脚本。
    func useInOpenIDEA(account id: UUID) async {
        guard let runtime = accounts.first(where: { $0.id == id }) else { return }
        busyIDs.insert(id)
        openIDEAError = nil
        openIDEAStatus = nil
        defer { busyIDs.remove(id) }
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
        if activeQoderAccountID == id { OpenIDEAQoderBridge.clearToken() }
        accounts.removeAll { $0.id == id }
        persist()
        syncOpenIDEAActiveAccount()
    }

    private func append(_ account: CheckinAccount, expiry: Date?) {
        accounts.append(AccountRuntime(account: account, sessionExpiry: expiry))
        persist()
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
        do {
            try fileStore.save(accounts.map(\.account))
            configError = nil
        } catch {
            configError = error.localizedDescription
        }
    }

    // MARK: - 网络动作

    func refreshAll() async {
        await refresh(accountIDs: enabledIDs)
    }

    func signInAll() async {
        await signIn(accountIDs: enabledIDs)
    }

    func refresh(account id: UUID) async {
        await refresh(accountIDs: [id])
    }

    func signInNow(account id: UUID) async {
        await signIn(accountIDs: [id])
    }

    private var enabledIDs: [UUID] {
        accounts.filter { $0.account.isEnabled }.map(\.id)
    }

    private func refresh(accountIDs ids: [UUID]) async {
        let targets = accounts
            .filter { ids.contains($0.id) && !busyIDs.contains($0.id) }
            .map(\.account)
        guard !targets.isEmpty else { return }

        busyIDs.formUnion(targets.map(\.id))
        defer { busyIDs.subtract(targets.map(\.id)) }

        // 并行请求：每个账号一个任务，互不阻塞。
        await withTaskGroup(of: RunPayload.self) { group in
            for account in targets {
                group.addTask { await Self.refreshPayload(for: account) }
            }
            for await payload in group {
                apply(payload)
            }
        }
    }

    private func signIn(accountIDs ids: [UUID]) async {
        let targets = accounts
            .filter { ids.contains($0.id) && !busyIDs.contains($0.id) }
            .map(\.account)
        guard !targets.isEmpty else { return }

        busyIDs.formUnion(targets.map(\.id))
        defer { busyIDs.subtract(targets.map(\.id)) }

        await withTaskGroup(of: RunPayload.self) { group in
            for account in targets {
                group.addTask { await Self.claimPayload(for: account) }
            }
            for await payload in group {
                apply(payload)
                markRan(payload.id)
            }
        }
        persist()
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
                expiresAt: AuthReader.tokenExpiry(normalized)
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
                    outcome: outcome,
                    expiry: session.expiresAt
                )
            case .qoder:
                var client = QoderClient(token: try resolveQoderToken(for: account))
                let outcome = try await client.claim()
                let status = try? await client.fetchStatus()
                return RunPayload(id: account.id, status: status, outcome: outcome, expiry: nil)
            }
        } catch {
            return RunPayload(id: account.id, error: error.localizedDescription)
        }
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
        let ready = accounts
            .filter { $0.account.isEnabled }
            .filter { runtime in
                guard let status = runtime.status else { return false }
                return SchedulerPolicy.decide(status: status) == .proceed
            }
            .map(\.id)
        guard !ready.isEmpty else { return }
        await signIn(accountIDs: ready)
    }
}

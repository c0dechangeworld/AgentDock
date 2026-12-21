import SwiftUI

struct MenuContent: View {
    @ObservedObject var store: CheckinStore

    @State private var showAddAccount = false
    @State private var showLogs = false
    @State private var editingAccount: CheckinAccount?
    @State private var confirmRemove: CheckinAccount?
    /// 展开的账号卡片；多账号时默认只展开当前使用/第一个账号。
    @State private var expandedAccounts: Set<UUID> = []
    @State private var loadedExpansion = false

    private enum ExpansionKeys {
        static let ids = "wb.expandedAccountIDs"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            accountSection
            if let error = store.configError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            autoSection
            Divider()
            actions
        }
        .padding(16)
        .frame(width: 400, alignment: .leading)
        .onAppear {
            store.syncOpenIDEAActiveAccount()
            loadExpansionIfNeeded()
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet(store: store)
        }
        .sheet(item: $editingAccount) { account in
            EditAccountSheet(store: store, account: account)
        }
        .sheet(isPresented: $showLogs) {
            ExecutionLogSheet(store: store)
        }
        .alert(
            "移除账号「\(confirmRemove?.name ?? "")」？",
            isPresented: Binding(
                get: { confirmRemove != nil },
                set: { if !$0 { confirmRemove = nil } }
            ),
            presenting: confirmRemove
        ) { account in
            Button("移除", role: .destructive) {
                store.removeAccount(id: account.id)
                confirmRemove = nil
            }
            Button("取消", role: .cancel) { confirmRemove = nil }
        } message: { _ in
            Text("只会删除本机保存的账号，不影响对应平台的登录状态。")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: store.menuBarIconName)
                .font(.title3)
                .foregroundStyle(Color(red: 0.15, green: 0.85, blue: 0.80))
            VStack(alignment: .leading, spacing: 1) {
                Text("AgentDock")
                    .font(.headline)
                Text("智能体账号坞")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if store.isWorking { ProgressView().controlSize(.small) }
            Button {
                showLogs = true
            } label: {
                Label("日志", systemImage: "list.bullet.rectangle")
            }
            .buttonStyle(.link)
            .help("查看登录、签到、刷新、切换等执行日志")
        }
    }

    // MARK: - 账号列表

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(accountSummary)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if store.accounts.count > 1 {
                    Button(allExpanded ? "收起全部" : "展开全部") {
                        toggleAll()
                    }
                    .buttonStyle(.link)
                    .help(allExpanded ? "折叠所有账号" : "展开所有账号")
                }
                Button {
                    showAddAccount = true
                } label: {
                    Label("添加账号", systemImage: "plus")
                }
                .buttonStyle(.link)
                .help("支持多个账号同时签到")
            }

            if store.accounts.isEmpty {
                Text("还没有账号。点击「添加账号」通过 WorkBuddy / WorkBuddy 国际版登录添加，或粘贴 Qoder CN 的 PAT。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            } else {
                accountList
            }

            if !store.accounts.isEmpty {
                Text("标记「OpenIDEA」的 WorkBuddy 账号供 CodeBuddy 使用，标记「Qoder CN」的账号供 Qoder CN 智能体使用；切换后新对话按新账号与模型执行。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let status = store.openIDEAStatus {
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = store.openIDEAError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let last = store.lastRunAt {
                Text("上次执行：\(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var accountList: some View {
        let content = VStack(alignment: .leading, spacing: 8) {
            ForEach(store.accounts) { runtime in
                accountRow(runtime)
            }
        }
        if estimatedListHeight > 360 {
            ScrollView(.vertical, showsIndicators: true) {
                content
                    .padding(.trailing, 2)
            }
            .frame(height: 360)
        } else {
            content
        }
    }

    /// 粗略估算列表高度：超过阈值就启用滚动，避免窗口越过屏幕。
    private var estimatedListHeight: CGFloat {
        let expanded = store.accounts.filter { isExpanded($0.id) }.count
        let collapsed = store.accounts.count - expanded
        return CGFloat(expanded) * 196
            + CGFloat(collapsed) * 64
            + CGFloat(max(0, store.accounts.count - 1)) * 8
    }

    private func isExpanded(_ id: UUID) -> Bool {
        store.accounts.count <= 1 || expandedAccounts.contains(id)
    }

    private var allExpanded: Bool {
        !store.accounts.isEmpty && store.accounts.allSatisfy { expandedAccounts.contains($0.id) }
    }

    private func toggleExpansion(_ id: UUID) {
        guard store.accounts.count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            if expandedAccounts.contains(id) {
                expandedAccounts.remove(id)
            } else {
                expandedAccounts.insert(id)
            }
        }
        saveExpansion()
    }

    private func toggleAll() {
        withAnimation(.easeInOut(duration: 0.18)) {
            if allExpanded {
                expandedAccounts.removeAll()
            } else {
                expandedAccounts = Set(store.accounts.map(\.id))
            }
        }
        saveExpansion()
    }

    private func loadExpansionIfNeeded() {
        guard !loadedExpansion else { return }
        loadedExpansion = true
        let valid = Set(store.accounts.map(\.id))
        if let saved = UserDefaults.standard.stringArray(forKey: ExpansionKeys.ids) {
            expandedAccounts = Set(saved.compactMap { UUID(uuidString: $0) }).intersection(valid)
        } else if let first = store.activeAccountID ?? store.activeQoderAccountID ?? store.accounts.first?.id {
            // 首次使用：只展开当前 OpenIDEA 账号，其余收起。
            expandedAccounts = [first]
        }
    }

    private func saveExpansion() {
        UserDefaults.standard.set(
            expandedAccounts.map(\.uuidString).sorted(),
            forKey: ExpansionKeys.ids
        )
    }

    private var accountSummary: String {
        let enabled = store.enabledRuntimes.count
        guard enabled > 0 else { return "未启用任何账号" }
        return "已签到 \(store.checkedInCount)/\(enabled) 个账号"
    }

    private func accountRow(_ runtime: CheckinStore.AccountRuntime) -> some View {
        let busy = store.busyIDs.contains(runtime.id)
        let expanded = isExpanded(runtime.id)
        let active = store.isActiveInOpenIDEA(runtime.account)

        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { runtime.account.isEnabled },
                set: { store.setEnabled($0, for: runtime.account.id) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .help(runtime.account.isEnabled ? "暂停该账号" : "启用该账号")

            VStack(alignment: .leading, spacing: 0) {
                accountHeader(runtime, expanded: expanded, active: active, busy: busy)
                if expanded {
                    expandedDetails(runtime, busy: busy, active: active)
                        .padding(.top, 8)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(active ? Color.green.opacity(0.05) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(active ? Color.green.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.18), value: expanded)
    }

    /// 卡片标题行：整行可点击折叠；收起时附带一行状态与额度摘要。
    private func accountHeader(
        _ runtime: CheckinStore.AccountRuntime,
        expanded: Bool,
        active: Bool,
        busy: Bool
    ) -> some View {
        let account = runtime.account
        let collapsible = store.accounts.count > 1

        return Button {
            if collapsible {
                toggleExpansion(account.id)
            } else {
                Task { await store.signInNow(account: account.id) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(account.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(account.provider.label)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    if active {
                        Label(account.provider == .qoder ? "Qoder CN" : "OpenIDEA",
                              systemImage: "checkmark.seal.fill")
                            .font(.caption2)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .background(Color.green.opacity(0.12), in: Capsule())
                            .foregroundStyle(.green)
                            .help(account.provider == .qoder
                                  ? "OpenIDEA 的 Qoder CN 智能体当前使用该账号"
                                  : "OpenIDEA 的 CodeBuddy 当前使用该账号（\(account.provider.label)）")
                    }
                    if !collapsible {
                        Text("点击签到")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: statusIcon(runtime))
                            .foregroundStyle(statusColor(runtime))
                            .help(runtime.status == nil ? "尚未获取状态" : runtime.summary)
                    }
                    if collapsible {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }

                if !expanded {
                    Text(collapsedSummary(runtime))
                        .font(.caption2)
                        .foregroundStyle(runtime.error == nil ? Color.secondary : Color.red)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!collapsible && (busy || !account.isEnabled))
        .help(collapsible ? (expanded ? "折叠账号详情" : "展开账号详情") : "点击签到")
    }

    /// 展开后的详情与操作。
    @ViewBuilder
    private func expandedDetails(
        _ runtime: CheckinStore.AccountRuntime,
        busy: Bool,
        active: Bool
    ) -> some View {
        let account = runtime.account
        VStack(alignment: .leading, spacing: 8) {
            if let meta = accountMeta(runtime) {
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(runtime.summary)
                .font(.caption)
                .foregroundStyle(runtime.error == nil ? Color.primary.opacity(0.75) : Color.red)
                .fixedSize(horizontal: false, vertical: true)

            if let quota = runtime.status?.quota {
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    Text("剩余额度")
                    Text("\(quota.remainingText) / \(quota.totalText) \(quota.unit)")
                        .monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .help("当前账号的可用额度 / 总额度")
            }

            HStack(spacing: 10) {
                Button("签到") {
                    Task { await store.signInNow(account: account.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy || !account.isEnabled)

                Button("刷新") {
                    Task { await store.refresh(account: account.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy)

                Button(active ? "使用中" : "切换使用") {
                    Task { await store.useInOpenIDEA(account: account.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy || !account.isEnabled || active)
                .help(account.provider == .qoder
                      ? "让 OpenIDEA 的 Qoder CN 智能体切换到该账号；新任务使用该账号与其模型"
                      : "让 OpenIDEA 的 CodeBuddy 切换到该账号；切换后新对话使用该账号与其模型")

                Spacer()

                Button {
                    editingAccount = account
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.plain)
                .help("编辑账号")

                Button {
                    confirmRemove = account
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .help("移除账号")
            }
        }
    }

    /// 收起状态的一行摘要：签到状态 + 额度。
    private func collapsedSummary(_ runtime: CheckinStore.AccountRuntime) -> String {
        if let error = runtime.error { return error }
        var parts: [String] = []
        if let status = runtime.status {
            if !status.active {
                parts.append("活动未开启")
            } else {
                parts.append(status.todayCheckedIn ? "今日已签到" : "今日待签到")
            }
        } else {
            parts.append(runtime.account.sourceLabel)
        }
        if let quota = runtime.status?.quota {
            parts.append("剩余 \(quota.remainingText) / \(quota.totalText) \(quota.unit)")
        }
        return parts.joined(separator: " · ")
    }

    /// 账号卡片里的次级信息；来源、令牌过期、签到结果合并，避免多段短行堆叠。
    private func accountMeta(_ runtime: CheckinStore.AccountRuntime) -> String? {
        var parts = [runtime.account.sourceLabel]
        if let expiry = runtime.sessionExpiry {
            parts.append("令牌到期 \(expiry.formatted(date: .numeric, time: .shortened))")
        }
        if let outcome = runtime.lastOutcome {
            parts.append(outcome.summary)
        }
        return parts.joined(separator: " · ")
    }

    private func statusIcon(_ runtime: CheckinStore.AccountRuntime) -> String {
        if runtime.error != nil { return "exclamationmark.triangle.fill" }
        if runtime.status?.todayCheckedIn == true { return "checkmark.circle.fill" }
        if runtime.status == nil { return "questionmark.circle" }
        return "circle"
    }

    private func statusColor(_ runtime: CheckinStore.AccountRuntime) -> Color {
        if runtime.error != nil { return .red }
        if runtime.status?.todayCheckedIn == true { return .green }
        return .secondary
    }

    // MARK: - 定时

    private var autoSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("每天自动签到（所有已启用账号）", isOn: $store.autoEnabled)
            if store.autoEnabled {
                HStack(spacing: 8) {
                    Text("时间")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $store.hour) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }
                    .labelsHidden().frame(width: 68)
                    Text(":")
                    Picker("", selection: $store.minute) {
                        ForEach([0, 5, 10, 15, 20, 30, 45, 50], id: \.self) {
                            Text(String(format: "%02d", $0)).tag($0)
                        }
                    }
                    .labelsHidden().frame(width: 68)
                    Spacer()
                }
                if let next = store.nextFireAt {
                    Text("下次触发：\(next.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 全部账号动作

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button("全部签到") {
                    Task { await store.signInAll() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isWorking || store.enabledRuntimes.isEmpty)

                Button("刷新全部") {
                    Task { await store.refreshAll() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isWorking || store.enabledRuntimes.isEmpty)

                Spacer()
            }
            if store.pendingCount > 0 {
                Text("提示：登录失效的账号需在对应桌面端重新登录，或更新该账号的令牌（Qoder 需重新生成 PAT）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

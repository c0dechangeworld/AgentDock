import SwiftUI
import AppKit

/// 新增账号：WorkBuddy / WorkBuddy 国际版只支持登录添加，Qoder 只支持粘贴 PAT。
struct AddAccountSheet: View {
    @ObservedObject var store: CheckinStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var token = ""
    @State private var provider: CheckinProvider = .workbuddy
    @State private var error: String?

    // 登录添加：App 内嵌 WebView 完成 OAuth 登录，用 code 换取访问令牌后添加。
    @State private var loginStatus: String?
    @State private var loginController: LoginWindowController?
    /// 登录成功后暂存的令牌与平台；用户名回填到备注名，确认后点「添加」落盘。
    @State private var pendingToken: String?
    @State private var pendingRefreshToken: String?
    @State private var pendingRefreshExpiresAt: Date?
    @State private var pendingProvider: CheckinProvider?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("添加签到账号").font(.headline)

            Picker("平台", selection: $provider) {
                ForEach(CheckinProvider.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(loginController != nil)
            .onChange(of: provider) { _ in
                pendingToken = nil
                pendingRefreshToken = nil
                pendingRefreshExpiresAt = nil
                pendingProvider = nil
                loginStatus = nil
                error = nil
            }

            TextField("备注名（可选）", text: $name)
                .textFieldStyle(.roundedBorder)

            if isQoder {
                qoderTokenSection
            } else {
                loginSection
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("添加") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAdd)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private var isQoder: Bool { provider == .qoder }

    private var canAdd: Bool {
        isQoder
            ? !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            : pendingToken != nil && pendingProvider == provider
    }

    @ViewBuilder
    private var loginSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(provider == .workbuddyIntl
                 ? "在弹出的登录窗口完成 WorkBuddy 国际版登录（Google / Microsoft / 邮箱），登录成功后会自动回填该账号的用户名，确认后点击「添加」。"
                 : "在弹出的登录窗口完成 WorkBuddy 登录（手机号 / 邮箱 / 微信），登录成功后会自动回填该账号的用户名，确认后点击「添加」。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                startLoginAdd()
            } label: {
                Label(pendingToken == nil ? "登录并添加账号" : "重新登录", systemImage: "person.badge.plus")
            }
            .disabled(loginController != nil)
            if let loginStatus {
                Label(loginStatus, systemImage: loginController != nil
                      ? "hourglass"
                      : (loginStatus.contains("失败") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                    .font(.caption)
                    .foregroundStyle(loginController != nil
                                     ? Color.secondary
                                     : (loginStatus.contains("失败") ? Color.red : Color.green))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var qoderTokenSection: some View {
        TextEditor(text: $token)
            .font(.system(.caption, design: .monospaced))
            .frame(height: 90)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.4)))
        Text("粘贴 qoder.cn → 个人设置 → 服务集成 中生成的 pt- 开头 PAT。设备身份从本机 Qoder CN 客户端自动读取；令牌保存在本机配置文件（权限 0600）。")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 登录添加

    /// 在 App 内打开登录窗口；官方登录页完成插件登录握手后，原生侧拿回完整登录态。
    private func startLoginAdd() {
        error = nil
        pendingToken = nil
        pendingRefreshToken = nil
        pendingRefreshExpiresAt = nil
        pendingProvider = nil
        let loginProvider = provider
        let controller = LoginWindowController(edition: loginProvider.workBuddyEdition ?? .china)
        loginController = controller
        loginStatus = "正在打开登录窗口…"
        store.recordLog(kind: .login, provider: loginProvider, success: true,
                        message: "开始登录（\(loginProvider.label)）")

        controller.onToken = { payload in
            self.loginStatus = "登录成功，正在获取账号信息…"
            Task { @MainActor in
                await self.finishLogin(payload: payload, provider: loginProvider)
            }
        }
        controller.onCancel = {
            self.loginController = nil
            if self.loginStatus?.contains("正在") == true {
                self.loginStatus = "已取消登录"
                self.store.recordLog(kind: .login, provider: loginProvider, success: false,
                                     message: "已取消登录")
            }
        }
        controller.onFailure = { reason in
            self.loginStatus = "登录失败：\(reason)"
            self.store.recordLog(kind: .login, provider: loginProvider, success: false,
                                 message: "登录失败：\(reason)")
        }
        controller.show()
        loginStatus = "请在登录窗口完成登录…"
    }

    /// 登录成功后先把用户名回填到备注名，确认后再由 `add()` 落盘。
    /// 优先用 `/console/accounts` 的昵称/手机号，失败时退回 JWT 声明。
    @MainActor
    private func finishLogin(payload: PluginAuthClient.TokenPayload,
                             provider loginProvider: CheckinProvider) async {
        loginController = nil
        pendingToken = payload.accessToken
        pendingRefreshToken = payload.refreshToken
        pendingRefreshExpiresAt = payload.refreshExpiresAt
        pendingProvider = loginProvider

        let edition = loginProvider.workBuddyEdition ?? .china
        let token = payload.accessToken
        let display = await AuthReader.fetchProfileName(token: token, edition: edition)
            ?? AuthReader.displayName(fromToken: token)
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let display {
            name = display
        }
        if let display {
            loginStatus = "已登录：\(display)，确认备注名后点击「添加」"
        } else {
            loginStatus = "已获取登录态，请填写备注名后点击「添加」"
        }
        store.recordLog(kind: .login, accountName: display ?? name, provider: loginProvider,
                        success: true,
                        message: display.map { "登录成功：\($0)" } ?? "登录成功，已获取登录态")
    }

    private func add() {
        do {
            if isQoder {
                try store.addManualAccount(name: name, token: token, provider: .qoder)
            } else {
                guard let token = pendingToken, pendingProvider == provider else {
                    startLoginAdd()
                    return
                }
                try store.addManualAccount(
                    name: name,
                    token: token,
                    provider: provider,
                    refreshToken: pendingRefreshToken,
                    refreshExpiresAt: pendingRefreshExpiresAt
                )
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 编辑账号备注名 / 手动令牌。
struct EditAccountSheet: View {
    @ObservedObject var store: CheckinStore
    let account: CheckinAccount
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var token: String
    @State private var desktopFile: URL?
    @State private var error: String?
    private let desktopSessions: [AuthReader.Session]
    private let initialDesktopFile: URL?

    init(store: CheckinStore, account: CheckinAccount) {
        self.store = store
        self.account = account
        _name = State(initialValue: account.name)
        _token = State(initialValue: account.manualToken ?? "")
        let initial = account.desktopPath.map { URL(fileURLWithPath: $0) }
        initialDesktopFile = initial
        _desktopFile = State(initialValue: initial)
        desktopSessions = account.isLocal ? AuthReader().readableSessions() : []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑账号").font(.headline)

            TextField("备注名", text: $name)
                .textFieldStyle(.roundedBorder)

            if account.isLocal {
                if desktopSessions.count > 1 {
                    Picker("绑定的桌面端文件", selection: $desktopFile) {
                        Text("自动选择（按优先级）").tag(URL?.none)
                        ForEach(desktopSessions, id: \.source) { session in
                            Text(session.source.lastPathComponent).tag(Optional(session.source))
                        }
                    }
                    .labelsHidden()
                }
                Text("该账号使用桌面端登录态，令牌随桌面端自动更新，仅可修改备注名"
                     + (desktopSessions.count > 1 ? "与绑定文件" : "") + "。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TextEditor(text: $token)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.4)))
                Text(account.provider == .qoder
                     ? "更新 qoder.cn → 个人设置 → 服务集成 中生成的 pt- 开头 PAT；设备身份从 Qoder CN 客户端自动读取。"
                     : (account.provider == .workbuddyIntl
                        ? "粘贴完整的 Bearer token（JWT，WorkBuddy 国际版）。"
                        : "粘贴完整的 Bearer token（JWT）。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(account.isLocal ? false : token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private func save() {
        do {
            try store.updateAccount(
                id: account.id,
                name: name,
                token: account.isLocal ? nil : token
            )
            if account.isLocal, desktopFile != initialDesktopFile {
                store.rebindDesktopFile(id: account.id, fileURL: desktopFile)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

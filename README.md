<p align="center">
  <img src="docs/icon.png" width="120" alt="AgentDock">
</p>

# AgentDock

**macOS 菜单栏里的智能体账号坞。**

AgentDock 统一管理 WorkBuddy（国内版 / 国际版）与 Qoder CN 账号：多账号签到、额度查看，以及 OpenIDEA 中 CodeBuddy / Qoder CN 智能体的账号切换。所有账号与令牌只保存在本机。

## 功能

- **多账号管理**：WorkBuddy（国内版 / 国际版）登录添加、Qoder CN PAT 添加；启用/暂停、编辑、删除、折叠列表。
- **每日签到**：一键全部签到，或每天定时自动签到（默认 10:05，可修改；3 小时补签窗口）。
- **额度展示**：WorkBuddy 资源包剩余/总额度；Qoder 资源包剩余/总额度。
- **OpenIDEA 账号切换**：
  - CodeBuddy：写入 CodeBuddy CLI 登录态，运行中的 CLI 自动重载，新对话使用新账号与模型。
  - Qoder CN：通过包装脚本注入 `QODERCN_PERSONAL_ACCESS_TOKEN`，新任务使用新账号与模型。
- **菜单栏状态**：三个连接节点；全部启用账号签到后变为实心。
- **执行日志**：记录登录、签到、刷新、OpenIDEA 切换与账号管理操作；按类型筛选、可清空，只保存在本机（不含令牌 / Cookie）。
- **本地优先**：无云端服务、无第三方依赖，账号数据不离开本机。

## 系统要求

- macOS 13 或更高
- Apple Silicon（当前 `build.sh` 生成 `arm64` 可执行文件）
- Command Line Tools（Swift 5.9+），不需要完整 Xcode
- 可选依赖：
  - WorkBuddy 账号
  - Qoder CN 客户端 + `qoderclicn`（用于 Qoder 签到与 OpenIDEA Qoder 集成）
  - OpenIDEA（账号切换目标）
- 可访问 `workbuddy.cn` / `workbuddy.ai`、`qoder.com.cn`

## 快速开始

```bash
git clone git@github.com:c0dechangeworld/AgentDock.git
cd AgentDock
./start.sh
```

没有配置 SSH 时可用 HTTPS：

```bash
git clone https://github.com/c0dechangeworld/AgentDock.git
```

`start.sh` 会构建并启动 `build/AgentDock.app`，会先结束旧的 AgentDock / WorkBuddyBar 实例。

仅构建：

```bash
./build.sh
# 产物：build/AgentDock.app
```

离线自检：

```bash
./verify.sh
```

如果本机 SDK 不在默认路径，可指定：

```bash
AGENTDOCK_SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk ./build.sh
```

## 添加账号

### WorkBuddy（国内版 / 国际版）

1. 菜单栏打开 AgentDock，点「添加账号」。
2. 平台选「WorkBuddy」（国内版，`workbuddy.cn`）或「WorkBuddy 国际版」（`workbuddy.ai`）。
3. 点「登录并添加账号」，在弹出窗口完成登录：
   - 国内版：手机号 / 邮箱 / 微信；
   - 国际版：Google / Microsoft / 邮箱。
4. 登录成功后会自动回填用户名；确认备注名，点「添加」。

WorkBuddy 只支持登录添加，不提供桌面端登录态和粘贴令牌入口。国内版与国际版账号、令牌互不通用，接口路径一致、域名不同；签到、额度与 OpenIDEA 切换会按所选版本访问对应域名。

### Qoder CN

1. 「添加账号」→ 平台选「Qoder CN」。
2. 在 qoder.cn → 个人设置 → 服务集成 生成 `pt-` 开头的 PAT。
3. 粘贴 PAT，点「添加」。

Qoder 签到依赖本机 Qoder CN 客户端的设备身份；请先安装并登录过 Qoder CN 客户端。

## OpenIDEA 账号切换

### CodeBuddy

在 WorkBuddy 账号卡片点「切换使用」。AgentDock 会：

- 首次切换前把原始登录态备份到 `<auth>.agentdock-orig`；
- 写入 `~/Library/Application Support/CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info`，`auth.domain` 按账号版本写入 `www.workbuddy.cn` 或 `www.workbuddy.ai`；
- CodeBuddy CLI 监听该文件并自动重载账号。

国内版与国际版共用同一个 CodeBuddy 登录态文件，同一时间只有一个生效；切换后新对话使用新账号，模型列表会按新账号重新拉取。当前账号显示绿色「OpenIDEA」徽标。

### Qoder CN

在 Qoder 账号卡片点「切换使用」。AgentDock 会：

- 把 PAT 写入 `~/Library/Application Support/AgentDock/qoder-active-token`（0600）；
- 安装包装脚本 `~/Library/Application Support/AgentDock/bin/qoder-cn-agent`（0700）；
- 写入 `~/Library/Application Support/ai.l0ng.openidea/agents/qodercn.toml`，覆盖内置 Qoder CN 启动命令；
- 原有 `qodercn.toml` 首次会备份为 `.agentdock-orig`。

Qoder CLICN 只从 `QODERCN_PERSONAL_ACCESS_TOKEN` 读取 PAT，包装脚本会在启动时注入当前账号。首次切换后，请在 OpenIDEA 智能体列表刷新一次（或重启 OpenIDEA）；之后新开 Qoder CN 任务即使用新账号与模型。已运行的任务保持原进程。

WorkBuddy 与 Qoder 的当前账号相互独立：绿色「OpenIDEA」表示 CodeBuddy 使用中，绿色「Qoder CN」表示 Qoder 智能体使用中。

## 执行日志

- 菜单栏面板右上角点「日志」查看。
- 记录登录、签到、刷新、OpenIDEA 切换、账号增删改/启停等操作及失败原因；支持按分类筛选。
- 日志保存在 `~/Library/Application Support/AgentDock/execution-log.json`（权限 0600），最多保留最近 300 条；不记录令牌、Cookie 等敏感信息。
- 日志文件损坏时会另存为 `execution-log.json.corrupt-<时间戳>` 备份。

## 自动签到

- 默认关闭；打开「每天自动签到」后，每天在设定时间触发一次，默认 10:05。
- 触发后先刷新状态；已签到或活动未开启的账号会跳过。
- 允许 3 小时补签窗口：到点后 App 才唤醒时，只要不超过 3 小时仍会执行当天任务。
- 定时器运行在 App 进程内；退出 AgentDock 后不会触发。需要常驻时请保持菜单栏 App 运行。

## 数据与安全

本机数据目录：

```text
~/Library/Application Support/AgentDock/
├── accounts.json          # 账号、备注、令牌；0600
├── qoder-active-token     # 当前 Qoder PAT；0600（切换后才有）
└── bin/qoder-cn-agent     # OpenIDEA Qoder 包装脚本；0700
```

- 目录权限 0700，账号/PAT 文件 0600。
- 旧版 `~/Library/Application Support/WorkBuddyBar/` 会在首次启动时自动迁移，旧目录保留作备份。
- 不向任何服务器上传账号数据；签到/额度请求直接发往对应平台。
- WorkBuddy 登录态使用 CodeBuddy 扩展共享目录；Qoder 集成会改写 OpenIDEA 的 `qodercn.toml`，请知悉。

## 项目结构

```text
Sources/AgentDock/
  AgentDockApp.swift          # 菜单栏 App 入口 / Dock 窗口
  MenuContent.swift           # 主面板、折叠账号卡片
  AccountSheets.swift         # 添加 / 编辑账号
  CheckinStore.swift          # 账号状态、签到调度、OpenIDEA 切换
  Accounts.swift              # 账号模型与本地文件存储
  AuthReader.swift            # WorkBuddy 登录态 / JWT / 账号资料（国内版 / 国际版）
  CheckinClient.swift         # WorkBuddy 签到、额度接口（按发行版选择域名）
  QoderClient.swift           # Qoder CN 签到、PAT / 设备身份
  OpenIDEABridge.swift        # CodeBuddy 登录态投递
  OpenIDEAQoderBridge.swift   # Qoder CN 包装脚本与 agent 配置
  LoginWebView.swift          # 内嵌 WorkBuddy 登录窗口（国内版 / 国际版）
  Protocol.swift              # 状态、额度、端点定义
  CookieReader.swift          # 兼容旧 Cookie 登录态
Sources/SelfTest/main.swift   # 离线自检
build.sh / start.sh / verify.sh
.openidea/run.toml            # OpenIDEA 运行配置
```

## 开发

- 无 Swift Package 第三方依赖。
- 主要使用的系统框架：SwiftUI、AppKit、WebKit、Foundation。
- 自检覆盖：令牌解析、账号校验、签到判定、额度解析、OpenIDEA 登录态/配置生成等，不访问网络。
- 构建脚本直接调用 `swiftc`，生成未签名的本地 App；如需分发请自行签名/公证。

## 常见问题

**登录窗口空白 / 打不开**<br>
检查网络与代理；关闭窗口后重新点「登录并添加账号」。

**账号显示「尚未获取状态」**<br>
令牌可能过期。WorkBuddy 重新登录；Qoder 重新生成 PAT 并更新账号。

**切换 Qoder 账号后 OpenIDEA 没变化**<br>
先刷新 OpenIDEA 智能体列表或重启 OpenIDEA；确认 `qodercn.toml` 指向 `.../AgentDock/bin/qoder-cn-agent`，且新开的是 Qoder CN 任务。

**切换 CodeBuddy 账号后仍是旧账号**<br>
确认 CodeBuddy CLI 在运行且登录态文件可写；重开对话或重启 OpenIDEA 的 CodeBuddy 智能体。

**构建报 SDK 不匹配**<br>
用 `AGENTDOCK_SDK` 指向本机可用的 macOS SDK，例如 `MacOSX15.4.sdk`。

**想恢复原始 OpenIDEA 配置**<br>
查看 `qodercn.toml.agentdock-orig` 或登录态旁的 `.agentdock-orig` 备份。

## 免责声明

AgentDock 是本地个人工具，与 WorkBuddy、Qoder、OpenIDEA 官方无关。使用前请确认符合对应平台的服务条款；账号与令牌由使用者自行保管。

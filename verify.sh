#!/bin/bash
# 离线自检：编译并运行 Sources/SelfTest。
# 核心逻辑（Protocol / CookieReader / AuthReader / Accounts / CheckinStore 的策略）直接参与编译。
set -euo pipefail
cd "$(dirname "$0")"

SDK="${AGENTDOCK_SDK:-${WB_SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk}}"
[ -d "$SDK" ] || SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk
CACHE="$PWD/.build-cache"

swiftc -sdk "$SDK" -module-cache-path "$CACHE" -target arm64-apple-macos13.0 -O \
  -o build/selftest \
  Sources/AgentDock/Protocol.swift \
  Sources/AgentDock/PluginAuthClient.swift \
  Sources/AgentDock/WorkBuddyClientFingerprint.swift \
  Sources/AgentDock/CookieReader.swift \
  Sources/AgentDock/AuthReader.swift \
  Sources/AgentDock/CheckinClient.swift \
  Sources/AgentDock/QoderClient.swift \
  Sources/AgentDock/Accounts.swift \
  Sources/AgentDock/ExecutionLog.swift \
  Sources/AgentDock/OpenIDEABridge.swift \
  Sources/AgentDock/OpenIDEAQoderBridge.swift \
  Sources/AgentDock/CheckinStore.swift \
  Sources/AgentDock/ExecutionLogView.swift \
  Sources/AgentDock/AccountSheets.swift \
  Sources/AgentDock/LoginWebView.swift \
  Sources/AgentDock/MenuContent.swift \
  -framework SwiftUI -framework AppKit -framework WebKit \
  Sources/SelfTest/main.swift

./build/selftest

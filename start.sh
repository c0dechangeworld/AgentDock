#!/bin/bash
# 构建并启动 AgentDock.app。
# 直接运行：./start.sh
set -euo pipefail

cd "$(dirname "$0")"

APP="$PWD/build/AgentDock.app"
BIN="$APP/Contents/MacOS/AgentDock"
# 改名前的旧实例也要退出，避免菜单栏出现两个图标。
LEGACY_BIN="$PWD/build/WorkBuddyBar.app/Contents/MacOS/WorkBuddyBar"

for target in "$BIN" "$LEGACY_BIN"; do
    if pgrep -f "$target" >/dev/null 2>&1; then
        pkill -f "$target" || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            pgrep -f "$target" >/dev/null 2>&1 || break
            sleep 0.2
        done
    fi
done

./build.sh
open "$APP"
echo "started: $APP"

#!/bin/bash
# 构建 AgentDock.app（无需 Xcode，仅用 Command Line Tools）。
#
# 本机 CLT 存在一个已知问题：默认 SDK（MacOSX.sdk -> 26.1）与 swiftc 6.2.1
# 的 Swift 模块版本不匹配，且模块缓存目录落在被沙箱禁止的 /var/folders。
# 因此这里显式指定 15.x SDK，并把模块缓存放进仓库内。
set -euo pipefail

cd "$(dirname "$0")"

SDK="${AGENTDOCK_SDK:-${WB_SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk}}"
if [ ! -d "$SDK" ]; then
  SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk
fi

APP="build/AgentDock.app"
BIN="$APP/Contents/MacOS/AgentDock"
CACHE="$PWD/.build-cache"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$CACHE"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AgentDock</string>
  <key>CFBundleDisplayName</key><string>AgentDock</string>
  <key>CFBundleIdentifier</key><string>cn.local.agentdock</string>
  <key>CFBundleExecutable</key><string>AgentDock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Local build</string>
</dict>
</plist>
PLIST

swiftc \
  -sdk "$SDK" \
  -module-cache-path "$CACHE" \
  -target arm64-apple-macos13.0 \
  -O \
  -o "$BIN" \
  Sources/AgentDock/*.swift

# 生成并写入 Dock 图标（太阳图案，与菜单栏图标呼应）
ICON_SRC="$PWD/Sources/AgentDock/AppIcon.icns"
if [ -f "$ICON_SRC" ]; then
  cp "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"
fi

codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "built: $APP"

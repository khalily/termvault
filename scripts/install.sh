#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC_APP="$ROOT_DIR/build/TermVault.app"
SRC_TV="$ROOT_DIR/build/tv"
DST_APP="/Applications/TermVault.app"
DST_TV="$HOME/.local/bin/tv"
if [ -n "${TERMVAULT_BUNDLE_ID:-}" ]; then
  PLIST_LABEL="$TERMVAULT_BUNDLE_ID"
elif [ -f "$SRC_APP/Contents/Info.plist" ]; then
  PLIST_LABEL="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC_APP/Contents/Info.plist" 2>/dev/null || echo 'io.termvault.app')"
else
  PLIST_LABEL="io.termvault.app"
fi
PLIST_FILE="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"

if [ ! -d "$SRC_APP" ]; then
  echo "[install] 未找到 $SRC_APP，请先运行 make build" >&2
  exit 1
fi

echo "[install] 关闭旧版 TermVault（如在运行）..."
pkill -x TermVault 2>/dev/null || true
sleep 0.5

echo "[install] 安装 $DST_APP"
rm -rf "$DST_APP"
ditto "$SRC_APP" "$DST_APP"

echo "[install] 安装 CLI 工具 $DST_TV"
mkdir -p "$HOME/.local/bin"
install -m 755 "$SRC_TV" "$DST_TV"

echo "[install] 写入并校验 LaunchAgent: $PLIST_FILE"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DST_APP}/Contents/MacOS/TermVault</string>
        <string>--background</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>${HOME}/Library/Logs/TermVault.out.log</string>
    <key>StandardErrorPath</key>
    <string>${HOME}/Library/Logs/TermVault.err.log</string>
</dict>
</plist>
EOF
chmod 644 "$PLIST_FILE"
plutil -lint "$PLIST_FILE"

UID_NUM="$(id -u)"
if launchctl print "gui/${UID_NUM}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/${UID_NUM}" "$PLIST_FILE"
  echo "[install] LaunchAgent 已注册: gui/${UID_NUM}/${PLIST_LABEL}"
else
  echo "[install] 当前非 GUI 会话，跳过 launchctl bootstrap"
fi

echo "[install] 完成！"

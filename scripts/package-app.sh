#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/app"
CORE_BIN="$ROOT_DIR/core/bin/vaultcore"
TV_BIN="$ROOT_DIR/core/bin/tv"
ICON_SRC="$APP_DIR/Resources/AppIcon.icns"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/TermVault.app"
TARGET_ARCH="${TERMVAULT_ARCH:-$(uname -m)}"

case "$TARGET_ARCH" in
  arm64|x86_64) ;;
  *)
    echo "[package-app] 错误: 不支持的 TERMVAULT_ARCH='$TARGET_ARCH'（仅支持 arm64 或 x86_64）" >&2
    exit 2
    ;;
esac

assert_arch() {
  local bin_path="$1"
  local expected_arch="$2"
  local actual_archs
  actual_archs="$(lipo -archs "$bin_path")"
  if [ "$actual_archs" != "$expected_arch" ]; then
    echo "[package-app] 错误: 架构不匹配: $bin_path 期望 '${expected_arch}'，实际 '${actual_archs}'" >&2
    exit 1
  fi
}

detect_signing_identity() {
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  local found
  found="$(printf '%s\n' "$identities" | sed -nE 's/.*"((Apple Development|Developer ID Application):[^"]+)".*/\1/p' | head -n 1)"
  printf '%s' "$found"
}

if [ ! -x "$CORE_BIN" ] || [ ! -x "$TV_BIN" ]; then
  echo "[package-app] 未找到 vaultcore 或 tv 二进制，请先运行 make build-core" >&2
  exit 1
fi

if [ ! -f "$ICON_SRC" ]; then
  echo "[package-app] 未找到应用图标: $ICON_SRC" >&2
  exit 1
fi

SWIFT_SCRATCH="$APP_DIR/.build/${TARGET_ARCH}"
echo "[package-app] 构建 SwiftUI Release 可执行文件 (arch=${TARGET_ARCH})..."
cd "$APP_DIR"
swift build -c release --arch "$TARGET_ARCH" --scratch-path "$SWIFT_SCRATCH"
SWIFT_BIN="$(swift build -c release --arch "$TARGET_ARCH" --scratch-path "$SWIFT_SCRATCH" --show-bin-path)/TermVault"

if [ ! -x "$SWIFT_BIN" ]; then
  echo "[package-app] 未找到 Swift 构建产物: $SWIFT_BIN" >&2
  exit 1
fi

echo "[package-app] 组装 App Bundle: $APP_BUNDLE (arch=${TARGET_ARCH})"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"

cp "$SWIFT_BIN" "$APP_BUNDLE/Contents/MacOS/TermVault"
cp "$CORE_BIN" "$APP_BUNDLE/Contents/Helpers/vaultcore"
cp "$ROOT_DIR/app/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
chmod 755 "$APP_BUNDLE/Contents/MacOS/TermVault" "$APP_BUNDLE/Contents/Helpers/vaultcore"
cp "$TV_BIN" "$BUILD_DIR/tv"
chmod 755 "$BUILD_DIR/tv"

echo "[package-app] 校验目标架构 (${TARGET_ARCH})..."
assert_arch "$APP_BUNDLE/Contents/MacOS/TermVault" "$TARGET_ARCH"
assert_arch "$APP_BUNDLE/Contents/Helpers/vaultcore" "$TARGET_ARCH"
assert_arch "$BUILD_DIR/tv" "$TARGET_ARCH"

if [ -n "${TERMVAULT_BUNDLE_ID:-}" ]; then
  echo "[package-app] 覆盖 CFBundleIdentifier: $TERMVAULT_BUNDLE_ID"
  plutil -replace CFBundleIdentifier -string "$TERMVAULT_BUNDLE_ID" "$APP_BUNDLE/Contents/Info.plist"
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo 'io.termvault.app')"
CLI_IDENTIFIER="${BUNDLE_ID}.cli"
CORE_IDENTIFIER="${BUNDLE_ID}.vaultcore"

sign_artifacts() {
  local identity="$1"
  local use_timestamp_none="${2:-0}"
  if [ "$use_timestamp_none" = "1" ]; then
    codesign --force --sign "$identity" --timestamp=none --identifier "$CORE_IDENTIFIER" "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign "$identity" --timestamp=none --identifier "$CLI_IDENTIFIER" "$BUILD_DIR/tv"
    codesign --force --sign "$identity" --timestamp=none "$APP_BUNDLE"
  else
    codesign --force --sign "$identity" --identifier "$CORE_IDENTIFIER" "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign "$identity" --identifier "$CLI_IDENTIFIER" "$BUILD_DIR/tv"
    codesign --force --sign "$identity" "$APP_BUNDLE"
  fi
}

if [ "${TERMVAULT_SIGN_IDENTITY:-}" = "-" ]; then
  echo "[package-app] 显式指定 ad-hoc 签名 (-) (cli=${CLI_IDENTIFIER})"
  sign_artifacts "-" 0
elif [ -n "${TERMVAULT_SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$TERMVAULT_SIGN_IDENTITY"
  echo "[package-app] 签名身份 (环境变量): $SIGN_IDENTITY (cli=${CLI_IDENTIFIER})"
  if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_IDENTITY"; then
    sign_artifacts "$SIGN_IDENTITY" 1
  else
    echo "[package-app] 警告: 未找到证书 '$SIGN_IDENTITY'，回退到 ad-hoc 签名" >&2
    sign_artifacts "-" 0
  fi
else
  SIGN_IDENTITY="$(detect_signing_identity)"
  if [ -n "$SIGN_IDENTITY" ]; then
    echo "[package-app] 自动探测签名身份: $SIGN_IDENTITY (cli=${CLI_IDENTIFIER})"
    sign_artifacts "$SIGN_IDENTITY" 1
  else
    echo "[package-app] 未探测到本机签名证书（可通过 TERMVAULT_SIGN_IDENTITY 指定），回退到 ad-hoc 签名" >&2
    sign_artifacts "-" 0
  fi
fi

echo "[package-app] 校验签名完整性..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign --verify --strict --verbose=2 "$BUILD_DIR/tv"
echo "[package-app] 完成: $APP_BUNDLE & $BUILD_DIR/tv (arch=${TARGET_ARCH})"

#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/app"
CORE_BIN="$ROOT_DIR/core/bin/vaultcore"
TV_BIN="$ROOT_DIR/core/bin/tv"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/TermVault.app"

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

echo "[package-app] 构建 SwiftUI Release 可执行文件..."
cd "$APP_DIR"
swift build -c release
SWIFT_BIN="$(swift build -c release --show-bin-path)/TermVault"

if [ ! -x "$SWIFT_BIN" ]; then
  echo "[package-app] 未找到 Swift 构建产物: $SWIFT_BIN" >&2
  exit 1
fi

echo "[package-app] 组装 App Bundle: $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"

cp "$SWIFT_BIN" "$APP_BUNDLE/Contents/MacOS/TermVault"
cp "$CORE_BIN" "$APP_BUNDLE/Contents/Helpers/vaultcore"
cp "$ROOT_DIR/app/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
chmod 755 "$APP_BUNDLE/Contents/MacOS/TermVault" "$APP_BUNDLE/Contents/Helpers/vaultcore"
cp "$TV_BIN" "$BUILD_DIR/tv"
chmod 755 "$BUILD_DIR/tv"

if [ -n "${TERMVAULT_BUNDLE_ID:-}" ]; then
  echo "[package-app] 覆盖 CFBundleIdentifier: $TERMVAULT_BUNDLE_ID"
  plutil -replace CFBundleIdentifier -string "$TERMVAULT_BUNDLE_ID" "$APP_BUNDLE/Contents/Info.plist"
fi

if [ "${TERMVAULT_SIGN_IDENTITY:-}" = "-" ]; then
  echo "[package-app] 显式指定 ad-hoc 签名 (-)"
  codesign --force --sign - "$APP_BUNDLE/Contents/Helpers/vaultcore"
  codesign --force --sign - "$APP_BUNDLE"
elif [ -n "${TERMVAULT_SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$TERMVAULT_SIGN_IDENTITY"
  echo "[package-app] 签名身份 (环境变量): $SIGN_IDENTITY"
  if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_IDENTITY"; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE"
  else
    echo "[package-app] 警告: 未找到证书 '$SIGN_IDENTITY'，回退到 ad-hoc 签名" >&2
    codesign --force --sign - "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign - "$APP_BUNDLE"
  fi
else
  SIGN_IDENTITY="$(detect_signing_identity)"
  if [ -n "$SIGN_IDENTITY" ]; then
    echo "[package-app] 自动探测签名身份: $SIGN_IDENTITY"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE"
  else
    echo "[package-app] 未探测到本机签名证书（可通过 TERMVAULT_SIGN_IDENTITY 指定），回退到 ad-hoc 签名" >&2
    codesign --force --sign - "$APP_BUNDLE/Contents/Helpers/vaultcore"
    codesign --force --sign - "$APP_BUNDLE"
  fi
fi

echo "[package-app] 校验签名完整性..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
echo "[package-app] 完成: $APP_BUNDLE"

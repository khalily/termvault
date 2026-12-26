#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CHECK_ONLY=0
SKIP_DELAY="${TERMVAULT_LIVE_L3_NO_DELAY:-0}"
BUILD_VERIFY=0
BASE_REF="main"

usage() {
  cat <<'EOF'
TermVault 真机前台 L3 测试入口 (Real Ghostty + Auto Pause/Resume Prod App)

用法: bash scripts/run-live-l3.sh [选项]

选项:
  --check-only     仅检查 diff 真机盲区、锁屏状态、Orca 环境与 Ghostty 可用性（不抢前台）
  --yes            跳过前台接管前的 3 秒倒计时提示（亦可通过 TERMVAULT_LIVE_L3_NO_DELAY=1 控制）
  --build-verify   真机 L3 通过后额外执行 TERMVAULT_SIGN_IDENTITY=- make build 校验正式版打包与签名
  --base <ref>     传递给 select-suite 的 git 基准引用（默认: main）
  -h, --help       显示本帮助信息
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check-only)
      CHECK_ONLY=1
      shift
      ;;
    --yes)
      SKIP_DELAY=1
      shift
      ;;
    --build-verify)
      BUILD_VERIFY=1
      shift
      ;;
    --base)
      if [ "$#" -lt 2 ]; then
        echo "[live-l3] 错误: --base 缺少参数" >&2
        exit 2
      fi
      BASE_REF="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[live-l3] 未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

check_ghostty_available() {
  if [ -d "/Applications/Ghostty.app" ] || [ -d "$HOME/Applications/Ghostty.app" ] || command -v ghostty >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

echo "[live-l3] === Diff 真机盲区检测 (base=${BASE_REF}) ==="
if ! python3 -B "$ROOT_DIR/e2e/harness.py" select-suite --base "$BASE_REF"; then
  echo "[live-l3] 警告: 无法基于 ${BASE_REF} 计算 diff 盲区，继续检查运行环境" >&2
fi

echo ""
echo "[live-l3] === 沙盒预检与锁屏检查 ==="
PREFLIGHT_ARGS=(preflight)
if [ "$CHECK_ONLY" -eq 0 ]; then
  PREFLIGHT_ARGS+=(--clean-orphans)
fi
set +e
python3 -B "$ROOT_DIR/e2e/harness.py" "${PREFLIGHT_ARGS[@]}"
PREFLIGHT_RC=$?
set -e
if [ "$PREFLIGHT_RC" -eq 4 ]; then
  echo "[live-l3] 屏幕已锁定，请先解锁 macOS 屏幕后再运行真机 L3 测试" >&2
  exit 4
fi
if [ "$PREFLIGHT_RC" -ne 0 ]; then
  echo "[live-l3] preflight 失败 (rc=${PREFLIGHT_RC})" >&2
  exit "$PREFLIGHT_RC"
fi

echo ""
echo "[live-l3] === Orca 后台输入能力检查 ==="
set +e
python3 -B "$ROOT_DIR/e2e/orca_l3.py" check-env
CHECK_ENV_RC=$?
set -e
if [ "$CHECK_ENV_RC" -eq 4 ]; then
  echo "[live-l3] 屏幕已锁定，请先解锁 macOS 屏幕后再运行真机 L3 测试" >&2
  exit 4
fi
if [ "$CHECK_ENV_RC" -ne 0 ]; then
  echo "[live-l3] orca_l3 check-env 失败 (rc=${CHECK_ENV_RC})" >&2
  exit "$CHECK_ENV_RC"
fi

echo ""
if check_ghostty_available; then
  echo "GHOSTTY_AVAILABLE=true"
else
  echo "GHOSTTY_AVAILABLE=false"
  echo "[live-l3] 未检测到 Ghostty（/Applications/Ghostty.app 或 PATH 中的 ghostty），无法执行真机 L3" >&2
  exit 3
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "[live-l3] 预检完成（--check-only，未触发任何前台窗口）"
  exit 0
fi

if [ "$SKIP_DELAY" != "1" ]; then
  echo ""
  echo "=================================================================="
  echo "[live-l3] 即将开始真机前台 L3 测试（terminal_hud / Ghostty）"
  echo "[live-l3] 过程会短暂拉起真实 Ghostty 窗口至前台，并自动暂停/恢复正式版 io.termvault.app"
  echo "[live-l3] 测试期间请勿操作键鼠（按 Ctrl+C 可随时取消）"
  echo "=================================================================="
  for sec in 3 2 1; do
    echo "[live-l3] ${sec} 秒后开始..."
    sleep 1
  done
fi

REPORT_MD="$(mktemp "${TMPDIR:-/tmp}/tv-live-l3-report.XXXXXX")"
trap 'rm -f "${REPORT_MD:-}"' EXIT

echo ""
echo "[live-l3] === 执行真机 L3 (Ghostty + manage-prod-app) ==="
set +e
python3 -B "$ROOT_DIR/e2e/orca_l3.py" run \
  --suite terminal_hud \
  --terminal-backend ghostty \
  --manage-prod-app \
  --md-out "$REPORT_MD"
LIVE_RC=$?
set -e

if [ -s "$REPORT_MD" ]; then
  echo ""
  cat "$REPORT_MD"
fi

echo ""
echo "[live-l3] === 正式版 io.termvault.app 状态核对 ==="
PROD_APP_RUNNING=false
for _ in 1 2 3 4 5 6; do
  if launchctl print "gui/$(id -u)/io.termvault.app" 2>/dev/null | grep -qE $'^\tstate = running$' \
    || pgrep -f '^/Applications/TermVault\.app/Contents/MacOS/TermVault' >/dev/null 2>&1; then
    PROD_APP_RUNNING=true
    break
  fi
  sleep 0.5
done
echo "PROD_APP_RUNNING=${PROD_APP_RUNNING}"

if [ "$LIVE_RC" -eq 0 ] && [ "$BUILD_VERIFY" -eq 1 ]; then
  echo ""
  echo "[live-l3] === 执行正式版打包签名校验 (--build-verify) ==="
  TERMVAULT_SIGN_IDENTITY=- make -C "$ROOT_DIR" build
fi

exit "$LIVE_RC"

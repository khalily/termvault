#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

MODE="default"
MODE_SET=0
BASE_REF=""

usage() {
  cat <<'EOF'
TermVault 统一合并前质量门禁脚本

用法: bash scripts/pre-merge.sh [选项]

选项:
  --fast           快速 L1 合并前门禁（scripts/check-hygiene.sh + make check）
  --strict         严格合并前门禁（工作区干净校验 + 全量 L1 + 安全无头 L2 与套件分级预检）
  --base <ref>     传递给 select-suite 的 git 基准引用（默认通过 make e2e-select-suite 使用 main）
  -h, --help       显示本帮助信息

默认模式（不传 --fast / --strict）:
  依次执行 L1（hygiene + make check）与安全无头 L2（e2e-l2-headless + e2e-select-suite + 按需 e2e-preflight），
  不强制要求工作区干净，便于提交前本地自检。

安全护栏:
  - 锁屏时自动将后台 L2b 预检优雅降级记为 L2_DEFERRED_LOCKED，不误报业务失败。
  - 严禁自动触发真机前台 Ghostty L3、正式版安装或远端推送；命中真机盲区仅输出人工确认提示。
EOF
}

set_mode() {
  local target_mode="$1"
  if [ "$MODE_SET" -ne 0 ] && [ "$MODE" != "$target_mode" ]; then
    echo "[pre-merge] 错误: --fast 与 --strict 互斥，请仅指定其中一个模式。" >&2
    usage >&2
    exit 2
  fi
  MODE="$target_mode"
  MODE_SET=1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --fast)
      set_mode "fast"
      shift
      ;;
    --strict)
      set_mode "strict"
      shift
      ;;
    --base)
      if [ "$#" -lt 2 ]; then
        echo "[pre-merge] 错误: --base 缺少基准引用参数。" >&2
        usage >&2
        exit 2
      fi
      case "${2:-}" in
        ""|-*)
          echo "[pre-merge] 错误: --base 参数无效: ${2:-<empty>}" >&2
          usage >&2
          exit 2
          ;;
      esac
      BASE_REF="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[pre-merge] 错误: 未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

extract_kv() {
  local text="$1"
  local key="$2"
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' <<< "$text"
}

check_clean_working_tree() {
  local dirty_status
  echo "[pre-merge] === 0. 工作区干净校验 (--strict) ==="
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "[pre-merge] 错误: 当前目录不是有效的 Git 仓库: ${ROOT_DIR}" >&2
    exit 1
  fi
  dirty_status="$(git status --porcelain --untracked-files=normal)"
  if [ -n "$dirty_status" ]; then
    echo "[pre-merge] 错误: --strict 模式要求工作区干净，检测到未提交或未跟踪改动:" >&2
    printf '%s\n' "$dirty_status" >&2
    exit 1
  fi
  echo "[pre-merge] 工作区干净校验通过。"
}

print_l2b_guidance() {
  local suite="$1"
  case "$suite" in
    terminal_hud)
      echo "[pre-merge] 提示: 需补跑后台 L2b 模拟 HUD 套件时可执行: make e2e-l2-bg-hud"
      ;;
    app_window)
      echo "[pre-merge] 提示: 需补跑后台 L2b 主窗口套件时请按 e2e/ORCA_L3_PROTOCOL.md 或 /tv-e2e app_window 执行"
      ;;
    all)
      echo "[pre-merge] 提示: 需补跑全量后台 L2b 套件时可执行 make e2e-l2-bg-hud 并按 e2e/ORCA_L3_PROTOCOL.md 或 /tv-e2e all 完成 app_window"
      ;;
    *)
      ;;
  esac
}

if [ "$MODE" = "strict" ]; then
  check_clean_working_tree
fi

echo "[pre-merge] === 1. 卫生与脱敏门禁 (scripts/check-hygiene.sh) ==="
bash "$ROOT_DIR/scripts/check-hygiene.sh"

echo "[pre-merge] === 2. 统一 L1 门禁 (make check) ==="
make -C "$ROOT_DIR" check

if [ "$MODE" = "fast" ]; then
  echo "[pre-merge] MODE=fast L2_SUITE=skipped L2_STATUS=SKIPPED_FAST NEEDS_LIVE_L3=unknown STATUS=PASS"
  exit 0
fi

echo "[pre-merge] === 3. 安全无头 L2 回环验证 (make e2e-l2-headless) ==="
make -C "$ROOT_DIR" e2e-l2-headless

echo "[pre-merge] === 4. E2E 套件路由与真机盲区探测 ==="
SELECT_OUTPUT=""
SELECT_RC=0
if [ -n "$BASE_REF" ]; then
  SELECT_OUTPUT="$(python3 -B "$ROOT_DIR/e2e/harness.py" select-suite --base "$BASE_REF" 2>&1)" || SELECT_RC=$?
else
  SELECT_OUTPUT="$(make -C "$ROOT_DIR" e2e-select-suite 2>&1)" || SELECT_RC=$?
fi

if [ -n "$SELECT_OUTPUT" ]; then
  printf '%s\n' "$SELECT_OUTPUT"
fi
if [ "$SELECT_RC" -ne 0 ]; then
  echo "[pre-merge] 错误: E2E 套件路由探测失败 (rc=${SELECT_RC})。" >&2
  exit "$SELECT_RC"
fi

L2_SUITE="$(extract_kv "$SELECT_OUTPUT" "SUITE")"
NEEDS_LIVE_L3="$(extract_kv "$SELECT_OUTPUT" "NEEDS_LIVE_L3")"
LIVE_L3_SCOPES="$(extract_kv "$SELECT_OUTPUT" "LIVE_L3_SCOPES")"
LIVE_L3_MATCHED_FILES="$(extract_kv "$SELECT_OUTPUT" "LIVE_L3_MATCHED_FILES")"

if [ -z "$L2_SUITE" ]; then
  L2_SUITE="none"
fi
if [ -z "$NEEDS_LIVE_L3" ]; then
  NEEDS_LIVE_L3="false"
fi

L2_STATUS="HEADLESS_PASS"
if [ "$L2_SUITE" != "none" ]; then
  echo "[pre-merge] === 5. 后台 L2b 安全预检 (suite=${L2_SUITE}) ==="
  PREFLIGHT_OUTPUT=""
  PREFLIGHT_RC=0
  PREFLIGHT_OUTPUT="$(make -C "$ROOT_DIR" e2e-preflight 2>&1)" || PREFLIGHT_RC=$?

  if [ -n "$PREFLIGHT_OUTPUT" ]; then
    printf '%s\n' "$PREFLIGHT_OUTPUT"
  fi

  if [ "$PREFLIGHT_RC" -eq 0 ]; then
    L2_STATUS="PREFLIGHT_OK"
    print_l2b_guidance "$L2_SUITE"
  elif grep -q '^SCREEN_LOCKED=true$' <<< "$PREFLIGHT_OUTPUT" \
    && grep -q '^PREFLIGHT_OK=false$' <<< "$PREFLIGHT_OUTPUT" \
    && ! grep -qE '^(PREFLIGHT_[A-Z_]+|ORPHAN_PROBE)=error' <<< "$PREFLIGHT_OUTPUT"; then
    L2_STATUS="L2_DEFERRED_LOCKED"
    echo "L2_DEFERRED_LOCKED=true"
    echo "[pre-merge] 检测到 macOS 屏幕已锁定，已将后台 L2b 套件 (${L2_SUITE}) 优雅降级记为 L2_DEFERRED_LOCKED，不误报业务失败。"
  else
    echo "[pre-merge] 错误: e2e-preflight 失败 (rc=${PREFLIGHT_RC})，请先排查沙盒或 E2E 配置问题。" >&2
    exit "$PREFLIGHT_RC"
  fi
fi

if [ "$NEEDS_LIVE_L3" = "true" ]; then
  echo "[pre-merge] 提醒: 检测到真机 L3 盲区 (NEEDS_LIVE_L3=true, scopes=${LIVE_L3_SCOPES:-none}, files=${LIVE_L3_MATCHED_FILES:-none})。"
  echo "[pre-merge] 安全护栏: 本脚本绝不自动启动前台真机测试；请经人工确认后单独执行: make e2e-l3-live"
fi

echo "[pre-merge] MODE=${MODE} L2_SUITE=${L2_SUITE} L2_STATUS=${L2_STATUS} NEEDS_LIVE_L3=${NEEDS_LIVE_L3} STATUS=PASS"

#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="/Applications/TermVault.app"
EXPECTED_PROGRAM="${APP_PATH}/Contents/MacOS/TermVault"
BUNDLE_ID="io.termvault.app"
ERR_LOG="${TERMVAULT_DIAG_ERR_LOG:-${HOME}/Library/Logs/TermVault.err.log}"
TS_RE='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z?'

find_tmux() {
  local candidate=""
  for candidate in /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  command -v tmux 2>/dev/null || true
}

echo "[1/5] App Bundle (${APP_PATH})"
if [ -d "$APP_PATH" ]; then
  mtime="$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S %z' "$APP_PATH" 2>/dev/null || echo 'unknown')"
  bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
  ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
  if codesign --verify --deep --strict "$APP_PATH" >/dev/null 2>&1; then
    sign_status="OK"
  else
    sign_status="FAIL"
  fi
  echo "  exists=true mtime=${mtime} bundle_id=${bid} version=${ver} codesign=${sign_status}"
else
  echo "  exists=false"
fi

echo "[2/5] LaunchAgent & Processes"
uid_num="$(id -u)"
launch_out="$(launchctl print "gui/${uid_num}/${BUNDLE_ID}" 2>/dev/null || true)"
if [ -n "$launch_out" ]; then
  printf '%s\n' "$launch_out" \
    | grep -E $'^\t(state|pid|active count|last exit code) =' \
    | sed $'s/^\t/  /' \
    || true
  program_val="$(printf '%s\n' "$launch_out" | sed -nE $'s/^\tprogram = //p' | head -n 1 || true)"
  if [ "$program_val" = "$EXPECTED_PROGRAM" ]; then
    echo "  program_matches_expected=true"
  else
    echo "  program_matches_expected=false"
  fi
else
  echo "  launchctl=not_loaded"
fi
tv_pids="$(pgrep -x TermVault 2>/dev/null | tr '\n' ',' | sed 's/,$//' || true)"
vc_pids="$(pgrep -x vaultcore 2>/dev/null | tr '\n' ',' | sed 's/,$//' || true)"
echo "  pids TermVault=${tv_pids:-none} vaultcore=${vc_pids:-none}"

echo "[3/5] Runtime Log Summary (~/Library/Logs/TermVault.err.log)"
if [ -f "$ERR_LOG" ] && [ ! -L "$ERR_LOG" ]; then
  size_bytes="$(wc -c < "$ERR_LOG" | tr -d ' ')"
  echo "  log_exists=true size_bytes=${size_bytes}"

  c_started="$(grep -cE "^\[${TS_RE}\] \[INFO\] \[PromptWatcher\] Started kernel TTY prompt watcher" "$ERR_LOG" 2>/dev/null || true)"
  c_detected="$(grep -cE "^\[${TS_RE}\] \[INFO\] \[PromptWatcher\] Detected prompt " "$ERR_LOG" 2>/dev/null || true)"
  c_injected="$(grep -cE "^\[${TS_RE}\] \[INFO\] \[AppModel\] Injected entry=" "$ERR_LOG" 2>/dev/null || true)"
  c_fallback="$(grep -cE "^\[${TS_RE}\] \[INFO\] \[AppModel\] Fallback concealed copy" "$ERR_LOG" 2>/dev/null || true)"
  c_warn="$(grep -cE "^\[${TS_RE}\] \[WARN\] \[[A-Za-z0-9._-]+\] " "$ERR_LOG" 2>/dev/null || true)"
  c_error="$(grep -cE "^\[${TS_RE}\] \[ERROR\] \[[A-Za-z0-9._-]+\] " "$ERR_LOG" 2>/dev/null || true)"
  echo "  counts started_watcher=${c_started:-0} detected_prompt=${c_detected:-0} injected=${c_injected:-0} fallback_copy=${c_fallback:-0} warn=${c_warn:-0} error=${c_error:-0}"

  last_init="$(grep -E "^\[${TS_RE}\] \[INFO\] \[AppModel\] TermVault initialized " "$ERR_LOG" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$last_init" ]; then
    init_parsed="$(printf '%s\n' "$last_init" | sed -nE "s/^\[(${TS_RE})\] \[INFO\] \[AppModel\] TermVault initialized .* touchID=([A-Za-z0-9._-]+) autoPop=(true|false)( axTrusted=(true|false))?$/ts=\1 touchID=\3 autoPop=\4 axTrusted=\6/p")"
    if [ -n "$init_parsed" ]; then
      init_parsed="${init_parsed%axTrusted=}"
      if [[ "$init_parsed" == *"axTrusted=true"* ]] || [[ "$init_parsed" == *"axTrusted=false"* ]]; then
        echo "  latest_init ${init_parsed}"
      else
        echo "  latest_init ${init_parsed}axTrusted=absent"
      fi
    else
      init_ts="$(printf '%s\n' "$last_init" | sed -nE "s/^\[(${TS_RE})\].*/\1/p")"
      echo "  latest_init ts=${init_ts:-unknown} touchID=unknown autoPop=unknown axTrusted=absent"
    fi
  else
    echo "  latest_init=none"
  fi

  last_detect="$(grep -E "^\[${TS_RE}\] \[INFO\] \[PromptWatcher\] Detected prompt " "$ERR_LOG" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$last_detect" ]; then
    det_parsed="$(printf '%s\n' "$last_detect" | sed -nE "s/^\[(${TS_RE})\] \[INFO\] \[PromptWatcher\] Detected prompt .* key=(tmux|tmux-remote|direct|direct-ax|direct-title)\|[^[:space:]]*$/ts=\1 key_kind=\3/p")"
    if [ -n "$det_parsed" ]; then
      echo "  latest_detected ${det_parsed}"
    else
      det_ts="$(printf '%s\n' "$last_detect" | sed -nE "s/^\[(${TS_RE})\].*/\1/p")"
      echo "  latest_detected ts=${det_ts:-unknown} key_kind=other"
    fi
  else
    echo "  latest_detected=none"
  fi

  last_inject="$(grep -E "^\[${TS_RE}\] \[INFO\] \[AppModel\] Injected entry=" "$ERR_LOG" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$last_inject" ]; then
    inj_ts="$(printf '%s\n' "$last_inject" | sed -nE "s/^\[(${TS_RE})\].*/\1/p")"
    inj_chan="other"
    if printf '%s\n' "$last_inject" | grep -Eq ' via tmux pane=%[0-9]+$'; then
      inj_chan="tmux"
    elif printf '%s\n' "$last_inject" | grep -Eq ' via Ghostty AppleScript tty=/dev/[^[:space:]]+$'; then
      inj_chan="ghostty_applescript"
    fi
    echo "  latest_injected ts=${inj_ts:-unknown} channel=${inj_chan}"
  else
    echo "  latest_injected=none"
  fi

  last_warn="$(grep -E "^\[${TS_RE}\] \[WARN\] \[[A-Za-z0-9._-]+\] " "$ERR_LOG" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$last_warn" ]; then
    warn_ts="$(printf '%s\n' "$last_warn" | sed -nE "s/^\[(${TS_RE})\] \[WARN\] \[([^]]+)\] .*/\1/p")"
    warn_raw_comp="$(printf '%s\n' "$last_warn" | sed -nE "s/^\[(${TS_RE})\] \[WARN\] \[([^]]+)\] .*/\3/p")"
    case "$warn_raw_comp" in
      AppModel|GhosttyBridge|PromptWatcher|TmuxInjector|VaultCoreClient|BiometricKeyStore|ICloudVaultCoordinator|HotKeyManager|AutoLockManager)
        warn_comp="$warn_raw_comp"
        ;;
      *)
        warn_comp="other"
        ;;
    esac
    echo "  latest_warn ts=${warn_ts:-unknown} component=${warn_comp}"
  else
    echo "  latest_warn=none"
  fi

  last_err="$(grep -E "^\[${TS_RE}\] \[ERROR\] \[[A-Za-z0-9._-]+\] " "$ERR_LOG" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$last_err" ]; then
    err_ts="$(printf '%s\n' "$last_err" | sed -nE "s/^\[(${TS_RE})\] \[ERROR\] \[([^]]+)\] .*/\1/p")"
    err_raw_comp="$(printf '%s\n' "$last_err" | sed -nE "s/^\[(${TS_RE})\] \[ERROR\] \[([^]]+)\] .*/\3/p")"
    case "$err_raw_comp" in
      AppModel|GhosttyBridge|PromptWatcher|TmuxInjector|VaultCoreClient|BiometricKeyStore|ICloudVaultCoordinator|HotKeyManager|AutoLockManager)
        err_comp="$err_raw_comp"
        ;;
      *)
        err_comp="other"
        ;;
    esac
    echo "  latest_error ts=${err_ts:-unknown} component=${err_comp}"
  else
    echo "  latest_error=none"
  fi
else
  echo "  log_exists=false"
fi

echo "[4/5] Bare LaunchAgent Env tmux -u Check"
tmux_bin="$(find_tmux)"
if [ -n "$tmux_bin" ]; then
  if tmux_clients="$(env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" "$tmux_bin" -u list-clients -F $'#{pane_id}\t#{pane_tty}\t#{pane_current_command}' 2>/dev/null)"; then
    if [ -n "$tmux_clients" ]; then
      client_count="$(printf '%s\n' "$tmux_clients" | wc -l | tr -d ' ')"
      tab_ok="$(printf '%s\n' "$tmux_clients" | awk -F'\t' 'NF < 3 { bad=1 } END { print (bad ? "false" : "true") }')"
      echo "  tmux_found=true server_running=true clients=${client_count} tab_separator_ok=${tab_ok}"
    else
      echo "  tmux_found=true server_running=true clients=0 tab_separator_ok=n/a"
    fi
  else
    echo "  tmux_found=true server_running=false clients=0 tab_separator_ok=n/a"
  fi
else
  echo "  tmux_found=false"
fi

echo "[5/5] E2E Sandboxes"
if command -v python3 >/dev/null 2>&1 && [ -f "${ROOT_DIR}/e2e/harness.py" ]; then
  sandbox_summary="$(
    python3 -B - "${ROOT_DIR}/e2e" <<'PY' 2>/dev/null || echo "probe=error"
import sys
sys.path.insert(0, sys.argv[1])
import harness
state = harness._classify_sandboxes()
active_count = len(state["active_dirs"])
retained_count = len(state["retained_dirs"])
orphan_count = len(state["orphan_dirs"])
orphan_pid_count = len(state["orphan_pids"])
print(
    f"active_dirs={active_count} "
    f"retained_log_dirs={retained_count} "
    f"orphan_dirs={orphan_count} "
    f"orphan_pids={orphan_pid_count}"
)
PY
  )"
  echo "  ${sandbox_summary}"
else
  echo "  probe=unavailable"
fi

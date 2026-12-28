#!/bin/bash
set -euo pipefail

# Isolate synthetic test repositories from host git/make environments.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
unset MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_SRC="${REPO_ROOT}/scripts/pre-merge.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/termvault-pre-merge-test.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

if [ ! -f "$SCRIPT_SRC" ]; then
  echo "[test-pre-merge] FAIL: missing script file: ${SCRIPT_SRC}" >&2
  exit 1
fi
if [ ! -x "$SCRIPT_SRC" ]; then
  echo "[test-pre-merge] FAIL: script file is not executable: ${SCRIPT_SRC}" >&2
  exit 1
fi

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUTPUT=""
LAST_RC=0

pass_test() {
  local name="$1"
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "[test-pre-merge] PASS: ${name}"
}

fail_test() {
  local name="$1"
  local detail="$2"
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "[test-pre-merge] FAIL: ${name}: ${detail}" >&2
}

create_synthetic_repo() {
  local name="$1"
  local repo="${TMP_ROOT}/${name}"
  local trace_file="${TMP_ROOT}/${name}.trace"
  local cfg_file="${TMP_ROOT}/${name}.cfg"

  mkdir -p "$repo/scripts" "$repo/e2e"
  git init -q "$repo"
  git -C "$repo" symbolic-ref HEAD refs/heads/feat/synthetic-pre-merge
  git -C "$repo" config user.name "Alice"
  git -C "$repo" config user.email "alice@example.com"

  cp "$SCRIPT_SRC" "$repo/scripts/pre-merge.sh"
  chmod +x "$repo/scripts/pre-merge.sh"

  cat > "$cfg_file" <<'EOF'
HYGIENE_RC=0
CHECK_RC=0
HEADLESS_RC=0
SELECT_RC=0
SELECT_SUITE=none
SELECT_NEEDS_LIVE_L3=false
SELECT_SCOPES=none
SELECT_MATCHED=none
PREFLIGHT_RC=0
PREFLIGHT_LOCKED=false
PREFLIGHT_DETAIL=ok
EOF

  cat > "$repo/scripts/check-hygiene.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${cfg_file}"
printf 'check-hygiene\n' >> "${trace_file}"
if [ "\${HYGIENE_RC}" -ne 0 ]; then
  echo "[check-hygiene] synthetic hygiene failure" >&2
  exit "\${HYGIENE_RC}"
fi
echo "[check-hygiene] synthetic ok"
EOF
  chmod +x "$repo/scripts/check-hygiene.sh"

  cat > "$repo/scripts/run-live-l3.sh" <<EOF
#!/bin/bash
set -euo pipefail
printf 'FORBIDDEN:run-live-l3\n' >> "${trace_file}"
echo "[run-live-l3] FORBIDDEN invocation in pre-merge" >&2
exit 99
EOF
  chmod +x "$repo/scripts/run-live-l3.sh"

  cat > "$repo/Makefile" <<EOF
SHELL := /bin/bash
TRACE_FILE := ${trace_file}
CFG_FILE := ${cfg_file}

.PHONY: check e2e-l2-headless e2e-select-suite e2e-preflight e2e-l3-live install

check:
	@source "\$(CFG_FILE)"; \\
	printf 'make:check\n' >> "\$(TRACE_FILE)"; \\
	if [ "\$\$CHECK_RC" -ne 0 ]; then \\
		echo "[make check] synthetic check failure" >&2; \\
		exit "\$\$CHECK_RC"; \\
	fi; \\
	echo "[make check] synthetic ok"

e2e-l2-headless:
	@source "\$(CFG_FILE)"; \\
	printf 'make:e2e-l2-headless\n' >> "\$(TRACE_FILE)"; \\
	if [ "\$\$HEADLESS_RC" -ne 0 ]; then \\
		echo "[make e2e-l2-headless] synthetic headless failure" >&2; \\
		exit "\$\$HEADLESS_RC"; \\
	fi; \\
	echo "[make e2e-l2-headless] synthetic ok"

e2e-select-suite:
	@source "\$(CFG_FILE)"; \\
	printf 'make:e2e-select-suite\n' >> "\$(TRACE_FILE)"; \\
	if [ "\$\$SELECT_RC" -ne 0 ]; then \\
		echo "[make e2e-select-suite] synthetic select failure" >&2; \\
		exit "\$\$SELECT_RC"; \\
	fi; \\
	echo "SUITE=\$\$SELECT_SUITE"; \\
	echo "ESTIMATED_MINUTES=0"; \\
	echo "MATCHED_FILES=\$\$SELECT_MATCHED"; \\
	echo "NEEDS_LIVE_L3=\$\$SELECT_NEEDS_LIVE_L3"; \\
	echo "LIVE_L3_SCOPES=\$\$SELECT_SCOPES"; \\
	echo "LIVE_L3_MATCHED_FILES=\$\$SELECT_MATCHED"

e2e-preflight:
	@source "\$(CFG_FILE)"; \\
	printf 'make:e2e-preflight\n' >> "\$(TRACE_FILE)"; \\
	if [ -n "\$\${PREFLIGHT_EXTRA_LINE:-}" ]; then \\
		echo "\$\$PREFLIGHT_EXTRA_LINE"; \\
	fi; \\
	echo "SCREEN_LOCKED=\$\$PREFLIGHT_LOCKED"; \\
	echo "PREFLIGHT_DETAIL=\$\$PREFLIGHT_DETAIL"; \\
	if [ "\$\${PREFLIGHT_OMIT_OK_LINE:-0}" -eq 1 ]; then \\
		exit "\$\$PREFLIGHT_RC"; \\
	fi; \\
	if [ "\$\$PREFLIGHT_RC" -ne 0 ]; then \\
		echo "PREFLIGHT_OK=false"; \\
		exit "\$\$PREFLIGHT_RC"; \\
	fi; \\
	echo "PREFLIGHT_OK=true"

e2e-l3-live:
	@printf 'FORBIDDEN:make:e2e-l3-live\n' >> "\$(TRACE_FILE)"
	@echo "[make e2e-l3-live] FORBIDDEN invocation in pre-merge" >&2
	@exit 99

install:
	@printf 'FORBIDDEN:make:install\n' >> "\$(TRACE_FILE)"
	@echo "[make install] FORBIDDEN invocation in pre-merge" >&2
	@exit 99
EOF

  printf '# Synthetic Repo\n' > "$repo/README.md"
  git -C "$repo" add -A
  git -C "$repo" commit --no-verify -q -m "chore(repo): initial synthetic commit"
}

set_cfg() {
  local name="$1"
  shift
  local cfg_file="${TMP_ROOT}/${name}.cfg"
  local kv
  for kv in "$@"; do
    printf '%s\n' "$kv" >> "$cfg_file"
  done
}

run_pre_merge() {
  local repo="$1"
  shift
  LAST_OUTPUT=""
  LAST_RC=0
  LAST_OUTPUT="$(
    cd "$repo" && bash "$repo/scripts/pre-merge.sh" "$@" 2>&1
  )" || LAST_RC=$?
}

read_trace() {
  local name="$1"
  local trace_file="${TMP_ROOT}/${name}.trace"
  if [ -f "$trace_file" ]; then
    cat "$trace_file"
  fi
}

test_help_exits_zero_and_prints_usage() {
  local name="help_exits_zero_and_prints_usage"
  local repo="${TMP_ROOT}/${name}"
  local trace

  create_synthetic_repo "$name"

  run_pre_merge "$repo" --help
  if [ "$LAST_RC" -ne 0 ] || [[ "$LAST_OUTPUT" != *"--fast"* ]] || [[ "$LAST_OUTPUT" != *"--strict"* ]] || [[ "$LAST_OUTPUT" != *"--help"* ]]; then
    fail_test "$name" "expected --help exit 0 with --fast/--strict/--help usage (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_merge "$repo" -h
  if [ "$LAST_RC" -ne 0 ] || [[ "$LAST_OUTPUT" != *"--fast"* ]]; then
    fail_test "$name" "expected -h exit 0 with usage (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [ -n "$trace" ]; then
    fail_test "$name" "expected --help/-h not to execute any gate commands (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_invalid_args_fail_with_exit_2() {
  local name="invalid_args_fail_with_exit_2"
  local repo="${TMP_ROOT}/${name}"
  local trace

  create_synthetic_repo "$name"

  run_pre_merge "$repo" --unknown-flag
  if [ "$LAST_RC" -ne 2 ]; then
    fail_test "$name" "expected unknown flag to exit 2 (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_merge "$repo" --fast --strict
  if [ "$LAST_RC" -ne 2 ]; then
    fail_test "$name" "expected mutually exclusive --fast --strict to exit 2 (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_merge "$repo" --base
  if [ "$LAST_RC" -ne 2 ]; then
    fail_test "$name" "expected --base without value to exit 2 (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_merge "$repo" --base --strict
  if [ "$LAST_RC" -ne 2 ]; then
    fail_test "$name" "expected --base followed by flag to exit 2 (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [ -n "$trace" ]; then
    fail_test "$name" "expected invalid args not to execute any gate commands (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_fast_mode_runs_l1_only_and_allows_dirty_tree() {
  local name="fast_mode_runs_l1_only_and_allows_dirty_tree"
  local repo="${TMP_ROOT}/${name}"
  local expected_trace trace

  create_synthetic_repo "$name"
  printf 'uncommitted change\n' >> "$repo/README.md"
  printf 'untracked\n' > "$repo/scratch.txt"

  run_pre_merge "$repo" --fast
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected --fast to pass on dirty tree (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  expected_trace="$(printf 'check-hygiene\nmake:check')"
  trace="$(read_trace "$name")"
  if [ "$trace" != "$expected_trace" ]; then
    fail_test "$name" "unexpected execution order (expected=[${expected_trace}] got=[${trace}])"
    return
  fi

  if [[ "$LAST_OUTPUT" != *"MODE=fast"* ]] || [[ "$LAST_OUTPUT" != *"STATUS=PASS"* ]]; then
    fail_test "$name" "expected summary with MODE=fast and STATUS=PASS (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_fast_mode_stops_on_hygiene_or_check_failure() {
  local name="fast_mode_stops_on_hygiene_or_check_failure"
  local repo="${TMP_ROOT}/${name}"
  local trace

  create_synthetic_repo "$name"
  set_cfg "$name" "HYGIENE_RC=1"

  run_pre_merge "$repo" --fast
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected --fast to fail when check-hygiene fails (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [ "$trace" != "check-hygiene" ]; then
    fail_test "$name" "expected fail-fast after check-hygiene failure (trace=${trace})"
    return
  fi

  rm -f "${TMP_ROOT}/${name}.trace"
  set_cfg "$name" "HYGIENE_RC=0" "CHECK_RC=1"

  run_pre_merge "$repo" --fast
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected --fast to fail when make check fails (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [ "$trace" != "$(printf 'check-hygiene\nmake:check')" ]; then
    fail_test "$name" "expected hygiene then check trace on check failure (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_strict_mode_blocks_dirty_working_tree() {
  local name="strict_mode_blocks_dirty_working_tree"
  local repo="${TMP_ROOT}/${name}"
  local trace

  create_synthetic_repo "$name"

  # 1. Unstaged tracked modification
  printf 'dirty\n' >> "$repo/README.md"
  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected --strict to reject unstaged tracked modification (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  # 2. Staged modification
  git -C "$repo" add README.md
  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected --strict to reject staged modification (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi
  git -C "$repo" reset -q --hard HEAD

  # 3. Untracked file (even when status.showUntrackedFiles=no is set)
  git -C "$repo" config status.showUntrackedFiles no
  printf 'untracked\n' > "$repo/untracked.txt"
  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected --strict to reject untracked file even with status.showUntrackedFiles=no (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [ -n "$trace" ]; then
    fail_test "$name" "expected --strict dirty-tree failure before running any gate commands (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_strict_mode_clean_tree_runs_full_l1_and_safe_headless_l2_suite_none() {
  local name="strict_mode_clean_tree_runs_full_l1_and_safe_headless_l2_suite_none"
  local repo="${TMP_ROOT}/${name}"
  local expected_trace trace

  create_synthetic_repo "$name"
  set_cfg "$name" "SELECT_SUITE=none" "SELECT_NEEDS_LIVE_L3=false"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected --strict on clean tree with SUITE=none to pass (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  expected_trace="$(printf 'check-hygiene\nmake:check\nmake:e2e-l2-headless\nmake:e2e-select-suite')"
  trace="$(read_trace "$name")"
  if [ "$trace" != "$expected_trace" ]; then
    fail_test "$name" "unexpected execution trace (expected=[${expected_trace}] got=[${trace}])"
    return
  fi

  if [[ "$LAST_OUTPUT" != *"MODE=strict"* ]] || [[ "$LAST_OUTPUT" != *"L2_SUITE=none"* ]] || [[ "$LAST_OUTPUT" != *"L2_STATUS=HEADLESS_PASS"* ]] || [[ "$LAST_OUTPUT" != *"STATUS=PASS"* ]]; then
    fail_test "$name" "missing expected strict summary fields (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_default_mode_runs_l1_and_l2_even_with_dirty_tree() {
  local name="default_mode_runs_l1_and_l2_even_with_dirty_tree"
  local repo="${TMP_ROOT}/${name}"
  local expected_trace trace

  create_synthetic_repo "$name"
  printf 'wip\n' >> "$repo/README.md"

  run_pre_merge "$repo"
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected default mode to allow dirty tree and pass (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  expected_trace="$(printf 'check-hygiene\nmake:check\nmake:e2e-l2-headless\nmake:e2e-select-suite')"
  trace="$(read_trace "$name")"
  if [ "$trace" != "$expected_trace" ]; then
    fail_test "$name" "unexpected default execution trace (expected=[${expected_trace}] got=[${trace}])"
    return
  fi

  if [[ "$LAST_OUTPUT" != *"MODE=default"* ]] || [[ "$LAST_OUTPUT" != *"STATUS=PASS"* ]]; then
    fail_test "$name" "missing expected default summary fields (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_strict_mode_suite_non_none_preflight_pass_and_live_l3_advisory() {
  local name="strict_mode_suite_non_none_preflight_pass_and_live_l3_advisory"
  local repo="${TMP_ROOT}/${name}"
  local expected_trace trace

  create_synthetic_repo "$name"
  set_cfg "$name" \
    "SELECT_SUITE=terminal_hud" \
    "SELECT_NEEDS_LIVE_L3=true" \
    "SELECT_SCOPES=ghostty_hud" \
    "SELECT_MATCHED=app/Sources/GhosttyBridge.swift" \
    "PREFLIGHT_RC=0" \
    "PREFLIGHT_LOCKED=false"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected --strict with preflight pass and live L3 advisory to pass (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  expected_trace="$(printf 'check-hygiene\nmake:check\nmake:e2e-l2-headless\nmake:e2e-select-suite\nmake:e2e-preflight')"
  trace="$(read_trace "$name")"
  if [ "$trace" != "$expected_trace" ]; then
    fail_test "$name" "unexpected execution trace (expected=[${expected_trace}] got=[${trace}])"
    return
  fi

  if [[ "$trace" == *"FORBIDDEN"* ]]; then
    fail_test "$name" "forbidden command invoked (trace=${trace})"
    return
  fi

  if [[ "$LAST_OUTPUT" != *"L2_STATUS=PREFLIGHT_OK"* ]] || [[ "$LAST_OUTPUT" != *"NEEDS_LIVE_L3=true"* ]] || [[ "$LAST_OUTPUT" != *"make e2e-l3-live"* ]]; then
    fail_test "$name" "expected PREFLIGHT_OK and human-confirmed live L3 advisory (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_locked_screen_gracefully_defers_as_l2_deferred_locked() {
  local name="locked_screen_gracefully_defers_as_l2_deferred_locked"
  local repo="${TMP_ROOT}/${name}"
  local trace

  create_synthetic_repo "$name"
  set_cfg "$name" \
    "SELECT_SUITE=app_window" \
    "SELECT_NEEDS_LIVE_L3=false" \
    "PREFLIGHT_RC=4" \
    "PREFLIGHT_LOCKED=true"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected locked screen to gracefully defer with exit 0 (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [[ "$trace" != *"make:e2e-preflight"* ]]; then
    fail_test "$name" "expected make:e2e-preflight to run (trace=${trace})"
    return
  fi

  if [[ "$LAST_OUTPUT" != *"L2_DEFERRED_LOCKED"* ]] || [[ "$LAST_OUTPUT" != *"L2_STATUS=L2_DEFERRED_LOCKED"* ]]; then
    fail_test "$name" "expected L2_DEFERRED_LOCKED marker in output (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_preflight_non_lock_failure_blocks_merge() {
  local name="preflight_non_lock_failure_blocks_merge"
  local repo="${TMP_ROOT}/${name}"

  create_synthetic_repo "$name"
  set_cfg "$name" \
    "SELECT_SUITE=terminal_hud" \
    "SELECT_NEEDS_LIVE_L3=false" \
    "PREFLIGHT_RC=1" \
    "PREFLIGHT_LOCKED=false" \
    "PREFLIGHT_DETAIL=catalog_error"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected non-lock preflight failure to exit non-zero (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  if [[ "$LAST_OUTPUT" == *"L2_DEFERRED_LOCKED"* ]]; then
    fail_test "$name" "non-lock preflight failure must not be reported as L2_DEFERRED_LOCKED (out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_headless_l2_failure_stops_pipeline() {
  local name="headless_l2_failure_stops_pipeline"
  local repo="${TMP_ROOT}/${name}"
  local expected_trace trace

  create_synthetic_repo "$name"
  set_cfg "$name" "HEADLESS_RC=1"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected headless L2 failure to fail --strict (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  expected_trace="$(printf 'check-hygiene\nmake:check\nmake:e2e-l2-headless')"
  trace="$(read_trace "$name")"
  if [ "$trace" != "$expected_trace" ]; then
    fail_test "$name" "expected pipeline to stop after headless L2 failure (expected=[${expected_trace}] got=[${trace}])"
    return
  fi

  pass_test "$name"
}

test_safety_redlines_no_live_l3_no_install_no_push_no_real_kdbx() {
  local name="safety_redlines_no_live_l3_no_install_no_push_no_real_kdbx"
  local repo="${TMP_ROOT}/${name}"
  local fake_home="${TMP_ROOT}/${name}.fake-home"
  local decoy_dir="${fake_home}/Library/Mobile Documents/com~apple~CloudDocs/Vault"
  local decoy_vault="${decoy_dir}/terminal.kdbx"
  local before_hash after_hash trace

  if grep -Eq '(--terminal-backend|run-live-l3\.sh|git[[:space:]]+push|make[^[:cntrl:]]*[[:space:]]install([[:space:]]|$)|CloudDocs|terminal\.kdbx)' "$SCRIPT_SRC"; then
    fail_test "$name" "scripts/pre-merge.sh contains forbidden live-L3, install, push, or real vault reference"
    return
  fi

  create_synthetic_repo "$name"
  set_cfg "$name" \
    "SELECT_SUITE=all" \
    "SELECT_NEEDS_LIVE_L3=true" \
    "SELECT_SCOPES=ghostty_hud,install_tcc" \
    "SELECT_MATCHED=app/Sources/GhosttyBridge.swift" \
    "PREFLIGHT_RC=0" \
    "PREFLIGHT_LOCKED=false"

  mkdir -p "$decoy_dir"
  printf 'synthetic-decoy-vault-do-not-touch\n' > "$decoy_vault"
  chmod 400 "$decoy_vault"
  before_hash="$(cksum "$decoy_vault")"

  LAST_OUTPUT=""
  LAST_RC=0
  LAST_OUTPUT="$(
    cd "$repo" && env HOME="$fake_home" bash "$repo/scripts/pre-merge.sh" --strict 2>&1
  )" || LAST_RC=$?

  after_hash="$(cksum "$decoy_vault")"
  trace="$(read_trace "$name")"

  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected strict run with isolated fake HOME to succeed (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi
  if [ "$before_hash" != "$after_hash" ]; then
    fail_test "$name" "decoy vault file was modified"
    return
  fi
  if [[ "$trace" == *"FORBIDDEN"* ]]; then
    fail_test "$name" "forbidden target invoked (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_base_option_passes_custom_ref_to_select_suite() {
  local name="base_option_passes_custom_ref_to_select_suite"
  local repo="${TMP_ROOT}/${name}"
  local trace_file="${TMP_ROOT}/${name}.trace"
  local trace

  create_synthetic_repo "$name"
  cat > "$repo/e2e/harness.py" <<EOF
#!/usr/bin/env python3
import sys
with open("${trace_file}", "a", encoding="utf-8") as fh:
    fh.write("harness:" + " ".join(sys.argv[1:]) + "\\n")
print("SUITE=none")
print("ESTIMATED_MINUTES=0")
print("MATCHED_FILES=none")
print("NEEDS_LIVE_L3=false")
print("LIVE_L3_SCOPES=none")
print("LIVE_L3_MATCHED_FILES=none")
EOF
  chmod +x "$repo/e2e/harness.py"
  git -C "$repo" add e2e/harness.py
  git -C "$repo" commit --no-verify -q -m "test(e2e): add synthetic harness stub"

  run_pre_merge "$repo" --strict --base origin/main
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected --strict --base origin/main to pass (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  trace="$(read_trace "$name")"
  if [[ "$trace" != *"harness:select-suite --base origin/main"* ]]; then
    fail_test "$name" "expected custom base passed to harness select-suite (trace=${trace})"
    return
  fi

  pass_test "$name"
}

test_locked_screen_with_hard_preflight_error_still_fails() {
  local name="locked_screen_with_hard_preflight_error_still_fails"
  local repo="${TMP_ROOT}/${name}"

  create_synthetic_repo "$name"
  set_cfg "$name" \
    "SELECT_SUITE=terminal_hud" \
    "SELECT_NEEDS_LIVE_L3=false" \
    "PREFLIGHT_RC=1" \
    "PREFLIGHT_LOCKED=true" \
    "PREFLIGHT_EXTRA_LINE='PREFLIGHT_CATALOG=error detail=invalid'"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected hard preflight error to fail even when screen is locked (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  if [[ "$LAST_OUTPUT" == *"L2_DEFERRED_LOCKED"* ]]; then
    fail_test "$name" "hard preflight error must not be masked as L2_DEFERRED_LOCKED (out=${LAST_OUTPUT})"
    return
  fi

  # Also ensure an unhandled preflight crash after SCREEN_LOCKED=true (missing PREFLIGHT_OK=false) fails.
  set_cfg "$name" \
    "PREFLIGHT_EXTRA_LINE=''" \
    "PREFLIGHT_OMIT_OK_LINE=1" \
    "PREFLIGHT_RC=1" \
    "PREFLIGHT_LOCKED=true"

  run_pre_merge "$repo" --strict
  if [ "$LAST_RC" -eq 0 ] || [[ "$LAST_OUTPUT" == *"L2_DEFERRED_LOCKED"* ]]; then
    fail_test "$name" "expected preflight crash without PREFLIGHT_OK=false to fail without L2_DEFERRED_LOCKED (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_help_exits_zero_and_prints_usage
test_invalid_args_fail_with_exit_2
test_fast_mode_runs_l1_only_and_allows_dirty_tree
test_fast_mode_stops_on_hygiene_or_check_failure
test_strict_mode_blocks_dirty_working_tree
test_strict_mode_clean_tree_runs_full_l1_and_safe_headless_l2_suite_none
test_default_mode_runs_l1_and_l2_even_with_dirty_tree
test_strict_mode_suite_non_none_preflight_pass_and_live_l3_advisory
test_locked_screen_gracefully_defers_as_l2_deferred_locked
test_preflight_non_lock_failure_blocks_merge
test_headless_l2_failure_stops_pipeline
test_safety_redlines_no_live_l3_no_install_no_push_no_real_kdbx
test_base_option_passes_custom_ref_to_select_suite
test_locked_screen_with_hard_preflight_error_still_fails

echo "[test-pre-merge] summary: passed=${PASS_COUNT} failed=${FAIL_COUNT}"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi

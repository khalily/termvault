#!/bin/bash
set -euo pipefail

# Isolate synthetic test repositories from host git config (global hooks/signing).
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK_SRC="${REPO_ROOT}/.githooks/pre-push"
ZERO_SHA="0000000000000000000000000000000000000000"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/termvault-pre-push-test.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

if [ ! -f "$HOOK_SRC" ]; then
  echo "[test-pre-push] FAIL: missing hook file: ${HOOK_SRC}" >&2
  exit 1
fi
if [ ! -x "$HOOK_SRC" ]; then
  echo "[test-pre-push] FAIL: hook file is not executable: ${HOOK_SRC}" >&2
  exit 1
fi

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUTPUT=""
LAST_RC=0

pass_test() {
  local name="$1"
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "[test-pre-push] PASS: ${name}"
}

fail_test() {
  local name="$1"
  local detail="$2"
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "[test-pre-push] FAIL: ${name}: ${detail}" >&2
}

create_synthetic_repo() {
  local name="$1"
  local hygiene_mode="${2:-pass}"
  local repo="${TMP_ROOT}/${name}"
  local marker="${TMP_ROOT}/${name}.hygiene-called"

  mkdir -p "$repo/.githooks" "$repo/scripts"
  git init -q "$repo"
  git -C "$repo" symbolic-ref HEAD refs/heads/main
  git -C "$repo" config user.name "Alice"
  git -C "$repo" config user.email "alice@example.com"
  git -C "$repo" config core.hooksPath .githooks

  cp "$HOOK_SRC" "$repo/.githooks/pre-push"
  chmod +x "$repo/.githooks/pre-push"

  case "$hygiene_mode" in
    pass)
      cat > "$repo/scripts/check-hygiene.sh" <<EOF
#!/bin/bash
set -euo pipefail
printf 'called\n' >> "${marker}"
exit 0
EOF
      chmod +x "$repo/scripts/check-hygiene.sh"
      ;;
    fail)
      cat > "$repo/scripts/check-hygiene.sh" <<EOF
#!/bin/bash
set -euo pipefail
printf 'called\n' >> "${marker}"
echo "[check-hygiene] synthetic failure" >&2
exit 1
EOF
      chmod +x "$repo/scripts/check-hygiene.sh"
      ;;
    real)
      cp "${REPO_ROOT}/scripts/check-hygiene.sh" "$repo/scripts/check-hygiene.sh"
      chmod +x "$repo/scripts/check-hygiene.sh"
      mkdir -p "$repo/app/Resources" "$repo/app/Sources" "$repo/core"
      cat > "$repo/app/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>io.termvault.app</string>
</dict>
</plist>
EOF
      printf 'let termVaultPlaceholder = 1\n' > "$repo/app/Sources/Dummy.swift"
      printf 'package dummy\n' > "$repo/core/dummy.go"
      ;;
    *)
      echo "[test-pre-push] internal error: unknown hygiene_mode=${hygiene_mode}" >&2
      exit 2
      ;;
  esac

  printf '# Synthetic Repo\n' > "$repo/README.md"
  : > "$repo/keep"
  git -C "$repo" add -A
  git -C "$repo" commit --no-verify -q -m "chore(repo): initial synthetic commit"
}

run_pre_push() {
  local repo="$1"
  local stdin_line="$2"
  shift 2

  LAST_OUTPUT=""
  LAST_RC=0
  if [ "$#" -gt 0 ]; then
    LAST_OUTPUT="$(
      cd "$repo" && printf '%s\n' "$stdin_line" | env "$@" bash "$repo/.githooks/pre-push" origin "file:///tmp/synthetic-remote.git" 2>&1
    )" || LAST_RC=$?
  else
    LAST_OUTPUT="$(
      cd "$repo" && printf '%s\n' "$stdin_line" | bash "$repo/.githooks/pre-push" origin "file:///tmp/synthetic-remote.git" 2>&1
    )" || LAST_RC=$?
  fi
}

commit_file() {
  local repo="$1"
  local rel_path="$2"
  local content="$3"
  local message="$4"
  local parent_dir

  parent_dir="$(dirname "${repo}/${rel_path}")"
  mkdir -p "$parent_dir"
  printf '%s' "$content" > "${repo}/${rel_path}"
  git -C "$repo" add -- "$rel_path"
  git -C "$repo" commit --no-verify -q -m "$message"
}

test_blocks_direct_push_to_main() {
  local name="blocks_direct_push_to_main"
  local repo="${TMP_ROOT}/${name}"
  local marker="${TMP_ROOT}/${name}.hygiene-called"
  local base_sha feat_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/main ${base_sha} refs/heads/main ${ZERO_SHA}"
  if [ "$LAST_RC" -eq 0 ] || [[ "$LAST_OUTPUT" != *"refs/heads/main"* ]]; then
    fail_test "$name" "expected direct push to main blocked with refs/heads/main message (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  git -C "$repo" checkout -q -b feat/x "$base_sha"
  commit_file "$repo" "x.txt" "hello\n" "feat(repo): add x"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/x ${feat_sha} refs/heads/main ${base_sha}"
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected feature branch push to refs/heads/main blocked (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_push "$repo" "(delete) ${ZERO_SHA} refs/heads/main ${base_sha}"
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected deletion of refs/heads/main blocked (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  rm -f "$marker"
  run_pre_push "$repo" "refs/heads/main ${base_sha} refs/heads/main ${ZERO_SHA}" TERMVAULT_ALLOW_MAIN_PUSH=1
  if [ "$LAST_RC" -ne 0 ] || [ ! -f "$marker" ]; then
    fail_test "$name" "expected TERMVAULT_ALLOW_MAIN_PUSH=1 to allow main push and run hygiene (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_blocks_large_file_over_10mb_default() {
  local name="blocks_large_file_over_10mb_default"
  local repo="${TMP_ROOT}/${name}"
  local base_sha feat_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/large-default "$base_sha"
  dd if=/dev/zero of="${repo}/big.bin" bs=1048576 count=10 2>/dev/null
  printf 'x' >> "${repo}/big.bin"
  git -C "$repo" add -- big.bin
  git -C "$repo" commit --no-verify -q -m "chore(repo): add large synthetic file"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/large-default ${feat_sha} refs/heads/feat/large-default ${ZERO_SHA}"
  if [ "$LAST_RC" -eq 0 ] || [[ "$LAST_OUTPUT" != *"10485760"* ]]; then
    fail_test "$name" "expected initial push >10MB blocked with 10485760 message (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  run_pre_push "$repo" "refs/heads/feat/large-default ${feat_sha} refs/heads/feat/large-default ${base_sha}"
  if [ "$LAST_RC" -eq 0 ] || [[ "$LAST_OUTPUT" != *"10485760"* ]]; then
    fail_test "$name" "expected incremental push >10MB blocked with 10485760 message (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_large_file_boundary_and_custom_limit_with_spaces() {
  local name="large_file_boundary_and_custom_limit_with_spaces"
  local repo="${TMP_ROOT}/${name}"
  local base_sha exact_sha over_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/exact-limit "$base_sha"
  dd if=/dev/zero of="${repo}/exact.bin" bs=1024 count=1 2>/dev/null
  git -C "$repo" add -- exact.bin
  git -C "$repo" commit --no-verify -q -m "chore(repo): add exact limit file"
  exact_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/exact-limit ${exact_sha} refs/heads/feat/exact-limit ${base_sha}" MAX_PUSH_FILE_BYTES=1024
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected exact 1024-byte file allowed (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  git -C "$repo" checkout -q -b feat/over-limit "$base_sha"
  mkdir -p "${repo}/assets"
  dd if=/dev/zero of="${repo}/assets/large file.bin" bs=1024 count=1 2>/dev/null
  printf 'x' >> "${repo}/assets/large file.bin"
  git -C "$repo" add -- "assets/large file.bin"
  git -C "$repo" commit --no-verify -q -m "chore(repo): add over limit file with spaces"
  over_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/over-limit ${over_sha} refs/heads/feat/over-limit ${base_sha}" MAX_PUSH_FILE_BYTES=1024
  if [ "$LAST_RC" -eq 0 ] || [[ "$LAST_OUTPUT" != *"assets/large file.bin"* ]]; then
    fail_test "$name" "expected 1025-byte file with spaces blocked with path in output (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_blocks_sensitive_suffixes() {
  local name="blocks_sensitive_suffixes"
  local repo="${TMP_ROOT}/${name}"
  local base_sha feat_sha
  local idx=0
  local path
  local paths=(
    "secrets/vault.kdbx"
    "Vault.KDBX"
    "certs/ca.pem"
    "keys/deploy.key"
    "certs/app.p12"
    "certs/app.pfx"
    "profiles/dev.mobileprovision"
  )

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  for path in "${paths[@]}"; do
    idx=$((idx + 1))
    git -C "$repo" checkout -q -b "feat/suffix-${idx}" "$base_sha"
    commit_file "$repo" "$path" "synthetic fixture\n" "chore(repo): add synthetic ${idx}"
    feat_sha="$(git -C "$repo" rev-parse HEAD)"

    run_pre_push "$repo" "refs/heads/feat/suffix-${idx} ${feat_sha} refs/heads/feat/suffix-${idx} ${base_sha}"
    if [ "$LAST_RC" -eq 0 ]; then
      fail_test "$name" "expected incremental push blocked for ${path} (rc=${LAST_RC}, out=${LAST_OUTPUT})"
      return
    fi

    run_pre_push "$repo" "refs/heads/feat/suffix-${idx} ${feat_sha} refs/heads/feat/suffix-${idx} ${ZERO_SHA}"
    if [ "$LAST_RC" -eq 0 ]; then
      fail_test "$name" "expected initial push blocked for ${path} (rc=${LAST_RC}, out=${LAST_OUTPUT})"
      return
    fi
  done

  pass_test "$name"
}

test_blocks_sensitive_basenames() {
  local name="blocks_sensitive_basenames"
  local repo="${TMP_ROOT}/${name}"
  local base_sha feat_sha
  local idx=0
  local path
  local paths=(
    ".env"
    "deploy/.env"
    ".env.local"
    ".env.production"
    "ssh/id_rsa"
    "ssh/id_ed25519"
  )

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  for path in "${paths[@]}"; do
    idx=$((idx + 1))
    git -C "$repo" checkout -q -b "feat/basename-${idx}" "$base_sha"
    commit_file "$repo" "$path" "SYNTHETIC_VALUE=placeholder\n" "chore(repo): add basename ${idx}"
    feat_sha="$(git -C "$repo" rev-parse HEAD)"

    run_pre_push "$repo" "refs/heads/feat/basename-${idx} ${feat_sha} refs/heads/feat/basename-${idx} ${base_sha}"
    if [ "$LAST_RC" -eq 0 ]; then
      fail_test "$name" "expected incremental push blocked for ${path} (rc=${LAST_RC}, out=${LAST_OUTPUT})"
      return
    fi
  done

  # Empty .env reuses the empty blob SHA from `keep` in base_sha.
  git -C "$repo" checkout -q -b feat/empty-env "$base_sha"
  commit_file "$repo" ".env" "" "chore(repo): add empty env file"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/empty-env ${feat_sha} refs/heads/feat/empty-env ${base_sha}"
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected empty .env reusing existing blob SHA to be blocked (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_allows_example_sample_template_files() {
  local name="allows_example_sample_template_files"
  local repo="${TMP_ROOT}/${name}"
  local marker="${TMP_ROOT}/${name}.hygiene-called"
  local base_sha feat_sha
  local path
  local paths=(
    ".env.example"
    ".env.sample"
    ".env.template"
    ".env.local.example"
    "config/.env.example"
    "id_rsa.example"
    "id_ed25519.pub"
    "server.key.template"
  )

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/env-templates "$base_sha"
  for path in "${paths[@]}"; do
    mkdir -p "$(dirname "${repo}/${path}")"
    printf 'EXAMPLE_KEY=placeholder\n' > "${repo}/${path}"
    git -C "$repo" add -- "$path"
  done
  git -C "$repo" commit --no-verify -q -m "docs(repo): add example template files"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  rm -f "$marker"
  run_pre_push "$repo" "refs/heads/feat/env-templates ${feat_sha} refs/heads/feat/env-templates ${base_sha}"
  if [ "$LAST_RC" -ne 0 ] || [ ! -f "$marker" ]; then
    fail_test "$name" "expected incremental push of template files allowed and hygiene called (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  rm -f "$marker"
  run_pre_push "$repo" "refs/heads/feat/env-templates ${feat_sha} refs/heads/feat/env-templates ${ZERO_SHA}"
  if [ "$LAST_RC" -ne 0 ] || [ ! -f "$marker" ]; then
    fail_test "$name" "expected initial push of template files allowed and hygiene called (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_allows_env_example_with_real_check_hygiene() {
  local name="allows_env_example_with_real_check_hygiene"
  local repo="${TMP_ROOT}/${name}"
  local base_sha feat_sha

  create_synthetic_repo "$name" real
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/real-hygiene-templates "$base_sha"
  printf 'EXAMPLE_KEY=placeholder\n' > "${repo}/.env.example"
  printf 'EXAMPLE_KEY=placeholder\n' > "${repo}/.env.sample"
  printf 'EXAMPLE_KEY=placeholder\n' > "${repo}/.env.template"
  git -C "$repo" add -- .env.example .env.sample .env.template
  git -C "$repo" commit --no-verify -q -m "docs(repo): add env template files"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/real-hygiene-templates ${feat_sha} refs/heads/feat/real-hygiene-templates ${base_sha}"
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected real check-hygiene.sh to allow env template files (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_allows_clean_feature_branch_push_and_runs_hygiene() {
  local name="allows_clean_feature_branch_push_and_runs_hygiene"
  local repo="${TMP_ROOT}/${name}"
  local marker="${TMP_ROOT}/${name}.hygiene-called"
  local base_sha feat_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/clean-change "$base_sha"
  commit_file "$repo" "notes.txt" "clean synthetic change\n" "docs(repo): add notes"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  rm -f "$marker"
  run_pre_push "$repo" "refs/heads/feat/clean-change ${feat_sha} refs/heads/feat/clean-change ${ZERO_SHA}"
  if [ "$LAST_RC" -ne 0 ] || [ ! -f "$marker" ]; then
    fail_test "$name" "expected initial clean feature push allowed and hygiene called (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  rm -f "$marker"
  run_pre_push "$repo" "refs/heads/feat/clean-change ${feat_sha} refs/heads/feat/clean-change ${base_sha}"
  if [ "$LAST_RC" -ne 0 ] || [ ! -f "$marker" ]; then
    fail_test "$name" "expected incremental clean feature push allowed and hygiene called (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_blocks_when_check_hygiene_fails() {
  local name="blocks_when_check_hygiene_fails"
  local repo="${TMP_ROOT}/${name}"
  local base_sha feat_sha

  create_synthetic_repo "$name" fail
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/hygiene-fail "$base_sha"
  commit_file "$repo" "notes.txt" "clean synthetic change\n" "docs(repo): add notes"
  feat_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/hygiene-fail ${feat_sha} refs/heads/feat/hygiene-fail ${base_sha}"
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected push blocked when check-hygiene.sh fails (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_allows_deleted_feature_ref() {
  local name="allows_deleted_feature_ref"
  local repo="${TMP_ROOT}/${name}"
  local base_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "(delete) ${ZERO_SHA} refs/heads/feat/old ${base_sha}"
  if [ "$LAST_RC" -ne 0 ]; then
    fail_test "$name" "expected deleting feature branch ref allowed (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_catches_sensitive_file_in_intermediate_commit() {
  local name="catches_sensitive_file_in_intermediate_commit"
  local repo="${TMP_ROOT}/${name}"
  local base_sha commit2_sha

  create_synthetic_repo "$name" pass
  base_sha="$(git -C "$repo" rev-parse HEAD)"

  git -C "$repo" checkout -q -b feat/intermediate-secret "$base_sha"
  commit_file "$repo" "temp.key" "synthetic fixture\n" "chore(repo): add temporary key"
  git -C "$repo" rm -q temp.key
  git -C "$repo" commit --no-verify -q -m "chore(repo): remove temporary key"
  commit2_sha="$(git -C "$repo" rev-parse HEAD)"

  run_pre_push "$repo" "refs/heads/feat/intermediate-secret ${commit2_sha} refs/heads/feat/intermediate-secret ${base_sha}"
  if [ "$LAST_RC" -eq 0 ]; then
    fail_test "$name" "expected sensitive file in intermediate commit blocked (rc=${LAST_RC}, out=${LAST_OUTPUT})"
    return
  fi

  pass_test "$name"
}

test_blocks_direct_push_to_main
test_blocks_large_file_over_10mb_default
test_large_file_boundary_and_custom_limit_with_spaces
test_blocks_sensitive_suffixes
test_blocks_sensitive_basenames
test_allows_example_sample_template_files
test_allows_env_example_with_real_check_hygiene
test_allows_clean_feature_branch_push_and_runs_hygiene
test_blocks_when_check_hygiene_fails
test_allows_deleted_feature_ref
test_catches_sensitive_file_in_intermediate_commit

echo "[test-pre-push] summary: passed=${PASS_COUNT} failed=${FAIL_COUNT}"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi

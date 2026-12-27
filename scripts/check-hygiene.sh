#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

check_commit_msg() {
  local target="${1:-}"
  if [ -z "$target" ]; then
    echo "[check-hygiene] 用法: $0 --check-commit-msg <file|->" >&2
    exit 2
  fi

  local first_line=""
  if [ "$target" = "-" ]; then
    IFS= read -r first_line || true
  else
    if [ ! -f "$target" ]; then
      echo "[check-hygiene] 错误: 找不到提交信息文件: $target" >&2
      exit 2
    fi
    IFS= read -r first_line < "$target" || true
  fi

  first_line="${first_line%$'\r'}"
  if [ -z "$first_line" ]; then
    echo "[check-hygiene] 错误: 提交信息/PR 标题不能为空" >&2
    exit 1
  fi

  if [[ "$first_line" =~ ^Merge[[:space:]] ]] || [[ "$first_line" =~ ^Revert[[:space:]]\" ]]; then
    echo "[check-hygiene] 提交标题检查通过（Merge/Revert）: $first_line"
    return 0
  fi

  local len="${#first_line}"
  if [ "$len" -gt 72 ]; then
    echo "[check-hygiene] 错误: 首行长度 ${len} 超过 72 字符上限: $first_line" >&2
    exit 1
  fi

  if [[ "$first_line" == *. ]]; then
    echo "[check-hygiene] 错误: 首行结尾不得包含英文句号: $first_line" >&2
    exit 1
  fi

  local cc_regex='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-z0-9][a-z0-9._/-]*\))?!?: [^[:space:]].*$'
  if [[ ! "$first_line" =~ $cc_regex ]]; then
    echo "[check-hygiene] 错误: 首行不符合 Conventional Commits 1.0.0 格式: $first_line" >&2
    echo "[check-hygiene] 示例: feat(core): add vault backup rotation" >&2
    exit 1
  fi

  echo "[check-hygiene] 提交标题检查通过: $first_line"
}

if [ "${1:-}" = "--check-commit-msg" ]; then
  check_commit_msg "${2:-}"
  exit 0
fi

failed=0

echo "[check-hygiene] 1/7 检查是否存在敏感文件..."
forbidden_files="$(
  git ls-files --cached --others --exclude-standard \
    | grep -E '(^|/)(\.env(\..+)?|sealed-master\.json|public-keys-cache\.json)$|\.(kdbx|keyx|pem|key|p12|mobileprovision|provisionprofile|sock)$' \
    | grep -vE '(^|/)\.env(\.[^/]+)?\.(example|sample|template)$' \
    || true
)"
if [ -n "$forbidden_files" ]; then
  echo "[check-hygiene] 错误: 检测到不应纳入仓库的敏感文件:" >&2
  printf '%s\n' "$forbidden_files" >&2
  failed=1
fi

echo "[check-hygiene] 2/7 检查硬编码本机 /Users/<name>/ 路径..."
hardcoded_users="$(
  git grep --untracked -nE '/Users/[A-Za-z0-9._-]+/' -- ':!scripts/check-hygiene.sh' \
    | grep -vE '/Users/(alice|bob|deploy|example|username|your-username)/' \
    || true
)"
if [ -n "$hardcoded_users" ]; then
  echo "[check-hygiene] 错误: 检测到非占位符本机绝对路径:" >&2
  printf '%s\n' "$hardcoded_users" >&2
  failed=1
fi

echo "[check-hygiene] 3/7 检查硬编码 Apple 签名证书身份与 Team ID..."
hardcoded_certs="$(
  git grep --untracked -nE '(Apple Development|Developer ID Application):[[:space:]]+[^"'\''`]+\([A-Z0-9]{10}\)' -- ':!scripts/check-hygiene.sh' \
    || true
)"
if [ -n "$hardcoded_certs" ]; then
  echo "[check-hygiene] 错误: 检测到硬编码 Apple 签名证书名称:" >&2
  printf '%s\n' "$hardcoded_certs" >&2
  failed=1
fi

echo "[check-hygiene] 4/7 检查非测试文件中的私钥 PEM 头..."
private_key_headers="$(
  git grep --untracked -nE 'BEGIN (RSA |OPENSSH |EC |DSA |ENCRYPTED )?PRIVATE KEY' \
    -- ':!scripts/check-hygiene.sh' ':!*_test.go' ':!*Tests.swift' \
    || true
)"
if [ -n "$private_key_headers" ]; then
  echo "[check-hygiene] 错误: 检测到非测试文件包含私钥 PEM 头:" >&2
  printf '%s\n' "$private_key_headers" >&2
  failed=1
fi

echo "[check-hygiene] 5/7 检查中立标识与 TermVaultIdentifiers 规范..."
if ! awk '
  /<key>CFBundleIdentifier<\/key>/ { found=1; next }
  found {
    if ($0 ~ /<string>io\.termvault\.app<\/string>/) { ok=1 }
    exit
  }
  END { exit (ok ? 0 : 1) }
' app/Resources/Info.plist; then
  echo "[check-hygiene] 错误: app/Resources/Info.plist 的 CFBundleIdentifier 必须为默认中立标识 io.termvault.app" >&2
  failed=1
fi

literal_ids="$(
  git grep --untracked -nE 'Logger\(subsystem:[[:space:]]*"|DispatchQueue\(label:[[:space:]]*"' -- app/Sources/ \
    || true
)"
if [ -n "$literal_ids" ]; then
  echo "[check-hygiene] 错误: app/Sources/ 中不得硬编码 Logger subsystem 或 DispatchQueue label，请统一使用 TermVaultIdentifiers:" >&2
  printf '%s\n' "$literal_ids" >&2
  failed=1
fi

echo "[check-hygiene] 6/7 检查 Shell 脚本与 Info.plist 语法..."
sh_files=()
for f in scripts/*.sh .githooks/*; do
  if [ -f "$f" ]; then
    sh_files+=("$f")
  fi
done
if [ "${#sh_files[@]}" -gt 0 ]; then
  if ! bash -n "${sh_files[@]}"; then
    echo "[check-hygiene] 错误: Shell 脚本语法检查失败" >&2
    failed=1
  fi
  if command -v shellcheck >/dev/null 2>&1; then
    if ! shellcheck "${sh_files[@]}"; then
      echo "[check-hygiene] 错误: shellcheck 检查未通过" >&2
      failed=1
    fi
  fi
fi

if command -v plutil >/dev/null 2>&1; then
  if ! plutil -lint app/Resources/Info.plist >/dev/null; then
    echo "[check-hygiene] 错误: app/Resources/Info.plist 校验失败" >&2
    failed=1
  fi
fi

echo "[check-hygiene] 7/7 检查 Go 格式（gofmt）..."
if command -v gofmt >/dev/null 2>&1; then
  unformatted_go="$(gofmt -l core/)"
  if [ -n "$unformatted_go" ]; then
    echo "[check-hygiene] 错误: 以下 Go 文件未通过 gofmt，请先运行 make fmt:" >&2
    printf '%s\n' "$unformatted_go" >&2
    failed=1
  fi
else
  echo "[check-hygiene] 警告: 未找到 gofmt，跳过 Go 格式检查" >&2
fi

if [ "$failed" -ne 0 ]; then
  echo "[check-hygiene] 检查未通过，请修复上述问题后重试。" >&2
  exit 1
fi

echo "[check-hygiene] 全部检查通过。"

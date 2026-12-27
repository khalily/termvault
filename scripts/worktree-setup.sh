#!/bin/bash
set -euo pipefail

FORCE_HOOKS=0
if [ "${1:-}" = "--force-hooks" ]; then
  FORCE_HOOKS=1
elif [ "$#" -gt 0 ]; then
  echo "[worktree-setup] usage: $0 [--force-hooks]" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "[worktree-setup] ROOT_DIR=${ROOT_DIR}"

for f in .githooks/pre-commit .githooks/commit-msg .githooks/pre-push scripts/*.sh; do
  if [ -f "$f" ]; then
    chmod +x "$f"
  fi
done

current_hooks="$(git config --get core.hooksPath || true)"
if [ -z "$current_hooks" ]; then
  git config --local core.hooksPath .githooks
  echo "[worktree-setup] set core.hooksPath=.githooks (shared across linked worktrees)"
elif [ "$current_hooks" = ".githooks" ]; then
  echo "[worktree-setup] core.hooksPath already .githooks"
elif [ "$FORCE_HOOKS" -eq 1 ]; then
  git config --local core.hooksPath .githooks
  echo "[worktree-setup] overwrote custom core.hooksPath (${current_hooks}) with .githooks (shared across linked worktrees)"
else
  echo "[worktree-setup] WARN: preserving existing core.hooksPath=${current_hooks} (pass --force-hooks to overwrite shared repo config)"
fi

if [ -d "e2e/__pycache__" ]; then
  rm -rf "e2e/__pycache__"
  echo "[worktree-setup] removed stale e2e/__pycache__"
fi

missing=0
if command -v go >/dev/null 2>&1; then
  echo "[worktree-setup] go: $(go version)"
else
  echo "[worktree-setup] ERROR: go not found" >&2
  missing=1
fi

if command -v swift >/dev/null 2>&1; then
  echo "[worktree-setup] swift: $(swift --version 2>&1 | head -n 1)"
else
  echo "[worktree-setup] ERROR: swift not found" >&2
  missing=1
fi

if command -v python3 >/dev/null 2>&1; then
  echo "[worktree-setup] python3: $(python3 -B --version 2>&1)"
else
  echo "[worktree-setup] ERROR: python3 not found" >&2
  missing=1
fi

if command -v tmux >/dev/null 2>&1; then
  echo "[worktree-setup] tmux: $(tmux -V 2>&1)"
else
  echo "[worktree-setup] WARN: tmux not found (optional for L3 terminal_hud suite)"
fi

if [ "$missing" -ne 0 ]; then
  exit 1
fi

echo "[worktree-setup] ready"

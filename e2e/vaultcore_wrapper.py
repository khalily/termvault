#!/usr/bin/env python3
"""Isolated vaultcore JSON-RPC proxy wrapper for TermVault E2E runs.

Security invariants:
1. Enforces `--data-dir` equals TERMVAULT_E2E_DATA_DIR strictly.
2. Derives the synthetic master password in memory (never from argv/disk/logs).
3. Unlocks only TERMVAULT_E2E_VAULT_PATH and rejects any forwarded vault.open,
   vault.create, vault.reload, vault.backup, or vault.merge_file pointing outside
   that synthetic vault's parent directory.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from synthetic import derive_secret  # noqa: E402


def _require_env(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        sys.stderr.write(f"[vaultcore_wrapper] missing required env var: {name}\n")
        sys.exit(2)
    return value


def _is_within_dir(candidate: object, allowed_dir: Path) -> bool:
    if not isinstance(candidate, str):
        return False
    cleaned = candidate.strip()
    if not cleaned:
        return False
    try:
        resolved = Path(cleaned).expanduser().resolve()
        resolved.relative_to(allowed_dir)
        return True
    except (OSError, ValueError):
        return False


def _send_json(stream, payload: dict) -> None:
    stream.write((json.dumps(payload) + "\n").encode("utf-8"))
    stream.flush()


def main() -> int:
    core_bin = _require_env("TERMVAULT_E2E_CORE_BIN")
    expected_data_dir = str(Path(_require_env("TERMVAULT_E2E_DATA_DIR")).resolve())
    expected_vault_path = str(Path(_require_env("TERMVAULT_E2E_VAULT_PATH")).resolve())
    run_id = _require_env("TERMVAULT_E2E_RUN_ID")
    allowed_vault_dir = Path(expected_vault_path).parent

    if len(sys.argv) != 3 or sys.argv[1] != "--data-dir":
        sys.stderr.write(
            "[vaultcore_wrapper] unexpected argv; expected: --data-dir <isolated_dir>\n"
        )
        return 2

    requested_data_dir = str(Path(sys.argv[2]).resolve())
    if requested_data_dir != expected_data_dir:
        sys.stderr.write(
            f"[vaultcore_wrapper] refusing unexpected data dir: {requested_data_dir}\n"
        )
        return 2

    Path(expected_data_dir).mkdir(parents=True, mode=0o700, exist_ok=True)
    child = subprocess.Popen(
        [core_bin, "--data-dir", expected_data_dir],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
    )

    def _terminate(_signum, _frame):
        if child.poll() is None:
            child.terminate()

    signal.signal(signal.SIGTERM, _terminate)
    signal.signal(signal.SIGINT, _terminate)

    stdout_lock = threading.Lock()

    def emit_to_client(payload_bytes: bytes) -> None:
        with stdout_lock:
            sys.stdout.buffer.write(payload_bytes)
            sys.stdout.buffer.flush()

    try:
        assert child.stdin is not None and child.stdout is not None
        auto_unlock_raw = os.environ.get("TERMVAULT_E2E_AUTO_UNLOCK", "1").strip().lower()
        auto_unlock = auto_unlock_raw not in ("0", "false", "no")
        if auto_unlock:
            open_req = {
                "id": 1000000,
                "method": "vault.open",
                "params": {
                    "path": expected_vault_path,
                    "password": derive_secret(run_id, "master"),
                },
            }
            _send_json(child.stdin, open_req)
            raw_resp = child.stdout.readline()
            if not raw_resp:
                sys.stderr.write("[vaultcore_wrapper] vaultcore exited before unlocking fixture\n")
                return 1
            resp = json.loads(raw_resp.decode("utf-8"))
            result = resp.get("result") or {}
            if not result.get("unlocked"):
                sys.stderr.write(
                    f"[vaultcore_wrapper] synthetic fixture unlock failed: {resp.get('error')}\n"
                )
                return 1

            event = {"method": "event.vault_changed", "params": result}
            emit_to_client((json.dumps(event) + "\n").encode("utf-8"))
        else:
            sys.stderr.write("[vaultcore_wrapper] auto-unlock disabled; forwarding locked session\n")
            sys.stderr.flush()

        def _reject_outside(req_id, method_name: str) -> None:
            sys.stderr.write(
                f"[vaultcore_wrapper] blocked {method_name} outside E2E sandbox\n"
            )
            if req_id is not None:
                err_resp = {
                    "id": req_id,
                    "error": {
                        "code": -32099,
                        "message": f"blocked {method_name} outside E2E sandbox",
                    },
                }
                emit_to_client((json.dumps(err_resp) + "\n").encode("utf-8"))

        def forward_stdin() -> None:
            try:
                for line in sys.stdin.buffer:
                    if not line.strip():
                        continue
                    try:
                        msg = json.loads(line.decode("utf-8"))
                    except ValueError:
                        child.stdin.write(line)
                        child.stdin.flush()
                        continue

                    method = msg.get("method")
                    raw_params = msg.get("params")
                    params = raw_params if isinstance(raw_params, dict) else {}
                    req_id = msg.get("id")
                    if method == "vault.open":
                        target = params.get("path", "")
                        key_file = params.get("keyFilePath", "")
                        if not _is_within_dir(target, allowed_vault_dir) or (
                            isinstance(key_file, str) and key_file.strip() and not _is_within_dir(key_file, allowed_vault_dir)
                        ) or (key_file not in (None, "") and not isinstance(key_file, str)):
                            _reject_outside(req_id, "vault.open")
                            continue
                    elif method == "vault.create":
                        target = params.get("path", "")
                        key_file = params.get("keyFilePath", "")
                        if not _is_within_dir(target, allowed_vault_dir) or (
                            isinstance(key_file, str) and key_file.strip() and not _is_within_dir(key_file, allowed_vault_dir)
                        ) or (key_file not in (None, "") and not isinstance(key_file, str)):
                            _reject_outside(req_id, "vault.create")
                            continue
                    elif method == "vault.reload":
                        target = params.get("path", "")
                        key_file = params.get("keyFilePath", "")
                        if (target not in (None, "") and not _is_within_dir(target, allowed_vault_dir)) or (
                            isinstance(key_file, str) and key_file.strip() and not _is_within_dir(key_file, allowed_vault_dir)
                        ) or (key_file not in (None, "") and not isinstance(key_file, str)):
                            _reject_outside(req_id, "vault.reload")
                            continue
                    elif method == "vault.backup":
                        target = params.get("destination", "")
                        if not _is_within_dir(target, allowed_vault_dir):
                            _reject_outside(req_id, "vault.backup")
                            continue
                    elif method == "vault.merge_file":
                        target = params.get("conflictPath", "")
                        if not _is_within_dir(target, allowed_vault_dir):
                            _reject_outside(req_id, "vault.merge_file")
                            continue

                    child.stdin.write(line)
                    child.stdin.flush()
            except BrokenPipeError:
                pass
            finally:
                try:
                    child.stdin.close()
                except OSError:
                    pass

        thread = threading.Thread(target=forward_stdin, daemon=True)
        thread.start()

        for out_line in child.stdout:
            emit_to_client(out_line)

        return child.wait()
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


if __name__ == "__main__":
    raise SystemExit(main())

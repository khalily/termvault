#!/usr/bin/env python3
"""TermVault background Orca Computer Use L3 runner (stdlib Python 3 only).

Subcommands:
  check-env   Check Orca CLI resolution, background input capability, and screen lock
  run         Route and run isolated L3 E2E suites without foreground focus stealing
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
HARNESS_SCRIPT = SCRIPT_DIR / "harness.py"
DEFAULT_ORCA_BIN = Path("/Applications/Orca.app/Contents/Resources/bin/orca")
E2E_BUNDLE_ID = "io.termvault.app.e2e"
PROD_LAUNCH_AGENT_LABEL = "io.termvault.app"
TRANSIENT_WINDOW_ERROR_CODES = frozenset({"window_not_found", "window_stale", "app_not_found"})


class OrcaComputerError(RuntimeError):
    """Structured error raised by `orca computer` CLI invocations."""

    def __init__(
        self,
        message: str,
        *,
        command: str = "",
        code: str = "",
        returncode: int = 1,
        payload: Optional[Dict[str, Any]] = None,
    ) -> None:
        super().__init__(message)
        self.command = command
        self.code = code
        self.returncode = returncode
        self.payload = payload if payload is not None else {}

if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import harness  # noqa: E402


def resolve_orca_cli() -> str:
    """Resolve the Orca CLI executable without hardcoding user-specific paths."""
    env_cmd = os.environ.get("ORCA_CLI_COMMAND", "").strip()
    if env_cmd:
        if os.sep in env_cmd:
            candidate = env_cmd
        else:
            candidate = shutil.which(env_cmd) or env_cmd
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
        raise FileNotFoundError(f"ORCA_CLI_COMMAND is not executable: {env_cmd}")

    path_cmd = shutil.which("orca")
    if path_cmd:
        return path_cmd

    if DEFAULT_ORCA_BIN.is_file() and os.access(DEFAULT_ORCA_BIN, os.X_OK):
        return str(DEFAULT_ORCA_BIN)

    raise FileNotFoundError(
        "Unable to locate Orca CLI (checked ORCA_CLI_COMMAND, PATH, and Orca.app bundle)."
    )


def _supports_background_input(caps: Any) -> bool:
    if not isinstance(caps, dict):
        return False
    supports = caps.get("supports")
    if not isinstance(supports, dict):
        return False
    input_caps = supports.get("input")
    if not isinstance(input_caps, dict):
        return False
    return bool(input_caps.get("background", False))


class OrcaComputerClient:
    """Thin safety-guarded wrapper around `orca computer` targeting TermVault E2E only."""

    def __init__(self, orca_bin: str, target_bundle_id: str = E2E_BUNDLE_ID) -> None:
        if target_bundle_id != E2E_BUNDLE_ID:
            raise ValueError(
                f"Refusing non-isolated target bundle id {target_bundle_id!r}; "
                f"only {E2E_BUNDLE_ID!r} is permitted."
            )
        self.orca_bin = orca_bin
        self.target_bundle_id = target_bundle_id

    def _run_json(
        self,
        args: List[str],
        *,
        stdin_text: Optional[str] = None,
        timeout: float = 30.0,
    ) -> Dict[str, Any]:
        for idx, arg in enumerate(args):
            if arg == "--restore-window" or arg.startswith("--restore-window="):
                raise ValueError("Refusing to pass --restore-window in background L3 runner.")
            if arg == "--app":
                if idx + 1 >= len(args) or args[idx + 1] != E2E_BUNDLE_ID:
                    bad = args[idx + 1] if idx + 1 < len(args) else "<missing>"
                    raise ValueError(
                        f"Refusing non-isolated target bundle id {bad!r}; "
                        f"only {E2E_BUNDLE_ID!r} is permitted."
                    )
            elif arg.startswith("--app="):
                app_val = arg[len("--app=") :]
                if app_val != E2E_BUNDLE_ID:
                    raise ValueError(
                        f"Refusing non-isolated target bundle id {app_val!r}; "
                        f"only {E2E_BUNDLE_ID!r} is permitted."
                    )
        cmd = [self.orca_bin, "computer", *args, "--json"]
        proc = subprocess.run(
            cmd,
            input=stdin_text,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
        stdout = (proc.stdout or "").strip()
        stderr = (proc.stderr or "").strip()
        command = args[0] if args else ""
        raw_for_json = stdout or stderr
        payload: Optional[Dict[str, Any]] = None
        if raw_for_json:
            try:
                parsed = json.loads(raw_for_json)
                if isinstance(parsed, dict):
                    payload = parsed
            except json.JSONDecodeError:
                payload = None

        if payload is not None and payload.get("ok") is False:
            err_obj = payload.get("error")
            code = ""
            message = ""
            if isinstance(err_obj, dict):
                code = str(err_obj.get("code") or "")
                message = str(err_obj.get("message") or "")
            elif err_obj is not None:
                message = str(err_obj)
            detail = f"{code}: {message}".strip(": ") if (code or message) else (stderr or stdout or f"exit {proc.returncode}")
            raise OrcaComputerError(
                f"orca computer {command} failed ({proc.returncode}): {detail}",
                command=command,
                code=code,
                returncode=proc.returncode,
                payload=payload,
            )

        if proc.returncode != 0:
            err = stderr or stdout or f"exit {proc.returncode}"
            raise OrcaComputerError(
                f"orca computer {' '.join(args[:2])} failed ({proc.returncode}): {err}",
                command=command,
                code="",
                returncode=proc.returncode,
                payload=payload,
            )

        if not stdout:
            return {"ok": True, "result": {}}
        if payload is None:
            raise OrcaComputerError(
                f"Invalid JSON from orca computer {command}",
                command=command,
                code="invalid_json",
                returncode=proc.returncode,
            )
        return payload

    def capabilities(self) -> Dict[str, Any]:
        payload = self._run_json(["capabilities"], timeout=15.0)
        return payload.get("result", payload)

    def get_app_state(self, *, no_screenshot: bool = True) -> Dict[str, Any]:
        args = ["get-app-state", "--app", self.target_bundle_id]
        if no_screenshot:
            args.append("--no-screenshot")
        return self._run_json(args, timeout=20.0)

    def wait_text(self, text: str, *, timeout_ms: int = 10000) -> Dict[str, Any]:
        return self._run_json(
            ["wait", "--app", self.target_bundle_id, "--text", text, "--timeout", str(timeout_ms)],
            timeout=max(15.0, timeout_ms / 1000.0 + 5.0),
        )

    def press_key(self, key: str, *, no_screenshot: bool = True) -> Dict[str, Any]:
        args = ["press-key", "--app", self.target_bundle_id, "--key", key]
        if no_screenshot:
            args.append("--no-screenshot")
        return self._run_json(args, timeout=15.0)

    def set_value_stdin(self, element_index: int, value: str, *, no_screenshot: bool = True) -> Dict[str, Any]:
        args = [
            "set-value",
            "--app",
            self.target_bundle_id,
            "--element-index",
            str(element_index),
            "--value-stdin",
        ]
        if no_screenshot:
            args.append("--no-screenshot")
        return self._run_json(args, stdin_text=value, timeout=15.0)

    def type_text_stdin(self, element_index: int, text: str, *, no_screenshot: bool = True) -> Dict[str, Any]:
        args = [
            "type-text",
            "--app",
            self.target_bundle_id,
            "--element-index",
            str(element_index),
            "--text-stdin",
        ]
        if no_screenshot:
            args.append("--no-screenshot")
        return self._run_json(args, stdin_text=text, timeout=15.0)


def default_harness_runner(args: List[str], timeout: float = 180.0) -> subprocess.CompletedProcess[str]:
    cmd = [sys.executable, "-B", str(HARNESS_SCRIPT), *args]
    return subprocess.run(
        cmd,
        cwd=str(REPO_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=timeout,
        check=False,
    )


def _extract_kv(output: str, key: str) -> str:
    prefix = f"{key}="
    for line in output.splitlines():
        s = line.strip()
        if s.startswith(prefix):
            return s[len(prefix) :].strip()
    return ""


def _extract_tree_text(state_payload: Dict[str, Any]) -> str:
    if not isinstance(state_payload, dict):
        return ""
    result = state_payload.get("result", state_payload)
    if isinstance(result, dict):
        snapshot = result.get("snapshot")
        if isinstance(snapshot, dict) and isinstance(snapshot.get("treeText"), str):
            return snapshot["treeText"]
        if isinstance(result.get("treeText"), str):
            return result["treeText"]
    return ""


def check_banner_and_top_entry(tree_text: str, cua_cfg: Dict[str, Any]) -> Tuple[bool, str]:
    """Verify Quick Access banner text and first matching entry order before pressing Return."""
    if not tree_text.strip():
        return False, "banner check failed: empty accessibility tree"

    lines = tree_text.splitlines()
    expected_banner = cua_cfg.get("expect_banner_contains")
    expected_banners_any = cua_cfg.get("expect_banner_contains_any") or []
    matched_banner = ""
    banner_line_idx = -1
    if expected_banner:
        for idx, line in enumerate(lines):
            if expected_banner in line:
                matched_banner = expected_banner
                banner_line_idx = idx
                break
        if not matched_banner:
            return False, f"banner mismatch: expected {expected_banner!r}"
    elif expected_banners_any:
        for idx, line in enumerate(lines):
            for candidate in expected_banners_any:
                if candidate in line:
                    matched_banner = candidate
                    banner_line_idx = idx
                    break
            if matched_banner:
                break
        if not matched_banner:
            return False, f"banner mismatch: expected any of {expected_banners_any!r}"

    top_entry = cua_cfg.get("expect_top_entry")
    if top_entry:
        # Scan only lines below the matched banner so banner titles cannot shadow entry order.
        entry_lines = lines[banner_line_idx + 1 :] if banner_line_idx >= 0 else lines
        candidate_titles = sorted(set(["kinit", "ecs", "bastion-totp", "deploy-ed25519", top_entry]))
        positions: List[Tuple[int, str]] = []
        for idx, line in enumerate(entry_lines):
            low = line.lower()
            for title in candidate_titles:
                if re.search(rf"(?<![A-Za-z0-9_-]){re.escape(title.lower())}(?![A-Za-z0-9_-])", low):
                    positions.append((idx, title))
        if not positions:
            return False, f"top entry missing: expected {top_entry!r}"
        first_idx, first_title = positions[0]
        if first_title != top_entry:
            return (
                False,
                f"top entry mismatch: expected {top_entry!r} first, saw {first_title!r} at line {first_idx + 1}",
            )

    return True, f"banner={matched_banner or 'n/a'}, top_entry={top_entry or 'n/a'}"


def _pause_prod_app() -> Tuple[bool, str]:
    uid = os.getuid()
    target = f"gui/{uid}/{PROD_LAUNCH_AGENT_LABEL}"
    res = subprocess.run(
        ["/bin/launchctl", "bootout", target],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
        check=False,
    )
    if res.returncode == 0:
        return True, "paused"
    return False, (res.stderr or res.stdout or "").strip()


def _resume_prod_app() -> Tuple[bool, str]:
    uid = os.getuid()
    plist = Path.home() / "Library" / "LaunchAgents" / f"{PROD_LAUNCH_AGENT_LABEL}.plist"
    if not plist.is_file():
        return False, f"missing plist: {plist.name}"
    res = subprocess.run(
        ["/bin/launchctl", "bootstrap", f"gui/{uid}", str(plist)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
        check=False,
    )
    if res.returncode == 0:
        return True, "resumed"
    return False, (res.stderr or res.stdout or "").strip()


def _read_latest_ax_trusted(run_dir: str) -> Optional[bool]:
    if not run_dir:
        return None
    err_log = Path(run_dir) / "termvault.err.log"
    if not err_log.is_file():
        return None
    try:
        text = err_log.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    matches = re.findall(r"\baxTrusted=(true|false)\b", text)
    if not matches:
        return None
    return matches[-1] == "true"


def _has_detected_prompt_since_case_offset(run_dir: str, case_id: str) -> bool:
    if not run_dir:
        return False
    err_log = Path(run_dir) / "termvault.err.log"
    if not err_log.is_file():
        return False
    log_offset = 0
    offset_file = Path(run_dir) / "case_offsets" / f"{case_id}.json"
    if offset_file.is_file():
        try:
            log_offset = int(json.loads(offset_file.read_text(encoding="utf-8")).get("log_offset", 0))
        except (OSError, ValueError, TypeError, json.JSONDecodeError):
            log_offset = 0
    try:
        with open(err_log, "rb") as fh:
            if log_offset > 0:
                fh.seek(log_offset)
            slice_text = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return False
    return "Detected prompt" in slice_text


def _safe_wait_for_banner(
    orca_client: Any,
    cua_cfg: Dict[str, Any],
    timeout_ms: int = 10000,
    poll_interval: float = 0.25,
) -> str:
    expected = cua_cfg.get("expect_banner_contains")
    expected_any = cua_cfg.get("expect_banner_contains_any") or []
    deadline = time.monotonic() + max(0.5, timeout_ms / 1000.0)
    last_tree = ""
    while True:
        if expected:
            remaining_ms = max(500, int((deadline - time.monotonic()) * 1000))
            try:
                orca_client.wait_text(expected, timeout_ms=min(5000, remaining_ms))
            except OrcaComputerError as exc:
                if exc.code not in TRANSIENT_WINDOW_ERROR_CODES and exc.code != "wait_timeout":
                    raise
            except Exception:
                pass
        try:
            state = orca_client.get_app_state(no_screenshot=True)
            last_tree = _extract_tree_text(state)
        except OrcaComputerError as exc:
            if exc.code not in TRANSIENT_WINDOW_ERROR_CODES:
                raise
            last_tree = ""
        if expected and expected in last_tree:
            return last_tree
        if expected_any and any(b in last_tree for b in expected_any):
            return last_tree
        if not expected and not expected_any and last_tree.strip():
            return last_tree
        if time.monotonic() >= deadline:
            return last_tree
        time.sleep(poll_interval)


def run_terminal_hud_suite(
    *,
    cases: List[Dict[str, Any]],
    harness_fn: Callable[..., subprocess.CompletedProcess[str]] = default_harness_runner,
    orca_client: Any = None,
    allow_locked_defer: bool = False,
    manage_prod_app: bool = False,
    terminal_backend: str = "simulated",
) -> Dict[str, Any]:
    """Deterministically execute `terminal_hud` (`cua_required`) cases in the background."""
    started_at = datetime.now(timezone.utc).isoformat()
    result: Dict[str, Any] = {
        "suite": "terminal_hud",
        "terminal_backend": terminal_backend,
        "started_at": started_at,
        "status": "FAIL",
        "exit_code": 1,
        "run_dir": "",
        "cleanup": "",
        "cases": [],
        "notes": [],
    }

    preflight = harness_fn(["preflight", "--clean-orphans"], timeout=60.0)
    if preflight.returncode == 4:
        if allow_locked_defer:
            result["status"] = "DEFERRED_LOCKED"
            result["exit_code"] = 0
            result["notes"].append("macOS screen locked; deferred background L3 without blocking.")
        else:
            result["status"] = "BLOCKED"
            result["exit_code"] = 4
            result["notes"].append("macOS screen locked (SCREEN_LOCKED=true).")
        return result
    if preflight.returncode != 0:
        result["status"] = "BLOCKED"
        result["exit_code"] = preflight.returncode
        result["notes"].append(f"preflight failed (rc={preflight.returncode}): {preflight.stdout.strip()[:240]}")
        return result

    try:
        caps = orca_client.capabilities()
    except Exception as exc:
        result["status"] = "BLOCKED"
        result["exit_code"] = 5
        result["notes"].append(f"Orca capabilities check failed: {exc}")
        return result
    if not _supports_background_input(caps):
        result["status"] = "BLOCKED"
        result["exit_code"] = 5
        result["notes"].append("Orca computer-use provider does not advertise supports.input.background=true.")
        return result

    run_dir = ""
    all_passed = False
    prod_paused = False
    active_case_rec: Optional[Dict[str, Any]] = None
    try:
        prep = harness_fn(["prepare"], timeout=240.0)
        run_dir = _extract_kv(prep.stdout, "RUN_DIR")
        result["run_dir"] = run_dir
        if prep.returncode != 0:
            result["notes"].append(f"prepare failed (rc={prep.returncode}): {(prep.stderr or prep.stdout).strip()[:240]}")
            return result
        if not run_dir:
            result["notes"].append("prepare succeeded without printing RUN_DIR.")
            return result

        probe = harness_fn(["probe", "--run-dir", run_dir], timeout=120.0)
        if probe.returncode != 0:
            result["notes"].append(f"probe failed (rc={probe.returncode}): {(probe.stderr or probe.stdout).strip()[:240]}")
            return result

        launch_args = ["launch-app", "--run-dir", run_dir, "--mode", "background"]
        if terminal_backend == "simulated":
            launch_args.extend(["--no-activate", "--simulated-terminal"])
        launch = harness_fn(launch_args, timeout=60.0)
        if launch.returncode != 0:
            result["status"] = "BLOCKED" if launch.returncode == 4 else "FAIL"
            result["exit_code"] = launch.returncode or 1
            result["notes"].append(f"launch-app failed (rc={launch.returncode}): {(launch.stderr or launch.stdout).strip()[:240]}")
            return result

        for idx, case in enumerate(cases):
            case_id = case["id"]
            cua_cfg = case.get("cua") or {}
            entry_rec: Dict[str, Any] = {"id": case_id, "status": "FAIL", "observation": "", "evidence": ""}
            active_case_rec = entry_rec
            result["cases"].append(entry_rec)

            if (
                terminal_backend == "ghostty"
                and manage_prod_app
                and case_id in ("direct_ssh_remote_kinit", "direct_ghostty_kinit")
                and not prod_paused
            ):
                paused, note = _pause_prod_app()
                prod_paused = paused
                result["notes"].append(f"prod app pause before {case_id}: {note}")

            if terminal_backend == "simulated":
                trig_args = ["trigger", "--run-dir", run_dir, "--case", case_id, "--backend", "simulated", "--no-activate"]
            else:
                trig_args = ["trigger", "--run-dir", run_dir, "--case", case_id, "--backend", "auto"]
            trig = harness_fn(trig_args, timeout=60.0)
            if trig.returncode == 3:
                entry_rec["status"] = "BLOCKED"
                entry_rec["observation"] = "TRIGGER_MODE=manual (Ghostty Automation permission or manual command required)"
                result["status"] = "BLOCKED"
                result["exit_code"] = 3
                return result
            if trig.returncode != 0:
                entry_rec["observation"] = f"trigger failed (rc={trig.returncode}): {(trig.stderr or trig.stdout).strip()[:180]}"
                return result

            if cua_cfg.get("expect_popup", False):
                tree_text = _safe_wait_for_banner(orca_client, cua_cfg, timeout_ms=10000)
                ok, detail = check_banner_and_top_entry(tree_text, cua_cfg)
                if not ok:
                    if not tree_text.strip():
                        if harness._is_screen_locked():
                            if allow_locked_defer:
                                entry_rec["status"] = "DEFERRED_LOCKED"
                                entry_rec["observation"] = "macOS screen locked mid-run; deferred without blocking"
                                result["status"] = "DEFERRED_LOCKED"
                                result["exit_code"] = 0
                            else:
                                entry_rec["status"] = "BLOCKED"
                                entry_rec["observation"] = "macOS screen locked mid-run (SCREEN_LOCKED=true)"
                                result["status"] = "BLOCKED"
                                result["exit_code"] = 4
                            return result
                        if (
                            terminal_backend == "ghostty"
                            and case_id == "direct_ssh_remote_kinit"
                            and _read_latest_ax_trusted(run_dir) is False
                        ):
                            if not _has_detected_prompt_since_case_offset(run_dir, case_id):
                                entry_rec["status"] = "BLOCKED"
                                obs = (
                                    f"TCC BLOCKED: no HUD popup for {case_id} "
                                    "(axTrusted=false; io.termvault.app.e2e lacks Accessibility and Ghostty Automation permission)"
                                )
                                if not manage_prod_app and harness._is_prod_termvault_running():
                                    obs += "; production io.termvault.app is running (pass --manage-prod-app to pause during direct Ghostty cases)"
                                entry_rec["observation"] = obs
                                result["status"] = "BLOCKED"
                                result["exit_code"] = 3
                                return result
                            entry_rec["observation"] = (
                                f"pre-return guard aborted: {detail} "
                                "(prompt was detected in log; possible focus/prod-app interference — pass --manage-prod-app)"
                            )
                            return result
                    entry_rec["observation"] = f"pre-return guard aborted: {detail}"
                    return result

                if cua_cfg.get("expect_only_hud_window"):
                    insp = harness_fn(["inspect-windows", "--run-dir", run_dir], timeout=20.0)
                    if insp.returncode != 0:
                        entry_rec["observation"] = f"inspect-windows failed (rc={insp.returncode})"
                        return result
                    try:
                        win_info = json.loads(insp.stdout.strip())
                    except json.JSONDecodeError:
                        entry_rec["observation"] = "inspect-windows returned invalid JSON"
                        return result
                    if win_info.get("main_window_count") != 0 or win_info.get("hud_window_count") != 1:
                        entry_rec["observation"] = (
                            f"window isolation mismatch: main={win_info.get('main_window_count')}, "
                            f"hud={win_info.get('hud_window_count')}"
                        )
                        return result

                try:
                    orca_client.press_key("Return")
                    entry_rec["observation"] = f"background AX verified ({detail}); sent Return"
                except OrcaComputerError as exc:
                    if exc.code in TRANSIENT_WINDOW_ERROR_CODES:
                        entry_rec["observation"] = (
                            f"background AX verified ({detail}); sent Return "
                            f"(HUD dismissed before post-action snapshot: {exc.code})"
                        )
                    else:
                        raise
            else:
                entry_rec["observation"] = "negative case: skipped AX/screenshot on zero-window background app"

            ver = harness_fn(["verify", "--run-dir", run_dir, "--case", case_id], timeout=45.0)
            if ver.returncode != 0:
                entry_rec["evidence"] = (ver.stderr or ver.stdout).strip()[:240]
                return result
            if terminal_backend == "simulated":
                frontmost = harness._frontmost_bundle_id()
                if frontmost == E2E_BUNDLE_ID:
                    entry_rec["evidence"] = f"foreground hijack detected: frontmost={frontmost}"
                    return result
            entry_rec["status"] = "PASS"
            entry_rec["evidence"] = (ver.stdout or "VERIFY_OK=true").strip()[:200]
            active_case_rec = None

            if (
                (case.get("trigger") == "window_open_then_tmux_kinit" or cua_cfg.get("expect_only_hud_window"))
                and idx + 1 < len(cases)
            ):
                relaunch_args = ["launch-app", "--run-dir", run_dir, "--mode", "background"]
                if terminal_backend == "simulated":
                    relaunch_args.extend(["--no-activate", "--simulated-terminal"])
                relaunch = harness_fn(relaunch_args, timeout=60.0)
                if relaunch.returncode != 0:
                    result["status"] = "BLOCKED" if relaunch.returncode == 4 else "FAIL"
                    result["exit_code"] = relaunch.returncode or 1
                    result["notes"].append(
                        f"relaunch background after {case_id} failed (rc={relaunch.returncode}): "
                        f"{(relaunch.stderr or relaunch.stdout).strip()[:240]}"
                    )
                    return result

        all_passed = True
        result["status"] = "PASS"
        result["exit_code"] = 0
        return result
    except Exception as exc:
        if active_case_rec is not None and not active_case_rec.get("observation"):
            if isinstance(exc, OrcaComputerError) and exc.code:
                active_case_rec["observation"] = f"error ({exc.code}): {exc}"
            else:
                active_case_rec["observation"] = f"error: {exc}"
        result["notes"].append(f"unexpected error: {exc}")
        return result
    finally:
        keep_logs = not all_passed
        if run_dir:
            cleanup_args = ["cleanup", "--run-dir", run_dir]
            if keep_logs:
                cleanup_args.append("--keep-logs")
            try:
                cl = harness_fn(cleanup_args, timeout=60.0)
                result["cleanup"] = f"rc={cl.returncode} keep_logs={keep_logs}"
                if cl.returncode != 0:
                    result["notes"].append(f"cleanup warning: {(cl.stderr or cl.stdout).strip()[:200]}")
            except Exception as exc:
                result["cleanup"] = f"error keep_logs={keep_logs}"
                result["notes"].append(f"cleanup error: {exc}")
        if prod_paused:
            try:
                resumed, rnote = _resume_prod_app()
                result["notes"].append(f"prod app resume: {rnote} (ok={resumed})")
            except Exception as exc:
                result["notes"].append(f"prod app resume error: {exc}")


def prepare_app_window_session(
    *,
    harness_fn: Callable[..., subprocess.CompletedProcess[str]] = default_harness_runner,
    orca_client: Any = None,
    allow_locked_defer: bool = False,
) -> Dict[str, Any]:
    """Prepare and launch TermVault E2E in window mode for agent-driven background `orca computer` checks."""
    preflight = harness_fn(["preflight", "--clean-orphans"], timeout=60.0)
    if preflight.returncode == 4:
        return {
            "suite": "app_window",
            "status": "DEFERRED_LOCKED" if allow_locked_defer else "BLOCKED",
            "exit_code": 0 if allow_locked_defer else 4,
            "notes": ["macOS screen locked."],
        }
    if preflight.returncode != 0:
        return {
            "suite": "app_window",
            "status": "BLOCKED",
            "exit_code": preflight.returncode,
            "notes": [f"preflight failed (rc={preflight.returncode})"],
        }

    if orca_client is not None:
        try:
            caps = orca_client.capabilities()
        except Exception as exc:
            return {
                "suite": "app_window",
                "status": "BLOCKED",
                "exit_code": 5,
                "notes": [f"Orca capabilities check failed: {exc}"],
            }
        if not _supports_background_input(caps):
            return {
                "suite": "app_window",
                "status": "BLOCKED",
                "exit_code": 5,
                "notes": ["Orca computer-use provider does not advertise supports.input.background=true."],
            }

    run_dir = ""
    session_ready = False
    try:
        prep = harness_fn(["prepare"], timeout=240.0)
        run_dir = _extract_kv(prep.stdout, "RUN_DIR")
        if prep.returncode != 0:
            detail = (prep.stderr or prep.stdout).strip()[:240]
            return {
                "suite": "app_window",
                "status": "FAIL",
                "exit_code": 1,
                "run_dir": run_dir,
                "notes": [f"prepare failed (rc={prep.returncode}): {detail}"],
            }
        if not run_dir:
            return {
                "suite": "app_window",
                "status": "FAIL",
                "exit_code": 1,
                "notes": ["prepare succeeded without printing RUN_DIR."],
            }
        probe = harness_fn(["probe", "--run-dir", run_dir], timeout=120.0)
        if probe.returncode != 0:
            detail = (probe.stderr or probe.stdout).strip()[:240]
            return {
                "suite": "app_window",
                "status": "FAIL",
                "exit_code": 1,
                "run_dir": run_dir,
                "notes": [f"probe failed (rc={probe.returncode}): {detail}"],
            }
        launch = harness_fn(
            ["launch-app", "--run-dir", run_dir, "--mode", "window", "--no-activate"],
            timeout=60.0,
        )
        if launch.returncode != 0:
            detail = (launch.stderr or launch.stdout).strip()[:240]
            return {
                "suite": "app_window",
                "status": "FAIL",
                "exit_code": launch.returncode or 1,
                "run_dir": run_dir,
                "notes": [f"launch-app failed (rc={launch.returncode}): {detail}"],
            }
        session_ready = True
        return {
            "suite": "app_window",
            "status": "SESSION_READY",
            "exit_code": 0,
            "run_dir": run_dir,
            "protocol": "e2e/ORCA_L3_PROTOCOL.md",
            "cases": [
                c["id"]
                for c in harness.load_catalog()["cases"]
                if c.get("suite") == "app_window" and c.get("tier") == "cua_window"
            ],
            "notes": ["Drive cases via background `orca computer` per e2e/ORCA_L3_PROTOCOL.md, then run harness cleanup."],
        }
    except Exception as exc:
        return {"suite": "app_window", "status": "FAIL", "exit_code": 1, "run_dir": run_dir, "notes": [str(exc)]}
    finally:
        if run_dir and not session_ready:
            try:
                harness_fn(["cleanup", "--run-dir", run_dir, "--keep-logs"], timeout=60.0)
            except Exception:
                pass


def _select_cases(suite: str) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    cases = harness.load_catalog()["cases"]
    hud = [c for c in cases if c.get("suite") == "terminal_hud" and c.get("tier") == "cua_required"]
    win = [c for c in cases if c.get("suite") == "app_window" and c.get("tier") == "cua_window"]
    if suite == "terminal_hud":
        return hud, []
    if suite == "app_window":
        return [], win
    if suite == "all":
        return hud, win
    return [], []


def run_cli_plan(
    *,
    suite: str,
    base_ref: str,
    dry_run: bool,
    allow_locked_defer: bool,
    manage_prod_app: bool = False,
    terminal_backend: str = "simulated",
) -> Tuple[int, Dict[str, Any]]:
    resolved_suite = suite
    route_info: Dict[str, Any] = {}
    if suite == "auto":
        changed = harness.collect_changed_files(base_ref=base_ref, repo_root=REPO_ROOT)
        diff_hunks = harness.collect_changed_diff_hunks(changed, base_ref=base_ref, repo_root=REPO_ROOT)
        route_info = harness.select_e2e_suite(changed, diff_text_by_file=diff_hunks)
        resolved_suite = route_info["suite"]
        if resolved_suite == "none":
            return 0, {
                "status": "SKIPPED_NONE",
                "suite": "none",
                "route": route_info,
                "needs_live_l3": bool(route_info.get("needs_live_l3", False)),
                "exit_code": 0,
            }

    hud_cases, win_cases = _select_cases(resolved_suite)
    needs_live: Optional[bool] = bool(route_info.get("needs_live_l3", False)) if route_info else None
    if dry_run:
        return 0, {
            "status": "DRY_RUN",
            "suite": resolved_suite,
            "route": route_info,
            "needs_live_l3": needs_live,
            "terminal_hud_cases": [c["id"] for c in hud_cases],
            "app_window_cases": [c["id"] for c in win_cases],
            "exit_code": 0,
        }

    try:
        orca_bin = resolve_orca_cli()
        client = OrcaComputerClient(orca_bin=orca_bin)
    except (FileNotFoundError, OSError, RuntimeError) as exc:
        return 5, {
            "status": "BLOCKED",
            "suite": resolved_suite,
            "route": route_info,
            "needs_live_l3": needs_live,
            "sections": [],
            "notes": [str(exc)],
            "exit_code": 5,
        }
    sections: List[Dict[str, Any]] = []
    overall_rc = 0
    overall_status = "PASS"

    if hud_cases:
        hud_res = run_terminal_hud_suite(
            cases=hud_cases,
            harness_fn=default_harness_runner,
            orca_client=client,
            allow_locked_defer=allow_locked_defer,
            manage_prod_app=manage_prod_app,
            terminal_backend=terminal_backend,
        )
        sections.append(hud_res)
        if hud_res["exit_code"] != 0:
            overall_rc = hud_res["exit_code"]
            overall_status = hud_res["status"]
        elif hud_res["status"] == "DEFERRED_LOCKED":
            overall_status = "DEFERRED_LOCKED"

    if win_cases and overall_rc == 0 and overall_status != "DEFERRED_LOCKED":
        win_res = prepare_app_window_session(
            harness_fn=default_harness_runner,
            orca_client=client,
            allow_locked_defer=allow_locked_defer,
        )
        sections.append(win_res)
        if win_res["exit_code"] != 0:
            overall_rc = win_res["exit_code"]
            overall_status = win_res["status"]
        elif win_res["status"] in ("DEFERRED_LOCKED", "SESSION_READY") and overall_status == "PASS":
            overall_status = win_res["status"]

    return overall_rc, {
        "status": overall_status,
        "suite": resolved_suite,
        "route": route_info,
        "needs_live_l3": needs_live,
        "sections": sections,
        "exit_code": overall_rc,
    }


def _escape_md_cell(value: Any) -> str:
    return str(value).replace("\r\n", " ").replace("\n", " ").replace("\r", " ").replace("|", "\\|")


def _render_markdown(payload: Dict[str, Any]) -> str:
    lines = [
        "# TermVault Orca L3 E2E Report",
        "",
        f"- **L3_STATUS**: `{payload.get('status')}`",
        f"- **Suite**: `{payload.get('suite')}`",
    ]
    for note in payload.get("notes", []):
        lines.append(f"- **Note**: {note}")
    lines.append("")
    for sec in payload.get("sections", []):
        lines.append(f"## {sec.get('suite')} (`{sec.get('status')}`)")
        if sec.get("run_dir"):
            lines.append(f"- Run dir: `{sec['run_dir']}`")
        if sec.get("cleanup"):
            lines.append(f"- Cleanup: `{sec['cleanup']}`")
        for note in sec.get("notes", []):
            lines.append(f"- Note: {note}")
        if sec.get("cases") and isinstance(sec["cases"][0], dict):
            lines.extend(["", "| Case | Status | Observation | Evidence |", "| --- | --- | --- | --- |"])
            for c in sec["cases"]:
                lines.append(
                    f"| `{_escape_md_cell(c['id'])}` | `{_escape_md_cell(c['status'])}` | "
                    f"{_escape_md_cell(c.get('observation', ''))} | {_escape_md_cell(c.get('evidence', ''))} |"
                )
        lines.append("")
    route = payload.get("route") or {}
    if route.get("needs_live_l3"):
        scopes = ", ".join(str(s) for s in route.get("live_l3_scopes", [])) or "none"
        cmd = str(route.get("live_l3_command") or "make e2e-l3-live")
        lines.extend(
            [
                "## Real-Machine L3 Recommendation",
                "",
                "- **Needs Live L3**: `true`",
                f"- **Scopes**: `{scopes}`",
                f"- **Recommended Command**: `{cmd}`",
            ]
        )
        reasons = route.get("live_l3_reasons") or []
        if reasons:
            lines.append("- **Reasons**:")
            for reason in reasons:
                lines.append(f"  - {reason}")
        manual_checks = route.get("manual_checks") or []
        if manual_checks:
            lines.append("- **Manual Checks**:")
            for chk in manual_checks:
                lines.append(f"  - {chk}")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def cmd_check_env(_args: argparse.Namespace) -> int:
    try:
        orca_bin = resolve_orca_cli()
        client = OrcaComputerClient(orca_bin=orca_bin)
        caps = client.capabilities()
    except Exception as exc:
        print(
            json.dumps(
                {
                    "orca_bin": "",
                    "provider": None,
                    "background_input": False,
                    "screen_locked": harness._is_screen_locked(),
                    "error": str(exc),
                },
                ensure_ascii=False,
            )
        )
        return 5
    bg = _supports_background_input(caps)
    locked = harness._is_screen_locked()
    info = {
        "orca_bin": orca_bin,
        "provider": caps.get("provider"),
        "background_input": bg,
        "screen_locked": locked,
    }
    print(json.dumps(info, ensure_ascii=False))
    if not bg:
        return 5
    if locked:
        return 4
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    rc, payload = run_cli_plan(
        suite=args.suite,
        base_ref=args.base,
        dry_run=args.dry_run,
        allow_locked_defer=args.allow_locked_defer,
        manage_prod_app=args.manage_prod_app,
        terminal_backend=args.terminal_backend,
    )
    if args.json_out:
        out = Path(args.json_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if args.md_out:
        out = Path(args.md_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(_render_markdown(payload), encoding="utf-8")
    print(f"L3_STATUS={payload['status']}")
    print(json.dumps(payload, ensure_ascii=False))
    return rc


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="TermVault background Orca Computer Use L3 runner")
    sub = parser.add_subparsers(dest="command", required=True)

    p_env = sub.add_parser("check-env", help="Verify Orca CLI, background input capability, and screen lock")
    p_env.set_defaults(func=cmd_check_env)

    p_run = sub.add_parser("run", help="Route and execute isolated L3 suites via background orca computer")
    p_run.add_argument("--suite", choices=["auto", "terminal_hud", "app_window", "all"], default="auto")
    p_run.add_argument("--base", default="main")
    p_run.add_argument("--allow-locked-defer", action="store_true")
    p_run.add_argument("--manage-prod-app", action="store_true")
    p_run.add_argument("--terminal-backend", choices=["simulated", "ghostty"], default="simulated")
    p_run.add_argument("--dry-run", action="store_true")
    p_run.add_argument("--json-out", default="")
    p_run.add_argument("--md-out", default="")
    p_run.set_defaults(func=cmd_run)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())

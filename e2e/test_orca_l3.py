"""Unit tests for TermVault background Orca Computer Use L3 runner (orca_l3.py)."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

import orca_l3  # noqa: E402


class TestResolveOrcaCli(unittest.TestCase):
    def test_prefers_env_var_over_path_and_default(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "custom-orca"
            fake.write_text("#!/bin/sh\n", encoding="utf-8")
            fake.chmod(0o755)
            with (
                mock.patch.dict(os.environ, {"ORCA_CLI_COMMAND": str(fake)}, clear=False),
                mock.patch.object(orca_l3.shutil, "which", return_value="/usr/local/bin/orca"),
            ):
                self.assertEqual(orca_l3.resolve_orca_cli(), str(fake))

    def test_falls_back_to_path_then_app_bundle(self) -> None:
        with (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(orca_l3.shutil, "which", return_value="/opt/homebrew/bin/orca"),
        ):
            self.assertEqual(orca_l3.resolve_orca_cli(), "/opt/homebrew/bin/orca")

        with tempfile.TemporaryDirectory() as tmp:
            bundle_bin = Path(tmp) / "orca"
            bundle_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            bundle_bin.chmod(0o755)
            with (
                mock.patch.dict(os.environ, {}, clear=True),
                mock.patch.object(orca_l3.shutil, "which", return_value=None),
                mock.patch.object(orca_l3, "DEFAULT_ORCA_BIN", bundle_bin),
            ):
                self.assertEqual(orca_l3.resolve_orca_cli(), str(bundle_bin))

    def test_raises_when_missing(self) -> None:
        with (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(orca_l3.shutil, "which", return_value=None),
            mock.patch.object(orca_l3, "DEFAULT_ORCA_BIN", Path("/nonexistent/orca-bin")),
        ):
            with self.assertRaises(FileNotFoundError):
                orca_l3.resolve_orca_cli()


class TestOrcaComputerClientGuardrails(unittest.TestCase):
    def test_rejects_non_e2e_bundle_id(self) -> None:
        for bad_target in ("io.termvault.app", "com.mitchellh.ghostty", "com.apple.finder", ""):
            with self.subTest(bad_target=bad_target):
                with self.assertRaises(ValueError):
                    orca_l3.OrcaComputerClient(orca_bin="/bin/echo", target_bundle_id=bad_target)

    def test_commands_never_include_restore_window_and_use_stdin(self) -> None:
        calls: list[tuple[list[str], str | None]] = []

        def fake_run(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            calls.append((cmd, kwargs.get("input")))  # type: ignore[arg-type]
            payload = {"ok": True, "result": {"snapshot": {"treeText": "ok"}, "action": {"delivery": "background"}}}
            return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")

        with mock.patch.object(orca_l3.subprocess, "run", side_effect=fake_run):
            client = orca_l3.OrcaComputerClient(orca_bin="/usr/bin/orca")
            client.get_app_state(no_screenshot=True)
            client.wait_text("检测到无回显密码框", timeout_ms=5000)
            client.press_key("Return")
            client.set_value_stdin(7, "synthetic-secret-value")
            client.type_text_stdin(9, "typed-secret-value")

        self.assertEqual(len(calls), 5)
        for cmd, _ in calls:
            self.assertNotIn("--restore-window", cmd)
            self.assertNotIn("io.termvault.app", cmd)
            if "--app" in cmd:
                app_val = cmd[cmd.index("--app") + 1]
                self.assertEqual(app_val, orca_l3.E2E_BUNDLE_ID)

        set_cmd, set_input = calls[3]
        self.assertIn("--value-stdin", set_cmd)
        self.assertNotIn("synthetic-secret-value", " ".join(set_cmd))
        self.assertEqual(set_input, "synthetic-secret-value")

        type_cmd, type_input = calls[4]
        self.assertIn("--text-stdin", type_cmd)
        self.assertNotIn("typed-secret-value", " ".join(type_cmd))
        self.assertEqual(type_input, "typed-secret-value")

    def test_capabilities_rejects_missing_background_support(self) -> None:
        resp = {
            "ok": True,
            "result": {"supports": {"input": {"background": False}}},
        }
        with mock.patch.object(
            orca_l3.subprocess,
            "run",
            return_value=subprocess.CompletedProcess([], 0, stdout=json.dumps(resp), stderr=""),
        ):
            client = orca_l3.OrcaComputerClient(orca_bin="/usr/bin/orca")
            caps = client.capabilities()
            self.assertFalse(caps["supports"]["input"]["background"])


class TestCheckBannerAndTopEntry(unittest.TestCase):
    def test_exact_banner_and_top_entry_match(self) -> None:
        tree = "window Quick Access\n  text 检测到无回显密码框\n  row [selected] kinit alice\n  row ecs alice\n"
        ok, detail = orca_l3.check_banner_and_top_entry(
            tree,
            {"expect_banner_contains": "检测到无回显密码框", "expect_top_entry": "kinit"},
        )
        self.assertTrue(ok, detail)

    def test_banner_any_match(self) -> None:
        tree = "window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n"
        ok, detail = orca_l3.check_banner_and_top_entry(
            tree,
            {
                "expect_banner_contains_any": ["检测到无回显密码框", "远端会话 Raw 模式"],
                "expect_top_entry": "kinit",
            },
        )
        self.assertTrue(ok, detail)

    def test_banner_mismatch_fails(self) -> None:
        tree = "window Quick Access\n  text 未捕获到 Ghostty 前台窗口\n  row kinit alice\n"
        ok, detail = orca_l3.check_banner_and_top_entry(
            tree,
            {"expect_banner_contains": "检测到无回显密码框", "expect_top_entry": "kinit"},
        )
        self.assertFalse(ok)
        self.assertIn("banner", detail)

    def test_top_entry_wrong_order_fails(self) -> None:
        tree = "window Quick Access\n  text 检测到无回显密码框\n  row ecs alice\n  row kinit alice\n"
        ok, detail = orca_l3.check_banner_and_top_entry(
            tree,
            {"expect_banner_contains": "检测到无回显密码框", "expect_top_entry": "kinit"},
        )
        self.assertFalse(ok)
        self.assertIn("top entry", detail)


class FakeHarnessRunner:
    def __init__(self, preflight_rc: int = 0, trigger_rc_by_case: dict[str, int] | None = None, verify_rc_by_case: dict[str, int] | None = None, window_inspect: dict | None = None) -> None:
        self.preflight_rc = preflight_rc
        self.trigger_rc_by_case = trigger_rc_by_case or {}
        self.verify_rc_by_case = verify_rc_by_case or {}
        self.window_inspect = window_inspect or {"main_window_count": 0, "hud_window_count": 1}
        self.calls: list[list[str]] = []

    def __call__(self, args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
        self.calls.append(list(args))
        cmd = args[0]
        if cmd == "preflight":
            out = "SCREEN_LOCKED=true\n" if self.preflight_rc == 4 else "SCREEN_LOCKED=false\nPREFLIGHT_OK=true\n"
            return subprocess.CompletedProcess(args, self.preflight_rc, stdout=out, stderr="")
        if cmd == "prepare":
            return subprocess.CompletedProcess(args, 0, stdout="RUN_DIR=/tmp/tv-e2e.mock123\n", stderr="")
        if cmd == "probe":
            return subprocess.CompletedProcess(args, 0, stdout="PROBE_OK=true\n", stderr="")
        if cmd == "launch-app":
            return subprocess.CompletedProcess(args, 0, stdout="APP_PID=9999\n", stderr="")
        if cmd == "trigger":
            case_id = args[args.index("--case") + 1]
            rc = self.trigger_rc_by_case.get(case_id, 0)
            out = "TRIGGER_MODE=manual\n" if rc == 3 else "PROMPT_READY=true\n"
            return subprocess.CompletedProcess(args, rc, stdout=out, stderr="")
        if cmd == "inspect-windows":
            return subprocess.CompletedProcess(args, 0, stdout=json.dumps(self.window_inspect), stderr="")
        if cmd == "verify":
            case_id = args[args.index("--case") + 1]
            rc = self.verify_rc_by_case.get(case_id, 0)
            return subprocess.CompletedProcess(args, rc, stdout=f"VERIFY_OK={'true' if rc == 0 else 'false'}\n", stderr="")
        if cmd == "cleanup":
            return subprocess.CompletedProcess(args, 0, stdout="CLEANUP_OK=true\n", stderr="")
        raise AssertionError(f"unexpected harness command: {args}")


class FakeOrcaClient:
    def __init__(self, tree_by_call: list[str] | None = None) -> None:
        self.tree_by_call = list(tree_by_call or [])
        self.actions: list[tuple[str, str]] = []

    def capabilities(self) -> dict:
        return {"supports": {"input": {"background": True}}}

    def wait_text(self, text: str, timeout_ms: int = 10000) -> dict:
        self.actions.append(("wait_text", text))
        return {"ok": True}

    def get_app_state(self, no_screenshot: bool = True) -> dict:
        self.actions.append(("get_app_state", str(no_screenshot)))
        tree = self.tree_by_call.pop(0) if self.tree_by_call else "检测到无回显密码框\nkinit alice\necs alice\n"
        return {"ok": True, "result": {"snapshot": {"treeText": tree}}}

    def press_key(self, key: str) -> dict:
        self.actions.append(("press_key", key))
        return {"ok": True, "result": {"action": {"delivery": "background"}}}


def _sample_hud_cases() -> list[dict]:
    return [
        {
            "id": "kinit_tmux_autofill",
            "suite": "terminal_hud",
            "tier": "cua_required",
            "cua": {"expect_popup": True, "expect_banner_contains": "检测到无回显密码框", "expect_top_entry": "kinit"},
        },
        {
            "id": "kinit_hud_hides_background_main_window",
            "suite": "terminal_hud",
            "tier": "cua_required",
            "cua": {
                "expect_popup": True,
                "expect_banner_contains": "检测到无回显密码框",
                "expect_top_entry": "kinit",
                "expect_only_hud_window": True,
            },
        },
        {
            "id": "plain_echo_blocked",
            "suite": "terminal_hud",
            "tier": "cua_required",
            "cua": {"expect_popup": False},
        },
        {
            "id": "direct_ssh_remote_kinit",
            "suite": "terminal_hud",
            "tier": "cua_required",
            "cua": {
                "expect_popup": True,
                "expect_banner_contains_any": ["检测到无回显密码框", "远端会话 Raw 模式"],
                "expect_top_entry": "kinit",
            },
        },
    ]


class TestRunTerminalHudSuite(unittest.TestCase):
    def test_locked_screen_defers_when_allowed_or_blocks(self) -> None:
        h = FakeHarnessRunner(preflight_rc=4)
        client = FakeOrcaClient()
        res_defer = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases(),
            harness_fn=h,
            orca_client=client,
            allow_locked_defer=True,
        )
        self.assertEqual(res_defer["status"], "DEFERRED_LOCKED")
        self.assertEqual(res_defer["exit_code"], 0)
        self.assertEqual(client.actions, [])

        res_block = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases(),
            harness_fn=h,
            orca_client=client,
            allow_locked_defer=False,
        )
        self.assertEqual(res_block["status"], "BLOCKED")
        self.assertEqual(res_block["exit_code"], 4)

    def test_all_pass_cleans_without_keep_logs_and_skips_ax_on_negative_case(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, window_inspect={"main_window_count": 0, "hud_window_count": 1})
        client = FakeOrcaClient(
            tree_by_call=[
                "window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n",
                "window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n",
                "window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n",
            ]
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases(),
            harness_fn=h,
            orca_client=client,
            allow_locked_defer=False,
        )
        self.assertEqual(res["status"], "PASS")
        self.assertEqual(res["exit_code"], 0)
        self.assertEqual(len(res["cases"]), 4)
        self.assertTrue(all(c["status"] == "PASS" for c in res["cases"]))
        # 3 positive cases -> 3 get_app_state & 3 press_key Return; negative case skips AX
        self.assertEqual(sum(1 for a, _ in client.actions if a == "get_app_state"), 3)
        self.assertEqual(sum(1 for a, k in client.actions if a == "press_key" and k == "Return"), 3)
        self.assertTrue(any(c[0] == "inspect-windows" for c in h.calls))
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertNotIn("--keep-logs", cleanup_calls[0])

    def test_mismatch_never_presses_return_and_keeps_logs(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0)
        client = FakeOrcaClient(
            tree_by_call=[
                "window Quick Access\n  text 检测到无回显密码框\n  row ecs alice\n  row kinit alice\n",
            ]
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases()[:1],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "FAIL")
        self.assertEqual(res["exit_code"], 1)
        self.assertEqual(sum(1 for a, _ in client.actions if a == "press_key"), 0)
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertIn("--keep-logs", cleanup_calls[0])

    def test_manual_trigger_rc3_blocks_and_keeps_logs(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, trigger_rc_by_case={"kinit_tmux_autofill": 3})
        client = FakeOrcaClient()
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases()[:1],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "BLOCKED")
        self.assertEqual(res["exit_code"], 3)
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertIn("--keep-logs", cleanup_calls[0])

    def test_window_check_failure_never_presses_return(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, window_inspect={"main_window_count": 1, "hud_window_count": 1})
        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"]
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=[_sample_hud_cases()[1]],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "FAIL")
        self.assertEqual(sum(1 for a, _ in client.actions if a == "press_key"), 0)
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertIn("--keep-logs", cleanup_calls[0])


class TestAutoSuiteAndDryRun(unittest.TestCase):
    def test_auto_suite_skips_when_none(self) -> None:
        with (
            mock.patch.object(orca_l3.harness, "collect_changed_files", return_value=["README.md"]),
            mock.patch.object(orca_l3.harness, "select_e2e_suite", return_value={"suite": "none", "estimated_minutes": 0, "matched_files": [], "reasons": []}),
        ):
            rc, payload = orca_l3.run_cli_plan(suite="auto", base_ref="main", dry_run=False, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "SKIPPED_NONE")

    def test_dry_run_lists_cases_without_starting_sandbox(self) -> None:
        rc, payload = orca_l3.run_cli_plan(suite="terminal_hud", base_ref="main", dry_run=True, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "DRY_RUN")
        self.assertEqual(payload["suite"], "terminal_hud")
        self.assertGreaterEqual(len(payload["terminal_hud_cases"]), 5)


if __name__ == "__main__":
    unittest.main()

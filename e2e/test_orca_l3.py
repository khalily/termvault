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
        self.assertIn("--no-screenshot", set_cmd)
        self.assertNotIn("synthetic-secret-value", " ".join(set_cmd))
        self.assertEqual(set_input, "synthetic-secret-value")

        type_cmd, type_input = calls[4]
        self.assertIn("--text-stdin", type_cmd)
        self.assertIn("--no-screenshot", type_cmd)
        self.assertNotIn("typed-secret-value", " ".join(type_cmd))
        self.assertEqual(type_input, "typed-secret-value")

        press_cmd, _ = calls[2]
        self.assertIn("--no-screenshot", press_cmd)

    def test_run_json_rejects_restore_window_prefix_and_bad_app_arg(self) -> None:
        client = orca_l3.OrcaComputerClient(orca_bin="/usr/bin/orca")
        with self.assertRaises(ValueError):
            client._run_json(["press-key", "--app", orca_l3.E2E_BUNDLE_ID, "--restore-window=true"])
        with self.assertRaises(ValueError):
            client._run_json(["get-app-state", "--app", "io.termvault.app"])
        with self.assertRaises(ValueError):
            client._run_json(["get-app-state", "--app=com.mitchellh.ghostty"])

    def test_structured_json_error_raises_orca_computer_error(self) -> None:
        err_payload = {
            "id": "req-1",
            "ok": False,
            "error": {
                "code": "window_not_found",
                "message": "app 'TermVault E2E' has visible windows but exposes no accessibility window",
            },
        }
        with mock.patch.object(
            orca_l3.subprocess,
            "run",
            return_value=subprocess.CompletedProcess(
                ["orca", "computer", "press-key"],
                1,
                stdout=json.dumps(err_payload),
                stderr="",
            ),
        ):
            client = orca_l3.OrcaComputerClient(orca_bin="/usr/bin/orca")
            with self.assertRaises(orca_l3.OrcaComputerError) as ctx:
                client.press_key("Return")
        self.assertEqual(ctx.exception.code, "window_not_found")
        self.assertEqual(ctx.exception.command, "press-key")
        self.assertEqual(ctx.exception.returncode, 1)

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

    def test_banner_title_does_not_shadow_entry_order(self) -> None:
        tree = (
            "window Quick Access\n"
            "  text Ghostty · tmux · kinit\n"
            "  text 检测到无回显密码框\n"
            "  row ecs alice\n"
            "  row kinit alice\n"
        )
        ok, detail = orca_l3.check_banner_and_top_entry(
            tree,
            {"expect_banner_contains": "检测到无回显密码框", "expect_top_entry": "kinit"},
        )
        self.assertFalse(ok)
        self.assertIn("top entry", detail)


class FakeHarnessRunner:
    def __init__(
        self,
        preflight_rc: int = 0,
        trigger_rc_by_case: dict[str, int] | None = None,
        verify_rc_by_case: dict[str, int] | None = None,
        window_inspect: dict | None = None,
        run_dir: str = "/tmp/tv-e2e.mock123",
        timeline: list[str] | None = None,
    ) -> None:
        self.preflight_rc = preflight_rc
        self.trigger_rc_by_case = trigger_rc_by_case or {}
        self.verify_rc_by_case = verify_rc_by_case or {}
        self.window_inspect = window_inspect or {"main_window_count": 0, "hud_window_count": 1}
        self.run_dir = run_dir
        self.timeline = timeline if timeline is not None else []
        self.calls: list[list[str]] = []

    def __call__(self, args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
        self.calls.append(list(args))
        cmd = args[0]
        self.timeline.append(f"harness:{cmd}")
        if cmd == "preflight":
            out = "SCREEN_LOCKED=true\n" if self.preflight_rc == 4 else "SCREEN_LOCKED=false\nPREFLIGHT_OK=true\n"
            return subprocess.CompletedProcess(args, self.preflight_rc, stdout=out, stderr="")
        if cmd == "prepare":
            return subprocess.CompletedProcess(args, 0, stdout=f"RUN_DIR={self.run_dir}\n", stderr="")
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
    def __init__(
        self,
        tree_by_call: list[str] | None = None,
        press_key_exc: BaseException | None = None,
        get_state_effects: list[object] | None = None,
        timeline: list[str] | None = None,
        caps_result: dict | BaseException | None = None,
    ) -> None:
        self.tree_by_call = list(tree_by_call or [])
        self.press_key_exc = press_key_exc
        self.get_state_effects = list(get_state_effects) if get_state_effects is not None else None
        self.timeline = timeline if timeline is not None else []
        self.caps_result = caps_result
        self.actions: list[tuple[str, str]] = []

    def capabilities(self) -> dict:
        if isinstance(self.caps_result, BaseException):
            raise self.caps_result
        if self.caps_result is not None:
            return self.caps_result
        return {"supports": {"input": {"background": True}}}

    def wait_text(self, text: str, timeout_ms: int = 10000) -> dict:
        self.actions.append(("wait_text", text))
        self.timeline.append("orca:wait_text")
        return {"ok": True}

    def get_app_state(self, no_screenshot: bool = True) -> dict:
        self.actions.append(("get_app_state", str(no_screenshot)))
        self.timeline.append("orca:get_app_state")
        if self.get_state_effects is not None:
            effect = self.get_state_effects.pop(0) if self.get_state_effects else ""
            if isinstance(effect, Exception):
                raise effect
            return {"ok": True, "result": {"snapshot": {"treeText": str(effect)}}}
        tree = self.tree_by_call.pop(0) if self.tree_by_call else "检测到无回显密码框\nkinit alice\necs alice\n"
        return {"ok": True, "result": {"snapshot": {"treeText": tree}}}

    def press_key(self, key: str) -> dict:
        self.actions.append(("press_key", key))
        self.timeline.append("orca:press_key")
        if self.press_key_exc is not None:
            raise self.press_key_exc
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

    def test_press_key_window_not_found_passes_when_verify_passes(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, verify_rc_by_case={"kinit_tmux_autofill": 0})
        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"],
            press_key_exc=orca_l3.OrcaComputerError(
                "window disappeared after Return",
                command="press-key",
                code="window_not_found",
                returncode=1,
            ),
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases()[:1],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "PASS")
        self.assertEqual(res["exit_code"], 0)
        self.assertEqual(res["cases"][0]["status"], "PASS")
        self.assertIn("window_not_found", res["cases"][0]["observation"])
        self.assertTrue(any(c[0] == "verify" for c in h.calls))
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertNotIn("--keep-logs", cleanup_calls[0])

    def test_press_key_window_not_found_fails_when_verify_fails(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, verify_rc_by_case={"kinit_tmux_autofill": 1})
        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"],
            press_key_exc=orca_l3.OrcaComputerError(
                "window disappeared after Return",
                command="press-key",
                code="window_not_found",
                returncode=1,
            ),
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases()[:1],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "FAIL")
        self.assertEqual(res["exit_code"], 1)
        self.assertEqual(res["cases"][0]["status"], "FAIL")
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertIn("--keep-logs", cleanup_calls[0])

    def test_press_key_non_dismiss_error_fails_and_keeps_logs(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0)
        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"],
            press_key_exc=orca_l3.OrcaComputerError(
                "background input unavailable",
                command="press-key",
                code="background_unavailable",
                returncode=1,
            ),
        )
        res = orca_l3.run_terminal_hud_suite(
            cases=_sample_hud_cases()[:1],
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "FAIL")
        self.assertEqual(res["exit_code"], 1)
        self.assertIn("background_unavailable", res["cases"][0]["observation"])
        self.assertFalse(any(c[0] == "verify" for c in h.calls))
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertIn("--keep-logs", cleanup_calls[0])

    def test_capabilities_unavailable_blocks_before_prepare(self) -> None:
        for bad_caps in (
            {"supports": {"input": {"background": False}}},
            {"supports": None},
            orca_l3.OrcaComputerError("denied", command="capabilities", code="runtime_access_denied"),
        ):
            with self.subTest(bad_caps=bad_caps):
                h = FakeHarnessRunner(preflight_rc=0)
                client = FakeOrcaClient(caps_result=bad_caps)
                res = orca_l3.run_terminal_hud_suite(
                    cases=_sample_hud_cases()[:1],
                    harness_fn=h,
                    orca_client=client,
                )
                self.assertEqual(res["status"], "BLOCKED")
                self.assertEqual(res["exit_code"], 5)
                self.assertFalse(any(c[0] == "prepare" for c in h.calls))

    def test_cleanup_runs_before_resume_and_both_are_isolated(self) -> None:
        order: list[str] = []

        def fake_harness(args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
            cmd = args[0]
            order.append(f"harness:{cmd}")
            if cmd == "preflight":
                return subprocess.CompletedProcess(args, 0, stdout="PREFLIGHT_OK=true\n", stderr="")
            if cmd == "prepare":
                return subprocess.CompletedProcess(args, 0, stdout="RUN_DIR=/tmp/tv-e2e.order\n", stderr="")
            if cmd in ("probe", "launch-app", "trigger", "verify", "cleanup"):
                return subprocess.CompletedProcess(args, 0, stdout="OK=true\n", stderr="")
            raise AssertionError(cmd)

        def fake_pause() -> tuple[bool, str]:
            order.append("pause")
            return True, "paused"

        def fake_resume() -> tuple[bool, str]:
            order.append("resume")
            return True, "resumed"

        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n"]
        )
        with (
            mock.patch.object(orca_l3, "_pause_prod_app", side_effect=fake_pause),
            mock.patch.object(orca_l3, "_resume_prod_app", side_effect=fake_resume),
        ):
            res = orca_l3.run_terminal_hud_suite(
                cases=[_sample_hud_cases()[3]],
                harness_fn=fake_harness,
                orca_client=client,
                manage_prod_app=True,
                terminal_backend="ghostty",
            )
        self.assertEqual(res["status"], "PASS")
        self.assertLess(order.index("harness:cleanup"), order.index("resume"))

        # Even when cleanup raises, resume still executes.
        order.clear()

        def failing_cleanup_harness(args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
            if args[0] == "cleanup":
                order.append("harness:cleanup-raise")
                raise RuntimeError("cleanup boom")
            return fake_harness(args, timeout=timeout)

        with (
            mock.patch.object(orca_l3, "_pause_prod_app", side_effect=fake_pause),
            mock.patch.object(orca_l3, "_resume_prod_app", side_effect=fake_resume),
        ):
            res2 = orca_l3.run_terminal_hud_suite(
                cases=[_sample_hud_cases()[3]],
                harness_fn=failing_cleanup_harness,
                orca_client=FakeOrcaClient(
                    tree_by_call=["window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n"]
                ),
                manage_prod_app=True,
                terminal_backend="ghostty",
            )
        self.assertIn("resume", order)
        self.assertTrue(any("cleanup" in n for n in res2["notes"]))

        # Even when resume raises, cleanup already ran and note is recorded.
        order.clear()

        def failing_resume() -> tuple[bool, str]:
            order.append("resume-raise")
            raise OSError("launchctl boom")

        with (
            mock.patch.object(orca_l3, "_pause_prod_app", side_effect=fake_pause),
            mock.patch.object(orca_l3, "_resume_prod_app", side_effect=failing_resume),
        ):
            res3 = orca_l3.run_terminal_hud_suite(
                cases=[_sample_hud_cases()[3]],
                harness_fn=fake_harness,
                orca_client=FakeOrcaClient(
                    tree_by_call=["window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n"]
                ),
                manage_prod_app=True,
                terminal_backend="ghostty",
            )
        self.assertLess(order.index("harness:cleanup"), order.index("resume-raise"))
        self.assertTrue(any("resume" in n for n in res3["notes"]))

    def test_keyboard_interrupt_keeps_logs_and_resumes_prod_app(self) -> None:
        calls: list[list[str]] = []
        resumed = False

        def fake_harness(args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
            calls.append(list(args))
            cmd = args[0]
            if cmd == "preflight":
                return subprocess.CompletedProcess(args, 0, stdout="PREFLIGHT_OK=true\n", stderr="")
            if cmd == "prepare":
                return subprocess.CompletedProcess(args, 0, stdout="RUN_DIR=/tmp/tv-e2e.kb\n", stderr="")
            if cmd == "probe":
                return subprocess.CompletedProcess(args, 0, stdout="PROBE_OK=true\n", stderr="")
            if cmd == "launch-app":
                return subprocess.CompletedProcess(args, 0, stdout="APP_PID=1\n", stderr="")
            if cmd == "trigger":
                raise KeyboardInterrupt()
            if cmd == "cleanup":
                return subprocess.CompletedProcess(args, 0, stdout="CLEANUP_OK=true\n", stderr="")
            raise AssertionError(cmd)

        def fake_resume() -> tuple[bool, str]:
            nonlocal resumed
            resumed = True
            return True, "resumed"

        with (
            mock.patch.object(orca_l3, "_pause_prod_app", return_value=(True, "paused")),
            mock.patch.object(orca_l3, "_resume_prod_app", side_effect=fake_resume),
        ):
            with self.assertRaises(KeyboardInterrupt):
                orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=fake_harness,
                    orca_client=FakeOrcaClient(),
                    manage_prod_app=True,
                    terminal_backend="ghostty",
                )
        cleanup_calls = [c for c in calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertIn("--keep-logs", cleanup_calls[0])
        self.assertTrue(resumed)

    def test_safe_wait_for_banner_retries_transient_errors_and_propagates_fatal(self) -> None:
        client = FakeOrcaClient(
            get_state_effects=[
                orca_l3.OrcaComputerError("not found yet", command="get-app-state", code="window_not_found"),
                orca_l3.OrcaComputerError("app starting", command="get-app-state", code="app_not_found"),
                "window Quick Access\n  text 远端会话 Raw 模式\n  row kinit alice\n",
            ]
        )
        tree = orca_l3._safe_wait_for_banner(
            client,
            {"expect_banner_contains_any": ["检测到无回显密码框", "远端会话 Raw 模式"]},
            timeout_ms=2000,
            poll_interval=0.01,
        )
        self.assertIn("远端会话 Raw 模式", tree)
        self.assertEqual(sum(1 for a, _ in client.actions if a == "get_app_state"), 3)

        fatal_client = FakeOrcaClient(
            get_state_effects=[
                orca_l3.OrcaComputerError("denied", command="get-app-state", code="accessibility_error"),
            ]
        )
        with self.assertRaises(orca_l3.OrcaComputerError) as ctx:
            orca_l3._safe_wait_for_banner(
                fatal_client,
                {"expect_banner_contains_any": ["检测到无回显密码框", "远端会话 Raw 模式"]},
                timeout_ms=2000,
                poll_interval=0.01,
            )
        self.assertEqual(ctx.exception.code, "accessibility_error")

    def test_hud_hides_main_window_waits_before_inspect_and_relaunches_background(self) -> None:
        timeline: list[str] = []
        h = FakeHarnessRunner(
            preflight_rc=0,
            window_inspect={"main_window_count": 0, "hud_window_count": 1},
            timeline=timeline,
        )
        client = FakeOrcaClient(
            tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"],
            timeline=timeline,
        )
        cases = _sample_hud_cases()[1:3]  # kinit_hud_hides_background_main_window -> plain_echo_blocked
        cases[0] = dict(cases[0], trigger="window_open_then_tmux_kinit")
        res = orca_l3.run_terminal_hud_suite(
            cases=cases,
            harness_fn=h,
            orca_client=client,
        )
        self.assertEqual(res["status"], "PASS")
        state_idx = timeline.index("orca:get_app_state")
        inspect_idx = timeline.index("harness:inspect-windows")
        press_idx = timeline.index("orca:press_key")
        self.assertLess(state_idx, inspect_idx)
        self.assertLess(inspect_idx, press_idx)
        launch_calls = [c for c in h.calls if c[0] == "launch-app"]
        self.assertEqual(len(launch_calls), 2)
        self.assertIn("--mode", launch_calls[1])
        self.assertEqual(launch_calls[1][launch_calls[1].index("--mode") + 1], "background")

    def test_direct_ssh_remote_kinit_reports_tcc_blocked_when_ax_untrusted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err_log = Path(tmp) / "termvault.err.log"
            err_log.write_text(
                "[INFO] [AppModel] TermVault initialized vaultPath=/tmp/fixture.kdbx axTrusted=false\n",
                encoding="utf-8",
            )
            h = FakeHarnessRunner(preflight_rc=0, run_dir=tmp)
            client = FakeOrcaClient(
                get_state_effects=[
                    orca_l3.OrcaComputerError("no window", command="get-app-state", code="window_not_found")
                ]
            )
            with (
                mock.patch.object(orca_l3.harness, "_is_screen_locked", return_value=False),
                mock.patch.object(orca_l3.harness, "_is_prod_termvault_running", return_value=True),
                mock.patch.object(
                    orca_l3,
                    "_safe_wait_for_banner",
                    return_value="",
                ),
            ):
                res = orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=h,
                    orca_client=client,
                    manage_prod_app=False,
                    terminal_backend="ghostty",
                )
        self.assertEqual(res["status"], "BLOCKED")
        self.assertEqual(res["exit_code"], 3)
        self.assertEqual(res["cases"][0]["status"], "BLOCKED")
        self.assertIn("axTrusted=false", res["cases"][0]["observation"])
        self.assertIn("--manage-prod-app", res["cases"][0]["observation"])
        cleanup_calls = [c for c in h.calls if c[0] == "cleanup"]
        self.assertEqual(len(cleanup_calls), 1)
        self.assertIn("--keep-logs", cleanup_calls[0])

    def test_mid_run_screen_lock_reports_locked_not_tcc_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err_log = Path(tmp) / "termvault.err.log"
            err_log.write_text(
                "[INFO] [AppModel] TermVault initialized vaultPath=/tmp/fixture.kdbx axTrusted=false\n",
                encoding="utf-8",
            )
            h_block = FakeHarnessRunner(preflight_rc=0, run_dir=tmp)
            with (
                mock.patch.object(orca_l3.harness, "_is_screen_locked", return_value=True),
                mock.patch.object(orca_l3, "_safe_wait_for_banner", return_value=""),
            ):
                res_block = orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=h_block,
                    orca_client=FakeOrcaClient(),
                    allow_locked_defer=False,
                )
            self.assertEqual(res_block["status"], "BLOCKED")
            self.assertEqual(res_block["exit_code"], 4)
            self.assertIn("locked", res_block["cases"][0]["observation"].lower())
            self.assertNotIn("TCC", res_block["cases"][0]["observation"])

            h_defer = FakeHarnessRunner(preflight_rc=0, run_dir=tmp)
            with (
                mock.patch.object(orca_l3.harness, "_is_screen_locked", return_value=True),
                mock.patch.object(orca_l3, "_safe_wait_for_banner", return_value=""),
            ):
                res_defer = orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=h_defer,
                    orca_client=FakeOrcaClient(),
                    allow_locked_defer=True,
                )
            self.assertEqual(res_defer["status"], "DEFERRED_LOCKED")
            self.assertEqual(res_defer["exit_code"], 0)
            self.assertEqual(res_defer["cases"][0]["status"], "DEFERRED_LOCKED")

    def test_direct_ssh_remote_kinit_with_detected_prompt_not_misclassified_as_tcc_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            prefix = "[INFO] [AppModel] TermVault initialized vaultPath=/tmp/fixture.kdbx axTrusted=false\n"
            detected = "[INFO] [PromptWatcher] Detected prompt app=Ghostty tty=/dev/ttys099 key=direct-title|/dev/ttys099|1|kinit\n"
            (Path(tmp) / "termvault.err.log").write_text(prefix + detected, encoding="utf-8")
            offsets_dir = Path(tmp) / "case_offsets"
            offsets_dir.mkdir(parents=True, exist_ok=True)
            (offsets_dir / "direct_ssh_remote_kinit.json").write_text(
                json.dumps({"log_offset": len(prefix.encode("utf-8"))}),
                encoding="utf-8",
            )
            h = FakeHarnessRunner(preflight_rc=0, run_dir=tmp)
            with (
                mock.patch.object(orca_l3.harness, "_is_screen_locked", return_value=False),
                mock.patch.object(orca_l3, "_safe_wait_for_banner", return_value=""),
            ):
                res = orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=h,
                    orca_client=FakeOrcaClient(),
                    manage_prod_app=False,
                    terminal_backend="ghostty",
                )
        self.assertEqual(res["status"], "FAIL")
        self.assertEqual(res["exit_code"], 1)
        self.assertEqual(res["cases"][0]["status"], "FAIL")
        self.assertNotIn("TCC BLOCKED", res["cases"][0]["observation"])
        self.assertIn("--manage-prod-app", res["cases"][0]["observation"])

    def test_simulated_backend_uses_headless_flags_and_never_pauses_prod(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, run_dir="/tmp/tv-e2e.sim")
        client = FakeOrcaClient(
            tree_by_call=[
                "window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n",
                "window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n",
                "window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n",
            ]
        )
        with (
            mock.patch.object(orca_l3, "_pause_prod_app") as mock_pause,
            mock.patch.object(orca_l3.harness, "_frontmost_bundle_id", return_value="com.stablyai.orca"),
        ):
            res = orca_l3.run_terminal_hud_suite(
                cases=[_sample_hud_cases()[0], _sample_hud_cases()[1], _sample_hud_cases()[3]],
                harness_fn=h,
                orca_client=client,
                manage_prod_app=True,
                terminal_backend="simulated",
            )
        self.assertEqual(res["status"], "PASS")
        self.assertEqual(res["terminal_backend"], "simulated")
        mock_pause.assert_not_called()
        launch_calls = [c for c in h.calls if c[0] == "launch-app"]
        self.assertEqual(len(launch_calls), 2)
        for lc in launch_calls:
            self.assertIn("--no-activate", lc)
            self.assertIn("--simulated-terminal", lc)
        trig_calls = [c for c in h.calls if c[0] == "trigger"]
        self.assertEqual(len(trig_calls), 3)
        for tc in trig_calls:
            self.assertEqual(tc[tc.index("--backend") + 1], "simulated")
            self.assertIn("--no-activate", tc)

    def test_simulated_backend_fails_on_foreground_hijack_and_ignores_ax_untrusted(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, run_dir="/tmp/tv-e2e.hijack")
        with mock.patch.object(orca_l3.harness, "_frontmost_bundle_id", return_value=orca_l3.E2E_BUNDLE_ID):
            res = orca_l3.run_terminal_hud_suite(
                cases=[_sample_hud_cases()[0]],
                harness_fn=h,
                orca_client=FakeOrcaClient(tree_by_call=["window Quick Access\n  text 检测到无回显密码框\n  row kinit alice\n"]),
                terminal_backend="simulated",
            )
        self.assertEqual(res["status"], "FAIL")
        self.assertIn("foreground hijack", res["cases"][0]["evidence"])

        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "termvault.err.log").write_text(
                "[INFO] [AppModel] TermVault initialized axTrusted=false\n",
                encoding="utf-8",
            )
            h2 = FakeHarnessRunner(preflight_rc=0, run_dir=tmp)
            with (
                mock.patch.object(orca_l3.harness, "_is_screen_locked", return_value=False),
                mock.patch.object(orca_l3, "_safe_wait_for_banner", return_value=""),
            ):
                res2 = orca_l3.run_terminal_hud_suite(
                    cases=[_sample_hud_cases()[3]],
                    harness_fn=h2,
                    orca_client=FakeOrcaClient(),
                    terminal_backend="simulated",
                )
        self.assertEqual(res2["status"], "FAIL")
        self.assertNotEqual(res2["exit_code"], 3)
        self.assertNotIn("TCC BLOCKED", res2["cases"][0]["observation"])


class TestPrepareAppWindowSession(unittest.TestCase):
    def test_capabilities_unavailable_blocks_without_prepare(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0)
        client = FakeOrcaClient(caps_result={"supports": {"input": {"background": False}}})
        res = orca_l3.prepare_app_window_session(harness_fn=h, orca_client=client)
        self.assertEqual(res["status"], "BLOCKED")
        self.assertEqual(res["exit_code"], 5)
        self.assertFalse(any(c[0] == "prepare" for c in h.calls))

        err_client = FakeOrcaClient(caps_result=RuntimeError("rpc down"))
        res2 = orca_l3.prepare_app_window_session(harness_fn=h, orca_client=err_client)
        self.assertEqual(res2["status"], "BLOCKED")
        self.assertEqual(res2["exit_code"], 5)

    def test_locked_defers_or_blocks(self) -> None:
        h = FakeHarnessRunner(preflight_rc=4)
        self.assertEqual(
            orca_l3.prepare_app_window_session(harness_fn=h, allow_locked_defer=True)["status"],
            "DEFERRED_LOCKED",
        )
        res_block = orca_l3.prepare_app_window_session(harness_fn=h, allow_locked_defer=False)
        self.assertEqual(res_block["status"], "BLOCKED")
        self.assertEqual(res_block["exit_code"], 4)

    def test_cleanup_runs_on_prepare_partial_failure_probe_failure_and_interrupt(self) -> None:
        for fail_step in ("prepare_rc", "probe", "launch-app", "interrupt"):
            with self.subTest(fail_step=fail_step):
                calls: list[list[str]] = []

                def fake_harness(args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
                    calls.append(list(args))
                    cmd = args[0]
                    if cmd == "preflight":
                        return subprocess.CompletedProcess(args, 0, stdout="PREFLIGHT_OK=true\n", stderr="")
                    if cmd == "prepare":
                        if fail_step == "prepare_rc":
                            return subprocess.CompletedProcess(args, 1, stdout="RUN_DIR=/tmp/tv-e2e.win\n", stderr="prep err")
                        return subprocess.CompletedProcess(args, 0, stdout="RUN_DIR=/tmp/tv-e2e.win\n", stderr="")
                    if cmd == "probe":
                        if fail_step == "probe":
                            return subprocess.CompletedProcess(args, 1, stdout="", stderr="probe err")
                        if fail_step == "interrupt":
                            raise KeyboardInterrupt()
                        return subprocess.CompletedProcess(args, 0, stdout="PROBE_OK=true\n", stderr="")
                    if cmd == "launch-app":
                        if fail_step == "launch-app":
                            return subprocess.CompletedProcess(args, 1, stdout="", stderr="launch err")
                        return subprocess.CompletedProcess(args, 0, stdout="APP_PID=1\n", stderr="")
                    if cmd == "cleanup":
                        return subprocess.CompletedProcess(args, 0, stdout="CLEANUP_OK=true\n", stderr="")
                    raise AssertionError(cmd)

                if fail_step == "interrupt":
                    with self.assertRaises(KeyboardInterrupt):
                        orca_l3.prepare_app_window_session(harness_fn=fake_harness, orca_client=FakeOrcaClient())
                else:
                    res = orca_l3.prepare_app_window_session(harness_fn=fake_harness, orca_client=FakeOrcaClient())
                    self.assertEqual(res["status"], "FAIL")
                    self.assertTrue(any("err" in n for n in res["notes"]))

                cleanup_calls = [c for c in calls if c[0] == "cleanup"]
                self.assertEqual(len(cleanup_calls), 1)
                self.assertIn("--keep-logs", cleanup_calls[0])

    def test_happy_path_filters_cua_window_cases(self) -> None:
        h = FakeHarnessRunner(preflight_rc=0, run_dir="/tmp/tv-e2e.ready")
        with mock.patch.object(
            orca_l3.harness,
            "load_catalog",
            return_value={
                "cases": [
                    {"id": "win_ok", "suite": "app_window", "tier": "cua_window"},
                    {"id": "win_opt", "suite": "app_window", "tier": "cua_optional"},
                    {"id": "hud_x", "suite": "terminal_hud", "tier": "cua_required"},
                ]
            },
        ):
            res = orca_l3.prepare_app_window_session(harness_fn=h, orca_client=FakeOrcaClient())
        self.assertEqual(res["status"], "SESSION_READY")
        self.assertEqual(res["exit_code"], 0)
        self.assertEqual(res["cases"], ["win_ok"])
        self.assertFalse(any(c[0] == "cleanup" for c in h.calls))
        launch_calls = [c for c in h.calls if c[0] == "launch-app"]
        self.assertEqual(len(launch_calls), 1)
        self.assertIn("--no-activate", launch_calls[0])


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

    def test_suite_all_skips_app_window_when_hud_deferred_locked(self) -> None:
        with (
            mock.patch.object(orca_l3, "resolve_orca_cli", return_value="/usr/bin/orca"),
            mock.patch.object(
                orca_l3,
                "run_terminal_hud_suite",
                return_value={"suite": "terminal_hud", "status": "DEFERRED_LOCKED", "exit_code": 0, "cases": [], "notes": []},
            ),
            mock.patch.object(orca_l3, "prepare_app_window_session") as mock_prep,
        ):
            rc, payload = orca_l3.run_cli_plan(suite="all", base_ref="main", dry_run=False, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "DEFERRED_LOCKED")
        mock_prep.assert_not_called()

    def test_missing_orca_cli_returns_blocked_5(self) -> None:
        with mock.patch.object(orca_l3, "resolve_orca_cli", side_effect=FileNotFoundError("orca not found")):
            rc, payload = orca_l3.run_cli_plan(suite="terminal_hud", base_ref="main", dry_run=False, allow_locked_defer=True)
        self.assertEqual(rc, 5)
        self.assertEqual(payload["status"], "BLOCKED")
        self.assertIn("orca not found", payload["notes"][0])

    def test_render_markdown_escapes_pipes_newlines_and_top_notes(self) -> None:
        md = orca_l3._render_markdown(
            {
                "status": "FAIL",
                "suite": "terminal_hud",
                "notes": ["orca missing"],
                "sections": [
                    {
                        "suite": "terminal_hud",
                        "status": "FAIL",
                        "cases": [{"id": "c1", "status": "FAIL", "observation": "a|b\nc", "evidence": "key=direct-ax|1"}],
                    }
                ],
            }
        )
        self.assertIn("orca missing", md)
        self.assertIn("a\\|b c", md)
        self.assertIn("key=direct-ax\\|1", md)

    def test_dry_run_auto_propagates_live_l3_metadata(self) -> None:
        route = {
            "suite": "terminal_hud",
            "l2_suite": "terminal_hud",
            "estimated_minutes": 4,
            "matched_files": ["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift"],
            "reasons": ["touches terminal detection"],
            "needs_live_l3": True,
            "live_l3_scopes": ["ghostty_hud"],
            "live_l3_matched_files": ["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift"],
            "live_l3_reasons": ["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift: 真实 Ghostty AppleScript 路径"],
            "live_l3_command": "make e2e-l3-live",
            "manual_checks": [],
        }
        with (
            mock.patch.object(
                orca_l3.harness,
                "collect_changed_files",
                return_value=["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift"],
            ),
            mock.patch.object(orca_l3.harness, "collect_changed_diff_hunks", return_value={}),
            mock.patch.object(orca_l3.harness, "select_e2e_suite", return_value=route) as mock_select,
        ):
            rc, payload = orca_l3.run_cli_plan(suite="auto", base_ref="main", dry_run=True, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "DRY_RUN")
        self.assertTrue(payload["needs_live_l3"])
        self.assertEqual(payload["route"]["live_l3_reasons"], route["live_l3_reasons"])
        mock_select.assert_called_once()

    def test_render_markdown_includes_live_l3_recommendation(self) -> None:
        md = orca_l3._render_markdown(
            {
                "status": "PASS",
                "suite": "terminal_hud",
                "route": {
                    "needs_live_l3": True,
                    "live_l3_scopes": ["ghostty_hud", "install_tcc"],
                    "live_l3_command": "make e2e-l3-live",
                    "live_l3_reasons": ["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift: 真实 Ghostty 路径"],
                    "manual_checks": ["安装后运行 make diag-runtime 核对 TCC 状态"],
                },
                "sections": [],
            }
        )
        self.assertIn("## Real-Machine L3 Recommendation", md)
        self.assertIn("`ghostty_hud, install_tcc`", md)
        self.assertIn("`make e2e-l3-live`", md)
        self.assertIn("真实 Ghostty 路径", md)
        self.assertIn("安装后运行 make diag-runtime 核对 TCC 状态", md)

    def test_auto_suite_none_still_preserves_needs_live_l3_true(self) -> None:
        route = {
            "suite": "none",
            "l2_suite": "none",
            "estimated_minutes": 0,
            "matched_files": [],
            "reasons": ["no UI files"],
            "needs_live_l3": True,
            "live_l3_scopes": ["live_harness"],
            "live_l3_matched_files": ["scripts/run-live-l3.sh"],
            "live_l3_reasons": ["scripts/run-live-l3.sh: 真机 L3 一键执行脚本变更"],
            "live_l3_command": "make e2e-l3-live",
            "manual_checks": [],
        }
        with (
            mock.patch.object(orca_l3.harness, "collect_changed_files", return_value=["scripts/run-live-l3.sh"]),
            mock.patch.object(orca_l3.harness, "collect_changed_diff_hunks", return_value={}),
            mock.patch.object(orca_l3.harness, "select_e2e_suite", return_value=route),
        ):
            rc, payload = orca_l3.run_cli_plan(suite="auto", base_ref="main", dry_run=False, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "SKIPPED_NONE")
        self.assertTrue(payload["needs_live_l3"])

    def test_explicit_suite_dry_run_reports_needs_live_l3_none(self) -> None:
        rc, payload = orca_l3.run_cli_plan(suite="terminal_hud", base_ref="main", dry_run=True, allow_locked_defer=True)
        self.assertEqual(rc, 0)
        self.assertEqual(payload["status"], "DRY_RUN")
        self.assertIsNone(payload["needs_live_l3"])


if __name__ == "__main__":
    unittest.main()

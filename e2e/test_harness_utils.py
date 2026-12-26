"""Unit tests for E2E harness helpers, suite routing, inline Swift syntax, and catalog schema."""

from __future__ import annotations

import argparse
import fcntl
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

E2E_DIR = Path(__file__).resolve().parent
CATALOG_PATH = E2E_DIR / "cases" / "catalog.json"
SWIFTC_BIN = Path("/usr/bin/swiftc")

if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

import harness  # noqa: E402


class TestSelectE2ESuite(unittest.TestCase):
    def test_none_suite_cases(self) -> None:
        cases = [
            [],
            ["README.md"],
            ["AGENTS.md"],
            ["CHANGELOG.md"],
            ["docs/e2e-testing.md"],
            ["e2e/CODEX_TEST_PROMPT.md"],
            [".agents/skills/tv-e2e/SKILL.md"],
            ["core/internal/kdbx/store.go"],
            ["core/cmd/tv/main.go"],
            ["core/cmd/vaultcore/main.go"],
            ["core/cmd/tv-e2e-fixture/main_test.go"],
            ["app/Tests/TermVaultAppTests/TTYInspectorTests.swift"],
            ["scripts/diag-runtime.sh"],
            ["scripts/worktree-setup.sh"],
            ["Makefile"],
            ["", "   "],
        ]
        for files in cases:
            with self.subTest(files=files):
                result = harness.select_e2e_suite(files)
                self.assertEqual(result["suite"], "none")
                self.assertEqual(result["estimated_minutes"], 0)
                self.assertEqual(result["matched_files"], [])

    def test_terminal_hud_suite_cases(self) -> None:
        files_list = [
            "app/Sources/TermVaultCore/Terminal/TTYInspector.swift",
            "app/Sources/TermVaultCore/UI/QuickAccessPanel.swift",
            "app/Sources/TermVaultCore/UI/QuickAccessView.swift",
            "scripts/install.sh",
            "scripts/package-app.sh",
        ]
        for path in files_list:
            with self.subTest(path=path):
                result = harness.select_e2e_suite([path])
                self.assertEqual(result["suite"], "terminal_hud")
                self.assertEqual(result["estimated_minutes"], 4)
                self.assertEqual(result["matched_files"], [path])

    def test_app_window_suite_cases(self) -> None:
        files_list = [
            "app/Sources/TermVaultApp/TermVaultApp.swift",
            "app/Sources/TermVaultCore/UI/MainVaultView.swift",
            "app/Sources/TermVaultCore/UI/SettingsView.swift",
            "app/Sources/TermVaultCore/UI/EntryEditorView.swift",
            "app/Sources/TermVaultCore/UI/SSHAuthSheet.swift",
            "app/Sources/TermVaultCore/UI/UnlockView.swift",
            "app/Sources/TermVaultCore/Sync/ICloudVaultCoordinator.swift",
            "app/Sources/TermVaultCore/Security/BiometricKeyStore.swift",
            "app/Resources/Info.plist",
        ]
        for path in files_list:
            with self.subTest(path=path):
                result = harness.select_e2e_suite([path])
                self.assertEqual(result["suite"], "app_window")
                self.assertEqual(result["estimated_minutes"], 15)
                self.assertEqual(result["matched_files"], [path])

    def test_combined_terminal_and_window_upgrades_to_all(self) -> None:
        result = harness.select_e2e_suite(
            [
                "app/Sources/TermVaultCore/Terminal/TTYInspector.swift",
                "app/Sources/TermVaultCore/UI/MainVaultView.swift",
            ]
        )
        self.assertEqual(result["suite"], "all")
        self.assertEqual(result["estimated_minutes"], 20)
        self.assertEqual(len(result["matched_files"]), 2)

    def test_direct_all_suite_cases(self) -> None:
        files_list = [
            "e2e/harness.py",
            "e2e/cases/catalog.json",
            "core/cmd/tv-e2e-fixture/main.go",
            "app/Sources/TermVaultCore/AppModel.swift",
            "app/Sources/TermVaultCore/CoreBridge/Identifiers.swift",
            "app/Package.swift",
        ]
        for path in files_list:
            with self.subTest(path=path):
                result = harness.select_e2e_suite([path])
                self.assertEqual(result["suite"], "all")
                self.assertEqual(result["estimated_minutes"], 20)
                self.assertEqual(result["matched_files"], [path])

    def test_path_normalization(self) -> None:
        result = harness.select_e2e_suite(
            [
                "",
                "  ./app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift  ",
                r".\docs\e2e-testing.md",
            ]
        )
        self.assertEqual(result["suite"], "terminal_hud")
        self.assertEqual(result["estimated_minutes"], 4)
        self.assertEqual(
            result["matched_files"],
            ["app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift"],
        )


class TestInlineSwiftSources(unittest.TestCase):
    EXPECTED_KEYS = {
        "check_screen",
        "write_clipboard_true",
        "write_clipboard_false",
        "read_clipboard",
        "clear_clipboard",
        "activate_app",
        "count_visible_app_windows",
        "inspect_onscreen_windows",
        "has_visible_app_window",
        "frontmost_bundle_id",
    }

    def test_all_expected_keys_and_syntax_parse(self) -> None:
        sources = harness.all_inline_swift_sources()
        self.assertEqual(set(sources.keys()), self.EXPECTED_KEYS)
        for name, src in sources.items():
            self.assertIsInstance(src, str)
            self.assertTrue(src.strip(), f"empty swift snippet: {name}")

        if not SWIFTC_BIN.is_file():
            self.skipTest("/usr/bin/swiftc not available")

        for name, src in sources.items():
            with self.subTest(snippet=name):
                res = subprocess.run(
                    [str(SWIFTC_BIN), "-parse", "-"],
                    input=src,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(
                    res.returncode,
                    0,
                    f"swiftc -parse failed for {name}: {res.stderr.strip()}",
                )


class TestCatalogSchema(unittest.TestCase):
    def test_catalog_structure_and_unique_ids(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        self.assertEqual(catalog.get("version"), 2)
        cases = catalog.get("cases")
        self.assertIsInstance(cases, list)
        self.assertTrue(cases, "catalog cases must not be empty")

        valid_suites = {"terminal_hud", "app_window"}
        valid_tiers = {"cua_required", "cua_optional", "cua_window"}
        seen_ids: set[str] = set()

        for case in cases:
            cid = case.get("id")
            self.assertIsInstance(cid, str)
            self.assertTrue(cid.strip())
            self.assertNotIn(cid, seen_ids, f"duplicate case id: {cid}")
            seen_ids.add(cid)

            self.assertIn(case.get("suite"), valid_suites, f"invalid suite for {cid}")
            self.assertIn(case.get("tier"), valid_tiers, f"invalid tier for {cid}")
            self.assertTrue(str(case.get("title", "")).strip(), f"empty title for {cid}")
            self.assertTrue(str(case.get("trigger", "")).strip(), f"empty trigger for {cid}")
            self.assertIsInstance(case.get("cua"), dict, f"invalid cua dict for {cid}")
            self.assertIsInstance(case.get("verify"), dict, f"invalid verify dict for {cid}")

    def test_direct_ssh_remote_kinit_case_contract(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        by_id = {c["id"]: c for c in catalog["cases"]}
        self.assertIn("direct_ssh_remote_kinit", by_id)
        case = by_id["direct_ssh_remote_kinit"]
        self.assertEqual(case["suite"], "terminal_hud")
        self.assertEqual(case["tier"], "cua_required")
        self.assertEqual(case["trigger"], "direct_ssh_remote_kinit")
        self.assertEqual(
            case["cua"].get("expect_banner_contains_any"),
            ["检测到无回显密码框", "远端会话 Raw 模式"],
        )
        self.assertEqual(
            case["verify"].get("log_must_contain_any"),
            ["key=direct-ax|", "key=direct-title|"],
        )


class TestReviewHardening(unittest.TestCase):
    def test_parse_git_name_status_z_handles_renames_spaces_and_unicode(self) -> None:
        raw = (
            b"R100\x00app/Sources/TermVaultCore/Terminal/Old Name.swift\x00"
            b"docs/New \xe4\xb8\xad\xe6\x96\x87.md\x00"
            b"M\x00e2e/harness.py\x00"
        )
        paths = harness._parse_git_name_status_z(raw)
        self.assertEqual(
            paths,
            [
                "app/Sources/TermVaultCore/Terminal/Old Name.swift",
                "docs/New 中文.md",
                "e2e/harness.py",
            ],
        )
        routed = harness.select_e2e_suite(paths)
        self.assertEqual(routed["suite"], "all")
        self.assertIn("app/Sources/TermVaultCore/Terminal/Old Name.swift", routed["matched_files"])

    def test_collect_changed_files_errors_on_missing_base_ref(self) -> None:
        with self.assertRaises(RuntimeError):
            harness.collect_changed_files(base_ref="definitely-nonexistent-ref-xyz")

    def test_validate_catalog_rejects_malformed_cases(self) -> None:
        for bad in (None, [], {"cases": []}, {"cases": [None]}, {"cases": [{"id": ""}]}):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    harness.validate_catalog(bad)

    def test_preflight_returns_error_on_malformed_catalog_and_ps_failure(self) -> None:
        args = argparse.Namespace(clean_orphans=False)
        buf = io.StringIO()
        with (
            mock.patch.object(harness, "load_catalog", return_value={"cases": [None]}),
            mock.patch.object(harness, "_is_screen_locked", return_value=False),
            mock.patch.object(harness, "_has_visible_app_window", return_value=False),
            mock.patch.object(harness, "_frontmost_bundle_id", return_value=""),
            mock.patch.object(harness, "_classify_sandboxes", side_effect=RuntimeError("ps failed")),
            redirect_stdout(buf),
        ):
            rc = harness.cmd_preflight(args)
        out = buf.getvalue()
        self.assertEqual(rc, 1)
        self.assertIn("PREFLIGHT_CATALOG=error", out)
        self.assertIn("ORPHAN_PROBE=error", out)
        self.assertIn("PREFLIGHT_OK=false", out)

    def test_find_orphan_sandboxes_skips_symlinks_and_locked_dirs(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-test-tmp.") as td:
            tmp_root = Path(td)
            real_target = tmp_root / "do-not-delete"
            real_target.mkdir()
            symlink_dir = tmp_root / "tv-e2e.symlink"
            symlink_dir.symlink_to(real_target)

            active_dir = tmp_root / "tv-e2e.active"
            active_dir.mkdir()
            lock_fd = os.open(str(active_dir / ".run.lock"), os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

            orphan_dir = tmp_root / "tv-e2e.orphan"
            orphan_dir.mkdir()

            my_uid = os.getuid()
            fake_ps = mock.Mock(
                returncode=0,
                stdout=(
                    f"111 {my_uid} /tmp/tv-e2e.active/TermVault E2E.app/Contents/MacOS/TermVault\n"
                    f"222 {my_uid} /tmp/tv-e2e.orphan/TermVault E2E.app/Contents/MacOS/TermVault\n"
                    f"333 {my_uid + 1} /tmp/tv-e2e.other/TermVault E2E.app/Contents/MacOS/TermVault\n"
                ),
                stderr="",
            )
            try:
                with mock.patch.object(harness.subprocess, "run", return_value=fake_ps):
                    dirs, pids = harness._find_orphan_sandboxes(tmp_root=tmp_root)
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                os.close(lock_fd)

            self.assertEqual(dirs, [orphan_dir])
            self.assertEqual(pids, [222])

    def test_classify_sandboxes_distinguishes_retained_active_and_orphan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-classify.") as td:
            tmp_root = Path(td)
            retained_dir = tmp_root / "tv-e2e.retained"
            retained_dir.mkdir()
            (retained_dir / ".keep-logs").write_text("retained\n", encoding="utf-8")

            active_dir = tmp_root / "tv-e2e.active-l3"
            active_dir.mkdir()
            active_manifest = {
                "run_dir": str(active_dir.resolve()),
                "kdc_pid": 444,
                "app_pid": 555,
            }
            harness.save_manifest(active_dir, active_manifest)

            orphan_dir = tmp_root / "tv-e2e.orphan"
            orphan_dir.mkdir()

            my_uid = os.getuid()
            fake_ps_all = mock.Mock(
                returncode=0,
                stdout=(
                    f"555 {my_uid} /tmp/tv-e2e.active-l3/TermVault E2E.app/Contents/MacOS/TermVault\n"
                    f"666 {my_uid} /tmp/tv-e2e.orphan/TermVault E2E.app/Contents/MacOS/TermVault\n"
                ),
                stderr="",
            )

            def fake_run(cmd, *args, **kwargs):
                if cmd == ["/bin/ps", "-axo", "pid=,uid=,comm="]:
                    return fake_ps_all
                if cmd == ["/bin/ps", "-p", "444", "-o", "uid=,comm="]:
                    return mock.Mock(
                        returncode=0,
                        stdout=f"{my_uid} {harness.KDC_BIN}\n",
                        stderr="",
                    )
                if cmd == ["/bin/ps", "-p", "444", "-o", "args="]:
                    return mock.Mock(
                        returncode=0,
                        stdout=f"{harness.KDC_BIN} -c {active_dir.resolve()}/krb5.conf --no-sandbox\n",
                        stderr="",
                    )
                if cmd[:2] == ["/bin/ps", "-p"]:
                    return mock.Mock(returncode=1, stdout="", stderr="")
                return fake_ps_all

            with mock.patch.object(harness.subprocess, "run", side_effect=fake_run):
                state = harness._classify_sandboxes(tmp_root=tmp_root, stale_seconds=1800.0)
                harness._cleanup_orphan_sandbox(active_dir, tmp_root=tmp_root, stale_seconds=1800.0)
                harness._cleanup_orphan_sandbox(retained_dir, tmp_root=tmp_root, stale_seconds=1800.0)

            self.assertEqual(state["active_dirs"], [active_dir])
            self.assertEqual(state["retained_dirs"], [retained_dir])
            self.assertEqual(state["orphan_dirs"], [orphan_dir])
            self.assertEqual(state["orphan_pids"], [666])
            self.assertTrue(active_dir.exists())
            self.assertTrue(retained_dir.exists())

    def test_classify_sandboxes_treats_locked_unmanifested_prepare_dir_as_active(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-prep-lock.") as td:
            tmp_root = Path(td)
            prep_dir = tmp_root / "tv-e2e.preparing"
            prep_dir.mkdir()
            lock_fd = os.open(str(prep_dir / ".run.lock"), os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fake_ps_all = mock.Mock(returncode=0, stdout="", stderr="")
            try:
                with mock.patch.object(harness.subprocess, "run", return_value=fake_ps_all):
                    state = harness._classify_sandboxes(tmp_root=tmp_root, stale_seconds=1800.0)
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                os.close(lock_fd)
            self.assertEqual(state["active_dirs"], [prep_dir])
            self.assertEqual(state["orphan_dirs"], [])

    def test_process_belongs_to_sandbox_rejects_editor_and_unrelated_generic_pids(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-bind.") as td:
            run_dir = Path(td) / "tv-e2e.run1"
            run_dir.mkdir()
            other_dir = Path(td) / "tv-e2e.other"
            my_uid = os.getuid()

            def make_ps_mock(comm: str, proc_args: str):
                def _fake_run(cmd, *args, **kwargs):
                    if cmd[-1] == "uid=,comm=":
                        return mock.Mock(returncode=0, stdout=f"{my_uid} {comm}\n", stderr="")
                    if cmd[-1] == "args=":
                        return mock.Mock(returncode=0, stdout=f"{proc_args}\n", stderr="")
                    return mock.Mock(returncode=1, stdout="", stderr="")

                return _fake_run

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock("/usr/bin/vim", f"/usr/bin/vim {run_dir.resolve()}/kdc.log"),
            ):
                self.assertFalse(harness._process_belongs_to_sandbox(775, run_dir, "kdc"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    harness.KDC_BIN, f"{harness.KDC_BIN} -c {run_dir.resolve()}/krb5.conf"
                ),
            ):
                self.assertTrue(harness._process_belongs_to_sandbox(776, run_dir, "kdc"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    harness.KDC_BIN, f"{harness.KDC_BIN} -c {run_dir.resolve()}/krb5.conf.backup"
                ),
            ):
                self.assertFalse(harness._process_belongs_to_sandbox(779, run_dir, "kdc"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    f"/elsewhere/{run_dir.name}/{harness.E2E_APP_NAME}.app/Contents/MacOS/TermVault",
                    "",
                ),
            ):
                self.assertFalse(harness._process_belongs_to_sandbox(780, run_dir, "app"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    f"{run_dir.resolve()}/{harness.E2E_APP_NAME}.app/Contents/MacOS/TermVault",
                    "",
                ),
            ):
                self.assertTrue(harness._process_belongs_to_sandbox(781, run_dir, "app"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    "/usr/local/bin/tv-e2e-fixture",
                    f"/usr/local/bin/tv-e2e-fixture ssh-server --ready-file {other_dir}/ssh-server.ready",
                ),
            ):
                self.assertFalse(harness._process_belongs_to_sandbox(777, run_dir, "ssh-server"))

            with mock.patch.object(
                harness.subprocess,
                "run",
                side_effect=make_ps_mock(
                    "/usr/local/bin/tv-e2e-fixture",
                    f"/usr/local/bin/tv-e2e-fixture ssh-server --ready-file {run_dir.resolve()}/ssh-server.ready",
                ),
            ):
                self.assertTrue(harness._process_belongs_to_sandbox(778, run_dir, "ssh-server"))

    def test_cleanup_orphan_sandbox_holds_lock_through_rmtree_and_skips_locked(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-lock-del.") as td:
            tmp_root = Path(td)
            orphan_dir = tmp_root / "tv-e2e.lockcheck"
            orphan_dir.mkdir()
            lock_state: dict[str, bool] = {"locked_during_rmtree": False}

            def fake_rmtree(target: Path) -> None:
                lock_state["locked_during_rmtree"] = harness._is_sandbox_locked(Path(target))

            with mock.patch.object(harness.shutil, "rmtree", side_effect=fake_rmtree) as mock_rm:
                harness._cleanup_orphan_sandbox(orphan_dir, tmp_root=tmp_root)
                mock_rm.assert_called_once_with(orphan_dir)
            self.assertTrue(lock_state["locked_during_rmtree"])

            locked_dir = tmp_root / "tv-e2e.already-locked"
            locked_dir.mkdir()
            fd = os.open(str(locked_dir / ".run.lock"), os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                with mock.patch.object(harness.shutil, "rmtree") as mock_rm2:
                    harness._cleanup_orphan_sandbox(locked_dir, tmp_root=tmp_root)
                    mock_rm2.assert_not_called()
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)
            self.assertTrue(locked_dir.exists())

    def test_cleanup_keep_logs_is_idempotent_and_clears_manifest_pids(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-clean.") as td:
            run_dir = Path(td) / "tv-e2e.retained-check"
            run_dir.mkdir()
            manifest = {
                "run_dir": str(run_dir.resolve()),
                "kdc_pid": 9991,
                "ssh_pid": 9992,
                "app_pid": 9993,
                "ssh_sign_pid": 9994,
            }
            harness.save_manifest(run_dir, manifest)

            args = argparse.Namespace(run_dir=str(run_dir), keep_logs=True)
            with (
                mock.patch.object(harness, "_process_belongs_to_sandbox", return_value=False) as mock_belong,
                mock.patch.object(harness, "_kill_pid") as mock_kill,
                mock.patch.object(harness.subprocess, "run", return_value=mock.Mock(returncode=0)),
            ):
                rc1 = harness.cmd_cleanup(args)
                self.assertEqual(rc1, 0)
                mock_kill.assert_not_called()
                self.assertTrue((run_dir / ".keep-logs").is_file())
                saved = json.loads((run_dir / "manifest.json").read_text(encoding="utf-8"))
                for key in ("kdc_pid", "ssh_pid", "app_pid", "ssh_sign_pid"):
                    self.assertIsNone(saved[key])

                mock_belong.reset_mock()
                rc2 = harness.cmd_cleanup(args)
                self.assertEqual(rc2, 0)
                mock_belong.assert_not_called()
                mock_kill.assert_not_called()

    def test_diag_runtime_anchors_log_prefix_and_redacts_body_markers(self) -> None:
        script = E2E_DIR.parent / "scripts" / "diag-runtime.sh"
        with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as tf:
            tf.write(
                "\n".join(
                    [
                        "[2026-12-25T07:00:00.123Z] [WARN] [GhosttyBridge] real warning detail secret-host",
                        "[2026-12-25T07:01:00.123Z] [INFO] [AppModel] Injected entry=my-secret [WARN] [secret-entry-title] via tmux pane=%9",
                        "[2026-12-25T07:02:00.456Z] [ERROR] [AppModel] failure [ERROR] [secret-host] boom",
                        "[2026-12-25T07:03:00.789Z] [INFO] [AppModel] TermVault initialized vaultPath=/secret/path/terminal.kdbx touchID=SecureEnclave autoPop=true axTrusted=true",
                        "[2026-12-25T07:05:00.000Z] [WARN] [forged-secret-comp] injected multiline warning",
                    ]
                )
                + "\n"
            )
            log_path = Path(tf.name)
        env = os.environ.copy()
        env["TERMVAULT_DIAG_ERR_LOG"] = str(log_path)
        try:
            res = subprocess.run(
                ["bash", str(script)],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=15,
            )
        finally:
            log_path.unlink(missing_ok=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        out = res.stdout
        self.assertIn("latest_warn ts=2026-12-25T07:05:00.000Z component=other", out)
        self.assertIn("latest_error ts=2026-12-25T07:02:00.456Z component=AppModel", out)
        self.assertIn("touchID=SecureEnclave autoPop=true axTrusted=true", out)
        self.assertIn("warn=2 error=1", out)
        self.assertIn("active_dirs=", out)
        self.assertIn("retained_log_dirs=", out)
        self.assertNotIn("probe=error", out)
        self.assertNotIn("forged-secret-comp", out)
        self.assertNotIn("secret-entry-title", out)
        self.assertNotIn("secret-host", out)
        self.assertNotIn("my-secret", out)
        self.assertNotIn("/secret/path", out)

    def test_trigger_direct_ssh_remote_kinit_timeout_closes_window(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-trig-timeout.") as td:
            run_dir = Path(td) / "tv-e2e.trig"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "smoke.sh").write_text("#!/bin/bash\n", encoding="utf-8")
            (run_dir / "ssh-server.log").write_text("", encoding="utf-8")
            harness.save_manifest(run_dir, {"run_dir": str(run_dir.resolve())})

            args = argparse.Namespace(
                run_dir=str(run_dir),
                case="direct_ssh_remote_kinit",
                backend="ghostty-applescript",
            )
            fake_clock = iter([0.0, 0.5, 9.0])
            with (
                mock.patch.object(harness, "_open_ghostty_window", return_value=(True, "win-123")),
                mock.patch.object(harness, "_close_ghostty_window", return_value=True) as mock_close,
                mock.patch.object(harness.time, "monotonic", side_effect=lambda: next(fake_clock)),
                mock.patch.object(harness.time, "sleep"),
            ):
                with self.assertRaises(RuntimeError):
                    harness.cmd_trigger(args)
            mock_close.assert_called_once_with("win-123")
            saved = json.loads((run_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertIsNone(saved.get("direct_ghostty_window_id"))

    def test_cleanup_keep_logs_removes_temp_key_suffixes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-clean-tmp.") as td:
            run_dir = Path(td) / "tv-e2e.tmpkeys"
            run_dir.mkdir()
            harness.save_manifest(run_dir, {"run_dir": str(run_dir.resolve())})
            for name in ("remote_kinit.pem", "remote_kinit.pem.tmp", "remote_kinit.pub", "remote_kinit.pub.tmp"):
                (run_dir / name).write_text("dummy\n", encoding="utf-8")

            args = argparse.Namespace(run_dir=str(run_dir), keep_logs=True)
            with mock.patch.object(harness.subprocess, "run", return_value=mock.Mock(returncode=0)):
                rc = harness.cmd_cleanup(args)
            self.assertEqual(rc, 0)
            for name in ("remote_kinit.pem", "remote_kinit.pem.tmp", "remote_kinit.pub", "remote_kinit.pub.tmp"):
                self.assertFalse((run_dir / name).exists(), f"{name} should be deleted")
            self.assertTrue((run_dir / ".keep-logs").is_file())

    def test_trigger_direct_ssh_remote_kinit_preserves_window_id_when_previous_close_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-trig-prev.") as td:
            run_dir = Path(td) / "tv-e2e.prev"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "smoke.sh").write_text("#!/bin/bash\n", encoding="utf-8")
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                    "direct_ghostty_window_id": "win-prev",
                },
            )
            args = argparse.Namespace(
                run_dir=str(run_dir),
                case="direct_ssh_remote_kinit",
                backend="ghostty-applescript",
            )
            with (
                mock.patch.object(harness, "_close_ghostty_window", return_value=False) as mock_close,
                mock.patch.object(harness, "_open_ghostty_window") as mock_open,
            ):
                with self.assertRaises(RuntimeError):
                    harness.cmd_trigger(args)
            mock_close.assert_called_once_with("win-prev")
            mock_open.assert_not_called()
            saved = json.loads((run_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(saved.get("direct_ghostty_window_id"), "win-prev")

    def test_cleanup_keep_logs_removes_keys_even_when_ghostty_close_times_out(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-clean-timeout.") as td:
            run_dir = Path(td) / "tv-e2e.timeout"
            run_dir.mkdir()
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                    "direct_ghostty_window_id": "win-stuck",
                },
            )
            for name in ("remote_kinit.pem", "remote_kinit.pem.tmp", "remote_kinit.pub", "remote_kinit.pub.tmp"):
                (run_dir / name).write_text("dummy\n", encoding="utf-8")

            def fake_run(cmd, *args, **kwargs):
                if cmd and cmd[0] == harness.OSASCRIPT_BIN:
                    raise subprocess.TimeoutExpired(cmd, timeout=10)
                return mock.Mock(returncode=0, stdout="", stderr="")

            args = argparse.Namespace(run_dir=str(run_dir), keep_logs=True)
            with mock.patch.object(harness.subprocess, "run", side_effect=fake_run):
                rc = harness.cmd_cleanup(args)
            self.assertEqual(rc, 0)
            for name in ("remote_kinit.pem", "remote_kinit.pem.tmp", "remote_kinit.pub", "remote_kinit.pub.tmp"):
                self.assertFalse((run_dir / name).exists(), f"{name} should be deleted")
            self.assertTrue((run_dir / ".keep-logs").is_file())


class TestAppWindowAutomationHelpers(unittest.TestCase):
    def test_ssh_sign_trigger_detects_panel_window_even_when_main_window_minimized(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-ssh-panel.") as td:
            run_dir = Path(td) / "tv-e2e.sshpanel"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "results").mkdir(parents=True)
            data_dir = run_dir / "data"
            data_dir.mkdir(parents=True)
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                    "data_dir": str(data_dir),
                    "app_pid": 12345,
                    "fixture_bin": "/usr/bin/true",
                },
            )
            fake_proc = mock.Mock(pid=54321)
            fake_proc.poll.return_value = None
            args = argparse.Namespace(
                run_dir=str(run_dir),
                case="window_ssh_auth_deny",
                backend="auto",
                no_activate=True,
            )
            with (
                mock.patch.object(harness.os, "kill"),
                mock.patch.object(harness, "_activate_app_by_pid") as mock_activate,
                mock.patch.object(harness.subprocess, "Popen", return_value=fake_proc),
                mock.patch.object(harness, "_count_visible_app_windows") as mock_count,
                mock.patch.object(
                    harness,
                    "_inspect_onscreen_windows",
                    side_effect=[
                        {"panel_window_count": 0, "windows": []},
                        {"panel_window_count": 1, "windows": [{"layer": 8}]},
                    ],
                ),
            ):
                rc = harness.cmd_trigger(args)
            self.assertEqual(rc, 0)
            mock_activate.assert_not_called()
            mock_count.assert_not_called()

    def test_ssh_sign_trigger_detects_swift_sheet_requested_log_marker(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-ssh-log.") as td:
            run_dir = Path(td) / "tv-e2e.sshlog"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "results").mkdir(parents=True)
            data_dir = run_dir / "data"
            data_dir.mkdir(parents=True)
            err_log = run_dir / "termvault.err.log"
            err_log.write_text("", encoding="utf-8")
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                    "data_dir": str(data_dir),
                    "app_pid": 12345,
                    "fixture_bin": "/usr/bin/true",
                },
            )
            fake_proc = mock.Mock(pid=54321)
            fake_proc.poll.return_value = None

            def write_log_on_popen(*_args, **_kwargs):
                err_log.write_text(
                    "[2026-12-26T00:00:00.000Z] [INFO] [AppModel] SSH authorization sheet requested locked=false\n",
                    encoding="utf-8",
                )
                return fake_proc

            args = argparse.Namespace(
                run_dir=str(run_dir),
                case="window_ssh_auth_deny",
                backend="auto",
                no_activate=True,
            )
            with (
                mock.patch.object(harness.os, "kill"),
                mock.patch.object(harness, "_activate_app_by_pid"),
                mock.patch.object(harness.subprocess, "Popen", side_effect=write_log_on_popen),
                mock.patch.object(
                    harness,
                    "_inspect_onscreen_windows",
                    return_value={"panel_window_count": 0, "windows": []},
                ) as mock_inspect,
            ):
                rc = harness.cmd_trigger(args)
            self.assertEqual(rc, 0)
            # Only the baseline call should run before the log marker matches.
            self.assertEqual(mock_inspect.call_count, 1)

    def test_launch_app_and_trigger_no_activate_skip_activate(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-no-act.") as td:
            run_dir = Path(td) / "tv-e2e.noact"
            data_dir = run_dir / "data"
            app_bundle = run_dir / f"{harness.E2E_APP_NAME}.app"
            (run_dir / "case_offsets").mkdir(parents=True)
            data_dir.mkdir(parents=True)
            (app_bundle / "Contents" / "MacOS").mkdir(parents=True)
            (app_bundle / "Contents" / "MacOS" / "TermVault").write_text("#!/bin/sh\n", encoding="utf-8")
            err_log = run_dir / "termvault.err.log"
            err_log.write_text("", encoding="utf-8")
            harness.save_manifest(
                run_dir,
                {
                    "run_id": "test-run-id",
                    "run_dir": str(run_dir.resolve()),
                    "data_dir": str(data_dir),
                    "vault_path": str(run_dir / "fixture.kdbx"),
                    "wrapper_bin": "/usr/bin/true",
                    "core_bin": "/usr/bin/true",
                    "tmux_tmpdir": str(run_dir),
                    "app_bundle": str(app_bundle),
                    "app_pid": None,
                },
            )
            spawned_argv: list[list[str]] = []
            fake_proc = mock.Mock(pid=22222)
            fake_proc.poll.return_value = None

            def fake_popen(argv, **_kwargs):
                spawned_argv.append(list(argv))
                err_log.write_text(
                    "[2026-12-26T00:00:00.000Z] [INFO] [AppModel] TermVault initialized\n",
                    encoding="utf-8",
                )
                return fake_proc

            launch_args = argparse.Namespace(
                run_dir=str(run_dir),
                mode="window",
                locked=True,
                preserve_defaults=True,
                no_activate=True,
            )
            with (
                mock.patch.object(harness, "_is_prod_termvault_running", return_value=False),
                mock.patch.object(harness, "_is_screen_locked", return_value=False),
                mock.patch.object(harness, "_has_visible_app_window", return_value=True),
                mock.patch.object(harness, "_activate_app_by_pid") as mock_activate,
                mock.patch.object(harness.subprocess, "Popen", side_effect=fake_popen),
            ):
                rc = harness.cmd_launch_app(launch_args)
            self.assertEqual(rc, 0)
            self.assertEqual(len(spawned_argv), 1)
            self.assertIn("--no-activate", spawned_argv[0])
            mock_activate.assert_not_called()

            trig_args = argparse.Namespace(
                run_dir=str(run_dir),
                case="window_navigation_and_search",
                backend="auto",
                no_activate=True,
            )
            with (
                mock.patch.object(harness.os, "kill"),
                mock.patch.object(harness, "_activate_app_by_pid") as mock_activate2,
            ):
                rc2 = harness.cmd_trigger(trig_args)
            self.assertEqual(rc2, 0)
            mock_activate2.assert_not_called()


class TestSimulatedTerminalHostAndVerify(unittest.TestCase):
    def test_terminal_screen_buffer_strips_ansi_extracts_osc_title_and_tracks_caret(self) -> None:
        buf = harness._TerminalScreenBuffer(max_chars=64)
        buf.feed(b"\x1b]0;remote-kinit\x07\x1b[32mhello\x1b[0m\r\n")
        buf.feed(b"old text\rPassword for alice@EXAMPLE.COM: ")
        self.assertEqual(buf.title, "remote-kinit")
        self.assertIn("Password for alice@EXAMPLE.COM: ", buf.text)
        self.assertNotIn("\x1b", buf.text)
        expected_offset = len(buf.text.encode("utf-16-le")) // 2
        self.assertEqual(buf.cursor_utf16_offset, expected_offset)

        # Split OSC sequence across reads with ST terminator.
        buf.feed(b"\x1b]2;kinit ")
        buf.feed(b"host\x1b\\")
        self.assertEqual(buf.title, "kinit host")

    def test_pty_host_spawn_roundtrip_and_zero_secret_leak(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-ptyhost.", dir="/tmp") as td:
            run_dir = Path(td) / "tv-e2e.ptytest"
            run_dir.mkdir(parents=True, mode=0o700)
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                },
            )
            manifest = harness.load_manifest(run_dir)
            sock_path, host_pid = harness._ensure_pty_host(run_dir, manifest)
            secret = "synthetic-do-not-log-secret-98765"
            try:
                self.assertEqual(os.stat(sock_path).st_mode & 0o777, 0o600)
                front = harness._pty_host_call(sock_path, {"cmd": "frontmost"})
                self.assertEqual(front["pid"], host_pid)
                self.assertEqual(front["bundle_id"], "com.mitchellh.ghostty")

                # Error path must never leak secret text.
                with self.assertRaises(RuntimeError) as err_ctx:
                    harness._pty_host_call(sock_path, {"cmd": "send_text", "id": "missing", "text": secret})
                self.assertNotIn(secret, str(err_ctx.exception))

                spawn = harness._pty_host_call(
                    sock_path,
                    {
                        "cmd": "spawn",
                        "session_key": "direct",
                        "stop_others": True,
                        "title": "remote-kinit",
                        "argv": [
                            "/bin/sh",
                            "-c",
                            "printf 'Password: '; stty -echo; read pw; stty echo; printf '\\nACK:%s\\n' \"$pw\"; while :; do sleep 1; done",
                        ],
                    },
                )
                sim_id = spawn["id"]
                sim_tty = spawn["tty"]
                self.assertTrue(sim_tty.startswith("/dev/ttys"))
                self.assertEqual(harness._pty_host_call(sock_path, {"cmd": "resolve_terminal_id", "tty": sim_tty})["id"], sim_id)
                self.assertTrue(harness._pty_host_call(sock_path, {"cmd": "terminal_exists", "id": sim_id})["exists"])

                deadline = harness.time.monotonic() + 3.0
                while harness.time.monotonic() < deadline:
                    tail = harness._pty_host_call(sock_path, {"cmd": "ax_tail", "id": sim_id})
                    if "Password:" in tail.get("text", ""):
                        break
                    harness.time.sleep(0.05)

                harness._pty_host_call(sock_path, {"cmd": "send_text", "id": sim_id, "text": secret})
                harness._pty_host_call(sock_path, {"cmd": "send_key", "id": sim_id, "key": "enter"})

                seen_ack = False
                deadline = harness.time.monotonic() + 3.0
                while harness.time.monotonic() < deadline:
                    tail = harness._pty_host_call(sock_path, {"cmd": "ax_tail", "id": sim_id})
                    if f"ACK:{secret}" in tail.get("text", ""):
                        seen_ack = True
                        break
                    harness.time.sleep(0.05)
                self.assertTrue(seen_ack)

                # Multi-session stop_all must clean up all sessions quickly.
                spawn2 = harness._pty_host_call(
                    sock_path,
                    {"cmd": "spawn", "session_key": "bg", "stop_others": False, "argv": ["/bin/sleep", "30"]},
                )
                stop_res = harness._pty_host_call(sock_path, {"cmd": "stop_all"})
                self.assertEqual(stop_res["removed"], 2)
                self.assertFalse(harness._pty_host_call(sock_path, {"cmd": "terminal_exists", "id": spawn2["id"]})["exists"])
            finally:
                harness._stop_pty_host_gracefully(sock_path, host_pid)

            self.assertFalse(sock_path.exists())
            log_text = (run_dir / "pty-host.log").read_text(encoding="utf-8", errors="replace")
            self.assertNotIn(secret, log_text)

    def test_process_belongs_to_sandbox_for_pty_host(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-ptybind.") as td:
            run_dir = Path(td) / "tv-e2e.bind"
            run_dir.mkdir()
            uid = os.getuid()
            sock = f"{run_dir.resolve()}/e2e-terminal.sock"
            ps_comm = mock.Mock(returncode=0, stdout=f"{uid} /opt/homebrew/bin/python3\n", stderr="")
            ps_args = mock.Mock(
                returncode=0,
                stdout=f"/opt/homebrew/bin/python3 -B /repo/e2e/harness.py pty-host --run-dir {run_dir.resolve()} --socket {sock}\n",
                stderr="",
            )
            with mock.patch.object(harness.subprocess, "run", side_effect=[ps_comm, ps_args]):
                self.assertTrue(harness._process_belongs_to_sandbox(4242, run_dir, "pty-host"))

            # Negative cases: wrong UID, wrong comm, wrong socket.
            ps_bad_uid = mock.Mock(returncode=0, stdout=f"{uid + 1} /opt/homebrew/bin/python3\n", stderr="")
            with mock.patch.object(harness.subprocess, "run", side_effect=[ps_bad_uid]):
                self.assertFalse(harness._process_belongs_to_sandbox(4242, run_dir, "pty-host"))

            ps_bad_comm = mock.Mock(returncode=0, stdout=f"{uid} /usr/bin/bash\n", stderr="")
            with mock.patch.object(harness.subprocess, "run", side_effect=[ps_bad_comm]):
                self.assertFalse(harness._process_belongs_to_sandbox(4242, run_dir, "pty-host"))

            ps_bad_sock = mock.Mock(
                returncode=0,
                stdout=f"/opt/homebrew/bin/python3 -B /repo/e2e/harness.py pty-host --run-dir {run_dir.resolve()} --socket /tmp/other.sock\n",
                stderr="",
            )
            with mock.patch.object(harness.subprocess, "run", side_effect=[ps_comm, ps_bad_sock]):
                self.assertFalse(harness._process_belongs_to_sandbox(4242, run_dir, "pty-host"))

    def test_verify_simulated_backend_checks_reactivate_no_hijack_and_backend_logs(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-versim.") as td:
            run_dir = Path(td) / "tv-e2e.versim"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "results").mkdir(parents=True)
            (run_dir / "data").mkdir(parents=True)
            (run_dir / "direct_ssh_remote_kinit.ok").write_text("ok", encoding="utf-8")
            (run_dir / "case_offsets" / "direct_ssh_remote_kinit.json").write_text(
                json.dumps({"log_offset": 0}),
                encoding="utf-8",
            )
            (run_dir / "termvault.err.log").write_text(
                "\n".join(
                    [
                        "[INFO] [PromptWatcher] Detected prompt app=Ghostty key=direct-ax|/dev/ttys010|1|abc",
                        "[INFO] [AppModel] E2E_SIMULATED_REACTIVATE pid=7777",
                        "[INFO] [AppModel] Injected entry=kinit via simulated Ghostty channel tty=/dev/ttys010",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            harness.save_manifest(
                run_dir,
                {
                    "run_id": "unit-sim-verify",
                    "run_dir": str(run_dir.resolve()),
                    "data_dir": str(run_dir / "data"),
                    "terminal_backend": "simulated",
                    "pty_host_pid": 7777,
                    "app_pid": 8888,
                },
            )
            args = argparse.Namespace(run_dir=str(run_dir), case="direct_ssh_remote_kinit", timeout=0.2)
            with (
                mock.patch.object(harness, "_frontmost_bundle_id", return_value="com.stablyai.orca"),
                mock.patch.object(
                    harness,
                    "_inspect_onscreen_windows",
                    return_value={"min_target_z": 12, "compare_normal_z": 3},
                ),
            ):
                rc = harness.cmd_verify(args)
            self.assertEqual(rc, 0)

            with (
                mock.patch.object(harness, "_frontmost_bundle_id", return_value="com.stablyai.orca"),
                mock.patch.object(
                    harness,
                    "_inspect_onscreen_windows",
                    return_value={"min_target_z": 1, "compare_normal_z": 3},
                ),
            ):
                rc_visual_hijack = harness.cmd_verify(args)
            self.assertEqual(rc_visual_hijack, 1)

            with mock.patch.object(harness, "_frontmost_bundle_id", return_value=harness.E2E_BUNDLE_ID):
                rc_hijack = harness.cmd_verify(args)
            self.assertEqual(rc_hijack, 1)

    def test_verify_simulated_main_window_behind_rejects_missing_compare_z(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-verbehind.") as td:
            run_dir = Path(td) / "tv-e2e.verbehind"
            (run_dir / "case_offsets").mkdir(parents=True)
            (run_dir / "results").mkdir(parents=True)
            (run_dir / "data").mkdir(parents=True)
            (run_dir / "kinit.ok").write_text("ok", encoding="utf-8")
            (run_dir / "case_offsets" / "kinit_hud_hides_background_main_window.json").write_text(
                json.dumps({"log_offset": 0}),
                encoding="utf-8",
            )
            (run_dir / "termvault.err.log").write_text(
                "\n".join(
                    [
                        "[INFO] [PromptWatcher] Detected prompt app=Ghostty key=tmux|%0|/dev/ttys010|1",
                        "[INFO] [AppModel] E2E_SIMULATED_REACTIVATE pid=7777",
                        "[INFO] [AppModel] Injected entry=kinit via tmux pane=%0",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            harness.save_manifest(
                run_dir,
                {
                    "run_id": "unit-behind-verify",
                    "run_dir": str(run_dir.resolve()),
                    "data_dir": str(run_dir / "data"),
                    "terminal_backend": "simulated",
                    "pty_host_pid": 7777,
                    "app_pid": 8888,
                },
            )
            args = argparse.Namespace(run_dir=str(run_dir), case="kinit_hud_hides_background_main_window", timeout=0.2)
            with (
                mock.patch.object(harness, "_frontmost_bundle_id", return_value="com.stablyai.orca"),
                mock.patch.object(harness.subprocess, "run", return_value=mock.Mock(returncode=0, stdout="alice@EXAMPLE.COM\n", stderr="")),
                mock.patch.object(
                    harness,
                    "_inspect_onscreen_windows",
                    return_value={"target_main_z": 0, "min_target_z": 0, "compare_normal_z": None},
                ),
            ):
                rc = harness.cmd_verify(args)
            self.assertEqual(rc, 1)

    def test_cleanup_keep_logs_stops_pty_host_and_removes_socket_and_ready(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tv-cleanpty.") as td:
            run_dir = Path(td) / "tv-e2e.cleanpty"
            run_dir.mkdir(parents=True)
            sock_path = run_dir / "e2e-terminal.sock"
            ready_path = run_dir / "pty-host.ready"
            sock_path.write_text("", encoding="utf-8")
            ready_path.write_text("ready\n", encoding="utf-8")
            harness.save_manifest(
                run_dir,
                {
                    "run_dir": str(run_dir.resolve()),
                    "pty_host_pid": 99999,
                    "terminal_sock": str(sock_path),
                },
            )
            args = argparse.Namespace(run_dir=str(run_dir), keep_logs=True)
            with (
                mock.patch.object(harness, "_process_belongs_to_sandbox", return_value=True),
                mock.patch.object(harness, "_stop_pty_host_gracefully") as mock_stop,
                mock.patch.object(harness.subprocess, "run", return_value=mock.Mock(returncode=0, stdout="", stderr="")),
            ):
                rc = harness.cmd_cleanup(args)
            self.assertEqual(rc, 0)
            mock_stop.assert_called_once_with(str(sock_path), 99999)
            self.assertFalse(sock_path.exists())
            self.assertFalse(ready_path.exists())
            self.assertIsNone(harness.load_manifest(run_dir)["pty_host_pid"])


if __name__ == "__main__":
    unittest.main()

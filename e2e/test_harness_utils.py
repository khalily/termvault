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


class TestLiveL3BlindSpotDetection(unittest.TestCase):
    def test_non_blind_spot_files_return_false(self) -> None:
        files = [
            "README.md",
            "docs/e2e-testing.md",
            "core/internal/kdbx/store.go",
            "core/cmd/tv/main.go",
            "app/Sources/TermVaultCore/UI/EntryEditorView.swift",
            "app/Sources/TermVaultCore/UI/SettingsView.swift",
            "app/Sources/TermVaultCore/UI/UnlockView.swift",
            "app/Sources/TermVaultCore/UI/Components.swift",
            "app/Tests/TermVaultAppTests/TTYInspectorTests.swift",
        ]
        for path in files:
            with self.subTest(path=path):
                result = harness.select_e2e_suite([path])
                self.assertEqual(result["l2_suite"], result["suite"])
                self.assertFalse(result["needs_live_l3"])
                self.assertEqual(result["live_l3_scopes"], [])
                self.assertEqual(result["live_l3_matched_files"], [])
                self.assertEqual(result["live_l3_reasons"], [])
                self.assertEqual(result["live_l3_command"], "")
                self.assertEqual(result["manual_checks"], [])

    def test_path_always_blind_spot_files(self) -> None:
        cases = [
            ("app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift", "ghostty_hud", False),
            ("app/Sources/TermVaultCore/Terminal/TerminalAccessibilityReader.swift", "ghostty_hud", False),
            ("app/Sources/TermVaultCore/Terminal/HotKeyManager.swift", "ghostty_hud", False),
            ("app/Sources/TermVaultCore/Terminal/TerminalPromptWatcher.swift", "ghostty_hud", False),
            ("app/Sources/TermVaultCore/CoreBridge/E2ERuntimeConfig.swift", "ghostty_hud", False),
            ("app/Sources/TermVaultCore/UI/QuickAccessPanel.swift", "panel_focus", False),
            ("app/Sources/TermVaultCore/UI/SSHAuthSheet.swift", "panel_focus", False),
            ("app/Sources/TermVaultApp/TermVaultApp.swift", "panel_focus", False),
            ("app/Resources/Info.plist", "install_tcc", True),
            ("scripts/package-app.sh", "install_tcc", True),
            ("scripts/install.sh", "install_tcc", True),
            ("app/Sources/TermVaultCore/CoreBridge/Identifiers.swift", "install_tcc", True),
            ("app/Sources/TermVaultCore/Security/BiometricKeyStore.swift", "install_tcc", True),
            ("scripts/run-live-l3.sh", "live_harness", False),
        ]
        for path, expected_scope, expect_manual in cases:
            with self.subTest(path=path):
                result = harness.select_e2e_suite([path], diff_text_by_file={})
                self.assertTrue(result["needs_live_l3"])
                self.assertIn(expected_scope, result["live_l3_scopes"])
                self.assertEqual(result["live_l3_matched_files"], [path])
                self.assertEqual(result["live_l3_command"], "make e2e-l3-live")
                self.assertTrue(any(path in r for r in result["live_l3_reasons"]))
                if expect_manual:
                    self.assertTrue(result["manual_checks"])
                else:
                    self.assertEqual(result["manual_checks"], [])
                if path == "scripts/run-live-l3.sh":
                    self.assertEqual(result["suite"], "none")
                    self.assertEqual(result["l2_suite"], "none")

    def test_hunk_aware_files_distinguish_benign_vs_sensitive_hunks(self) -> None:
        benign_app_model = "app/Sources/TermVaultCore/AppModel.swift"
        res_benign = harness.select_e2e_suite(
            [benign_app_model],
            diff_text_by_file={benign_app_model: "@@ -100,3 +100,4 @@ func filteredEntries\n+ let filtered = entries.filter { !$0.inRecycleBin }"},
        )
        self.assertFalse(res_benign["needs_live_l3"])
        self.assertEqual(res_benign["live_l3_scopes"], [])

        res_header_hit = harness.select_e2e_suite(
            [benign_app_model],
            diff_text_by_file={benign_app_model: "@@ -870,5 +870,6 @@ func reactivateApp(pid: pid_t)\n+ let ok = true"},
        )
        self.assertTrue(res_header_hit["needs_live_l3"])
        self.assertEqual(res_header_hit["live_l3_scopes"], ["ghostty_hud"])

        res_policy_hit = harness.select_e2e_suite(
            [benign_app_model],
            diff_text_by_file={benign_app_model: "+ NSApp.setActivationPolicy(.accessory)"},
        )
        self.assertTrue(res_policy_hit["needs_live_l3"])
        self.assertEqual(res_policy_hit["live_l3_scopes"], ["panel_focus"])

        res_bio_hit = harness.select_e2e_suite(
            [benign_app_model],
            diff_text_by_file={benign_app_model: "+ try bioStore.enable()"},
        )
        self.assertTrue(res_bio_hit["needs_live_l3"])
        self.assertEqual(res_bio_hit["live_l3_scopes"], ["install_tcc"])
        self.assertTrue(res_bio_hit["manual_checks"])

        for real_sym, expected_scope in (
            ("+ let cfg = self.e2eConfig", "ghostty_hud"),
            ("+ guard allowsDirectInjection else { return }", "ghostty_hud"),
            ("@@ -500,2 +500,3 @@ func unlockWithTouchID()", "install_tcc"),
        ):
            with self.subTest(real_sym=real_sym):
                r = harness.select_e2e_suite([benign_app_model], diff_text_by_file={benign_app_model: real_sym})
                self.assertTrue(r["needs_live_l3"])
                self.assertEqual(r["live_l3_scopes"], [expected_scope])

        for fallback_path in (
            "app/Sources/TermVaultCore/AppModel.swift",
            "app/Sources/TermVaultCore/Terminal/SequenceExecutor.swift",
            "app/Sources/TermVaultCore/Terminal/TTYInspector.swift",
        ):
            with self.subTest(fallback_path=fallback_path):
                res_fb = harness.select_e2e_suite([fallback_path], diff_text_by_file=None)
                self.assertTrue(res_fb["needs_live_l3"])
                self.assertIn("ghostty_hud", res_fb["live_l3_scopes"])
                self.assertTrue(any("保守" in r for r in res_fb["live_l3_reasons"]))

        seq_path = "app/Sources/TermVaultCore/Terminal/SequenceExecutor.swift"
        self.assertFalse(
            harness.select_e2e_suite([seq_path], diff_text_by_file={seq_path: "+ let delayMs = 25"})["needs_live_l3"]
        )
        self.assertTrue(
            harness.select_e2e_suite(
                [seq_path],
                diff_text_by_file={seq_path: "@@ -28,3 +28,4 @@ public static func liveGhostty()\n+ let ok = true"},
            )["needs_live_l3"]
        )

        tty_path = "app/Sources/TermVaultCore/Terminal/TTYInspector.swift"
        self.assertFalse(
            harness.select_e2e_suite([tty_path], diff_text_by_file={tty_path: "+ let trimmed = line.trimmingCharacters(in: .whitespaces)"})["needs_live_l3"]
        )
        for tty_sym in (
            "+ let snap = TerminalAccessibilityReader.read()",
            "@@ -958,3 +958,4 @@ func inspectFrontmostTerminalForHUD()",
            "+ let fg = focusedGhostty",
        ):
            with self.subTest(tty_sym=tty_sym):
                self.assertTrue(
                    harness.select_e2e_suite([tty_path], diff_text_by_file={tty_path: tty_sym})["needs_live_l3"]
                )

        ui_path = "app/Sources/TermVaultCore/UI/AccessibleControls.swift"
        self.assertFalse(
            harness.select_e2e_suite([ui_path], diff_text_by_file={ui_path: "+ field.placeholderString = \"Search\""})["needs_live_l3"]
        )
        for ui_sym in (
            "+ window.level = E2ERuntimeConfig.backgroundWindowLevel",
            "+ final class BackgroundOrderingView: NSView {}",
        ):
            with self.subTest(ui_sym=ui_sym):
                ui_hit = harness.select_e2e_suite([ui_path], diff_text_by_file={ui_path: ui_sym})
                self.assertTrue(ui_hit["needs_live_l3"])
                self.assertEqual(ui_hit["live_l3_scopes"], ["panel_focus"])

        harness_path = "e2e/harness.py"
        self.assertFalse(
            harness.select_e2e_suite([harness_path], diff_text_by_file={harness_path: "+ # benign comment"})["needs_live_l3"]
        )
        for harness_sym in (
            "+ def _open_ghostty_window(cmd):",
            "+ res = subprocess.run([OSASCRIPT_BIN, '-e', 'return 1'])",
            "+ if manage_prod_app:",
        ):
            with self.subTest(harness_sym=harness_sym):
                h_hit = harness.select_e2e_suite([harness_path], diff_text_by_file={harness_path: harness_sym})
                self.assertTrue(h_hit["needs_live_l3"])
                self.assertEqual(h_hit["live_l3_scopes"], ["live_harness"])

    def test_collect_changed_diff_hunks_skips_git_when_no_hunk_files(self) -> None:
        with mock.patch.object(harness.subprocess, "run") as mock_run:
            result = harness.collect_changed_diff_hunks(["README.md", "core/internal/kdbx/store.go"])
        self.assertEqual(result, {})
        mock_run.assert_not_called()

    def test_collect_changed_diff_hunks_reads_only_headers_and_changed_lines(self) -> None:
        fake_diff = (
            "diff --git a/app/Sources/TermVaultCore/AppModel.swift b/app/Sources/TermVaultCore/AppModel.swift\n"
            "index 1111111..2222222 100644\n"
            "--- a/app/Sources/TermVaultCore/AppModel.swift\n"
            "+++ b/app/Sources/TermVaultCore/AppModel.swift\n"
            "@@ -100,4 +100,5 @@ func updateFilter()\n"
            " let x = GhosttyBridge.bundleIdentifier\n"
            "+let y = entries.count\n"
            "+ ++counter\n"
            "-let y = 0\n"
            " return y\n"
        )
        target = "app/Sources/TermVaultCore/AppModel.swift"
        seen_diff_cmds: list[list[str]] = []

        def fake_run(cmd: list[str], **_kwargs: object) -> mock.Mock:
            if cmd[:2] == ["git", "diff"]:
                seen_diff_cmds.append(cmd)
                if "--cached" not in cmd and "main...HEAD" not in cmd:
                    return mock.Mock(returncode=0, stdout=fake_diff, stderr="")
            return mock.Mock(returncode=0, stdout="", stderr="")

        with mock.patch.object(harness.subprocess, "run", side_effect=fake_run):
            hunks = harness.collect_changed_diff_hunks([target], base_ref="main")
        self.assertTrue(seen_diff_cmds)
        for cmd in seen_diff_cmds:
            self.assertIn("-U0", cmd)
            self.assertIn("--no-ext-diff", cmd)
        hunk_text = hunks[target]
        assert hunk_text is not None
        self.assertIn("@@ -100,4 +100,5 @@ func updateFilter()", hunk_text)
        self.assertIn("+let y = entries.count", hunk_text)
        self.assertIn("+ ++counter", hunk_text)
        self.assertIn("-let y = 0", hunk_text)
        self.assertNotIn("+++ b/", hunk_text)
        self.assertNotIn("GhosttyBridge", hunk_text)
        self.assertFalse(harness.select_e2e_suite([target], diff_text_by_file=hunks)["needs_live_l3"])

    def test_extract_diff_hunk_lines_ignores_file_headers_and_keeps_in_hunk_plus_minus(self) -> None:
        raw = (
            "diff --git a/foo.swift b/foo.swift\n"
            "--- a/foo.swift\n"
            "+++ b/foo.swift\n"
            "@@ -1,2 +1,2 @@ func demo()\n"
            "--- comment inside hunk\n"
            "+++ another line inside hunk\n"
            "diff --git a/bar.swift b/bar.swift\n"
            "--- a/bar.swift\n"
            "+++ b/bar.swift\n"
        )
        lines = harness._extract_diff_hunk_lines(raw)
        self.assertEqual(
            lines,
            [
                "@@ -1,2 +1,2 @@ func demo()",
                "--- comment inside hunk",
                "+++ another line inside hunk",
            ],
        )

    def test_collect_changed_diff_hunks_tracked_mode_only_and_git_error(self) -> None:
        target = "app/Sources/TermVaultCore/AppModel.swift"
        with tempfile.TemporaryDirectory(prefix="tv-mode.") as td:
            repo = Path(td)
            file_path = repo / target
            file_path.parent.mkdir(parents=True)
            file_path.write_text("GhosttyBridge.focusTerminal(id: \"1\")\n", encoding="utf-8")

            def fake_mode_only(cmd: list[str], **_kwargs: object) -> mock.Mock:
                if cmd[:3] == ["git", "ls-files", "--error-unmatch"]:
                    return mock.Mock(returncode=0, stdout=target, stderr="")
                return mock.Mock(returncode=0, stdout="", stderr="")

            with mock.patch.object(harness.subprocess, "run", side_effect=fake_mode_only):
                hunks = harness.collect_changed_diff_hunks([target], base_ref="", repo_root=repo)
            self.assertEqual(hunks[target], "")
            self.assertFalse(harness.select_e2e_suite([target], diff_text_by_file=hunks)["needs_live_l3"])

            def fake_git_err(cmd: list[str], **_kwargs: object) -> mock.Mock:
                if cmd[:3] == ["git", "ls-files", "--error-unmatch"]:
                    return mock.Mock(returncode=0, stdout=target, stderr="")
                return mock.Mock(returncode=128, stdout="", stderr="fatal: bad object")

            with mock.patch.object(harness.subprocess, "run", side_effect=fake_git_err):
                err_hunks = harness.collect_changed_diff_hunks([target], base_ref="main", repo_root=repo)
            self.assertIsNone(err_hunks[target])
            err_res = harness.select_e2e_suite([target], diff_text_by_file=err_hunks)
            self.assertTrue(err_res["needs_live_l3"])
            self.assertTrue(any("git diff 失败" in r for r in err_res["live_l3_reasons"]))

    def test_collect_changed_diff_hunks_reads_untracked_file(self) -> None:
        target = "app/Sources/TermVaultCore/AppModel.swift"
        with tempfile.TemporaryDirectory(prefix="tv-hunk.") as td:
            repo = Path(td)
            file_path = repo / target
            file_path.parent.mkdir(parents=True)
            file_path.write_text("GhosttyBridge.focusTerminal(id: \"1\")\n", encoding="utf-8")

            def fake_untracked(cmd: list[str], **_kwargs: object) -> mock.Mock:
                if cmd[:3] == ["git", "ls-files", "--error-unmatch"]:
                    return mock.Mock(returncode=1, stdout="", stderr="not tracked")
                return mock.Mock(returncode=0, stdout="", stderr="")

            with mock.patch.object(harness.subprocess, "run", side_effect=fake_untracked):
                hunks = harness.collect_changed_diff_hunks([target], base_ref="", repo_root=repo)
        self.assertIsNotNone(hunks[target])
        self.assertIn("GhosttyBridge", hunks[target] or "")

    def test_cmd_select_suite_text_and_json_output(self) -> None:
        files = ["app/Resources/Info.plist"]
        args_json = argparse.Namespace(base="main", files=files, format="json", no_diff_hunks=False)
        buf_json = io.StringIO()
        with redirect_stdout(buf_json):
            rc = harness.cmd_select_suite(args_json)
        self.assertEqual(rc, 0)
        payload = json.loads(buf_json.getvalue())
        self.assertTrue(payload["needs_live_l3"])
        self.assertEqual(payload["live_l3_scopes"], ["install_tcc"])
        self.assertEqual(payload["live_l3_command"], "make e2e-l3-live")
        self.assertTrue(payload["manual_checks"])

        args_text = argparse.Namespace(base="main", files=files, format="text", no_diff_hunks=False)
        buf_text = io.StringIO()
        with redirect_stdout(buf_text):
            rc = harness.cmd_select_suite(args_text)
        self.assertEqual(rc, 0)
        out = buf_text.getvalue()
        self.assertIn("NEEDS_LIVE_L3=true", out)
        self.assertIn("LIVE_L3_SCOPES=install_tcc", out)
        self.assertIn("LIVE_L3_MATCHED_FILES=app/Resources/Info.plist", out)
        self.assertIn("LIVE_L3_COMMAND=make e2e-l3-live", out)
        self.assertIn("LIVE_L3_REASON=", out)
        self.assertIn("MANUAL_CHECK=", out)


class TestProjectShortcutsAndLiveScript(unittest.TestCase):
    def test_run_live_l3_script_exists_executable_and_help(self) -> None:
        script = E2E_DIR.parent / "scripts" / "run-live-l3.sh"
        self.assertTrue(script.is_file(), "scripts/run-live-l3.sh must exist")
        self.assertTrue(os.access(script, os.X_OK), "scripts/run-live-l3.sh must be executable")
        syn = subprocess.run(["bash", "-n", str(script)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(syn.returncode, 0, syn.stderr)
        hlp = subprocess.run(["bash", str(script), "--help"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(hlp.returncode, 0, hlp.stderr)
        self.assertIn("--check-only", hlp.stdout)
        self.assertIn("--yes", hlp.stdout)
        self.assertIn("--build-verify", hlp.stdout)

        missing_base = subprocess.run(["bash", str(script), "--base"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(missing_base.returncode, 2)
        unknown_flag = subprocess.run(["bash", str(script), "--bogus"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(unknown_flag.returncode, 2)

    def test_orca_yaml_commands_valid_and_unique(self) -> None:
        orca_yaml = E2E_DIR.parent / "orca.yaml"
        self.assertTrue(orca_yaml.is_file(), "orca.yaml must exist")
        lines = orca_yaml.read_text(encoding="utf-8").splitlines()

        section = ""
        setup_cmd = ""
        commands: list[dict[str, str]] = []
        current: dict[str, str] | None = None
        for raw in lines:
            if not raw.strip() or raw.lstrip().startswith("#"):
                continue
            indent = len(raw) - len(raw.lstrip(" "))
            stripped = raw.strip()
            if indent == 0 and stripped.endswith(":"):
                section = stripped[:-1].strip()
                current = None
                continue
            if section == "scripts" and stripped.startswith("setup:"):
                setup_cmd = stripped.split(":", 1)[1].strip().strip("\"'")
            elif section == "commands":
                if stripped.startswith("- "):
                    current = {}
                    commands.append(current)
                    rest = stripped[2:].strip()
                    if ":" in rest:
                        k, v = rest.split(":", 1)
                        current[k.strip()] = v.strip().strip("\"'")
                elif current is not None and ":" in stripped:
                    k, v = stripped.split(":", 1)
                    current[k.strip()] = v.strip().strip("\"'")

        self.assertTrue(setup_cmd, "orca.yaml must keep scripts.setup")
        self.assertGreaterEqual(len(commands), 3, "orca.yaml must define project shortcut commands")
        seen_names: set[str] = set()
        for entry in commands:
            name = entry.get("name", "").strip()
            cmd = entry.get("command", "").strip()
            self.assertTrue(name, f"missing command name: {entry}")
            self.assertTrue(cmd, f"missing command value: {entry}")
            self.assertNotIn(name, seen_names, f"duplicate command name: {name}")
            seen_names.add(name)
        self.assertTrue(any("run-live-l3.sh" in c["command"] for c in commands))
        self.assertTrue(any("--check-only" in c["command"] for c in commands))


class TestVaultcoreWrapperSandbox(unittest.TestCase):
    def test_vault_create_blocks_outside_sandbox_and_forwards_inside(self) -> None:
        wrapper = E2E_DIR / "vaultcore_wrapper.py"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data_dir = root / "data"
            sandbox_dir = root / "sandbox"
            outside_dir = root / "outside"
            sandbox_dir.mkdir(parents=True)
            outside_dir.mkdir(parents=True)
            vault_path = sandbox_dir / "fixture.kdbx"
            fake_core = root / "fake_core.py"
            fake_core.write_text(
                "\n".join(
                    [
                        "#!/usr/bin/env python3",
                        "import json, sys",
                        "for line in sys.stdin:",
                        "    msg = json.loads(line)",
                        "    req_id = msg.get('id')",
                        "    method = msg.get('method')",
                        "    if req_id is None:",
                        "        continue",
                        "    resp = {'id': req_id, 'result': {'echoed_method': method, 'path': (msg.get('params') or {}).get('path', '')}}",
                        "    sys.stdout.write(json.dumps(resp) + '\\n')",
                        "    sys.stdout.flush()",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            os.chmod(fake_core, 0o755)

            env = os.environ.copy()
            env.update(
                {
                    "TERMVAULT_E2E_CORE_BIN": str(fake_core),
                    "TERMVAULT_E2E_DATA_DIR": str(data_dir),
                    "TERMVAULT_E2E_VAULT_PATH": str(vault_path),
                    "TERMVAULT_E2E_RUN_ID": "unit-test-run",
                    "TERMVAULT_E2E_AUTO_UNLOCK": "0",
                }
            )
            requests = [
                json.dumps({"id": 1, "method": "vault.create", "params": {"path": str(outside_dir / "escape.kdbx")}}),
                json.dumps({"id": 2, "method": "vault.create", "params": {"path": str(sandbox_dir / "new.kdbx")}}),
                json.dumps({"id": 3, "method": "vault.create", "params": {"path": " " + str(outside_dir / "space.kdbx")}}),
                json.dumps({"id": 4, "method": "vault.create", "params": {"path": 12345}}),
                json.dumps({"id": 5, "method": "vault.create", "params": {"path": str(sandbox_dir / "new2.kdbx"), "keyFilePath": str(outside_dir / "secret.keyx")}}),
                json.dumps({"id": 6, "method": "vault.open", "params": {"path": str(vault_path), "keyFilePath": str(outside_dir / "secret.keyx")}}),
            ]
            proc = subprocess.run(
                [sys.executable, "-B", str(wrapper), "--data-dir", str(data_dir)],
                input="\n".join(requests) + "\n",
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
                cwd=str(sandbox_dir),
                timeout=10,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            responses = {json.loads(line)["id"]: json.loads(line) for line in proc.stdout.splitlines() if line.strip()}
            for blocked_id in (1, 3, 4, 5, 6):
                self.assertIn(blocked_id, responses)
                self.assertEqual(responses[blocked_id].get("error", {}).get("code"), -32099, responses[blocked_id])
            self.assertIn(2, responses)
            self.assertEqual(
                responses[2].get("result", {}).get("echoed_method"),
                "vault.create",
                responses[2],
            )
            self.assertEqual(
                responses[2].get("result", {}).get("path"),
                str(sandbox_dir / "new.kdbx"),
                responses[2],
            )

    def test_cli_auth_catalog_and_sandbox_binding(self) -> None:
        catalog = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        by_id = {c["id"]: c for c in catalog["cases"]}
        self.assertEqual(by_id["window_settings_and_backup"]["verify"].get("expect_cli_policy"), "always")
        self.assertEqual(by_id["window_settings_and_backup"]["verify"]["expect_defaults"].get("tv.cliPolicy"), "always")
        self.assertIn("window_cli_auth_deny", by_id)
        self.assertIn("window_cli_auth_approve", by_id)
        self.assertEqual(by_id["window_cli_auth_deny"]["trigger"], "window_cli_get_deny")
        self.assertEqual(by_id["window_cli_auth_approve"]["trigger"], "window_cli_get_approve")

        with tempfile.TemporaryDirectory(prefix="tv-cli-bind.") as td:
            run_dir = Path(td) / "tv-e2e.clibind"
            run_dir.mkdir()
            my_uid = os.getuid()
            sock = f"{run_dir.resolve()}/data/cli.sock"

            def fake_ps(cmd, *_args, **_kwargs):
                if cmd[-1] == "uid=,comm=":
                    return mock.Mock(returncode=0, stdout=f"{my_uid} /usr/bin/python3\n", stderr="")
                return mock.Mock(
                    returncode=0,
                    stdout=f"/usr/bin/python3 -B -c helper /repo/core/bin/tv {sock} bastion-totp out.json\n",
                    stderr="",
                )

            with mock.patch.object(harness.subprocess, "run", side_effect=fake_ps):
                self.assertTrue(harness._process_belongs_to_sandbox(888, run_dir, "cli-auth-probe"))


if __name__ == "__main__":
    unittest.main()

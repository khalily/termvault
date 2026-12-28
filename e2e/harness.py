#!/usr/bin/env python3
"""TermVault isolated E2E test harness (stdlib Python 3 only).

Subcommands:
  prepare      Build isolated fixtures, loopback KDC/SSH, and optional TermVault E2E.app
  probe        Run headless L2 PTY auth probes and vaultcore JSON-RPC verification
  headless     Run prepare --no-app -> probe -> cleanup
  launch-app   Start TermVault E2E.app with 6-layer isolation
  trigger      Trigger one catalog test case in Ghostty (auto/applescript/manual)
  verify       Assert marker file, optional klist, log evidence, and zero secret leaks
  preflight    Validate Python/Swift syntax, catalog, read-only probes, and orphan sandboxes
  select-suite Route changed files to none/terminal_hud/app_window/all
  cleanup      Stop all processes, close E2E Ghostty window, clear prefs and temp dir
"""

from __future__ import annotations

import argparse
import base64
import errno
import fcntl
import hashlib
import hmac
import json
import os
import plistlib
import pty
import re
import select
import selectors
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time
import uuid
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
CATALOG_PATH = SCRIPT_DIR / "cases" / "catalog.json"
CORE_DIR = REPO_ROOT / "core"
APP_DIR = REPO_ROOT / "app"

E2E_BUNDLE_ID = "io.termvault.app.e2e"
E2E_APP_NAME = "TermVault E2E"
PROD_BUNDLE_ID = "io.termvault.app"
KDC_BIN = "/System/Library/PrivateFrameworks/Heimdal.framework/Helpers/kdc"
KADMIN_BIN = "/usr/sbin/kadmin"
KINIT_BIN = "/usr/bin/kinit"
KLIST_BIN = "/usr/bin/klist"
SSH_BIN = "/usr/bin/ssh"
OSASCRIPT_BIN = "/usr/bin/osascript"
TMUX_SESSION = "e2e"

sys.path.insert(0, str(SCRIPT_DIR))
from synthetic import (  # noqa: E402
    assert_no_secret_leaks,
    derive_secret,
    find_executable,
    pick_free_port,
    wait_for_tcp,
)


def load_catalog() -> Dict[str, Any]:
    return json.loads(CATALOG_PATH.read_text(encoding="utf-8"))


def get_case(case_id: str) -> Dict[str, Any]:
    for item in load_catalog()["cases"]:
        if item["id"] == case_id:
            return item
    raise SystemExit(f"[harness] unknown case id: {case_id}")


def load_manifest(run_dir: Path) -> Dict[str, Any]:
    return json.loads((run_dir / "manifest.json").read_text(encoding="utf-8"))


def save_manifest(run_dir: Path, manifest: Dict[str, Any]) -> None:
    manifest["updated_at"] = time.time()
    tmp = run_dir / "manifest.json.tmp"
    tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    tmp.replace(run_dir / "manifest.json")


def all_derived_secrets(run_id: str) -> List[str]:
    catalog = load_catalog()
    labels = ["master"]
    for item in catalog.get("fixture_entries", []):
        if item.get("secret_label"):
            labels.append(item["secret_label"])
    for case in catalog["cases"]:
        entry = case.get("entry")
        if entry and entry.get("secret_label"):
            labels.append(entry["secret_label"])
    return [derive_secret(run_id, label) for label in sorted(set(labels))]


def _normalize_entry_spec(item: Dict[str, Any], run_id: str) -> Dict[str, Any]:
    spec: Dict[str, Any] = {
        "title": item["title"],
        "username": item.get("username", ""),
        "url": item.get("url", ""),
        "tags": item.get("tags", []),
        "notes": item.get("notes", ""),
        "favorite": bool(item.get("favorite", False)),
        "inRecycleBin": bool(item.get("in_recycle_bin", False)),
    }
    if item.get("secret_label"):
        spec["password"] = derive_secret(run_id, item["secret_label"])
    elif item.get("password"):
        spec["password"] = item["password"]
    if item.get("otp"):
        spec["otp"] = item["otp"]
    if item.get("auto_type_sequence"):
        spec["autoTypeSequence"] = item["auto_type_sequence"]
    if item.get("ssh_key"):
        spec["sshKey"] = item["ssh_key"]
    return spec


def _swift_check_screen_source() -> str:
    return (
        "import CoreGraphics; import Foundation; "
        "let d = (CGSessionCopyCurrentDictionary() as? [String: Any]) ?? [:]; "
        "let locked = (d[\"CGSSessionScreenIsLocked\"] as? NSNumber)?.boolValue ?? false; "
        "print(locked ? \"LOCKED\" : \"UNLOCKED\")"
    )


def _swift_write_clipboard_source(concealed: bool) -> str:
    concealed_literal = "true" if concealed else "false"
    return (
        "import AppKit; import Foundation; "
        "let data = FileHandle.standardInput.readDataToEndOfFile(); "
        "let text = String(data: data, encoding: .utf8) ?? \"\"; "
        f"let concealed = {concealed_literal}; "
        "let pb = NSPasteboard.general; pb.clearContents(); "
        "let item = NSPasteboardItem(); "
        "item.setString(text, forType: .string); "
        "if concealed { "
        "  item.setString(\"\", forType: NSPasteboard.PasteboardType(\"org.nspasteboard.ConcealedType\")); "
        "  item.setString(\"\", forType: NSPasteboard.PasteboardType(\"org.nspasteboard.TransientType\")); "
        "  item.setString(\"\", forType: NSPasteboard.PasteboardType(\"org.nspasteboard.AutoGeneratedType\")); "
        "}; "
        "pb.writeObjects([item])"
    )


def _swift_read_clipboard_source() -> str:
    return (
        "import AppKit; import Foundation; "
        "let pb = NSPasteboard.general; "
        "let text = pb.string(forType: .string) ?? \"\"; "
        "let types = (pb.pasteboardItems?.first?.types ?? []).map { $0.rawValue }; "
        "let obj: [String: Any] = [\"text\": text, \"types\": types]; "
        "let out = try! JSONSerialization.data(withJSONObject: obj); "
        "FileHandle.standardOutput.write(out)"
    )


def _swift_clear_clipboard_source() -> str:
    return "import AppKit; NSPasteboard.general.clearContents()"


def _swift_activate_app_source(pid: int) -> str:
    return (
        "import AppKit; "
        f"guard let app = NSRunningApplication(processIdentifier: {int(pid)}) else {{ print(\"MISSING\"); exit(0) }}; "
        "let ok = app.activate(); "
        "print(ok ? \"OK\" : \"FAIL\")"
    )


def _swift_count_visible_app_windows_source(pid: int) -> str:
    return (
        "import CoreGraphics; import Foundation; "
        f"let targetPID = {int(pid)}; "
        "let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []; "
        "let count = list.filter { info in "
        "guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue, owner == targetPID else { return false }; "
        "let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0; "
        "let bounds = (info[kCGWindowBounds as String] as? [String: Any]) ?? [:]; "
        "let width = (bounds[\"Width\"] as? NSNumber)?.doubleValue ?? 0; "
        "let height = (bounds[\"Height\"] as? NSNumber)?.doubleValue ?? 0; "
        "return layer < 20 && width >= 200 && height >= 120 "
        "}.count; "
        "print(count)"
    )


def _swift_inspect_onscreen_windows_source(pid: int, compare_bundle_id: str = "") -> str:
    escaped_bundle = compare_bundle_id.replace("\\", "\\\\").replace('"', '\\"')
    return (
        "import AppKit; import CoreGraphics; import Foundation; "
        f"let targetPID = {int(pid)}; "
        f"let compareBundle = \"{escaped_bundle}\"; "
        "let comparePIDs = Set(compareBundle.isEmpty ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: compareBundle).map { Int($0.processIdentifier) }); "
        "let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []; "
        "var windows: [[String: Any]] = []; "
        "var targetMainIdx: Int? = nil; "
        "var minTargetZ: Int? = nil; "
        "var compareNormalIdx: Int? = nil; "
        "for (idx, info) in list.enumerated() { "
        "  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue ?? -1; "
        "  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0; "
        "  let bounds = (info[kCGWindowBounds as String] as? [String: Any]) ?? [:]; "
        "  let width = (bounds[\"Width\"] as? NSNumber)?.doubleValue ?? 0; "
        "  let height = (bounds[\"Height\"] as? NSNumber)?.doubleValue ?? 0; "
        "  if layer == 0 && width >= 200 && height >= 120 && comparePIDs.contains(owner) && compareNormalIdx == nil { "
        "    compareNormalIdx = idx; "
        "  }; "
        "  if owner == targetPID && layer < 20 && width >= 200 && height >= 120 { "
        "    if minTargetZ == nil { minTargetZ = idx }; "
        "    let isMain = (layer <= 0 && width >= 800 && height >= 500); "
        "    let isHUD = ((layer > 0 && width >= 500 && height >= 300) || (layer <= 0 && !isMain && width >= 500 && height >= 300)); "
        "    if isMain && targetMainIdx == nil { targetMainIdx = idx }; "
        "    windows.append([\"zIndex\": idx, \"layer\": layer, \"width\": width, \"height\": height, \"isMain\": isMain, \"isHUD\": isHUD]); "
        "  }; "
        "}; "
        "let payload: [String: Any] = [\"pid\": targetPID, \"windows\": windows, \"main_window_count\": windows.filter { ($0[\"isMain\"] as? Bool) == true }.count, \"hud_window_count\": windows.filter { ($0[\"isHUD\"] as? Bool) == true }.count, \"panel_window_count\": windows.filter { let l = ($0[\"layer\"] as? Int) ?? 0; let m = ($0[\"isMain\"] as? Bool) == true; let w = ($0[\"width\"] as? Double) ?? 0; let h = ($0[\"height\"] as? Double) ?? 0; return l > 0 || (l <= 0 && !m && w >= 350 && h >= 200) }.count, \"target_main_z\": targetMainIdx ?? NSNull(), \"min_target_z\": minTargetZ ?? NSNull(), \"compare_normal_z\": compareNormalIdx ?? NSNull()]; "
        "let data = try! JSONSerialization.data(withJSONObject: payload); "
        "FileHandle.standardOutput.write(data)"
    )


def _swift_has_visible_app_window_source(pid: int) -> str:
    return (
        "import CoreGraphics; import Foundation; "
        f"let targetPID = {int(pid)}; "
        "let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []; "
        "let found = list.contains { info in "
        "guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.intValue, owner == targetPID else { return false }; "
        "let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0; "
        "let bounds = (info[kCGWindowBounds as String] as? [String: Any]) ?? [:]; "
        "let width = (bounds[\"Width\"] as? NSNumber)?.doubleValue ?? 0; "
        "let height = (bounds[\"Height\"] as? NSNumber)?.doubleValue ?? 0; "
        "return layer < 20 && width >= 200 && height >= 120 "
        "}; "
        "print(found ? \"VISIBLE\" : \"NONE\")"
    )


def _swift_frontmost_bundle_id_source() -> str:
    return "import AppKit; print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? \"\")"


def all_inline_swift_sources() -> Dict[str, str]:
    """Return every inline Swift snippet used by this harness for syntax preflight checks."""
    return {
        "check_screen": _swift_check_screen_source(),
        "write_clipboard_true": _swift_write_clipboard_source(True),
        "write_clipboard_false": _swift_write_clipboard_source(False),
        "read_clipboard": _swift_read_clipboard_source(),
        "clear_clipboard": _swift_clear_clipboard_source(),
        "activate_app": _swift_activate_app_source(0),
        "count_visible_app_windows": _swift_count_visible_app_windows_source(0),
        "inspect_onscreen_windows": _swift_inspect_onscreen_windows_source(0, "com.mitchellh.ghostty"),
        "has_visible_app_window": _swift_has_visible_app_window_source(0),
        "frontmost_bundle_id": _swift_frontmost_bundle_id_source(),
    }


def _is_screen_locked() -> bool:
    script = _swift_check_screen_source()
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        raise RuntimeError(f"screen lock check failed: {res.stderr.strip()}")
    return "LOCKED" in res.stdout.strip().splitlines()


def cmd_check_screen(_args: argparse.Namespace) -> int:
    locked = _is_screen_locked()
    if locked:
        print("SCREEN_LOCKED=true")
        return 4
    print("SCREEN_LOCKED=false")
    return 0


def _write_clipboard(text: str, concealed: bool) -> None:
    script = _swift_write_clipboard_source(concealed)
    subprocess.run(
        ["/usr/bin/swift", "-e", script],
        input=text.encode("utf-8"),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        check=True,
        timeout=10,
    )


def _read_clipboard() -> Tuple[str, List[str]]:
    script = _swift_read_clipboard_source()
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=10,
    )
    data = json.loads(res.stdout.decode("utf-8"))
    return str(data.get("text", "")), list(data.get("types", []))


def _clear_clipboard() -> None:
    script = _swift_clear_clipboard_source()
    subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        check=True,
        timeout=10,
    )


def _generate_rfc6238_totp(secret_b32: str, step_offset: int = 0, period: int = 30) -> str:
    padded = secret_b32.upper().replace(" ", "")
    padding = (-len(padded)) % 8
    key = base64.b32decode(padded + ("=" * padding))
    counter = int(time.time() // period) + step_offset
    msg = struct.pack(">Q", counter)
    digest = hmac.new(key, msg, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = (struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF) % 1_000_000
    return f"{code:06d}"


def _stage_ephemeral_ssh_key(run_dir: Path, manifest: Dict[str, Any]) -> str:
    fixture_bin = manifest.get("fixture_bin") or str(CORE_DIR / "bin" / "tv-e2e-fixture")
    tmp_key = run_dir / f".tmp-ephemeral-{uuid.uuid4().hex}.pem"
    try:
        res = run_checked([fixture_bin, "generate-ephemeral-key", "--output", str(tmp_key)])
        line = res.stdout.decode("utf-8").strip()
        if not line.startswith("EPHEMERAL_KEY_READY "):
            raise RuntimeError(f"unexpected generate-ephemeral-key output: {line}")
        fingerprint = line.split(" ", 1)[1].strip()
        pem_text = tmp_key.read_text(encoding="utf-8")
        _write_clipboard(pem_text, concealed=True)
    finally:
        tmp_key.unlink(missing_ok=True)
    fp_file = run_dir / "ephemeral_ssh_key.fp"
    fp_file.write_text(fingerprint + "\n", encoding="utf-8")
    os.chmod(fp_file, 0o600)
    return fingerprint


def cmd_stage_clipboard(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    if args.kind == "clear":
        _clear_clipboard()
        print("STAGED=clear")
        return 0
    if args.kind == "master":
        _write_clipboard(derive_secret(manifest["run_id"], "master"), concealed=True)
        print("STAGED=master concealed=true")
        return 0
    if args.kind == "ephemeral_ssh_key":
        fp = _stage_ephemeral_ssh_key(run_dir, manifest)
        print(f"STAGED=ephemeral_ssh_key concealed=true fingerprint={fp}")
        return 0
    raise SystemExit(f"[stage-clipboard] unsupported kind: {args.kind}")


def run_checked(
    cmd: List[str],
    *,
    cwd: Optional[Path] = None,
    env: Optional[Dict[str, str]] = None,
    input_bytes: Optional[bytes] = None,
    timeout: int = 120,
) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=env,
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=True,
    )


def build_core_binaries() -> Tuple[Path, Path, Path]:
    bin_dir = CORE_DIR / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    vaultcore = bin_dir / "vaultcore"
    fixture_bin = bin_dir / "tv-e2e-fixture"
    tv_bin = bin_dir / "tv"
    run_checked(["go", "build", "-o", str(vaultcore), "./cmd/vaultcore"], cwd=CORE_DIR)
    run_checked(["go", "build", "-o", str(fixture_bin), "./cmd/tv-e2e-fixture"], cwd=CORE_DIR)
    run_checked(["go", "build", "-o", str(tv_bin), "./cmd/tv"], cwd=CORE_DIR)
    run_checked(
        ["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", f"{PROD_BUNDLE_ID}.cli", str(tv_bin)]
    )
    run_checked(["/usr/bin/codesign", "--verify", "--strict", str(tv_bin)])
    return vaultcore, fixture_bin, tv_bin


def build_e2e_app(run_dir: Path, vaultcore_bin: Path, release: bool) -> Path:
    cfg = "release" if release else "debug"
    build_args = ["swift", "build"]
    if release:
        build_args.extend(["-c", "release"])
    run_checked(build_args, cwd=APP_DIR, timeout=300)
    bin_path_res = run_checked(build_args + ["--show-bin-path"], cwd=APP_DIR)
    swift_bin = Path(bin_path_res.stdout.decode("utf-8").strip()) / "TermVault"
    if not swift_bin.is_file():
        raise RuntimeError(f"built Swift binary not found: {swift_bin}")

    app_bundle = run_dir / f"{E2E_APP_NAME}.app"
    macos_dir = app_bundle / "Contents" / "MacOS"
    helpers_dir = app_bundle / "Contents" / "Helpers"
    resources_dir = app_bundle / "Contents" / "Resources"
    for d in (macos_dir, helpers_dir, resources_dir):
        d.mkdir(parents=True, exist_ok=True)

    shutil.copy2(swift_bin, macos_dir / "TermVault")
    shutil.copy2(vaultcore_bin, helpers_dir / "vaultcore")
    shutil.copy2(APP_DIR / "Resources" / "Info.plist", app_bundle / "Contents" / "Info.plist")
    icon_file = APP_DIR / "Resources" / "AppIcon.icns"
    if icon_file.is_file():
        shutil.copy2(icon_file, resources_dir / "AppIcon.icns")
    os.chmod(macos_dir / "TermVault", 0o755)
    os.chmod(helpers_dir / "vaultcore", 0o755)

    plist = app_bundle / "Contents" / "Info.plist"
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleIdentifier", "-string", E2E_BUNDLE_ID, str(plist)])
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleName", "-string", E2E_APP_NAME, str(plist)])
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleDisplayName", "-string", E2E_APP_NAME, str(plist)])
    run_checked(["/usr/bin/plutil", "-replace", "LSUIElement", "-bool", "true", str(plist)])

    run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(helpers_dir / "vaultcore")])
    run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(app_bundle)])
    run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app_bundle)])
    print(f"[prepare] built isolated {cfg} app bundle: {app_bundle}")
    return app_bundle


def create_synthetic_vault(run_dir: Path, run_id: str, fixture_bin: Path) -> Path:
    vault_path = run_dir / "fixture.kdbx"
    catalog = load_catalog()
    entries = []
    for item in catalog.get("fixture_entries", []):
        entries.append(_normalize_entry_spec(item, run_id))
    for case in catalog["cases"]:
        entry = case.get("entry")
        if not entry:
            continue
        entries.append(_normalize_entry_spec(entry, run_id))
    spec = {
        "databaseName": "TermVaultE2E",
        "masterPassword": derive_secret(run_id, "master"),
        "entries": entries,
    }
    res = run_checked(
        [str(fixture_bin), "create-vault", "--output", str(vault_path)],
        input_bytes=json.dumps(spec).encode("utf-8"),
    )
    print(f"[prepare] {res.stdout.decode('utf-8').strip()}")
    return vault_path


def _kadmin_add_principal_pty(cmd: List[str], password: str, timeout: float = 15.0) -> None:
    """Create a Kerberos principal via PTY so the synthetic password never enters argv."""
    pw_bytes = (password + "\n").encode("utf-8")
    child, fd = pty.fork()
    if child == 0:
        os.execv(cmd[0], cmd)
    buf = bytearray()
    sent = 0
    deadline = time.monotonic() + timeout
    try:
        while time.monotonic() < deadline:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], min(0.5, remaining))[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError as err:
                if err.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            buf.extend(chunk)
            low = buf.lower()
            if sent == 0 and b"password:" in low:
                os.write(fd, pw_bytes)
                sent = 1
            elif sent == 1 and b"verify password" in low:
                os.write(fd, pw_bytes)
                sent = 2
        else:
            os.kill(child, signal.SIGTERM)
            raise TimeoutError("kadmin add principal timed out waiting for password prompts")
    finally:
        os.close(fd)
        _, wait_status = os.waitpid(child, 0)
    exit_code = os.waitstatus_to_exitcode(wait_status)
    if exit_code != 0 or sent != 2:
        scrubbed = buf.decode("utf-8", errors="replace").replace(password, "[synthetic-secret]")
        raise RuntimeError(f"kadmin add failed (exit={exit_code}, sent={sent}): {scrubbed}")


def start_loopback_kdc(run_dir: Path, run_id: str) -> Tuple[int, int]:
    if not os.path.isfile(KDC_BIN) or not os.path.isfile(KADMIN_BIN):
        raise RuntimeError("macOS Heimdal kdc/kadmin binaries not found")

    port = pick_free_port()
    krb5_conf = run_dir / "krb5.conf"
    krb5_conf.write_text(
        "\n".join(
            [
                "[libdefaults]",
                " default_realm = EXAMPLE.COM",
                " dns_lookup_kdc = false",
                " dns_lookup_realm = false",
                " dns_canonicalize_hostname = false",
                " rdns = false",
                " udp_preference_limit = 1",
                "",
                "[realms]",
                " EXAMPLE.COM = {",
                f"  kdc = tcp/127.0.0.1:{port}",
                " }",
                "",
                "[kdc]",
                " database = {",
                "  realm = EXAMPLE.COM",
                f"  dbname = {run_dir / 'principal'}",
                f"  mkey_file = {run_dir / 'mkey'}",
                f"  log_file = {run_dir / 'kadm.log'}",
                f"  acl_file = {run_dir / 'kadm.acl'}",
                " }",
                "",
            ]
        ),
        encoding="utf-8",
    )
    (run_dir / "kadm.acl").write_text("", encoding="utf-8")

    kadmin_base = [
        KADMIN_BIN,
        "-l",
        "-c",
        str(krb5_conf),
        "-k",
        str(run_dir / "mkey"),
        "-r",
        "EXAMPLE.COM",
    ]
    run_checked(
        kadmin_base
        + [
            "init",
            "--realm-max-ticket-life=1h",
            "--realm-max-renewable-life=1h",
            "EXAMPLE.COM",
        ],
        input_bytes=b"\n\n",
    )
    kinit_pw = derive_secret(run_id, "kinit")
    _kadmin_add_principal_pty(
        kadmin_base
        + [
            "add",
            "--max-ticket-life=1h",
            "--max-renewable-life=1h",
            "--expiration-time=never",
            "--pw-expiration-time=never",
            "--attributes=",
            "--policy=default",
            "alice@EXAMPLE.COM",
        ],
        kinit_pw,
    )

    kdc_log = open(run_dir / "kdc.log", "ab")
    try:
        proc = subprocess.Popen(
            [
                KDC_BIN,
                "-c",
                str(krb5_conf),
                "--no-sandbox",
                "--listen-on-network",
                "--addresses=127.0.0.1",
                f"--ports={port}/tcp",
            ],
            stdin=subprocess.DEVNULL,
            stdout=kdc_log,
            stderr=kdc_log,
            start_new_session=True,
        )
    finally:
        kdc_log.close()

    if not wait_for_tcp("127.0.0.1", port, timeout=10.0):
        _kill_pid(proc.pid, "kdc")
        raise RuntimeError(f"loopback KDC failed to listen on 127.0.0.1:{port}")
    print(f"[prepare] started loopback KDC pid={proc.pid} port={port}")
    return port, proc.pid


def start_loopback_ssh(run_dir: Path, run_id: str, fixture_bin: Path) -> Tuple[int, int]:
    remote_kinit_pem = run_dir / "remote_kinit.pem"
    remote_kinit_pub = run_dir / "remote_kinit.pub"
    run_checked(
        [
            str(fixture_bin),
            "generate-ephemeral-key",
            "--output",
            str(remote_kinit_pem),
            "--comment",
            "remote-kinit@example.com",
        ]
    )
    os.chmod(remote_kinit_pem, 0o600)
    pub_res = run_checked(["/usr/bin/ssh-keygen", "-y", "-f", str(remote_kinit_pem)])
    remote_kinit_pub.write_bytes(pub_res.stdout)
    os.chmod(remote_kinit_pub, 0o600)

    ready_file = run_dir / "ssh-server.ready"
    log_file = open(run_dir / "ssh-server.log", "ab")
    try:
        proc = subprocess.Popen(
            [
                str(fixture_bin),
                "ssh-server",
                "--listen",
                "127.0.0.1:0",
                "--user",
                "alice",
                "--ready-file",
                str(ready_file),
                "--remote-kinit-user",
                "remote-kinit",
                "--remote-kinit-authorized-key-file",
                str(remote_kinit_pub),
                "--remote-kinit-password-stdin",
            ],
            stdin=subprocess.PIPE,
            stdout=log_file,
            stderr=log_file,
            start_new_session=True,
        )
    finally:
        log_file.close()

    assert proc.stdin is not None
    ecs_pw = derive_secret(run_id, "ecs")
    kinit_pw = derive_secret(run_id, "kinit")
    proc.stdin.write((ecs_pw + "\n" + kinit_pw + "\n").encode("utf-8"))
    proc.stdin.close()

    deadline = time.monotonic() + 10.0
    ready_line = ""
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"ssh-server exited early with status {proc.returncode}")
        if ready_file.is_file():
            content = ready_file.read_text(encoding="utf-8").strip()
            if content.startswith("SSH_FIXTURE_READY "):
                ready_line = content
                break
        time.sleep(0.05)
    if not ready_line:
        raise RuntimeError("ssh-server did not publish ready file in time")

    parts = ready_line.split(" ", 2)
    if len(parts) != 3:
        raise RuntimeError(f"unexpected ssh-server ready line: {ready_line}")
    port = int(parts[1])
    host_key = parts[2].strip()

    known_hosts = run_dir / "known_hosts"
    known_hosts.write_text(f"[127.0.0.1]:{port} {host_key}\n", encoding="utf-8")
    os.chmod(known_hosts, 0o600)

    ssh_config = run_dir / "ssh_config"
    ssh_config.write_text(
        "\n".join(
            [
                "Host ecs",
                "    HostName 127.0.0.1",
                f"    Port {port}",
                "    User alice",
                "    IdentityAgent none",
                "    IdentitiesOnly yes",
                "    PubkeyAuthentication no",
                "    KbdInteractiveAuthentication no",
                "    PreferredAuthentications password",
                "    NumberOfPasswordPrompts 1",
                "    ConnectTimeout 5",
                f"    UserKnownHostsFile {known_hosts}",
                "    GlobalKnownHostsFile /dev/null",
                "    StrictHostKeyChecking yes",
                "    RemoteCommand termvault-smoke",
                "",
                "Host remote-kinit",
                "    HostName 127.0.0.1",
                f"    Port {port}",
                "    User remote-kinit",
                "    IdentityAgent none",
                "    IdentitiesOnly yes",
                f"    IdentityFile {remote_kinit_pem}",
                "    PubkeyAuthentication yes",
                "    PasswordAuthentication no",
                "    KbdInteractiveAuthentication no",
                "    PreferredAuthentications publickey",
                "    RequestTTY force",
                "    ConnectTimeout 5",
                f"    UserKnownHostsFile {known_hosts}",
                "    GlobalKnownHostsFile /dev/null",
                "    StrictHostKeyChecking yes",
                "",
            ]
        ),
        encoding="utf-8",
    )
    os.chmod(ssh_config, 0o600)

    print(f"[prepare] started loopback SSH server pid={proc.pid} port={port}")
    return port, proc.pid


def write_helper_scripts(run_dir: Path) -> None:
    smoke_sh = run_dir / "smoke.sh"
    smoke_sh.write_text(
        "\n".join(
            [
                "#!/bin/bash",
                "set -euo pipefail",
                f'root="{run_dir}"',
                "export LC_ALL=C",
                'case "${1:-}" in',
                "  kinit)",
                f'    /usr/bin/env "KRB5_CONFIG=$root/krb5.conf" "{KINIT_BIN}" --no-change-default -c "FILE:$root/kinit.ccache" alice@EXAMPLE.COM',
                f'    "{KLIST_BIN}" -c "FILE:$root/kinit.ccache" >/dev/null',
                '    /usr/bin/touch "$root/kinit.ok"',
                '    echo "TERMVAULT_KINIT_OK"',
                "    ;;",
                "  direct_kinit)",
                f'    /usr/bin/env "KRB5_CONFIG=$root/krb5.conf" "{KINIT_BIN}" --no-change-default -c "FILE:$root/direct_kinit.ccache" alice@EXAMPLE.COM',
                f'    "{KLIST_BIN}" -c "FILE:$root/direct_kinit.ccache" >/dev/null',
                '    /usr/bin/touch "$root/direct_kinit.ok"',
                '    echo "TERMVAULT_KINIT_OK"',
                "    ;;",
                "  ssh)",
                f'    "{SSH_BIN}" -F "$root/ssh_config" ecs',
                '    /usr/bin/touch "$root/ssh.ok"',
                "    ;;",
                "  direct_ssh_remote_kinit)",
                f'    "{SSH_BIN}" -F "$root/ssh_config" remote-kinit',
                '    /usr/bin/touch "$root/direct_ssh_remote_kinit.ok"',
                "    ;;",
                "  plain)",
                "    /bin/stty icanon echo 2>/dev/null || true",
                '    /usr/bin/touch "$root/plain.ok"',
                '    echo "TERMVAULT_PLAIN_READY"',
                "    /bin/sleep 4",
                "    ;;",
                "  *)",
                '    echo "Usage: smoke.sh {kinit|direct_kinit|ssh|direct_ssh_remote_kinit|plain}" >&2',
                "    exit 2",
                "    ;;",
                "esac",
                "",
            ]
        ),
        encoding="utf-8",
    )
    os.chmod(smoke_sh, 0o700)

    wrapper_sh = run_dir / "vaultcore-wrapper"
    wrapper_sh.write_text(
        "\n".join(
            [
                "#!/bin/bash",
                "set -euo pipefail",
                f'exec /usr/bin/python3 -B "{SCRIPT_DIR / "vaultcore_wrapper.py"}" "$@"',
                "",
            ]
        ),
        encoding="utf-8",
    )
    os.chmod(wrapper_sh, 0o700)

    tmux_bin = find_executable("tmux")
    if tmux_bin:
        attach_sh = run_dir / "attach-tmux.sh"
        attach_sh.write_text(
            "\n".join(
                [
                    "#!/bin/bash",
                    "set -euo pipefail",
                    "unset TMUX TMUX_PANE",
                    f'export TMUX_TMPDIR="{run_dir / "tmux-tmp"}"',
                    f'exec "{tmux_bin}" attach-session -t {TMUX_SESSION}',
                    "",
                ]
            ),
            encoding="utf-8",
        )
        os.chmod(attach_sh, 0o700)


def cmd_prepare(args: argparse.Namespace) -> int:
    if args.run_dir:
        run_dir = Path(args.run_dir).resolve()
        run_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    else:
        run_dir = Path(tempfile.mkdtemp(prefix="tv-e2e.", dir="/tmp")).resolve()
    os.chmod(run_dir, 0o700)

    if str(REPO_ROOT) in str(run_dir):
        raise SystemExit("[prepare] refusing to place E2E sandbox inside repository")

    lock_fd: Optional[int] = None
    if not getattr(args, "_lock_held", False):
        lock_path = run_dir / ".run.lock"
        if lock_path.is_symlink():
            raise SystemExit(f"[prepare] refusing symlink lock file: {lock_path}")
        lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if os.fstat(lock_fd).st_ino != os.lstat(lock_path).st_ino:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(lock_fd)
            raise SystemExit(f"[prepare] lock file replaced concurrently: {lock_path}")

    try:
        run_id = uuid.uuid4().hex
        data_dir = run_dir / "data"
        tmux_tmpdir = run_dir / "tmux-tmp"
        (run_dir / "case_offsets").mkdir(parents=True, mode=0o700, exist_ok=True)
        (run_dir / "results").mkdir(parents=True, mode=0o700, exist_ok=True)
        data_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
        tmux_tmpdir.mkdir(parents=True, mode=0o700, exist_ok=True)

        vaultcore_bin, fixture_bin, tv_bin = build_core_binaries()
        app_bundle = ""
        if not args.no_app:
            app_bundle = str(build_e2e_app(run_dir, vaultcore_bin, release=args.release))
        vault_path = create_synthetic_vault(run_dir, run_id, fixture_bin)
        kdc_port, kdc_pid = start_loopback_kdc(run_dir, run_id)
        ssh_port, ssh_pid = start_loopback_ssh(run_dir, run_id, fixture_bin)
        write_helper_scripts(run_dir)

        manifest: Dict[str, Any] = {
            "run_id": run_id,
            "repo_root": str(REPO_ROOT),
            "run_dir": str(run_dir),
            "app_bundle": app_bundle,
            "bundle_id": E2E_BUNDLE_ID,
            "app_name": E2E_APP_NAME,
            "core_bin": str(vaultcore_bin),
            "fixture_bin": str(fixture_bin),
            "tv_bin": str(tv_bin),
            "wrapper_bin": str(run_dir / "vaultcore-wrapper"),
            "data_dir": str(data_dir),
            "vault_path": str(vault_path),
            "tmux_tmpdir": str(tmux_tmpdir),
            "kdc_port": kdc_port,
            "kdc_pid": kdc_pid,
            "ssh_port": ssh_port,
            "ssh_pid": ssh_pid,
            "app_pid": None,
            "ghostty_window_id": None,
        }
        save_manifest(run_dir, manifest)
        print(f"RUN_DIR={run_dir}")
        return 0
    finally:
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(lock_fd)


def _pty_auth_probe(smoke_sh: Path, mode: str, expected: bytes, secret: str) -> None:
    sent = False
    output = bytearray()
    child, fd = pty.fork()
    if child == 0:
        os.execv("/bin/bash", ["/bin/bash", str(smoke_sh), mode])
    deadline = time.monotonic() + 15.0
    try:
        while not sent or expected not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                raise TimeoutError(f"PTY probe timeout for {mode}")
            try:
                chunk = os.read(fd, 4096)
            except OSError as err:
                if err.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            output.extend(chunk)
            low = output.lower()
            pw_for_idx = low.rfind(b"password for ")
            prompt_seen = (b"password:" in low) or (
                pw_for_idx != -1 and b":" in low[pw_for_idx:]
            )
            if not sent and prompt_seen:
                os.write(fd, (secret + "\n").encode("utf-8"))
                sent = True
        if not sent or expected not in output:
            scrubbed = output.decode("utf-8", errors="replace").replace(
                secret, "[synthetic-secret]"
            )
            raise RuntimeError(f"PTY probe failed for {mode}: {scrubbed}")
    finally:
        os.close(fd)
        os.waitpid(child, 0)


def _rpc_call(proc: subprocess.Popen, req_id: int, method: str, params: dict) -> dict:
    assert proc.stdin is not None and proc.stdout is not None
    req = {"id": req_id, "method": method, "params": params}
    proc.stdin.write((json.dumps(req) + "\n").encode("utf-8"))
    proc.stdin.flush()
    while True:
        raw = proc.stdout.readline()
        if not raw:
            raise RuntimeError(f"vaultcore closed stdout during {method}")
        msg = json.loads(raw.decode("utf-8"))
        if msg.get("id") == req_id:
            if msg.get("error"):
                raise RuntimeError(f"vaultcore {method} error: {msg['error']}")
            return msg.get("result")


def _run_tv_with_rpc_auth(
    proc: subprocess.Popen,
    tv_bin: str,
    cli_sock: Path,
    tv_args: List[str],
    *,
    approve: bool,
    cwd: Optional[Path] = None,
) -> Tuple[int, str, str, Dict[str, Any]]:
    """Run real tv CLI while handling vaultcore's reverse auth.cli_request JSON-RPC call."""
    assert proc.stdin is not None and proc.stdout is not None
    env = os.environ.copy()
    env["TERMVAULT_CLI_SOCK"] = str(cli_sock)
    tv_proc = subprocess.Popen(
        [tv_bin, *tv_args],
        cwd=str(cwd) if cwd else None,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    auth_req_params: Dict[str, Any] = {}
    deadline = time.monotonic() + 10.0
    try:
        while time.monotonic() < deadline:
            ready, _, _ = select.select([proc.stdout], [], [], 0.1)
            if ready:
                raw = proc.stdout.readline()
                if not raw:
                    break
                msg = json.loads(raw.decode("utf-8"))
                if msg.get("method") == "auth.cli_request":
                    auth_req_params = msg.get("params") or {}
                    reply = {"id": msg.get("id"), "result": {"approved": bool(approve)}}
                    proc.stdin.write((json.dumps(reply) + "\n").encode("utf-8"))
                    proc.stdin.flush()
                    break
            if tv_proc.poll() is not None:
                break
        stdout_b, stderr_b = tv_proc.communicate(timeout=10)
        return (
            tv_proc.returncode,
            stdout_b.decode("utf-8", errors="replace"),
            stderr_b.decode("utf-8", errors="replace"),
            auth_req_params,
        )
    finally:
        if tv_proc.poll() is None:
            tv_proc.kill()
            tv_proc.wait()


def _probe_vaultcore_rpc(run_dir: Path, manifest: Dict[str, Any]) -> None:
    probe_data = run_dir / "probe-data"
    probe_data.mkdir(parents=True, mode=0o700, exist_ok=True)
    run_id = manifest["run_id"]
    tv_bin = manifest.get("tv_bin") or str(CORE_DIR / "bin" / "tv")
    proc = subprocess.Popen(
        [manifest["core_bin"], "--data-dir", str(probe_data)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        # 1. Verify initial default zero-trust policies before opening vault.
        init_status = _rpc_call(proc, 100, "vault.status", {})
        if init_status.get("sshPolicy") != "always":
            raise RuntimeError(f"expected initial sshPolicy='always', got {init_status.get('sshPolicy')!r}")
        if init_status.get("cliPolicy") != "always":
            raise RuntimeError(f"expected initial cliPolicy='always', got {init_status.get('cliPolicy')!r}")

        status = _rpc_call(
            proc,
            1,
            "vault.open",
            {
                "path": manifest["vault_path"],
                "password": derive_secret(run_id, "master"),
                "keyFilePath": "",
            },
        )
        if not status.get("unlocked"):
            raise RuntimeError("vaultcore did not report unlocked=true")

        entries = _rpc_call(proc, 2, "entries.list", {"includeRecycleBin": False})
        by_title = {e["title"]: e for e in entries}
        for title, label in (("kinit", "kinit"), ("ecs", "ecs")):
            if title not in by_title:
                raise RuntimeError(f"missing synthetic entry in vault: {title}")
            plan = _rpc_call(
                proc,
                10 + len(title),
                "entry.get_injection_plan",
                {"uuid": by_title[title]["uuid"], "mode": "default"},
            )
            steps = plan.get("steps") or []
            expected_pw = derive_secret(run_id, label)
            if not any(s.get("type") == "text" and s.get("value") == expected_pw for s in steps):
                raise RuntimeError(f"injection plan mismatch for entry {title}")

        if "bastion-totp" in by_title:
            bastion_sec = _rpc_call(
                proc, 30, "entry.get_secret", {"uuid": by_title["bastion-totp"]["uuid"]}
            )
            totp_val = (bastion_sec.get("totp") or {}).get("value", "")
            if not (isinstance(totp_val, str) and len(totp_val) == 6 and totp_val.isdigit()):
                raise RuntimeError("bastion-totp did not produce a valid 6-digit TOTP code")
            if not by_title["bastion-totp"].get("favorite"):
                raise RuntimeError("bastion-totp expected favorite=true")

        if "deploy-ed25519" in by_title:
            pk = _rpc_call(
                proc, 31, "entry.get_public_key", {"uuid": by_title["deploy-ed25519"]["uuid"]}
            )
            if not str(pk.get("fingerprint", "")).startswith("SHA256:"):
                raise RuntimeError("deploy-ed25519 missing SHA256 fingerprint")
            if not str(pk.get("authorized", "")).startswith("ssh-ed25519 "):
                raise RuntimeError("deploy-ed25519 missing ssh-ed25519 authorized key")
            ssh_status = _rpc_call(proc, 32, "ssh.status", {})
            managed = ssh_status.get("managedKeys") or []
            if not any(k.get("title") == "deploy-ed25519" for k in managed):
                raise RuntimeError("deploy-ed25519 not loaded in SSH agent")

        if "archived-host" in by_title:
            raise RuntimeError("archived-host should not appear when includeRecycleBin=false")
        all_entries = _rpc_call(proc, 33, "entries.list", {"includeRecycleBin": True})
        all_by_title = {e["title"]: e for e in all_entries}
        archived = all_by_title.get("archived-host")
        if not archived or not archived.get("inRecycleBin"):
            raise RuntimeError("archived-host missing or not marked inRecycleBin=true")

        # 2. Direct Python connection to cli.sock: Tier 0 succeeds, Tier 1/2 hard-rejected (A3).
        cli_sock = probe_data / "cli.sock"
        py_status = _cli_sock_call(probe_data, {"command": "status"})
        if not py_status.get("ok"):
            raise RuntimeError(f"python cli.sock status failed: {py_status}")
        py_ssh = _cli_sock_call(probe_data, {"command": "ssh-list"})
        if not py_ssh.get("ok"):
            raise RuntimeError(f"python cli.sock ssh-list failed: {py_ssh}")
        for bad_req in (
            {"command": "list"},
            {"command": "get", "ref": "bastion-totp", "field": "password"},
            {"command": "backup"},
        ):
            bad_resp = _cli_sock_call(probe_data, bad_req)
            if bad_resp.get("ok"):
                raise RuntimeError(f"python direct cli.sock {bad_req['command']} must be hard-rejected")
            if "untrusted CLI client" not in str(bad_resp.get("error", "")):
                raise RuntimeError(
                    f"python direct cli.sock {bad_req['command']} unexpected error: {bad_resp.get('error')}"
                )

        # 3. cli.set_policy disabled removes cli.sock; always restores cli.sock.
        st_dis = _rpc_call(proc, 40, "cli.set_policy", {"policy": "disabled"})
        if st_dis.get("cliPolicy") != "disabled":
            raise RuntimeError(f"expected cliPolicy='disabled', got {st_dis.get('cliPolicy')!r}")
        if cli_sock.exists():
            raise RuntimeError("cli.sock must be removed when cliPolicy='disabled'")
        st_always = _rpc_call(proc, 41, "cli.set_policy", {"policy": "always"})
        if st_always.get("cliPolicy") != "always" or not cli_sock.exists():
            raise RuntimeError("cli.sock was not restored when switching cliPolicy back to 'always'")

        # 4. Real signed tv binary: deny, approve, and block SSH key passphrase export.
        rc_deny, out_deny, err_deny, req_deny = _run_tv_with_rpc_auth(
            proc, tv_bin, cli_sock, ["get", "bastion-totp"], approve=False
        )
        if rc_deny == 0 or req_deny.get("command") != "get" or req_deny.get("targetTitle") != "bastion-totp":
            raise RuntimeError(f"tv get deny failed: rc={rc_deny} req={req_deny} err={err_deny}")
        expected_bastion = derive_secret(run_id, "bastion-totp")
        if expected_bastion in out_deny or expected_bastion in err_deny:
            raise RuntimeError("tv get deny leaked secret")

        rc_ok, out_ok, err_ok, req_ok = _run_tv_with_rpc_auth(
            proc, tv_bin, cli_sock, ["get", "bastion-totp"], approve=True
        )
        if rc_ok != 0 or out_ok != expected_bastion:
            raise RuntimeError(f"tv get approve failed: rc={rc_ok} req={req_ok} err={err_ok}")

        # Relative-path invocation (./tv) must also resolve via live kernel vnode and succeed.
        tv_path = Path(tv_bin)
        rc_rel, out_rel, err_rel, _ = _run_tv_with_rpc_auth(
            proc, "./tv", cli_sock, ["get", "bastion-totp"], approve=True, cwd=tv_path.parent
        )
        if rc_rel != 0 or out_rel != expected_bastion:
            raise RuntimeError(f"relative ./tv get approve failed: rc={rc_rel} err={err_rel}")

        rc_ssh, _, err_ssh, req_ssh = _run_tv_with_rpc_auth(
            proc, tv_bin, cli_sock, ["get", "deploy-ed25519", "--field", "password"], approve=True
        )
        if rc_ssh == 0 or "SSH key passphrase cannot be exported via CLI" not in err_ssh:
            raise RuntimeError(f"expected SSH passphrase export blocked: rc={rc_ssh} err={err_ssh}")
        if req_ssh:
            raise RuntimeError(f"unlocked SSH passphrase block must not prompt auth.cli_request: {req_ssh}")

        print("[probe] vaultcore JSON-RPC unlock, injection plan, TOTP, SSH key, recycle bin, and CLI zero-trust passed")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        shutil.rmtree(probe_data, ignore_errors=True)


def cmd_probe(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    run_id = manifest["run_id"]
    smoke_sh = run_dir / "smoke.sh"

    _pty_auth_probe(smoke_sh, "kinit", b"TERMVAULT_KINIT_OK", derive_secret(run_id, "kinit"))
    print("[probe] kinit PTY probe passed")
    for name in ("kinit.ok", "kinit.ccache"):
        (run_dir / name).unlink(missing_ok=True)

    _pty_auth_probe(smoke_sh, "ssh", b"TERMVAULT_SSH_OK", derive_secret(run_id, "ecs"))
    print("[probe] ssh PTY probe passed")
    (run_dir / "ssh.ok").unlink(missing_ok=True)

    _pty_auth_probe(
        smoke_sh,
        "direct_ssh_remote_kinit",
        b"TERMVAULT_REMOTE_KINIT_OK",
        derive_secret(run_id, "kinit"),
    )
    print("[probe] direct_ssh_remote_kinit PTY probe passed")
    (run_dir / "direct_ssh_remote_kinit.ok").unlink(missing_ok=True)

    _probe_vaultcore_rpc(run_dir, manifest)

    leaked = assert_no_secret_leaks(
        [
            run_dir / "manifest.json",
            run_dir / "kdc.log",
            run_dir / "ssh-server.log",
        ],
        all_derived_secrets(run_id),
    )
    if leaked:
        raise RuntimeError(f"plaintext synthetic secret leaked in: {leaked}")
    print("[probe] secret leak check passed")
    return 0


def _is_prod_termvault_running() -> bool:
    res = subprocess.run(
        [
            "/usr/bin/osascript",
            "-e",
            f'application id "{PROD_BUNDLE_ID}" is running',
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    return res.returncode == 0 and res.stdout.strip() == "true"


def _cli_sock_call(data_dir: Path, payload: dict, timeout: float = 5.0) -> dict:
    sock_path = data_dir / "cli.sock"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(str(sock_path))
        sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        chunks = bytearray()
        while True:
            data = sock.recv(65536)
            if not data:
                break
            chunks.extend(data)
            if b"\n" in chunks:
                break
    if not chunks:
        raise RuntimeError(f"empty response from cli.sock for {payload.get('command')}")
    return json.loads(chunks.split(b"\n", 1)[0].decode("utf-8"))


def _activate_app_by_pid(pid: int) -> bool:
    script = _swift_activate_app_source(pid)
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    return res.returncode == 0 and "OK" in res.stdout.strip().splitlines()


def cmd_launch_app(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    if not manifest.get("app_bundle"):
        raise SystemExit("[launch-app] run_dir was prepared with --no-app")

    if manifest.get("app_pid"):
        _kill_pid(manifest.get("app_pid"), "TermVault E2E")
        manifest["app_pid"] = None
        save_manifest(run_dir, manifest)

    if _is_prod_termvault_running():
        sys.stderr.write(
            "[launch-app] notice: production TermVault (io.termvault.app) is running; "
            "isolated TermVault E2E uses separate bundle ID, data dir, vault, and disabled hotkey\n"
        )

    if not getattr(args, "preserve_defaults", False):
        subprocess.run(
            ["/usr/bin/defaults", "delete", E2E_BUNDLE_ID],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    err_log = run_dir / "termvault.err.log"
    initial_offset = err_log.stat().st_size if err_log.is_file() else 0
    err_fh = open(err_log, "ab")
    # Mirror macOS LaunchAgent minimal environment (no LANG/LC_*, restricted PATH)
    env = os.environ.copy()
    for key in (
        "TMUX",
        "TMUX_PANE",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LC_MESSAGES",
        "LC_COLLATE",
        "LC_TIME",
        "LC_NUMERIC",
        "LC_MONETARY",
    ):
        env.pop(key, None)
    env.update(
        {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERMVAULT_DATA_DIR": manifest["data_dir"],
            "TERMVAULT_VAULT_PATH": manifest["vault_path"],
            "TERMVAULT_CORE_BIN": manifest["wrapper_bin"],
            "TERMVAULT_DISABLE_HOTKEY": "1",
            "TMUX_TMPDIR": manifest["tmux_tmpdir"],
            "TERMVAULT_E2E_CORE_BIN": manifest["core_bin"],
            "TERMVAULT_E2E_DATA_DIR": manifest["data_dir"],
            "TERMVAULT_E2E_VAULT_PATH": manifest["vault_path"],
            "TERMVAULT_E2E_RUN_ID": manifest["run_id"],
            "TERMVAULT_E2E_AUTO_UNLOCK": "0" if args.locked else "1",
        }
    )

    mode = getattr(args, "mode", "background")
    no_activate = bool(getattr(args, "no_activate", False))
    simulated_terminal = bool(getattr(args, "simulated_terminal", False))
    if simulated_terminal:
        no_activate = True
        sock_path, host_pid = _ensure_pty_host(run_dir, manifest)
        manifest["terminal_sock"] = str(sock_path)
        manifest["pty_host_pid"] = host_pid
        manifest["terminal_backend"] = "simulated"
        env["TERMVAULT_E2E_TERMINAL_SOCK"] = str(sock_path)
    else:
        manifest["terminal_backend"] = "ghostty"
    if no_activate:
        env["TERMVAULT_E2E_NO_ACTIVATE"] = "1"
    executable = Path(manifest["app_bundle"]) / "Contents" / "MacOS" / "TermVault"
    if mode == "window":
        argv = [str(executable)] + (["--no-activate"] if no_activate else [])
    else:
        argv = [str(executable), "--background"] + (["--no-activate"] if no_activate else [])
    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=err_fh,
            env=env,
            start_new_session=True,
        )
    finally:
        err_fh.close()

    deadline = time.monotonic() + 15.0
    ready = False
    initialized_marker = "TermVault initialized" if mode == "window" else "Started kernel TTY prompt watcher"
    data_dir = Path(manifest["data_dir"])
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            tail = err_log.read_text(encoding="utf-8", errors="replace")[-2000:] if err_log.is_file() else ""
            raise RuntimeError(f"TermVault E2E exited early ({proc.returncode}): {tail}")
        if err_log.is_file():
            with open(err_log, "rb") as fh:
                fh.seek(initial_offset)
                content = fh.read().decode("utf-8", errors="replace")
            if initialized_marker in content:
                if mode == "background":
                    ready = True
                    break
                if _has_visible_app_window(proc.pid):
                    if args.locked:
                        ready = True
                        break
                    try:
                        status_resp = _cli_sock_call(data_dir, {"command": "status"}, timeout=2.0)
                        if status_resp.get("ok") and (status_resp.get("data") or {}).get("unlocked") is True:
                            ready = True
                            break
                    except (OSError, ValueError, RuntimeError):
                        pass
        time.sleep(0.15)

    if not ready:
        _kill_pid(proc.pid, "TermVault E2E")
        tail = err_log.read_text(encoding="utf-8", errors="replace")[-2000:] if err_log.is_file() else ""
        raise RuntimeError(f"TermVault E2E ({mode}) did not become ready within 15s: {tail}")

    if mode == "window":
        if _is_screen_locked():
            sys.stderr.write(
                "[launch-app] warning: macOS screen is locked (CGSSessionScreenIsLocked=1); "
                "Computer Use window capture will be blocked until unlocked\n"
            )
            print("SCREEN_LOCKED=true")
        if not no_activate:
            _activate_app_by_pid(proc.pid)

    manifest["app_pid"] = proc.pid
    manifest["app_mode"] = mode
    save_manifest(run_dir, manifest)
    print(f"APP_READY=true pid={proc.pid} mode={mode} locked={bool(args.locked)} bundle_id={E2E_BUNDLE_ID} log={err_log}")
    return 0


def _tmux_env(manifest: Dict[str, Any]) -> Dict[str, str]:
    env = os.environ.copy()
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    env["TMUX_TMPDIR"] = manifest["tmux_tmpdir"]
    return env


def _tmux_first_pane_id(tmux_bin: str, manifest: Dict[str, Any]) -> str:
    res = run_checked(
        [tmux_bin, "list-panes", "-t", TMUX_SESSION, "-F", "#{pane_id}"],
        env=_tmux_env(manifest),
    )
    for line in res.stdout.decode("utf-8").splitlines():
        pane_id = line.strip()
        if pane_id:
            return pane_id
    raise RuntimeError(f"no tmux panes found in isolated session {TMUX_SESSION}")


def _tmux_has_client(tmux_bin: str, manifest: Dict[str, Any]) -> bool:
    res = subprocess.run(
        [tmux_bin, "list-clients", "-F", "#{client_tty}"],
        env=_tmux_env(manifest),
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    return res.returncode == 0 and bool(res.stdout.strip())


def _tmux_active_pane(tmux_bin: str, manifest: Dict[str, Any]) -> Optional[Tuple[str, str]]:
    res = subprocess.run(
        [tmux_bin, "list-clients", "-F", "#{pane_id}\t#{pane_tty}"],
        env=_tmux_env(manifest),
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    if res.returncode != 0 or not res.stdout.strip():
        return None
    first = res.stdout.strip().splitlines()[0]
    parts = first.split("\t")
    if len(parts) != 2:
        return None
    return parts[0], parts[1]


def _read_tty_flags(tty_path: str) -> Optional[Tuple[bool, bool]]:
    if not tty_path:
        return None
    try:
        fd = os.open(tty_path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
    except OSError:
        return None
    try:
        attrs = termios.tcgetattr(fd)
        lflag = attrs[3]
        return bool(lflag & termios.ICANON), bool(lflag & termios.ECHO)
    except (termios.error, OSError):
        return None
    finally:
        os.close(fd)


def _applescript_escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def _open_ghostty_window(command: str, env_vars: List[str]) -> Tuple[bool, str]:
    esc_cmd = _applescript_escape(command)
    env_list = ", ".join(f'"{_applescript_escape(item)}"' for item in env_vars)
    script = f'''
tell application "Ghostty"
    set cfg to new surface configuration
    set command of cfg to "{esc_cmd}"
    set environment variables of cfg to {{{env_list}}}
    set w to new window with configuration cfg
    activate window w
    activate
    return id of w
end tell
'''
    res = subprocess.run(
        [OSASCRIPT_BIN, "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=15,
    )
    if res.returncode != 0:
        return False, res.stderr.strip() or res.stdout.strip()
    return True, res.stdout.strip()


def _activate_ghostty_window(window_id: Optional[str]) -> bool:
    if window_id:
        esc_id = _applescript_escape(window_id)
        script = f'''
tell application "Ghostty"
    repeat with w in windows
        if (id of w) is "{esc_id}" then
            activate window w
            activate
            return "ok"
        end if
    end repeat
    return "missing"
end tell
'''
    else:
        script = 'tell application "Ghostty" to activate\nreturn "ok"'
    res = subprocess.run(
        [OSASCRIPT_BIN, "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    return res.returncode == 0 and res.stdout.strip() == "ok"


def _close_ghostty_window(window_id: Optional[str]) -> bool:
    if not window_id:
        return True
    esc_id = _applescript_escape(window_id)
    script = f'''
tell application "Ghostty"
    repeat with w in windows
        if (id of w) is "{esc_id}" then
            close window w
            return "closed"
        end if
    end repeat
    return "missing"
end tell
'''
    try:
        res = subprocess.run(
            [OSASCRIPT_BIN, "-e", script],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return res.returncode == 0 and res.stdout.strip() in ("closed", "missing")


class _TerminalScreenBuffer:
    """Minimal ANSI-stripping rolling screen buffer with OSC title extraction and UTF-16 caret tracking."""

    def __init__(self, max_chars: int = 4096) -> None:
        self.max_chars = max_chars
        self.title: str = ""
        self._lines: List[str] = [""]
        self._col: int = 0
        self._state: str = "normal"
        self._osc_buf: List[str] = []

    def feed(self, data: bytes) -> None:
        chunk = data.decode("utf-8", errors="replace")
        for ch in chunk:
            st = self._state
            if st == "normal":
                if ch == "\x1b":
                    self._state = "esc"
                elif ch == "\r":
                    self._col = 0
                elif ch == "\n":
                    self._lines.append("")
                    self._col = 0
                    self._trim()
                elif ch == "\b":
                    if self._col > 0:
                        self._col -= 1
                elif ch == "\t":
                    next_col = ((self._col // 8) + 1) * 8
                    cur = self._lines[-1]
                    if len(cur) < self._col:
                        cur += " " * (self._col - len(cur))
                    pad = " " * (next_col - self._col)
                    self._lines[-1] = cur[: self._col] + pad + cur[self._col + len(pad) :]
                    self._col = next_col
                elif ord(ch) >= 0x20:
                    cur = self._lines[-1]
                    if self._col < len(cur):
                        self._lines[-1] = cur[: self._col] + ch + cur[self._col + 1 :]
                    elif self._col == len(cur):
                        self._lines[-1] = cur + ch
                    else:
                        self._lines[-1] = cur + (" " * (self._col - len(cur))) + ch
                    self._col += 1
                    self._trim()
            elif st == "esc":
                if ch == "[":
                    self._state = "csi"
                elif ch == "]":
                    self._osc_buf = []
                    self._state = "osc"
                else:
                    self._state = "normal"
            elif st == "csi":
                if 0x40 <= ord(ch) <= 0x7E:
                    self._state = "normal"
            elif st == "osc":
                if ch == "\x07":
                    self._finish_osc()
                    self._state = "normal"
                elif ch == "\x1b":
                    self._state = "osc_esc"
                else:
                    if len(self._osc_buf) < 512:
                        self._osc_buf.append(ch)
            elif st == "osc_esc":
                if ch == "\\":
                    self._finish_osc()
                self._state = "normal"

    def _finish_osc(self) -> None:
        raw = "".join(self._osc_buf)
        self._osc_buf = []
        if ";" in raw:
            code, val = raw.split(";", 1)
            if code in ("0", "2"):
                self.title = val.strip()

    def _trim(self) -> None:
        joined_len = sum(len(ln) for ln in self._lines) + max(0, len(self._lines) - 1)
        if joined_len <= self.max_chars:
            return
        while len(self._lines) > 1 and joined_len > self.max_chars:
            removed = self._lines.pop(0)
            joined_len -= len(removed) + 1
        if len(self._lines) == 1 and len(self._lines[0]) > self.max_chars:
            drop = len(self._lines[0]) - self.max_chars
            self._lines[0] = self._lines[0][drop:]
            self._col = max(0, self._col - drop)

    @property
    def text(self) -> str:
        return "\n".join(self._lines)

    @property
    def cursor_utf16_offset(self) -> int:
        prefix_lines = self._lines[:-1]
        prefix = ("\n".join(prefix_lines) + "\n") if prefix_lines else ""
        line_prefix = self._lines[-1][: self._col]
        full_prefix = prefix + line_prefix
        return len(full_prefix.encode("utf-16-le")) // 2


def _pty_host_call(sock_path: Path | str, payload: Dict[str, Any], timeout: float = 5.0) -> Dict[str, Any]:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(str(sock_path))
        sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        chunks = bytearray()
        while True:
            data = sock.recv(65536)
            if not data:
                break
            chunks.extend(data)
            if b"\n" in chunks or len(chunks) > 65536:
                break
    if not chunks:
        raise RuntimeError(f"empty response from pty-host for {payload.get('cmd')}")
    resp = json.loads(chunks.split(b"\n", 1)[0].decode("utf-8"))
    if not resp.get("ok"):
        raise RuntimeError(f"pty-host {payload.get('cmd')} failed: {resp.get('error')}")
    return resp


def _pty_host_minimal_env() -> Dict[str, str]:
    env: Dict[str, str] = {
        "PATH": os.environ.get("PATH") or "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "TERM": "xterm-256color",
        "LC_CTYPE": "UTF-8",
    }
    for key in ("HOME", "USER", "TMPDIR"):
        val = os.environ.get(key)
        if val:
            env[key] = val
    return env


def _stop_pty_host_gracefully(sock_path: Path | str, pid: int) -> None:
    try:
        _pty_host_call(sock_path, {"cmd": "stop_all"}, timeout=1.0)
    except (OSError, ValueError, RuntimeError):
        pass
    _kill_pid(pid, "pty-host")


def _ensure_pty_host(run_dir: Path, manifest: Dict[str, Any]) -> Tuple[Path, int]:
    sock_path = Path(manifest.get("terminal_sock") or (run_dir / "e2e-terminal.sock"))
    existing_pid = manifest.get("pty_host_pid")
    if isinstance(existing_pid, int) and _process_belongs_to_sandbox(existing_pid, run_dir, "pty-host"):
        try:
            resp = _pty_host_call(sock_path, {"cmd": "ping"}, timeout=2.0)
            if resp.get("ok"):
                return sock_path, existing_pid
        except (OSError, ValueError, RuntimeError):
            pass
        _stop_pty_host_gracefully(sock_path, existing_pid)

    sock_path.unlink(missing_ok=True)
    ready_file = run_dir / "pty-host.ready"
    ready_file.unlink(missing_ok=True)
    log_path = run_dir / "pty-host.log"
    log_fh = open(log_path, "ab")
    try:
        proc = subprocess.Popen(
            [
                sys.executable,
                "-B",
                str(Path(__file__).resolve()),
                "pty-host",
                "--run-dir",
                str(run_dir),
                "--socket",
                str(sock_path),
            ],
            stdin=subprocess.DEVNULL,
            stdout=log_fh,
            stderr=log_fh,
            env=_pty_host_minimal_env(),
            start_new_session=True,
        )
    finally:
        log_fh.close()

    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            tail = log_path.read_text(encoding="utf-8", errors="replace")[-1000:] if log_path.is_file() else ""
            raise RuntimeError(f"pty-host exited early ({proc.returncode}): {tail}")
        if ready_file.is_file() and sock_path.exists():
            try:
                resp = _pty_host_call(sock_path, {"cmd": "ping"}, timeout=1.5)
                if resp.get("ok"):
                    manifest["terminal_sock"] = str(sock_path)
                    manifest["pty_host_pid"] = proc.pid
                    save_manifest(run_dir, manifest)
                    return sock_path, proc.pid
            except (OSError, ValueError, RuntimeError):
                pass
        time.sleep(0.05)

    _kill_pid(proc.pid, "pty-host")
    try:
        proc.wait(timeout=2.0)
    except (OSError, subprocess.TimeoutExpired):
        pass
    raise RuntimeError("pty-host did not become ready within 8s")


def _reap_pid_with_timeout(pid: int, timeout: float = 0.5) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            wpid, _ = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                return
        except ChildProcessError:
            return
        time.sleep(0.02)
    try:
        os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        pass


def _close_session_fd(session: Dict[str, Any], sel: selectors.BaseSelector) -> None:
    master_fd = session.get("master_fd")
    if isinstance(master_fd, int):
        try:
            sel.unregister(master_fd)
        except Exception:
            pass
        try:
            os.close(master_fd)
        except OSError:
            pass
        session["master_fd"] = None


def _signal_session_group(pid: int, sig: int) -> None:
    try:
        os.killpg(pid, sig)
    except ProcessLookupError:
        try:
            os.kill(pid, sig)
        except OSError:
            pass
    except PermissionError:
        try:
            os.kill(pid, sig)
        except OSError:
            pass


def _stop_pty_session(session: Dict[str, Any], sel: selectors.BaseSelector) -> None:
    _close_session_fd(session, sel)
    pid = session.get("pid")
    if not isinstance(pid, int) or pid <= 1:
        return
    _signal_session_group(pid, signal.SIGTERM)

    deadline = time.monotonic() + 1.0
    while time.monotonic() < deadline:
        try:
            wpid, _ = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                return
        except ChildProcessError:
            return
        time.sleep(0.05)

    _signal_session_group(pid, signal.SIGKILL)
    _reap_pid_with_timeout(pid, timeout=0.5)


def _stop_all_pty_sessions(
    sessions: Dict[str, Dict[str, Any]],
    session_order: List[str],
    sel: selectors.BaseSelector,
    grace_seconds: float = 0.8,
) -> int:
    active = list(sessions.values())
    sessions.clear()
    session_order.clear()
    pids: List[int] = []
    for sess in active:
        _close_session_fd(sess, sel)
        pid = sess.get("pid")
        if isinstance(pid, int) and pid > 1:
            _signal_session_group(pid, signal.SIGTERM)
            pids.append(pid)

    pending = set(pids)
    deadline = time.monotonic() + grace_seconds
    while pending and time.monotonic() < deadline:
        for pid in list(pending):
            try:
                wpid, _ = os.waitpid(pid, os.WNOHANG)
                if wpid == pid:
                    pending.discard(pid)
            except ChildProcessError:
                pending.discard(pid)
        if pending:
            time.sleep(0.02)

    for pid in list(pending):
        _signal_session_group(pid, signal.SIGKILL)
    for pid in list(pending):
        _reap_pid_with_timeout(pid, timeout=0.5)
    return len(active)


def _write_all_pty(master_fd: int, data: bytes, timeout: float = 2.0) -> None:
    view = memoryview(data)
    offset = 0
    deadline = time.monotonic() + timeout
    while offset < len(data):
        try:
            written = os.write(master_fd, view[offset:])
            offset += written
        except BlockingIOError:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("PTY write timed out")
            _, writable, _ = select.select([], [master_fd], [], min(0.1, remaining))
            if not writable and time.monotonic() >= deadline:
                raise TimeoutError("PTY write timed out")


def cmd_pty_host(args: argparse.Namespace) -> int:
    """Single-threaded headless macOS PTY host serving simulated Ghostty semantics over AF_UNIX."""
    run_dir = Path(args.run_dir).resolve()
    sock_path = Path(args.socket).resolve()
    ready_file = run_dir / "pty-host.ready"

    stop_requested = False

    def _on_signal(_signum: int, _frame: Any) -> None:
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    sock_path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    sock_path.unlink(missing_ok=True)

    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old_umask = os.umask(0o077)
    try:
        server.bind(str(sock_path))
    finally:
        os.umask(old_umask)
    os.chmod(sock_path, 0o600)
    server.listen(16)
    server.setblocking(False)

    sel = selectors.DefaultSelector()
    sel.register(server, selectors.EVENT_READ, data=("server", None))

    sessions: Dict[str, Dict[str, Any]] = {}
    session_order: List[str] = []

    def _log(msg: str) -> None:
        sys.stderr.write(f"[pty-host] {msg}\n")
        sys.stderr.flush()

    def _reap_dead() -> None:
        dead_ids: List[str] = []
        for sid, sess in sessions.items():
            pid = sess.get("pid")
            if isinstance(pid, int) and pid > 0:
                try:
                    wpid, _ = os.waitpid(pid, os.WNOHANG)
                    if wpid == pid:
                        dead_ids.append(sid)
                except ChildProcessError:
                    dead_ids.append(sid)
        for sid in dead_ids:
            sess = sessions.pop(sid, None)
            if sid in session_order:
                session_order.remove(sid)
            if sess is not None:
                mfd = sess.get("master_fd")
                if isinstance(mfd, int):
                    try:
                        sel.unregister(mfd)
                    except Exception:
                        pass
                    try:
                        os.close(mfd)
                    except OSError:
                        pass
                _log(f"session exited id={sid} session_key={sess.get('session_key')}")

    def _remove_session(sid: str) -> None:
        sess = sessions.pop(sid, None)
        if sid in session_order:
            session_order.remove(sid)
        if sess is not None:
            _stop_pty_session(sess, sel)
            _log(f"stopped session id={sid} session_key={sess.get('session_key')}")

    def _focused_session() -> Optional[Dict[str, Any]]:
        for sid in reversed(session_order):
            sess = sessions.get(sid)
            if sess is not None:
                return sess
        return None

    def _handle_command(req: Dict[str, Any]) -> Dict[str, Any]:
        cmd = str(req.get("cmd") or "")
        if cmd == "ping":
            return {"ok": True, "pid": os.getpid()}
        if cmd == "frontmost":
            return {
                "ok": True,
                "pid": os.getpid(),
                "bundle_id": "com.mitchellh.ghostty",
                "name": "Ghostty",
            }
        if cmd == "spawn":
            argv = req.get("argv")
            if not isinstance(argv, list) or not argv or not all(isinstance(x, str) for x in argv):
                return {"ok": False, "error": "invalid argv"}
            session_key = str(req.get("session_key") or "default")
            title = str(req.get("title") or "")
            stop_others = bool(req.get("stop_others", False))
            env_overrides = req.get("env") if isinstance(req.get("env"), dict) else {}

            if stop_others:
                _stop_all_pty_sessions(sessions, session_order, sel)
            else:
                for old_id, old_sess in list(sessions.items()):
                    if old_sess.get("session_key") == session_key:
                        _remove_session(old_id)

            child_env = os.environ.copy()
            child_env.setdefault("TERM", "xterm-256color")
            for k, v in env_overrides.items():
                if isinstance(k, str) and isinstance(v, str):
                    child_env[k] = v

            master_fd, slave_fd = pty.openpty()
            try:
                winsize = struct.pack("HHHH", 24, 80, 0, 0)
                fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, winsize)
                slave_tty = os.ttyname(slave_fd)
            except Exception as exc:
                os.close(master_fd)
                os.close(slave_fd)
                return {"ok": False, "error": f"pty init failed: {exc}"}

            try:
                pid = os.fork()
            except OSError as exc:
                os.close(master_fd)
                os.close(slave_fd)
                return {"ok": False, "error": f"pty fork failed: {exc}"}
            if pid == 0:
                try:
                    signal.signal(signal.SIGTERM, signal.SIG_DFL)
                    signal.signal(signal.SIGINT, signal.SIG_DFL)
                    os.setsid()
                    fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)
                    os.dup2(slave_fd, 0)
                    os.dup2(slave_fd, 1)
                    os.dup2(slave_fd, 2)
                    if slave_fd > 2:
                        os.close(slave_fd)
                    try:
                        max_fd = os.sysconf("SC_OPEN_MAX")
                    except (ValueError, OSError):
                        max_fd = 1024
                    os.closerange(3, min(max_fd, 65536))
                    os.execve(argv[0], argv, child_env)
                except BaseException:
                    os._exit(127)

            os.close(slave_fd)
            os.set_blocking(master_fd, False)
            sid = f"sim-{uuid.uuid4().hex[:8]}"
            sess: Dict[str, Any] = {
                "id": sid,
                "session_key": session_key,
                "pid": pid,
                "tty": slave_tty,
                "master_fd": master_fd,
                "screen": _TerminalScreenBuffer(max_chars=4096),
                "default_title": title,
            }
            try:
                sel.register(master_fd, selectors.EVENT_READ, data=("pty", sid))
            except Exception as exc:
                _stop_pty_session(sess, sel)
                return {"ok": False, "error": f"pty selector register failed: {exc}"}
            sessions[sid] = sess
            session_order.append(sid)
            _log(f"spawned session_key={session_key} id={sid} pid={pid} tty={slave_tty}")
            return {"ok": True, "id": sid, "pid": pid, "tty": slave_tty}

        if cmd == "stop_session":
            session_key = str(req.get("session_key") or "")
            removed = 0
            for old_id, old_sess in list(sessions.items()):
                if old_sess.get("session_key") == session_key:
                    _remove_session(old_id)
                    removed += 1
            return {"ok": True, "removed": removed}

        if cmd == "stop_all":
            removed = _stop_all_pty_sessions(sessions, session_order, sel)
            return {"ok": True, "removed": removed}

        if cmd == "ax_tail":
            sess = sessions.get(str(req.get("id") or "")) if req.get("id") else None
            if sess is None:
                req_pid = req.get("pid")
                if isinstance(req_pid, int) and req_pid > 0 and req_pid != os.getpid():
                    for cand in reversed([sessions[s] for s in session_order if s in sessions]):
                        if cand.get("pid") == req_pid:
                            sess = cand
                            break
            if sess is None:
                sess = _focused_session()
            if sess is None:
                return {"ok": True, "text": "", "cursor_utf16_offset": 0}
            screen: _TerminalScreenBuffer = sess["screen"]
            return {
                "ok": True,
                "id": sess["id"],
                "tty": sess["tty"],
                "text": screen.text,
                "cursor_utf16_offset": screen.cursor_utf16_offset,
            }

        if cmd == "focused_terminal":
            sess = _focused_session()
            if sess is None:
                return {"ok": True, "id": "", "tty": "", "pid": 0, "title": ""}
            screen = sess["screen"]
            title = screen.title or sess.get("default_title") or ""
            return {
                "ok": True,
                "id": sess["id"],
                "tty": sess["tty"],
                "pid": sess["pid"],
                "title": title,
            }

        if cmd == "resolve_terminal_id":
            target_tty = str(req.get("tty") or "")
            for sid in reversed(session_order):
                sess = sessions.get(sid)
                if sess is not None and sess.get("tty") == target_tty:
                    return {"ok": True, "id": sid}
            return {"ok": True, "id": ""}

        if cmd == "terminal_exists":
            sid = str(req.get("id") or "")
            return {"ok": True, "exists": sid in sessions}

        if cmd == "send_text":
            # Security invariant: never log `text` or raw JSON payload.
            sid = str(req.get("id") or "")
            text = req.get("text")
            sess = sessions.get(sid)
            if sess is None:
                return {"ok": False, "error": f"terminal not found: {sid}"}
            if not isinstance(text, str):
                return {"ok": False, "error": "text must be a string"}
            mfd = sess.get("master_fd")
            if not isinstance(mfd, int):
                return {"ok": False, "error": "pty closed"}
            try:
                _write_all_pty(mfd, text.encode("utf-8"))
            except (OSError, TimeoutError):
                return {"ok": False, "error": "pty write failed"}
            return {"ok": True}

        if cmd == "send_key":
            sid = str(req.get("id") or "")
            key = str(req.get("key") or "").lower()
            sess = sessions.get(sid)
            if sess is None:
                return {"ok": False, "error": f"terminal not found: {sid}"}
            mfd = sess.get("master_fd")
            if not isinstance(mfd, int):
                return {"ok": False, "error": "pty closed"}
            key_map = {"enter": b"\r", "return": b"\r", "tab": b"\t"}
            if key not in key_map:
                return {"ok": False, "error": f"unsupported key: {key}"}
            _write_all_pty(mfd, key_map[key])
            return {"ok": True}

        return {"ok": False, "error": f"unknown cmd: {cmd}"}

    tmp_ready = ready_file.with_suffix(".ready.tmp")
    tmp_ready.write_text(f"PTY_HOST_READY pid={os.getpid()}\n", encoding="utf-8")
    os.chmod(tmp_ready, 0o600)
    tmp_ready.replace(ready_file)
    _log(f"ready pid={os.getpid()} socket={sock_path}")

    try:
        while not stop_requested:
            events = sel.select(timeout=0.2)
            for key, _mask in events:
                kind, sid = key.data
                if kind == "server":
                    try:
                        conn, _ = server.accept()
                    except OSError:
                        continue
                    try:
                        conn.settimeout(2.0)
                        buf = bytearray()
                        while True:
                            chunk = conn.recv(4096)
                            if not chunk:
                                break
                            buf.extend(chunk)
                            if b"\n" in buf or len(buf) > 65536:
                                break
                        raw = buf.split(b"\n", 1)[0]
                        if not raw:
                            resp = {"ok": False, "error": "empty request"}
                        else:
                            req_obj = json.loads(raw.decode("utf-8"))
                            if not isinstance(req_obj, dict):
                                resp = {"ok": False, "error": "request must be object"}
                            else:
                                resp = _handle_command(req_obj)
                    except Exception as exc:
                        resp = {"ok": False, "error": str(exc)}
                    try:
                        conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
                    except OSError:
                        pass
                    finally:
                        conn.close()
                elif kind == "pty" and isinstance(sid, str):
                    sess = sessions.get(sid)
                    if sess is None:
                        continue
                    mfd = key.fileobj
                    try:
                        data = os.read(int(mfd), 8192)
                    except BlockingIOError:
                        continue
                    except OSError as exc:
                        if exc.errno in (errno.EINTR, errno.EAGAIN, errno.EWOULDBLOCK):
                            continue
                        data = b""
                    if not data:
                        _remove_session(sid)
                    else:
                        sess["screen"].feed(data)
            _reap_dead()
    finally:
        _stop_all_pty_sessions(sessions, session_order, sel)
        try:
            sel.unregister(server)
        except Exception:
            pass
        sel.close()
        server.close()
        sock_path.unlink(missing_ok=True)
        ready_file.unlink(missing_ok=True)
        _log("stopped cleanly")
    return 0


def _record_case_offset(run_dir: Path, case_id: str) -> None:
    err_log = run_dir / "termvault.err.log"
    offset = err_log.stat().st_size if err_log.is_file() else 0
    out = run_dir / "case_offsets" / f"{case_id}.json"
    out.write_text(json.dumps({"log_offset": offset, "started_at": time.time()}) + "\n", encoding="utf-8")


def _count_visible_app_windows(pid: int) -> int:
    script = _swift_count_visible_app_windows_source(pid)
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        return 0
    try:
        return int(res.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return 0


def _ensure_window_app_alive(manifest: Dict[str, Any], *, no_activate: bool = False) -> int:
    pid = manifest.get("app_pid")
    if not pid:
        raise RuntimeError("TermVault E2E app_pid missing from manifest; run launch-app --mode window first")
    try:
        os.kill(int(pid), 0)
    except OSError as err:
        raise RuntimeError(f"TermVault E2E pid={pid} is not running: {err}") from err
    if not no_activate:
        _activate_app_by_pid(int(pid))
    return int(pid)


def _create_conflict_copy(run_dir: Path, manifest: Dict[str, Any]) -> Path:
    fixture_bin = manifest.get("fixture_bin") or str(CORE_DIR / "bin" / "tv-e2e-fixture")
    conflict_path = run_dir / "fixture conflict.kdbx"
    spec = {
        "databaseName": "TermVaultE2E",
        "masterPassword": derive_secret(manifest["run_id"], "master"),
        "entries": [
            {
                "title": "conflict-sync-host",
                "username": "alice",
                "password": derive_secret(manifest["run_id"], "conflict-sync-host"),
                "url": "ssh://conflict.example.com",
                "tags": ["conflict", "e2e"],
                "notes": "Synthetic entry from sibling conflict KDBX copy",
            }
        ],
    }
    run_checked(
        [fixture_bin, "create-vault", "--output", str(conflict_path)],
        input_bytes=json.dumps(spec).encode("utf-8"),
    )
    return conflict_path


def cmd_trigger(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    case = get_case(args.case)
    trigger = case["trigger"]
    verify_cfg = case.get("verify", {})

    if verify_cfg.get("marker_file"):
        (run_dir / verify_cfg["marker_file"]).unlink(missing_ok=True)
    if verify_cfg.get("ccache_file"):
        (run_dir / verify_cfg["ccache_file"]).unlink(missing_ok=True)
    _record_case_offset(run_dir, case["id"])

    no_activate = bool(getattr(args, "no_activate", False))

    if trigger == "window_noop":
        pid = _ensure_window_app_alive(manifest, no_activate=no_activate)
        print(f"WINDOW_READY=true pid={pid} case={case['id']}")
        return 0

    if trigger == "window_stage_ephemeral_ssh_key":
        pid = _ensure_window_app_alive(manifest, no_activate=no_activate)
        fp = _stage_ephemeral_ssh_key(run_dir, manifest)
        print(f"WINDOW_READY=true pid={pid} staged=ephemeral_ssh_key fingerprint={fp}")
        return 0

    if trigger in ("window_ssh_sign_deny", "window_ssh_sign_approve"):
        pid = _ensure_window_app_alive(manifest, no_activate=no_activate)
        if manifest.get("ssh_sign_pid"):
            _kill_pid(manifest.get("ssh_sign_pid"), "ssh-agent-sign")
            manifest["ssh_sign_pid"] = None
            save_manifest(run_dir, manifest)
        result_file = run_dir / "results" / f"ssh_sign_{case['id']}.json"
        result_file.unlink(missing_ok=True)
        fixture_bin = manifest.get("fixture_bin") or str(CORE_DIR / "bin" / "tv-e2e-fixture")
        sock_path = Path(manifest["data_dir"]) / "ssh-agent.sock"
        err_log = run_dir / "termvault.err.log"
        log_offset = err_log.stat().st_size if err_log.is_file() else 0
        baseline_panel_count = 0
        try:
            baseline_info = _inspect_onscreen_windows(pid)
            baseline_panel_count = int(baseline_info.get("panel_window_count", 0))
        except Exception as exc:
            sys.stderr.write(f"[trigger] warning: baseline window inspect failed: {exc}\n")
        proc = subprocess.Popen(
            [
                fixture_bin,
                "ssh-agent-sign",
                "--socket",
                str(sock_path),
                "--key-title",
                "deploy-ed25519",
                "--timeout",
                "30s",
                "--result-file",
                str(result_file),
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        manifest["ssh_sign_pid"] = proc.pid
        save_manifest(run_dir, manifest)
        deadline = time.monotonic() + 6.0
        sheet_seen = False
        while time.monotonic() < deadline:
            if err_log.is_file():
                with open(err_log, "rb") as fh:
                    fh.seek(log_offset)
                    log_chunk = fh.read().decode("utf-8", errors="replace")
                    if (
                        "SSH authorization sheet requested" in log_chunk
                        or "requesting SSH authorization" in log_chunk
                    ):
                        sheet_seen = True
                        break
            try:
                win_info = _inspect_onscreen_windows(pid)
                windows_list = win_info.get("windows") or []
                if any(int(w.get("layer", 0)) == 8 for w in windows_list if isinstance(w, dict)):
                    sheet_seen = True
                    break
                if int(win_info.get("panel_window_count", 0)) > baseline_panel_count:
                    sheet_seen = True
                    break
                if len(windows_list) >= 2:
                    sheet_seen = True
                    break
            except Exception as exc:
                sys.stderr.write(f"[trigger] warning: window inspect failed: {exc}\n")
            if proc.poll() is not None:
                break
            time.sleep(0.15)
        if not sheet_seen:
            raise RuntimeError(f"SSH authorization sheet did not appear for {case['id']}")
        print(f"SSH_AUTH_TRIGGERED=true pid={proc.pid} case={case['id']} result_file={result_file}")
        return 0

    if trigger in ("window_cli_get_deny", "window_cli_get_approve"):
        pid = _ensure_window_app_alive(manifest, no_activate=no_activate)
        if manifest.get("cli_auth_pid"):
            _kill_pid(manifest.get("cli_auth_pid"), "cli-auth-probe")
            manifest["cli_auth_pid"] = None
            save_manifest(run_dir, manifest)
        result_file = run_dir / "results" / f"cli_auth_{case['id']}.json"
        result_file.unlink(missing_ok=True)
        tv_bin = manifest.get("tv_bin") or str(CORE_DIR / "bin" / "tv")
        sock_path = Path(manifest["data_dir"]) / "cli.sock"
        err_log = run_dir / "termvault.err.log"
        log_offset = err_log.stat().st_size if err_log.is_file() else 0
        baseline_panel_count = 0
        try:
            baseline_info = _inspect_onscreen_windows(pid)
            baseline_panel_count = int(baseline_info.get("panel_window_count", 0))
        except Exception as exc:
            sys.stderr.write(f"[trigger] warning: baseline window inspect failed: {exc}\n")

        helper_code = (
            "import hashlib, json, os, subprocess, sys; "
            "tv_bin, sock, entry, out_path = sys.argv[1:5]; "
            "env = os.environ.copy(); env['TERMVAULT_CLI_SOCK'] = sock; "
            "res = subprocess.run([tv_bin, 'get', entry], env=env, stdin=subprocess.DEVNULL, "
            "stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60); "
            "payload = {'ok': res.returncode == 0, 'returncode': res.returncode, "
            "'stdout_sha256': hashlib.sha256(res.stdout).hexdigest() if res.returncode == 0 else '', "
            "'error': res.stderr.decode('utf-8', errors='replace').strip()}; "
            "tmp = out_path + '.tmp'; "
            "open(tmp, 'w', encoding='utf-8').write(json.dumps(payload)); "
            "os.replace(tmp, out_path)"
        )
        proc = subprocess.Popen(
            [sys.executable, "-B", "-c", helper_code, tv_bin, str(sock_path), "bastion-totp", str(result_file)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        manifest["cli_auth_pid"] = proc.pid
        save_manifest(run_dir, manifest)
        deadline = time.monotonic() + 6.0
        sheet_seen = False
        while time.monotonic() < deadline:
            if err_log.is_file():
                with open(err_log, "rb") as fh:
                    fh.seek(log_offset)
                    log_chunk = fh.read().decode("utf-8", errors="replace")
                    if (
                        "CLI authorization sheet requested" in log_chunk
                        or "requesting CLI authorization" in log_chunk
                    ):
                        sheet_seen = True
                        break
            try:
                win_info = _inspect_onscreen_windows(pid)
                windows_list = win_info.get("windows") or []
                if any(int(w.get("layer", 0)) == 8 for w in windows_list if isinstance(w, dict)):
                    sheet_seen = True
                    break
                if int(win_info.get("panel_window_count", 0)) > baseline_panel_count:
                    sheet_seen = True
                    break
                if len(windows_list) >= 2:
                    sheet_seen = True
                    break
            except Exception as exc:
                sys.stderr.write(f"[trigger] warning: window inspect failed: {exc}\n")
            if proc.poll() is not None:
                break
            time.sleep(0.15)
        if not sheet_seen:
            raise RuntimeError(f"CLI authorization sheet did not appear for {case['id']}")
        print(f"CLI_AUTH_TRIGGERED=true pid={proc.pid} case={case['id']} result_file={result_file}")
        return 0

    if trigger == "window_create_conflict":
        conflict_path = _create_conflict_copy(run_dir, manifest)
        relaunch_args = argparse.Namespace(
            run_dir=str(run_dir),
            mode="window",
            locked=False,
            preserve_defaults=True,
            no_activate=no_activate,
        )
        rc = cmd_launch_app(relaunch_args)
        if rc != 0:
            return rc
        print(f"CONFLICT_CREATED=true path={conflict_path}")
        return 0

    smoke_sh = run_dir / "smoke.sh"

    if trigger == "direct_ssh_remote_kinit":
        cmd = f'/bin/bash "{smoke_sh}" direct_ssh_remote_kinit'
        if args.backend == "simulated":
            sock_path, host_pid = _ensure_pty_host(run_dir, manifest)
            manifest["terminal_backend"] = "simulated"
            manifest["terminal_sock"] = str(sock_path)
            manifest["pty_host_pid"] = host_pid
            save_manifest(run_dir, manifest)
            ssh_log = run_dir / "ssh-server.log"
            ssh_log_offset = ssh_log.stat().st_size if ssh_log.is_file() else 0
            spawn_resp = _pty_host_call(
                sock_path,
                {
                    "cmd": "spawn",
                    "session_key": "direct",
                    "stop_others": True,
                    "title": "remote-kinit",
                    "argv": ["/bin/bash", str(smoke_sh), "direct_ssh_remote_kinit"],
                    "env": {"LC_ALL": "C", "TERM": "xterm-256color"},
                },
            )
            sim_tty = str(spawn_resp.get("tty") or "")
            manifest["simulated_direct_id"] = spawn_resp.get("id")
            save_manifest(run_dir, manifest)
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                log_ready = False
                if ssh_log.is_file():
                    with open(ssh_log, "rb") as fh:
                        fh.seek(ssh_log_offset)
                        log_ready = "SSH_FIXTURE_REMOTE_KINIT_PROMPTED" in fh.read().decode("utf-8", errors="replace")
                if log_ready:
                    ax_resp = _pty_host_call(sock_path, {"cmd": "ax_tail", "id": spawn_resp.get("id")})
                    ax_text = str(ax_resp.get("text") or "").lower()
                    flags = _read_tty_flags(sim_tty)
                    if "password" in ax_text and flags == (False, False):
                        print(f"PROMPT_READY=true mode=direct_ssh_remote_kinit backend=simulated tty={sim_tty}")
                        return 0
                time.sleep(0.1)
            _pty_host_call(sock_path, {"cmd": "stop_session", "session_key": "direct"})
            raise RuntimeError("timed out waiting for simulated direct_ssh_remote_kinit password prompt")
        if args.backend == "manual":
            print("TRIGGER_MODE=manual")
            print(f"RUN_IN_GHOSTTY={cmd}")
            return 3
        prev_win = manifest.get("direct_ghostty_window_id")
        if prev_win:
            if not _close_ghostty_window(prev_win):
                raise RuntimeError(
                    f"failed to close previous direct Ghostty window {prev_win}; preserving id in manifest"
                )
            manifest["direct_ghostty_window_id"] = None
            save_manifest(run_dir, manifest)
        ssh_log = run_dir / "ssh-server.log"
        ssh_log_offset = ssh_log.stat().st_size if ssh_log.is_file() else 0
        ok, info = _open_ghostty_window(cmd, ["LC_ALL=C"])
        if not ok:
            if args.backend == "auto":
                print(f"TRIGGER_MODE=manual reason={info}")
                print(f"RUN_IN_GHOSTTY={cmd}")
                return 3
            raise RuntimeError(f"Ghostty AppleScript failed: {info}")
        manifest["direct_ghostty_window_id"] = info
        save_manifest(run_dir, manifest)
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            if ssh_log.is_file():
                with open(ssh_log, "rb") as fh:
                    fh.seek(ssh_log_offset)
                    if "SSH_FIXTURE_REMOTE_KINIT_PROMPTED" in fh.read().decode("utf-8", errors="replace"):
                        print(f"PROMPT_READY=true mode=direct_ssh_remote_kinit window_id={info}")
                        return 0
            time.sleep(0.1)
        if _close_ghostty_window(info):
            manifest["direct_ghostty_window_id"] = None
            save_manifest(run_dir, manifest)
        raise RuntimeError("timed out waiting for SSH_FIXTURE_REMOTE_KINIT_PROMPTED")

    if trigger == "direct_kinit":
        cmd = f'/bin/bash "{smoke_sh}" direct_kinit'
        if args.backend == "simulated":
            sock_path, host_pid = _ensure_pty_host(run_dir, manifest)
            manifest["terminal_backend"] = "simulated"
            manifest["terminal_sock"] = str(sock_path)
            manifest["pty_host_pid"] = host_pid
            save_manifest(run_dir, manifest)
            spawn_resp = _pty_host_call(
                sock_path,
                {
                    "cmd": "spawn",
                    "session_key": "direct",
                    "stop_others": True,
                    "title": "kinit",
                    "argv": ["/bin/bash", str(smoke_sh), "direct_kinit"],
                    "env": {"LC_ALL": "C", "TERM": "xterm-256color"},
                },
            )
            sim_tty = str(spawn_resp.get("tty") or "")
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                if _read_tty_flags(sim_tty) == (True, False):
                    print(f"PROMPT_READY=true mode=direct_kinit backend=simulated tty={sim_tty}")
                    return 0
                time.sleep(0.1)
            _pty_host_call(sock_path, {"cmd": "stop_session", "session_key": "direct"})
            raise RuntimeError("timed out waiting for simulated direct_kinit echo-off prompt")
        if args.backend == "manual":
            print("TRIGGER_MODE=manual")
            print(f"RUN_IN_GHOSTTY={cmd}")
            return 3
        ok, info = _open_ghostty_window(cmd, ["LC_ALL=C"])
        if not ok:
            if args.backend == "auto":
                print(f"TRIGGER_MODE=manual reason={info}")
                print(f"RUN_IN_GHOSTTY={cmd}")
                return 3
            raise RuntimeError(f"Ghostty AppleScript failed: {info}")
        manifest["direct_ghostty_window_id"] = info
        save_manifest(run_dir, manifest)
        print(f"TRIGGER_MODE=ghostty-applescript window_id={info}")
        return 0

    if trigger == "window_open_then_tmux_kinit":
        app_alive = False
        expected_backend = "simulated" if args.backend == "simulated" else "ghostty"
        if (
            manifest.get("app_mode") == "window"
            and manifest.get("app_pid")
            and manifest.get("terminal_backend") == expected_backend
        ):
            try:
                os.kill(int(manifest["app_pid"]), 0)
                app_alive = _has_visible_app_window(int(manifest["app_pid"]))
            except OSError:
                app_alive = False
        if not app_alive:
            launch_args = argparse.Namespace(
                run_dir=str(run_dir),
                mode="window",
                locked=False,
                preserve_defaults=False,
                no_activate=(args.backend == "simulated" or no_activate),
                simulated_terminal=(args.backend == "simulated"),
            )
            rc = cmd_launch_app(launch_args)
            if rc != 0:
                return rc
            manifest = load_manifest(run_dir)
        _record_case_offset(run_dir, case["id"])

    tmux_bin = find_executable("tmux")
    if not tmux_bin:
        raise RuntimeError("tmux not found")

    if args.backend == "simulated":
        sock_path, host_pid = _ensure_pty_host(run_dir, manifest)
        manifest["terminal_backend"] = "simulated"
        manifest["terminal_sock"] = str(sock_path)
        manifest["pty_host_pid"] = host_pid
        save_manifest(run_dir, manifest)
        _pty_host_call(sock_path, {"cmd": "stop_session", "session_key": "direct"})

    subcmd_map = {
        "tmux_kinit": "kinit",
        "window_open_then_tmux_kinit": "kinit",
        "tmux_ssh": "ssh",
        "tmux_plain_shell": "plain",
    }
    if trigger not in subcmd_map:
        raise RuntimeError(f"unsupported trigger type: {trigger}")
    subcmd = subcmd_map[trigger]
    pane_cmd = f'/bin/bash "{smoke_sh}" {subcmd}'
    env = _tmux_env(manifest)

    has_session = (
        subprocess.run(
            [tmux_bin, "has-session", "-t", TMUX_SESSION],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode
        == 0
    )
    if not has_session:
        run_checked(
            [tmux_bin, "-f", "/dev/null", "new-session", "-d", "-s", TMUX_SESSION, pane_cmd],
            env=env,
        )
        run_checked(
            [tmux_bin, "set-option", "-t", TMUX_SESSION, "remain-on-exit", "on"],
            env=env,
        )
    else:
        pane_id = _tmux_first_pane_id(tmux_bin, manifest)
        run_checked(
            [tmux_bin, "respawn-pane", "-k", "-t", pane_id, pane_cmd],
            env=env,
        )

    attached = _tmux_has_client(tmux_bin, manifest)
    attach_cmd = f'/bin/bash "{run_dir / "attach-tmux.sh"}"'
    manual_cmd = f'TMUX_TMPDIR="{manifest["tmux_tmpdir"]}" {attach_cmd}'

    if not attached:
        if args.backend == "simulated":
            sock_path = Path(manifest["terminal_sock"])
            _pty_host_call(
                sock_path,
                {
                    "cmd": "spawn",
                    "session_key": "tmux",
                    "stop_others": False,
                    "title": "tmux",
                    "argv": ["/bin/bash", str(run_dir / "attach-tmux.sh")],
                    "env": {
                        "TMUX_TMPDIR": manifest["tmux_tmpdir"],
                        "TERM": "xterm-256color",
                        "LC_CTYPE": "UTF-8",
                    },
                },
            )
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                if _tmux_has_client(tmux_bin, manifest):
                    attached = True
                    break
                time.sleep(0.1)
            if not attached:
                try:
                    _pty_host_call(sock_path, {"cmd": "stop_session", "session_key": "tmux"}, timeout=1.0)
                except (OSError, ValueError, RuntimeError):
                    pass
                raise RuntimeError("pty-host spawned attach-tmux.sh, but tmux client did not attach")
        elif args.backend == "manual":
            print("TRIGGER_MODE=manual")
            print(f"RUN_IN_GHOSTTY={manual_cmd}")
            return 3
        else:
            ok, info = _open_ghostty_window(
                attach_cmd, [f'TMUX_TMPDIR={manifest["tmux_tmpdir"]}']
            )
            if not ok:
                if args.backend == "auto":
                    print(f"TRIGGER_MODE=manual reason={info}")
                    print(f"RUN_IN_GHOSTTY={manual_cmd}")
                    return 3
                raise RuntimeError(f"Ghostty AppleScript failed: {info}")
            manifest["ghostty_window_id"] = info
            save_manifest(run_dir, manifest)
            # Wait for tmux client attach
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                if _tmux_has_client(tmux_bin, manifest):
                    attached = True
                    break
                time.sleep(0.1)
            if not attached:
                raise RuntimeError("Ghostty opened E2E window, but tmux client did not attach")
    else:
        if args.backend not in ("manual", "simulated"):
            _activate_ghostty_window(manifest.get("ghostty_window_id"))

    if trigger == "tmux_plain_shell":
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if (run_dir / "plain.ok").is_file():
                print("PLAIN_READY=true")
                return 0
            time.sleep(0.1)
        raise RuntimeError("plain echo shell fixture did not write plain.ok in time")

    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        pane = _tmux_active_pane(tmux_bin, manifest)
        if pane:
            pane_id, pane_tty = pane
            flags = _read_tty_flags(pane_tty)
            if flags == (True, False):
                print(f"PROMPT_READY=true pane={pane_id} tty={pane_tty}")
                return 0
        time.sleep(0.1)

    raise RuntimeError(f"timed out waiting for echo-off password prompt on case {case['id']}")


def _inspect_onscreen_windows(pid: int, compare_bundle_id: str = "") -> Dict[str, Any]:
    script = _swift_inspect_onscreen_windows_source(pid, compare_bundle_id)
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=10,
    )
    return json.loads(res.stdout.decode("utf-8"))


def cmd_inspect_windows(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    pid = manifest.get("app_pid")
    if not pid:
        raise SystemExit("[inspect-windows] missing app_pid in manifest")
    payload = _inspect_onscreen_windows(int(pid), args.compare_bundle_id)
    print(json.dumps(payload, ensure_ascii=False))
    return 0


def _has_visible_app_window(pid: int) -> bool:
    """Return True if pid owns an on-screen HUD or main window (excluding status bar items)."""
    script = _swift_has_visible_app_window_source(pid)
    res = subprocess.run(
        ["/usr/bin/swift", "-e", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        raise RuntimeError(f"CGWindowListCopyWindowInfo check failed: {res.stderr.strip()}")
    return "VISIBLE" in res.stdout.strip().splitlines()


def _frontmost_bundle_id() -> str:
    res = subprocess.run(
        [
            "/usr/bin/swift",
            "-e",
            _swift_frontmost_bundle_id_source(),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        raise RuntimeError(f"frontmost bundle check failed: {res.stderr.strip()}")
    return res.stdout.strip()


def _inspect_vault_on_disk(run_dir: Path, manifest: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], Dict[str, Dict[str, Any]], Dict[str, Dict[str, Any]]]:
    inspect_data = run_dir / f".inspect-{uuid.uuid4().hex}"
    inspect_data.mkdir(parents=True, mode=0o700, exist_ok=True)
    proc = subprocess.Popen(
        [manifest["core_bin"], "--data-dir", str(inspect_data)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        _rpc_call(
            proc,
            1,
            "vault.open",
            {
                "path": manifest["vault_path"],
                "password": derive_secret(manifest["run_id"], "master"),
                "keyFilePath": "",
            },
        )
        entries = _rpc_call(proc, 2, "entries.list", {"includeRecycleBin": True})
        secrets: Dict[str, Dict[str, Any]] = {}
        pubkeys: Dict[str, Dict[str, Any]] = {}
        req_id = 100
        for e in entries:
            uid = e["uuid"]
            req_id += 1
            secrets[uid] = _rpc_call(proc, req_id, "entry.get_secret", {"uuid": uid})
            if e.get("kind") == "ssh_key":
                req_id += 1
                pubkeys[uid] = _rpc_call(proc, req_id, "entry.get_public_key", {"uuid": uid})
        return entries, secrets, pubkeys
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        shutil.rmtree(inspect_data, ignore_errors=True)


def _normalize_key_name(name: str) -> str:
    low = name.strip().lower()
    if low.startswith("id_"):
        low = low[3:]
    return low.replace("-", "_")


def _read_app_defaults() -> Dict[str, Any]:
    res = subprocess.run(
        ["/usr/bin/defaults", "export", E2E_BUNDLE_ID, "-"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    if res.returncode != 0 or not res.stdout:
        return {}
    return plistlib.loads(res.stdout)


def cmd_verify(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    case = get_case(args.case)
    verify_cfg = case.get("verify", {})
    offset_file = run_dir / "case_offsets" / f"{case['id']}.json"
    log_offset = 0
    if offset_file.is_file():
        log_offset = int(json.loads(offset_file.read_text(encoding="utf-8")).get("log_offset", 0))

    failures: List[str] = []
    marker_ok = True
    marker_name = verify_cfg.get("marker_file")
    if marker_name:
        marker_path = run_dir / marker_name
        deadline = time.monotonic() + args.timeout
        while time.monotonic() < deadline and not marker_path.is_file():
            time.sleep(0.15)
        marker_ok = marker_path.is_file()
        if not marker_ok:
            failures.append(f"missing marker file: {marker_name}")

    wait_seconds = float(verify_cfg.get("wait_seconds", 0))
    no_hud_window_ok: Optional[bool] = None
    if verify_cfg.get("assert_no_hud_window") and manifest.get("app_pid"):
        target_pid = int(manifest["app_pid"])
        window_seen = False
        end_at = time.monotonic() + max(wait_seconds, 0.5)
        while True:
            if _has_visible_app_window(target_pid):
                window_seen = True
                break
            remaining = end_at - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(0.5, remaining))
        no_hud_window_ok = not window_seen
        if window_seen:
            failures.append("unexpected visible TermVault E2E window detected")
    elif wait_seconds > 0:
        time.sleep(wait_seconds)

    klist_ok = None
    if verify_cfg.get("check_klist"):
        ccache = run_dir / verify_cfg.get("ccache_file", "kinit.ccache")
        res = subprocess.run(
            [KLIST_BIN, "-c", f"FILE:{ccache}"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        klist_ok = res.returncode == 0 and "alice@EXAMPLE.COM" in res.stdout
        if not klist_ok:
            failures.append("klist did not confirm synthetic ticket for alice@EXAMPLE.COM")

    backend = str(manifest.get("terminal_backend") or "ghostty")
    err_log = run_dir / "termvault.err.log"
    by_backend = verify_cfg.get("log_must_contain_by_backend") or {}
    required_needles = list(verify_cfg.get("log_must_contain", [])) + list(by_backend.get(backend, []))
    any_needles = verify_cfg.get("log_must_contain_any") or []
    expected_frontmost = verify_cfg.get("assert_frontmost_bundle_id")
    reactivate_marker = (
        f"E2E_SIMULATED_REACTIVATE pid={manifest.get('pty_host_pid')}"
        if expected_frontmost and backend == "simulated"
        else ""
    )
    if reactivate_marker:
        required_needles.append(reactivate_marker)

    def _read_log_slice() -> str:
        if not err_log.is_file():
            return ""
        with open(err_log, "rb") as fh:
            fh.seek(log_offset)
            return fh.read().decode("utf-8", errors="replace")

    log_slice = _read_log_slice()
    if required_needles or any_needles:
        log_deadline = time.monotonic() + min(float(args.timeout), 3.0)
        while time.monotonic() < log_deadline:
            missing_req = any(n not in log_slice for n in required_needles)
            missing_any = bool(any_needles) and not any(n in log_slice for n in any_needles)
            if not missing_req and not missing_any:
                break
            time.sleep(0.1)
            log_slice = _read_log_slice()

    frontmost_bundle_ok: Optional[bool] = None
    observed_frontmost_bundle_id: Optional[str] = None
    if expected_frontmost:
        if backend == "simulated":
            deadline = time.monotonic() + 2.0
            visual_hijack = False
            min_z_seen: Any = None
            cmp_z_seen: Any = None
            while True:
                observed_frontmost_bundle_id = _frontmost_bundle_id()
                no_hijack = observed_frontmost_bundle_id != E2E_BUNDLE_ID
                if manifest.get("app_pid") and observed_frontmost_bundle_id:
                    win_info = _inspect_onscreen_windows(int(manifest["app_pid"]), observed_frontmost_bundle_id)
                    min_z_seen = win_info.get("min_target_z")
                    cmp_z_seen = win_info.get("compare_normal_z")
                    visual_hijack = (
                        min_z_seen is not None
                        and cmp_z_seen is not None
                        and int(min_z_seen) < int(cmp_z_seen)
                    )
                else:
                    visual_hijack = False
                if no_hijack and not visual_hijack:
                    break
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.15)
            reactivate_ok = reactivate_marker in log_slice
            frontmost_bundle_ok = no_hijack and not visual_hijack and reactivate_ok
            if not no_hijack:
                failures.append(
                    f"TermVault E2E hijacked foreground in simulated mode (frontmost={observed_frontmost_bundle_id!r})"
                )
            if visual_hijack:
                failures.append(
                    f"TermVault E2E visually raised above {observed_frontmost_bundle_id} "
                    f"(min_target_z={min_z_seen} compare_normal_z={cmp_z_seen})"
                )
            if not reactivate_ok:
                failures.append(f"log missing expected simulated reactivate marker: {reactivate_marker}")
        else:
            deadline = time.monotonic() + 2.0
            while True:
                observed_frontmost_bundle_id = _frontmost_bundle_id()
                if observed_frontmost_bundle_id == expected_frontmost:
                    frontmost_bundle_ok = True
                    break
                if time.monotonic() >= deadline:
                    frontmost_bundle_ok = False
                    failures.append(
                        f"expected frontmost bundle {expected_frontmost}, got {observed_frontmost_bundle_id!r}"
                    )
                    break
                time.sleep(0.2)

    main_window_behind_ok: Optional[bool] = None
    behind_bundle = verify_cfg.get("assert_main_window_behind_bundle_id")
    if behind_bundle and manifest.get("app_pid"):
        if backend == "simulated":
            deadline = time.monotonic() + 2.0
            while True:
                observed = _frontmost_bundle_id()
                if observed == E2E_BUNDLE_ID:
                    main_window_behind_ok = False
                    if time.monotonic() >= deadline:
                        failures.append(
                            f"expected TermVault E2E behind frontmost app in simulated mode, got frontmost={observed!r}"
                        )
                        break
                    time.sleep(0.15)
                    continue
                win_info = _inspect_onscreen_windows(int(manifest["app_pid"]), observed)
                main_z = win_info.get("target_main_z")
                cmp_z = win_info.get("compare_normal_z")
                if main_z is None or (bool(observed) and cmp_z is not None and int(cmp_z) < int(main_z)):
                    main_window_behind_ok = True
                    break
                if time.monotonic() >= deadline:
                    main_window_behind_ok = False
                    failures.append(
                        f"expected TermVault E2E main window behind {observed!r}, got target_main_z={main_z} compare_normal_z={cmp_z}"
                    )
                    break
                time.sleep(0.15)
        else:
            deadline = time.monotonic() + 2.0
            while True:
                win_info = _inspect_onscreen_windows(int(manifest["app_pid"]), behind_bundle)
                main_z = win_info.get("target_main_z")
                cmp_z = win_info.get("compare_normal_z")
                if main_z is None or (cmp_z is not None and int(cmp_z) < int(main_z)):
                    main_window_behind_ok = True
                    break
                if time.monotonic() >= deadline:
                    main_window_behind_ok = False
                    failures.append(
                        f"expected TermVault E2E main window behind {behind_bundle}, got target_main_z={main_z} compare_normal_z={cmp_z}"
                    )
                    break
                time.sleep(0.2)

    data_dir = Path(manifest["data_dir"])
    cli_status: Optional[Dict[str, Any]] = None
    need_cli_status = (
        "expect_unlocked" in verify_cfg
        or "expect_ssh_policy" in verify_cfg
        or "expect_cli_policy" in verify_cfg
    )
    if need_cli_status:
        try:
            resp = _cli_sock_call(data_dir, {"command": "status"}, timeout=3.0)
            if resp.get("ok"):
                cli_status = resp.get("data") or {}
            else:
                failures.append(f"cli.sock status returned error: {resp.get('error')}")
        except (OSError, ValueError, RuntimeError) as err:
            failures.append(f"cli.sock status failed: {err}")

    if "expect_unlocked" in verify_cfg and cli_status is not None:
        want = bool(verify_cfg["expect_unlocked"])
        got = bool(cli_status.get("unlocked"))
        if got != want:
            failures.append(f"expected unlocked={want}, got {got}")

    if "expect_ssh_policy" in verify_cfg and cli_status is not None:
        want = str(verify_cfg["expect_ssh_policy"])
        got = str(cli_status.get("sshPolicy", ""))
        if got != want:
            failures.append(f"expected sshPolicy={want!r}, got {got!r}")

    if "expect_cli_policy" in verify_cfg and cli_status is not None:
        want = str(verify_cfg["expect_cli_policy"])
        got = str(cli_status.get("cliPolicy", ""))
        if got != want:
            failures.append(f"expected cliPolicy={want!r}, got {got!r}")

    if "expect_min_ssh_agent_keys" in verify_cfg or "expect_ssh_agent_key_titles" in verify_cfg:
        try:
            resp = _cli_sock_call(data_dir, {"command": "ssh-list"}, timeout=3.0)
            if not resp.get("ok"):
                failures.append(f"cli.sock ssh-list returned error: {resp.get('error')}")
            else:
                keys = resp.get("data") or []
                min_keys = int(verify_cfg.get("expect_min_ssh_agent_keys", 0))
                if len(keys) < min_keys:
                    failures.append(f"expected >= {min_keys} SSH agent keys, got {len(keys)}")
                for title in verify_cfg.get("expect_ssh_agent_key_titles", []):
                    norm_want = _normalize_key_name(title)
                    if not any(
                        _normalize_key_name(str(k.get("title", ""))) == norm_want
                        or norm_want in _normalize_key_name(str(k.get("comment", "")))
                        for k in keys
                    ):
                        failures.append(f"SSH agent missing expected key: {title}")
        except (OSError, ValueError, RuntimeError) as err:
            failures.append(f"cli.sock ssh-list failed: {err}")

    need_disk_inspect = (
        bool(verify_cfg.get("expect_entries_present"))
        or bool(verify_cfg.get("expect_entries_absent"))
        or bool(verify_cfg.get("expect_fingerprint_match_ssh_key_title"))
    )
    if need_disk_inspect:
        try:
            disk_entries, disk_secrets, disk_pubkeys = _inspect_vault_on_disk(run_dir, manifest)
            by_title: Dict[str, List[Dict[str, Any]]] = {}
            for e in disk_entries:
                by_title.setdefault(e["title"], []).append(e)

            for spec in verify_cfg.get("expect_entries_present", []):
                title = spec["title"]
                matches = by_title.get(title, [])
                if not matches:
                    failures.append(f"vault missing expected entry: {title}")
                    continue
                e = matches[0]
                sec = disk_secrets.get(e["uuid"], {})
                if "kind" in spec and e.get("kind") != spec["kind"]:
                    failures.append(f"entry {title}: expected kind={spec['kind']}, got {e.get('kind')}")
                if "favorite" in spec and bool(e.get("favorite")) != bool(spec["favorite"]):
                    failures.append(f"entry {title}: expected favorite={spec['favorite']}, got {e.get('favorite')}")
                if "has_totp" in spec and bool(e.get("hasTOTP")) != bool(spec["has_totp"]):
                    failures.append(f"entry {title}: expected hasTOTP={spec['has_totp']}, got {e.get('hasTOTP')}")
                if "in_recycle_bin" in spec and bool(e.get("inRecycleBin")) != bool(spec["in_recycle_bin"]):
                    failures.append(f"entry {title}: expected inRecycleBin={spec['in_recycle_bin']}, got {e.get('inRecycleBin')}")
                if "username" in spec and e.get("username") != spec["username"]:
                    failures.append(f"entry {title}: expected username={spec['username']!r}, got {e.get('username')!r}")
                if "auto_type_sequence" in spec and e.get("autoTypeSequence") != spec["auto_type_sequence"]:
                    failures.append(
                        f"entry {title}: expected autoTypeSequence={spec['auto_type_sequence']!r}, got {e.get('autoTypeSequence')!r}"
                    )
                if "ssh_confirm" in spec and bool(e.get("sshConfirm")) != bool(spec["ssh_confirm"]):
                    failures.append(f"entry {title}: expected sshConfirm={spec['ssh_confirm']}, got {e.get('sshConfirm')}")
                if "min_history_count" in spec and int(e.get("historyCount", 0)) < int(spec["min_history_count"]):
                    failures.append(
                        f"entry {title}: expected historyCount>={spec['min_history_count']}, got {e.get('historyCount', 0)}"
                    )
                if "notes_contains" in spec and spec["notes_contains"] not in str(sec.get("notes", "")):
                    failures.append(f"entry {title}: notes missing {spec['notes_contains']!r}")

            for title in verify_cfg.get("expect_entries_absent", []):
                if any(not e.get("inRecycleBin") for e in by_title.get(title, [])):
                    failures.append(f"vault unexpectedly contains active entry: {title}")

            fp_title = verify_cfg.get("expect_fingerprint_match_ssh_key_title")
            if fp_title:
                fp_file = run_dir / "ephemeral_ssh_key.fp"
                if not fp_file.is_file():
                    failures.append("missing ephemeral_ssh_key.fp")
                else:
                    expected_fp = fp_file.read_text(encoding="utf-8").strip()
                    matches = by_title.get(fp_title, [])
                    if not matches:
                        failures.append(f"missing SSH key entry for fingerprint check: {fp_title}")
                    else:
                        got_fp = str(disk_pubkeys.get(matches[0]["uuid"], {}).get("fingerprint", ""))
                        if got_fp != expected_fp:
                            failures.append(f"SSH key {fp_title} fingerprint mismatch: got {got_fp!r}, want {expected_fp!r}")
        except (OSError, ValueError, RuntimeError) as err:
            failures.append(f"disk vault inspection failed: {err}")

    clip_cfg = verify_cfg.get("expect_clipboard")
    clipboard_ok: Optional[bool] = None
    if clip_cfg:
        try:
            text, types = _read_clipboard()
            clip_fails: List[str] = []
            want_concealed = bool(clip_cfg.get("concealed", False))
            required_concealed_types = (
                "org.nspasteboard.ConcealedType",
                "org.nspasteboard.TransientType",
                "org.nspasteboard.AutoGeneratedType",
            )
            if want_concealed:
                for t in required_concealed_types:
                    if t not in types:
                        clip_fails.append(f"clipboard missing marker type: {t}")
            if "secret_label" in clip_cfg:
                expected_val = derive_secret(manifest["run_id"], clip_cfg["secret_label"])
                if text != expected_val:
                    clip_fails.append(f"clipboard content did not match derived secret label={clip_cfg['secret_label']}")
            if "equals" in clip_cfg and text != clip_cfg["equals"]:
                clip_fails.append("clipboard content did not match expected literal")
            if "prefix" in clip_cfg and not text.startswith(clip_cfg["prefix"]):
                clip_fails.append(f"clipboard content missing expected prefix {clip_cfg['prefix']!r}")
            if clip_cfg.get("is_six_digit_otp"):
                valid_codes = {_generate_rfc6238_totp("JBSWY3DPEHPK3PXP", off) for off in (-1, 0, 1)}
                if text not in valid_codes:
                    clip_fails.append("clipboard content did not match valid RFC 6238 6-digit OTP window")
            clipboard_ok = len(clip_fails) == 0
            failures.extend(clip_fails)
            if want_concealed or clip_cfg.get("clear_after"):
                _clear_clipboard()
        except (OSError, ValueError, subprocess.SubprocessError) as err:
            clipboard_ok = False
            failures.append(f"clipboard verification failed: {err}")

    if "expect_defaults" in verify_cfg:
        defaults = _read_app_defaults()
        for k, want in verify_cfg["expect_defaults"].items():
            got = defaults.get(k)
            if got != want:
                failures.append(f"defaults[{k!r}] expected {want!r}, got {got!r}")

    if verify_cfg.get("expect_backup_created"):
        backup_dir = run_dir / "Backups"
        backups = sorted(backup_dir.glob("terminal-*.kdbx")) if backup_dir.is_dir() else []
        if not any(b.stat().st_size > 0 for b in backups):
            failures.append("expected non-empty backup snapshot under <run_dir>/Backups/terminal-*.kdbx")

    if verify_cfg.get("expect_conflict_resolved"):
        conflict_file = run_dir / "fixture conflict.kdbx"
        if conflict_file.exists():
            failures.append("conflict sibling file still exists after merge")
        resolved_dir = data_dir / "backups"
        resolved = sorted(resolved_dir.glob("resolved-*")) if resolved_dir.is_dir() else []
        if not resolved:
            failures.append("expected archived resolved-* conflict copy in <data_dir>/backups")

    sign_cfg = verify_cfg.get("expect_ssh_sign_result")
    if sign_cfg:
        sign_pid = manifest.get("ssh_sign_pid")
        sign_file = run_dir / sign_cfg["file"]
        deadline = time.monotonic() + min(args.timeout, 10.0)
        while time.monotonic() < deadline and not sign_file.is_file():
            time.sleep(0.15)
        if sign_pid:
            deadline_wait = time.monotonic() + 2.0
            while time.monotonic() < deadline_wait:
                try:
                    os.kill(int(sign_pid), 0)
                except OSError:
                    break
                time.sleep(0.1)
        if not sign_file.is_file():
            failures.append(f"missing ssh-agent-sign result file: {sign_cfg['file']}")
        else:
            res_obj = json.loads(sign_file.read_text(encoding="utf-8"))
            if bool(res_obj.get("ok")) != bool(sign_cfg["ok"]):
                failures.append(f"ssh-agent-sign expected ok={sign_cfg['ok']}, got {res_obj.get('ok')} ({res_obj.get('error', '')})")

    cli_auth_cfg = verify_cfg.get("expect_cli_auth_result")
    if cli_auth_cfg:
        cli_pid = manifest.get("cli_auth_pid")
        cli_file = run_dir / cli_auth_cfg["file"]
        deadline = time.monotonic() + min(args.timeout, 10.0)
        while time.monotonic() < deadline and not cli_file.is_file():
            time.sleep(0.15)
        if cli_pid:
            deadline_wait = time.monotonic() + 2.0
            while time.monotonic() < deadline_wait:
                try:
                    os.kill(int(cli_pid), 0)
                except OSError:
                    break
                time.sleep(0.1)
        if not cli_file.is_file():
            failures.append(f"missing cli-auth result file: {cli_auth_cfg['file']}")
        else:
            res_obj = json.loads(cli_file.read_text(encoding="utf-8"))
            if bool(res_obj.get("ok")) != bool(cli_auth_cfg["ok"]):
                failures.append(
                    f"cli-auth expected ok={cli_auth_cfg['ok']}, got {res_obj.get('ok')} ({res_obj.get('error', '')})"
                )
            elif cli_auth_cfg.get("ok") and cli_auth_cfg.get("secret_label"):
                want_sha = hashlib.sha256(
                    derive_secret(manifest["run_id"], cli_auth_cfg["secret_label"]).encode("utf-8")
                ).hexdigest()
                got_sha = str(res_obj.get("stdout_sha256", ""))
                if got_sha != want_sha:
                    failures.append("cli-auth stdout sha256 did not match expected synthetic secret")

    matched_lines: List[str] = []
    for needle in verify_cfg.get("log_must_contain", []):
        if needle not in log_slice:
            failures.append(f"log missing expected text: {needle}")
        else:
            for line in log_slice.splitlines():
                if needle in line and line not in matched_lines:
                    matched_lines.append(line)

    by_backend = verify_cfg.get("log_must_contain_by_backend") or {}
    for needle in by_backend.get(backend, []):
        if needle not in log_slice:
            failures.append(f"log missing expected text for backend={backend}: {needle}")
        else:
            for line in log_slice.splitlines():
                if needle in line and line not in matched_lines:
                    matched_lines.append(line)

    any_needles = verify_cfg.get("log_must_contain_any") or []
    if any_needles:
        matched_any = False
        for needle in any_needles:
            if needle in log_slice:
                matched_any = True
                for line in log_slice.splitlines():
                    if needle in line and line not in matched_lines:
                        matched_lines.append(line)
        if not matched_any:
            failures.append(f"log missing any of expected texts: {any_needles}")

    for forbidden in verify_cfg.get("log_must_not_contain", []):
        if forbidden in log_slice:
            failures.append(f"log contained forbidden text: {forbidden}")

    scan_paths = [
        run_dir / "termvault.err.log",
        run_dir / "pty-host.log",
        run_dir / "manifest.json",
        run_dir / "kdc.log",
        run_dir / "ssh-server.log",
    ]
    results_dir = run_dir / "results"
    if results_dir.is_dir():
        scan_paths.extend(sorted(results_dir.glob("*.json")))
    leaked = assert_no_secret_leaks(scan_paths, all_derived_secrets(manifest["run_id"]))
    if leaked:
        failures.append(f"plaintext synthetic secret leaked in: {leaked}")

    result = {
        "case_id": case["id"],
        "passed": len(failures) == 0,
        "marker_ok": marker_ok,
        "klist_ok": klist_ok,
        "no_hud_window_ok": no_hud_window_ok,
        "clipboard_ok": clipboard_ok,
        "frontmost_bundle_ok": frontmost_bundle_ok,
        "main_window_behind_ok": main_window_behind_ok,
        "observed_frontmost_bundle_id": observed_frontmost_bundle_id,
        "matched_log_lines": matched_lines,
        "failures": failures,
    }
    out = results_dir / f"{case['id']}.json"
    out.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result["passed"] else 1


def _kill_pid(pid: Optional[int], label: str) -> None:
    if not pid or pid <= 1:
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except PermissionError:
        sys.stderr.write(f"[cleanup] permission denied killing {label} pid={pid}\n")
        return
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(0.05)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass


def cmd_cleanup(args: argparse.Namespace) -> int:
    raw_run_dir = Path(args.run_dir)
    if raw_run_dir.is_symlink():
        raise SystemExit(f"[cleanup] refusing symlink run_dir: {raw_run_dir}")
    run_dir = raw_run_dir.resolve()
    if not run_dir.exists():
        print(f"[cleanup] run_dir already absent: {run_dir}")
        return 0
    if str(REPO_ROOT) in str(run_dir):
        raise SystemExit("[cleanup] refusing to remove path inside repository")

    keep_marker = run_dir / ".keep-logs"
    if args.keep_logs and keep_marker.is_file() and not keep_marker.is_symlink():
        print(f"[cleanup] sanitized logs already retained at {run_dir}")
        return 0

    manifest_path = run_dir / "manifest.json"
    manifest: Dict[str, Any] = {}
    if manifest_path.is_file() and not manifest_path.is_symlink():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    for key, kind in (
        ("cli_auth_pid", "cli-auth-probe"),
        ("ssh_sign_pid", "ssh-agent-sign"),
        ("pty_host_pid", "pty-host"),
        ("app_pid", "app"),
        ("kdc_pid", "kdc"),
        ("ssh_pid", "ssh-server"),
    ):
        pid_val = manifest.get(key)
        if isinstance(pid_val, int) and _process_belongs_to_sandbox(pid_val, run_dir, kind):
            if kind == "pty-host":
                _stop_pty_host_gracefully(manifest.get("terminal_sock") or (run_dir / "e2e-terminal.sock"), pid_val)
            else:
                _kill_pid(pid_val, kind)

    _close_ghostty_window(manifest.get("direct_ghostty_window_id"))
    _close_ghostty_window(manifest.get("ghostty_window_id"))

    tmux_bin = find_executable("tmux")
    if tmux_bin and manifest.get("tmux_tmpdir"):
        subprocess.run(
            [tmux_bin, "kill-server"],
            env=_tmux_env(manifest),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    if manifest.get("run_id"):
        try:
            clip_text, _ = _read_clipboard()
            if clip_text and clip_text in all_derived_secrets(manifest["run_id"]):
                _clear_clipboard()
        except (OSError, ValueError, subprocess.SubprocessError):
            pass

    subprocess.run(
        ["/usr/bin/defaults", "delete", E2E_BUNDLE_ID],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    subprocess.run(
        ["/usr/bin/security", "delete-generic-password", "-s", f"{E2E_BUNDLE_ID}.masterkey"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    if args.keep_logs:
        for pattern in (
            "*.kdbx",
            "Backups",
            "*.pem",
            "*.pem.tmp",
            "*.pub",
            "*.pub.tmp",
            "ephemeral_ssh_key.fp",
            "mkey",
            "principal*",
            "*.ccache",
            "e2e-terminal.sock",
            "pty-host.ready",
            f"{E2E_APP_NAME}.app",
            "data",
            "tmux-tmp",
            "probe-data",
        ):
            for match in run_dir.glob(pattern):
                if match.is_dir():
                    shutil.rmtree(match, ignore_errors=True)
                else:
                    match.unlink(missing_ok=True)
        if manifest_path.is_file() and not manifest_path.is_symlink() and isinstance(manifest, dict):
            for key in ("cli_auth_pid", "ssh_sign_pid", "pty_host_pid", "app_pid", "kdc_pid", "ssh_pid"):
                manifest[key] = None
            save_manifest(run_dir, manifest)
        keep_marker = run_dir / ".keep-logs"
        keep_marker.write_text("retained\n", encoding="utf-8")
        os.chmod(keep_marker, 0o600)
        print(f"[cleanup] processes stopped; sanitized logs retained at {run_dir}")
    else:
        shutil.rmtree(run_dir, ignore_errors=True)
        print(f"[cleanup] stopped processes and removed {run_dir}")
    return 0


def _parse_git_name_status_z(raw: bytes) -> List[str]:
    """Parse NUL-delimited `git diff -z --name-status -M` output, keeping both old and new rename paths."""
    tokens = [t.decode("utf-8", errors="surrogateescape") for t in raw.split(b"\x00")]
    paths: List[str] = []
    i = 0
    while i < len(tokens):
        status = tokens[i]
        i += 1
        if not status:
            continue
        if status[0] in ("R", "C"):
            if i + 1 >= len(tokens):
                raise RuntimeError(f"truncated git diff -z rename/copy entry for status {status!r}")
            if tokens[i]:
                paths.append(tokens[i])
            if tokens[i + 1]:
                paths.append(tokens[i + 1])
            i += 2
        else:
            if i >= len(tokens):
                raise RuntimeError(f"truncated git diff -z entry for status {status!r}")
            if tokens[i]:
                paths.append(tokens[i])
            i += 1
    return paths


def collect_changed_files(base_ref: str = "main", repo_root: Path = REPO_ROOT) -> List[str]:
    """Collect deduplicated changed and untracked paths relative to repo_root using NUL-delimited git output."""
    collected: set[str] = set()

    def _run_git_bytes(git_args: List[str]) -> bytes:
        res = subprocess.run(
            ["git", *git_args],
            cwd=str(repo_root),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=10,
        )
        if res.returncode != 0:
            err_msg = res.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"git {' '.join(git_args)} failed ({res.returncode}): {err_msg}")
        return res.stdout

    if base_ref:
        _run_git_bytes(["rev-parse", "--verify", base_ref])
        collected.update(_parse_git_name_status_z(_run_git_bytes(["diff", "-z", "--name-status", "-M", f"{base_ref}...HEAD"])))

    collected.update(_parse_git_name_status_z(_run_git_bytes(["diff", "-z", "--name-status", "-M", "--cached"])))
    collected.update(_parse_git_name_status_z(_run_git_bytes(["diff", "-z", "--name-status", "-M"])))

    untracked_raw = _run_git_bytes(["ls-files", "--others", "--exclude-standard", "-z"])
    for item in untracked_raw.split(b"\x00"):
        if item:
            collected.add(item.decode("utf-8", errors="surrogateescape"))

    return sorted(collected)


LIVE_L3_SCOPE_ORDER: Tuple[str, ...] = (
    "ghostty_hud",
    "panel_focus",
    "install_tcc",
    "live_harness",
)

LIVE_L3_ALWAYS_RULES: Dict[str, Tuple[str, str, Tuple[str, ...]]] = {
    "app/Sources/TermVaultCore/Terminal/GhosttyBridge.swift": (
        "ghostty_hud",
        "真实 Ghostty AppleScript / Automation 权限与 focused terminal 路径（L2b 模拟终端不覆盖）",
        (),
    ),
    "app/Sources/TermVaultCore/Terminal/TerminalAccessibilityReader.swift": (
        "ghostty_hud",
        "真实 AXUIElement 屏幕尾部文本读取与辅助功能权限探测（L2b 模拟终端不覆盖）",
        (),
    ),
    "app/Sources/TermVaultCore/Terminal/HotKeyManager.swift": (
        "ghostty_hud",
        "Carbon 全局热键注册与回调（L2b 禁用全局热键）",
        (),
    ),
    "app/Sources/TermVaultCore/Terminal/TerminalPromptWatcher.swift": (
        "ghostty_hud",
        "真实前台终端监听与提示防抖触发路径（需核验真实 Ghostty 前台切换）",
        (),
    ),
    "app/Sources/TermVaultCore/CoreBridge/E2ERuntimeConfig.swift": (
        "ghostty_hud",
        "E2E/正式版行为隔离栅栏（需确认正式版与真机行为不受影响）",
        (),
    ),
    "app/Sources/TermVaultCore/UI/QuickAccessPanel.swift": (
        "panel_focus",
        "真实 .floating 窗口层级、NSApp.activate 与焦点交还（L2b 使用 layer=-1 后台模式）",
        (),
    ),
    "app/Sources/TermVaultCore/UI/SSHAuthSheet.swift": (
        "panel_focus",
        "真实 .modalPanel 签名授权弹窗前置与焦点恢复（L2b 使用 layer=-1 后台模式）",
        (),
    ),
    "app/Sources/TermVaultApp/TermVaultApp.swift": (
        "panel_focus",
        "应用激活策略（.regular/.accessory）、Dock 表现与主窗口前台展示",
        (),
    ),
    "app/Resources/Info.plist": (
        "install_tcc",
        "Bundle 元数据、LSUIElement 与系统权限描述声明",
        ("安装正式版后运行 make diag-runtime 核对 Bundle/TCC 状态",),
    ),
    "scripts/package-app.sh": (
        "install_tcc",
        "正式版应用打包与代码签名流程",
        ("执行 TERMVAULT_SIGN_IDENTITY=- make build 或 make install 后核验签名与启动",),
    ),
    "scripts/install.sh": (
        "install_tcc",
        "正式版 /Applications/TermVault.app 安装与 LaunchAgent 重启流程",
        ("安装后运行 make diag-runtime 核对常驻进程与 TCC 权限",),
    ),
    "app/Sources/TermVaultCore/CoreBridge/Identifiers.swift": (
        "install_tcc",
        "Bundle ID / Keychain / LaunchAgent 统一标识源",
        ("核对 Keychain、LaunchAgent 与 TCC 标识一致性",),
    ),
    "app/Sources/TermVaultCore/Security/BiometricKeyStore.swift": (
        "install_tcc",
        "真实 Keychain 与 Touch ID（LAContext）鉴权策略（L2b 跳过物理 Touch ID）",
        ("人工核验物理 Touch ID 启用/解锁/重启复用流程",),
    ),
    "scripts/run-live-l3.sh": (
        "live_harness",
        "真机 L3 一键执行脚本变更",
        (),
    ),
}

_PANEL_FOCUS_RE = re.compile(
    r"(\bWindowBackgroundOrderer\b|\bBackgroundOrderingView\b|\benforceBackgroundLevel\b|"
    r"\borderBackIfNeeded\b|\borderBack\b|NSApp\.activate|\bmakeKeyAndOrderFront\b|"
    r"\borderFrontRegardless\b|\.floating\b|\.modalPanel\b|\bbackgroundWindowLevel\b|\bwindow\.level\b)"
)
_LIVE_HARNESS_RE = re.compile(
    r"(?:ghostty|osascript|_pause_prod_app|_resume_prod_app|manage_prod_app|"
    r"terminal_backend|direct_ssh_remote_kinit|direct_ghostty_kinit)",
    re.IGNORECASE,
)

LIVE_L3_HUNK_RULES: Dict[str, Tuple[Tuple[str, re.Pattern[str], str, Tuple[str, ...]], ...]] = {
    "app/Sources/TermVaultCore/AppModel.swift": (
        (
            "ghostty_hud",
            re.compile(
                r"\b(GhosttyBridge|NSWorkspace|frontmostApplication|reactivateApp|"
                r"toggleQuickAccessHUD|hotKey|HotKeyManager|E2ERuntimeConfig|e2eConfig|"
                r"allowsDirectInjection|performQuickAccessPrimaryAction|yieldActivation|"
                r"restoreMainWindowIfParked|restoreParkedWindowsFront)\b"
            ),
            "AppModel 触及真实 Ghostty / 前台应用 / 热键 / 焦点交还路径",
            (),
        ),
        (
            "panel_focus",
            re.compile(r"\bsetActivationPolicy\b"),
            "AppModel 触及应用激活策略切换（.regular/.accessory）",
            (),
        ),
        (
            "install_tcc",
            re.compile(
                r"\b(bioStore|unlockWithTouchID|approveActiveSSHAuthWithTouchID|"
                r"enableTouchIDForCurrentSession|disableTouchID)\b"
            ),
            "AppModel 触及 Touch ID / BiometricKeyStore 集成",
            ("人工核验物理 Touch ID 启用与解锁流程",),
        ),
    ),
    "app/Sources/TermVaultCore/Terminal/SequenceExecutor.swift": (
        (
            "ghostty_hud",
            re.compile(r"\b(liveGhostty|GhosttyBridge)\b"),
            "SequenceExecutor 触及真实 Ghostty AppleScript 注入分支",
            (),
        ),
    ),
    "app/Sources/TermVaultCore/Terminal/TTYInspector.swift": (
        (
            "ghostty_hud",
            re.compile(
                r"\b(TerminalAccessibilityReader|readAXFocusedTerminalTail|GhosttyBridge|"
                r"focusedGhostty|inspectFrontmostTerminalForHUD|resolveDetectedAXRemotePrompt|"
                r"evaluateDirectRemoteFallback|isSecureInputActiveForPID|secureInputOwnerPID)\b"
            ),
            "TTYInspector 触及真实 AX / Ghostty 前台终端探测",
            (),
        ),
    ),
    "app/Sources/TermVaultCore/UI/AccessibleControls.swift": (
        ("panel_focus", _PANEL_FOCUS_RE, "UI 控件/视图触及窗口层级或前台激活控制", ()),
    ),
    "app/Sources/TermVaultCore/UI/QuickAccessView.swift": (
        ("panel_focus", _PANEL_FOCUS_RE, "UI 控件/视图触及窗口层级或前台激活控制", ()),
    ),
    "app/Sources/TermVaultCore/UI/MainVaultView.swift": (
        ("panel_focus", _PANEL_FOCUS_RE, "UI 控件/视图触及窗口层级或前台激活控制", ()),
    ),
    "e2e/harness.py": (
        ("live_harness", _LIVE_HARNESS_RE, "E2E 编排器/用例目录触及真机 Ghostty 驱动或正式版避让逻辑", ()),
    ),
    "e2e/orca_l3.py": (
        ("live_harness", _LIVE_HARNESS_RE, "E2E 编排器/用例目录触及真机 Ghostty 驱动或正式版避让逻辑", ()),
    ),
    "e2e/cases/catalog.json": (
        ("live_harness", _LIVE_HARNESS_RE, "E2E 编排器/用例目录触及真机 Ghostty 驱动或正式版避让逻辑", ()),
    ),
}

LIVE_L3_CONSERVATIVE_FALLBACK_FILES: set[str] = {
    "app/Sources/TermVaultCore/AppModel.swift",
    "app/Sources/TermVaultCore/Terminal/SequenceExecutor.swift",
    "app/Sources/TermVaultCore/Terminal/TTYInspector.swift",
}


def _normalize_repo_rel_path(raw: str) -> str:
    norm = raw.strip().replace("\\", "/")
    while norm.startswith("./"):
        norm = norm[2:]
    return norm


def _extract_diff_hunk_lines(diff_text: str) -> List[str]:
    lines: List[str] = []
    in_hunk = False
    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            in_hunk = False
            continue
        if line.startswith("@@"):
            in_hunk = True
            lines.append(line)
        elif in_hunk and (line.startswith("+") or line.startswith("-")):
            lines.append(line)
    return lines


def collect_changed_diff_hunks(
    changed_files: Iterable[str],
    base_ref: str = "main",
    repo_root: Path = REPO_ROOT,
    max_bytes_per_file: int = 512 * 1024,
) -> Dict[str, Optional[str]]:
    """Collect hunk headers and added/removed lines for mixed files that use hunk-aware live L3 rules."""
    targets = sorted(
        {
            norm
            for raw in changed_files
            if (norm := _normalize_repo_rel_path(raw)) in LIVE_L3_HUNK_RULES
        }
    )
    if not targets:
        return {}

    hunks_by_file: Dict[str, Optional[str]] = {}
    root_resolved = repo_root.resolve()
    diff_specs: List[List[str]] = []
    if base_ref:
        diff_specs.append(["diff", "-U0", "--no-color", "--no-ext-diff", f"{base_ref}...HEAD", "--"])
    diff_specs.append(["diff", "-U0", "--no-color", "--no-ext-diff", "--cached", "--"])
    diff_specs.append(["diff", "-U0", "--no-color", "--no-ext-diff", "--"])

    for rel_path in targets:
        collected_lines: List[str] = []
        had_success = False
        had_error = False
        for spec in diff_specs:
            try:
                res = subprocess.run(
                    ["git", *spec, rel_path],
                    cwd=str(repo_root),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=10,
                )
            except (OSError, subprocess.SubprocessError):
                had_error = True
                continue
            if res.returncode == 0:
                had_success = True
                if res.stdout:
                    collected_lines.extend(_extract_diff_hunk_lines(res.stdout))
            else:
                had_error = True

        if collected_lines:
            hunks_by_file[rel_path] = "\n".join(collected_lines)[:max_bytes_per_file]
            continue

        try:
            ls_res = subprocess.run(
                ["git", "ls-files", "--error-unmatch", "--", rel_path],
                cwd=str(repo_root),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=10,
            )
            is_tracked = ls_res.returncode == 0
        except (OSError, subprocess.SubprocessError):
            hunks_by_file[rel_path] = None
            continue

        if is_tracked:
            hunks_by_file[rel_path] = None if (had_error and not had_success) else ""
            continue

        candidate = (repo_root / rel_path).resolve()
        try:
            in_repo = candidate.is_relative_to(root_resolved)
        except ValueError:
            in_repo = False
        if in_repo and candidate.is_file():
            try:
                with candidate.open("rb") as fh:
                    raw = fh.read(max_bytes_per_file)
                hunks_by_file[rel_path] = raw.decode("utf-8", errors="replace")
            except OSError:
                hunks_by_file[rel_path] = None
        else:
            hunks_by_file[rel_path] = None if had_error else ""

    return hunks_by_file


def _evaluate_live_l3_gaps(
    norm_files: Iterable[str],
    diff_text_by_file: Optional[Dict[str, Optional[str]]],
) -> Dict[str, Any]:
    scopes: set[str] = set()
    matched_files: set[str] = set()
    reasons: List[str] = []
    manual_checks: List[str] = []

    def _add_reason(path: str, reason: str) -> None:
        item = f"{path}: {reason}"
        if item not in reasons:
            reasons.append(item)

    def _add_manual_checks(checks: Tuple[str, ...]) -> None:
        for chk in checks:
            if chk and chk not in manual_checks:
                manual_checks.append(chk)

    for norm in sorted(set(norm_files)):
        if not norm or norm.endswith(".md"):
            continue
        if norm in LIVE_L3_ALWAYS_RULES:
            scope, reason, checks = LIVE_L3_ALWAYS_RULES[norm]
            scopes.add(scope)
            matched_files.add(norm)
            _add_reason(norm, reason)
            _add_manual_checks(checks)
            continue
        if norm in LIVE_L3_HUNK_RULES:
            if diff_text_by_file is None:
                if norm in LIVE_L3_CONSERVATIVE_FALLBACK_FILES:
                    scopes.add("ghostty_hud")
                    matched_files.add(norm)
                    _add_reason(norm, "无 diff hunk 上下文，按核心集成路径保守建议真机验证")
                continue
            if norm in diff_text_by_file and diff_text_by_file[norm] is None:
                fallback_scope = LIVE_L3_HUNK_RULES[norm][0][0]
                scopes.add(fallback_scope)
                matched_files.add(norm)
                _add_reason(norm, "无法获取 diff hunk（git diff 失败），按集成路径保守建议真机验证")
                continue
            hunk_text = diff_text_by_file.get(norm) or ""
            if not hunk_text:
                continue
            for scope, pattern, reason, checks in LIVE_L3_HUNK_RULES[norm]:
                if pattern.search(hunk_text):
                    scopes.add(scope)
                    matched_files.add(norm)
                    _add_reason(norm, reason)
                    _add_manual_checks(checks)

    ordered_scopes = [s for s in LIVE_L3_SCOPE_ORDER if s in scopes]
    needs_live = bool(matched_files)
    return {
        "needs_live_l3": needs_live,
        "live_l3_scopes": ordered_scopes,
        "live_l3_matched_files": sorted(matched_files),
        "live_l3_reasons": reasons,
        "live_l3_command": "make e2e-l3-live" if needs_live else "",
        "manual_checks": manual_checks,
    }


def select_e2e_suite(
    changed_files: Iterable[str],
    diff_text_by_file: Optional[Dict[str, Optional[str]]] = None,
) -> Dict[str, Any]:
    """Map changed repository paths to the minimal required L2 E2E suite and live L3 blind spots."""
    all_hits: set[str] = set()
    terminal_hits: set[str] = set()
    window_hits: set[str] = set()
    reasons: List[str] = []
    norm_files: List[str] = []

    for raw in changed_files:
        norm = _normalize_repo_rel_path(raw)
        if not norm or norm.endswith(".md"):
            continue
        norm_files.append(norm)

        if (
            norm.startswith("e2e/")
            or (norm.startswith("core/cmd/tv-e2e-fixture/") and not norm.endswith("_test.go"))
            or norm == "app/Sources/TermVaultCore/AppModel.swift"
            or norm.startswith("app/Sources/TermVaultCore/CoreBridge/")
            or norm == "app/Package.swift"
        ):
            all_hits.add(norm)
            continue

        if (
            norm.startswith("app/Sources/TermVaultCore/Terminal/")
            or norm
            in (
                "app/Sources/TermVaultCore/UI/QuickAccessPanel.swift",
                "app/Sources/TermVaultCore/UI/QuickAccessView.swift",
                "scripts/install.sh",
                "scripts/package-app.sh",
            )
        ):
            terminal_hits.add(norm)
            continue

        if (
            norm.startswith("app/Sources/TermVaultApp/")
            or norm.startswith("app/Sources/TermVaultCore/UI/")
            or norm.startswith("app/Sources/TermVaultCore/Sync/")
            or norm.startswith("app/Sources/TermVaultCore/Security/")
            or norm == "app/Resources/Info.plist"
        ):
            window_hits.add(norm)

    if all_hits or (terminal_hits and window_hits):
        suite = "all"
        estimated_minutes = 20
        matched = sorted(all_hits | terminal_hits | window_hits)
        if all_hits:
            reasons.append("touches shared core/app model, package manifest, or E2E harness")
        if terminal_hits and window_hits:
            reasons.append("touches both terminal HUD and app window paths")
    elif terminal_hits:
        suite = "terminal_hud"
        estimated_minutes = 4
        matched = sorted(terminal_hits)
        reasons.append("touches terminal detection, Quick Access HUD, or packaging/install scripts")
    elif window_hits:
        suite = "app_window"
        estimated_minutes = 15
        matched = sorted(window_hits)
        reasons.append("touches main app window, sync/security UI paths, or Info.plist")
    else:
        suite = "none"
        estimated_minutes = 0
        matched = []
        reasons.append("no UI, terminal, or E2E runtime files changed")

    live_info = _evaluate_live_l3_gaps(norm_files, diff_text_by_file)
    return {
        "suite": suite,
        "l2_suite": suite,
        "estimated_minutes": estimated_minutes,
        "matched_files": matched,
        "reasons": reasons,
        **live_info,
    }


def cmd_select_suite(args: argparse.Namespace) -> int:
    try:
        files = list(args.files) if args.files is not None else collect_changed_files(args.base)
        diff_hunks: Optional[Dict[str, Optional[str]]]
        if args.files is None and not getattr(args, "no_diff_hunks", False):
            diff_hunks = collect_changed_diff_hunks(files, base_ref=args.base)
        else:
            diff_hunks = None
    except (OSError, RuntimeError, subprocess.SubprocessError) as err:
        sys.stderr.write(f"[select-suite] failed to determine changed files: {err}\n")
        return 1
    result = select_e2e_suite(files, diff_text_by_file=diff_hunks)
    if args.format == "json":
        print(json.dumps(result, ensure_ascii=False))
    else:
        print(f"SUITE={result['suite']}")
        print(f"ESTIMATED_MINUTES={result['estimated_minutes']}")
        matched = ",".join(result["matched_files"]) if result["matched_files"] else "none"
        print(f"MATCHED_FILES={matched}")
        print(f"NEEDS_LIVE_L3={'true' if result['needs_live_l3'] else 'false'}")
        scopes = ",".join(result["live_l3_scopes"]) if result["live_l3_scopes"] else "none"
        print(f"LIVE_L3_SCOPES={scopes}")
        live_matched = (
            ",".join(result["live_l3_matched_files"]) if result["live_l3_matched_files"] else "none"
        )
        print(f"LIVE_L3_MATCHED_FILES={live_matched}")
        if result["needs_live_l3"]:
            print(f"LIVE_L3_COMMAND={result['live_l3_command']}")
            for reason in result["live_l3_reasons"]:
                print(f"LIVE_L3_REASON={reason}")
        for check in result["manual_checks"]:
            print(f"MANUAL_CHECK={check}")
    return 0


def validate_catalog(catalog: Any) -> int:
    """Validate e2e/cases/catalog.json schema and return the number of cases."""
    if not isinstance(catalog, dict):
        raise ValueError("catalog root must be an object")
    cases = catalog.get("cases")
    if not isinstance(cases, list) or not cases:
        raise ValueError("catalog cases must be a non-empty array")
    valid_suites = {"terminal_hud", "app_window"}
    valid_tiers = {"cua_required", "cua_optional", "cua_window"}
    seen_ids: set[str] = set()
    for idx, case in enumerate(cases):
        if not isinstance(case, dict):
            raise ValueError(f"cases[{idx}] must be an object")
        cid = case.get("id")
        if not isinstance(cid, str) or not cid.strip():
            raise ValueError(f"cases[{idx}].id must be a non-empty string")
        if cid in seen_ids:
            raise ValueError(f"duplicate case id: {cid}")
        seen_ids.add(cid)
        suite = case.get("suite")
        if not isinstance(suite, str) or suite not in valid_suites:
            raise ValueError(f"cases[{idx}].suite invalid: {suite!r}")
        tier = case.get("tier")
        if not isinstance(tier, str) or tier not in valid_tiers:
            raise ValueError(f"cases[{idx}].tier invalid: {tier!r}")
        for field in ("title", "trigger"):
            val = case.get(field)
            if not isinstance(val, str) or not val.strip():
                raise ValueError(f"cases[{idx}].{field} must be a non-empty string")
        if not isinstance(case.get("cua"), dict):
            raise ValueError(f"cases[{idx}].cua must be an object")
        if not isinstance(case.get("verify"), dict):
            raise ValueError(f"cases[{idx}].verify must be an object")
    return len(cases)


def _is_sandbox_locked(run_dir: Path) -> bool:
    lock_path = run_dir / ".run.lock"
    if lock_path.is_symlink() or not lock_path.is_file():
        return False
    try:
        fd = os.open(str(lock_path), os.O_RDONLY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        except OSError as err:
            if err.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                return True
            return False
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError:
            pass
        return False
    finally:
        os.close(fd)


def _process_matches_identity(pid: int, expected_needles: Tuple[str, ...]) -> bool:
    if pid <= 1:
        return False
    res = subprocess.run(
        ["/bin/ps", "-p", str(int(pid)), "-o", "uid=,comm="],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        return False
    lines = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]
    if not lines:
        return False
    parts = lines[0].split(None, 1)
    if len(parts) != 2:
        return False
    try:
        uid = int(parts[0])
    except ValueError:
        return False
    if uid != os.getuid():
        return False
    comm = parts[1]
    return any(needle in comm for needle in expected_needles)


def _has_flag_value(tokens: List[str], flag: str, allowed_values: set[str]) -> bool:
    for i in range(len(tokens) - 1):
        if tokens[i] == flag and tokens[i + 1] in allowed_values:
            return True
    return False


def _process_belongs_to_sandbox(pid: int, run_dir: Path, kind: str) -> bool:
    """Verify PID belongs to current UID, exact executable path/role, and exact flag-value run_dir binding."""
    if pid <= 1:
        return False
    comm_res = subprocess.run(
        ["/bin/ps", "-p", str(int(pid)), "-o", "uid=,comm="],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=10,
    )
    if comm_res.returncode != 0:
        return False
    comm_lines = [ln.strip() for ln in comm_res.stdout.splitlines() if ln.strip()]
    if not comm_lines:
        return False
    comm_parts = comm_lines[0].split(None, 1)
    if len(comm_parts) != 2:
        return False
    try:
        uid = int(comm_parts[0])
    except ValueError:
        return False
    if uid != os.getuid():
        return False

    comm = comm_parts[1]
    resolved_dir = run_dir.resolve()
    valid_roots = {str(resolved_dir)}
    if run_dir.parent.resolve() == Path("/tmp").resolve():
        valid_roots.add(str(Path("/tmp") / run_dir.name))

    if kind == "app":
        allowed_app_paths = {
            f"{root}/{E2E_APP_NAME}.app/Contents/MacOS/TermVault" for root in valid_roots
        }
        return comm in allowed_app_paths
    if kind == "kdc":
        if comm != KDC_BIN:
            return False
    elif kind in ("pty-host", "cli-auth-probe"):
        if not Path(comm).name.lower().startswith("python"):
            return False
    elif kind in ("ssh-server", "ssh-agent-sign"):
        if Path(comm).name != "tv-e2e-fixture":
            return False
    else:
        return False

    args_res = subprocess.run(
        ["/bin/ps", "-p", str(int(pid)), "-o", "args="],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=10,
    )
    if args_res.returncode != 0:
        return False
    proc_args = args_res.stdout.strip()
    if not proc_args:
        return False
    tokens = proc_args.split()

    if kind == "kdc":
        return _has_flag_value(tokens, "-c", {f"{root}/krb5.conf" for root in valid_roots})
    if kind == "pty-host":
        return "pty-host" in tokens and _has_flag_value(
            tokens, "--socket", {f"{root}/e2e-terminal.sock" for root in valid_roots}
        )
    if kind == "cli-auth-probe":
        expected_socks = {f"{root}/data/cli.sock" for root in valid_roots}
        return any(tok in expected_socks for tok in tokens)
    if kind == "ssh-server":
        return "ssh-server" in tokens and _has_flag_value(
            tokens, "--ready-file", {f"{root}/ssh-server.ready" for root in valid_roots}
        )
    if kind == "ssh-agent-sign":
        return "ssh-agent-sign" in tokens and _has_flag_value(
            tokens, "--socket", {f"{root}/data/ssh-agent.sock" for root in valid_roots}
        )
    return False


def _sandbox_last_activity(run_dir: Path, manifest: Dict[str, Any]) -> float:
    timestamps: List[float] = []
    updated = manifest.get("updated_at")
    if isinstance(updated, (int, float)):
        timestamps.append(float(updated))
    for name in ("manifest.json", "termvault.err.log"):
        candidate = run_dir / name
        try:
            if candidate.is_file() and not candidate.is_symlink():
                timestamps.append(candidate.stat().st_mtime)
        except OSError:
            pass
    if not timestamps:
        try:
            timestamps.append(run_dir.stat().st_mtime)
        except OSError:
            return 0.0
    return max(timestamps)


def _sandbox_has_live_bound_process(run_dir: Path, manifest: Dict[str, Any]) -> bool:
    pid_specs = (
        ("cli_auth_pid", "cli-auth-probe"),
        ("ssh_sign_pid", "ssh-agent-sign"),
        ("pty_host_pid", "pty-host"),
        ("app_pid", "app"),
        ("kdc_pid", "kdc"),
        ("ssh_pid", "ssh-server"),
    )
    for key, kind in pid_specs:
        pid_val = manifest.get(key)
        if isinstance(pid_val, int) and _process_belongs_to_sandbox(pid_val, run_dir, kind):
            return True
    return False


def _classify_sandboxes(
    tmp_root: Path = Path("/tmp"), stale_seconds: float = 1800.0
) -> Dict[str, List[Any]]:
    my_uid = os.getuid()
    active_dirs: List[Path] = []
    retained_dirs: List[Path] = []
    orphan_dirs: List[Path] = []
    active_dir_names: set[str] = set()
    active_app_pids: set[int] = set()
    now = time.time()

    for candidate in sorted(tmp_root.glob("tv-e2e.*")):
        if candidate.is_symlink() or not candidate.is_dir():
            continue
        try:
            if candidate.lstat().st_uid != my_uid:
                continue
        except OSError:
            continue

        keep_marker = candidate / ".keep-logs"
        if keep_marker.is_file() and not keep_marker.is_symlink():
            retained_dirs.append(candidate)
            continue

        manifest_data: Optional[Dict[str, Any]] = None
        manifest_path = candidate / "manifest.json"
        if manifest_path.is_file() and not manifest_path.is_symlink():
            try:
                loaded = json.loads(manifest_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict) and loaded.get("run_dir") == str(candidate.resolve()):
                    manifest_data = loaded
            except (OSError, ValueError):
                manifest_data = None

        is_active = _is_sandbox_locked(candidate)
        if not is_active and manifest_data is not None:
            age = max(0.0, now - _sandbox_last_activity(candidate, manifest_data))
            if age < stale_seconds and _sandbox_has_live_bound_process(candidate, manifest_data):
                is_active = True

        if is_active:
            active_dirs.append(candidate)
            active_dir_names.add(candidate.name)
            if manifest_data is not None and isinstance(manifest_data.get("app_pid"), int):
                active_app_pids.add(int(manifest_data["app_pid"]))
            continue

        orphan_dirs.append(candidate)

    res = subprocess.run(
        ["/bin/ps", "-axo", "pid=,uid=,comm="],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        err_msg = res.stderr.strip() or f"exit {res.returncode}"
        raise RuntimeError(f"ps process probe failed: {err_msg}")

    orphan_pids: List[int] = []
    app_needle = f"{E2E_APP_NAME}.app/Contents/MacOS/TermVault"
    for line in res.stdout.splitlines():
        stripped = line.strip()
        if not stripped or app_needle not in stripped or "/tv-e2e." not in stripped:
            continue
        parts = stripped.split(None, 2)
        if len(parts) != 3:
            continue
        try:
            pid = int(parts[0])
            uid = int(parts[1])
        except ValueError:
            continue
        comm = parts[2]
        if uid != my_uid or pid in active_app_pids:
            continue
        if any(f"/{name}/" in comm for name in active_dir_names):
            continue
        orphan_pids.append(pid)

    return {
        "active_dirs": active_dirs,
        "retained_dirs": retained_dirs,
        "orphan_dirs": orphan_dirs,
        "orphan_pids": sorted(set(orphan_pids)),
    }


def _find_orphan_sandboxes(
    tmp_root: Path = Path("/tmp"), stale_seconds: float = 1800.0
) -> Tuple[List[Path], List[int]]:
    state = _classify_sandboxes(tmp_root=tmp_root, stale_seconds=stale_seconds)
    return list(state["orphan_dirs"]), list(state["orphan_pids"])


def _cleanup_orphan_sandbox(
    run_dir: Path, tmp_root: Path = Path("/tmp"), stale_seconds: float = 1800.0
) -> None:
    """Safely remove one verified inactive orphan sandbox while holding .run.lock through deletion."""
    if run_dir.is_symlink() or not run_dir.is_dir():
        return
    if run_dir.lstat().st_uid != os.getuid():
        return
    if run_dir.parent.resolve() != tmp_root.resolve():
        return
    resolved = run_dir.resolve()
    if str(REPO_ROOT) in str(resolved):
        return

    lock_path = run_dir / ".run.lock"
    if lock_path.is_symlink():
        return
    try:
        lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    except OSError:
        return
    try:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        except OSError as err:
            if err.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                return
            return
        try:
            if os.fstat(lock_fd).st_ino != os.lstat(lock_path).st_ino:
                return
        except OSError:
            return

        keep_marker = run_dir / ".keep-logs"
        if keep_marker.is_file() and not keep_marker.is_symlink():
            return

        manifest_path = run_dir / "manifest.json"
        if manifest_path.is_file() and not manifest_path.is_symlink():
            try:
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                manifest = None
            if isinstance(manifest, dict) and manifest.get("run_dir") == str(resolved):
                age = max(0.0, time.time() - _sandbox_last_activity(run_dir, manifest))
                if age < stale_seconds and _sandbox_has_live_bound_process(run_dir, manifest):
                    return
                pid_specs = (
                    ("cli_auth_pid", "cli-auth-probe"),
                    ("ssh_sign_pid", "ssh-agent-sign"),
                    ("pty_host_pid", "pty-host"),
                    ("app_pid", "app"),
                    ("kdc_pid", "kdc"),
                    ("ssh_pid", "ssh-server"),
                )
                for key, kind in pid_specs:
                    pid_val = manifest.get(key)
                    if isinstance(pid_val, int) and _process_belongs_to_sandbox(
                        pid_val, run_dir, kind
                    ):
                        if kind == "pty-host":
                            _stop_pty_host_gracefully(
                                manifest.get("terminal_sock") or (run_dir / "e2e-terminal.sock"),
                                pid_val,
                            )
                        else:
                            _kill_pid(pid_val, f"orphan-{key}")
                for win_key in ("direct_ghostty_window_id", "ghostty_window_id"):
                    win_id = manifest.get(win_key)
                    if isinstance(win_id, str) and win_id:
                        _close_ghostty_window(win_id)
                tmux_tmpdir = manifest.get("tmux_tmpdir")
                tmux_bin = find_executable("tmux")
                if tmux_bin and isinstance(tmux_tmpdir, str) and tmux_tmpdir:
                    try:
                        Path(tmux_tmpdir).resolve().relative_to(resolved)
                        subprocess.run(
                            [tmux_bin, "kill-server"],
                            env=_tmux_env({"tmux_tmpdir": tmux_tmpdir}),
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                            timeout=10,
                        )
                    except (OSError, ValueError, subprocess.SubprocessError):
                        pass

        shutil.rmtree(run_dir)
        print(f"[preflight] removed verified orphan sandbox {run_dir}")
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)


def cmd_preflight(args: argparse.Namespace) -> int:
    hard_error = False
    stale_seconds = float(getattr(args, "stale_seconds", 1800.0))

    py_files = sorted(SCRIPT_DIR.glob("*.py"))
    py_errors: List[str] = []
    for py_path in py_files:
        try:
            compile(py_path.read_text(encoding="utf-8"), str(py_path), "exec")
        except (OSError, SyntaxError, ValueError) as err:
            py_errors.append(f"{py_path.name}: {err}")
    if py_errors:
        hard_error = True
        print(f"PREFLIGHT_PY_SYNTAX=error detail={'; '.join(py_errors)}")
    else:
        print(f"PREFLIGHT_PY_SYNTAX=ok count={len(py_files)}")

    try:
        case_count = validate_catalog(load_catalog())
        print(f"PREFLIGHT_CATALOG=ok count={case_count}")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as err:
        hard_error = True
        print(f"PREFLIGHT_CATALOG=error detail={err}")

    swift_sources = all_inline_swift_sources()
    swift_errors: List[str] = []
    swiftc_bin = "/usr/bin/swiftc"
    if not os.path.isfile(swiftc_bin):
        swift_errors.append("missing /usr/bin/swiftc")
    else:
        for name, src in swift_sources.items():
            try:
                res = subprocess.run(
                    [swiftc_bin, "-parse", "-"],
                    input=src,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=10,
                )
                if res.returncode != 0:
                    swift_errors.append(f"{name}: {res.stderr.strip().splitlines()[:1]}")
            except (OSError, subprocess.SubprocessError) as err:
                swift_errors.append(f"{name}: {err}")
    if swift_errors:
        hard_error = True
        print(f"PREFLIGHT_SWIFT_SYNTAX=error detail={'; '.join(swift_errors)}")
    else:
        print(f"PREFLIGHT_SWIFT_SYNTAX=ok count={len(swift_sources)}")

    locked = False
    try:
        locked = _is_screen_locked()
        _has_visible_app_window(os.getpid())
        frontmost = _frontmost_bundle_id()
        print(f"PREFLIGHT_PROBES=ok frontmost={frontmost or 'none'}")
    except (OSError, RuntimeError, subprocess.SubprocessError) as err:
        hard_error = True
        print(f"PREFLIGHT_PROBES=error detail={err}")

    print(f"SCREEN_LOCKED={'true' if locked else 'false'}")

    active_dirs: List[Path] = []
    retained_dirs: List[Path] = []
    orphan_dirs: List[Path] = []
    orphan_pids: List[int] = []
    try:
        state = _classify_sandboxes(stale_seconds=stale_seconds)
        active_dirs = state["active_dirs"]
        retained_dirs = state["retained_dirs"]
        orphan_dirs = state["orphan_dirs"]
        orphan_pids = state["orphan_pids"]
        if (not hard_error) and (not locked) and args.clean_orphans and (orphan_dirs or orphan_pids):
            for orphan_dir in orphan_dirs:
                _cleanup_orphan_sandbox(orphan_dir, stale_seconds=stale_seconds)
            for orphan_pid in orphan_pids:
                if _process_matches_identity(
                    orphan_pid, (f"{E2E_APP_NAME}.app/Contents/MacOS/TermVault",)
                ):
                    _kill_pid(orphan_pid, "TermVault E2E orphan")
            state = _classify_sandboxes(stale_seconds=stale_seconds)
            active_dirs = state["active_dirs"]
            retained_dirs = state["retained_dirs"]
            orphan_dirs = state["orphan_dirs"]
            orphan_pids = state["orphan_pids"]
        print(
            f"ACTIVE_SANDBOXES={len(active_dirs)}"
            + (f" paths={','.join(str(p) for p in active_dirs)}" if active_dirs else "")
        )
        print(
            f"RETAINED_LOG_DIRS={len(retained_dirs)}"
            + (f" paths={','.join(str(p) for p in retained_dirs)}" if retained_dirs else "")
        )
        print(
            f"ORPHAN_SANDBOXES={len(orphan_dirs)}"
            + (f" paths={','.join(str(p) for p in orphan_dirs)}" if orphan_dirs else "")
        )
        print(
            f"ORPHAN_PIDS={len(orphan_pids)}"
            + (f" pids={','.join(str(p) for p in orphan_pids)}" if orphan_pids else "")
        )
    except (OSError, RuntimeError, subprocess.SubprocessError) as err:
        hard_error = True
        print(f"ORPHAN_PROBE=error detail={err}")

    ok = (
        (not hard_error)
        and (not locked)
        and (not active_dirs)
        and (not orphan_dirs)
        and (not orphan_pids)
    )
    print(f"PREFLIGHT_OK={'true' if ok else 'false'}")
    if hard_error:
        return 1
    if locked:
        return 4
    if active_dirs or orphan_dirs or orphan_pids:
        return 2
    return 0


def cmd_headless(_args: argparse.Namespace) -> int:
    run_dir = Path(tempfile.mkdtemp(prefix="tv-e2e.", dir="/tmp")).resolve()
    lock_fd = os.open(str(run_dir / ".run.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    try:
        prep_args = argparse.Namespace(run_dir=str(run_dir), no_app=True, release=False, _lock_held=True)
        rc = cmd_prepare(prep_args)
        if rc != 0:
            return rc
        return cmd_probe(argparse.Namespace(run_dir=str(run_dir)))
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)
        cmd_cleanup(argparse.Namespace(run_dir=str(run_dir), keep_logs=False))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="TermVault isolated E2E test harness")
    sub = parser.add_subparsers(dest="command", required=True)

    p_prep = sub.add_parser("prepare", help="Create isolated E2E sandbox and loopback services")
    p_prep.add_argument("--run-dir", default="", help="Optional temp directory outside repo")
    p_prep.add_argument("--no-app", action="store_true", help="Skip building TermVault E2E.app")
    p_prep.add_argument("--release", action="store_true", help="Build Swift app in release mode")
    p_prep.set_defaults(func=cmd_prepare)

    p_probe = sub.add_parser("probe", help="Run headless PTY auth + vaultcore RPC probes")
    p_probe.add_argument("--run-dir", required=True)
    p_probe.set_defaults(func=cmd_probe)

    p_headless = sub.add_parser("headless", help="Run prepare --no-app -> probe -> cleanup")
    p_headless.set_defaults(func=cmd_headless)

    p_launch = sub.add_parser("launch-app", help="Launch isolated TermVault E2E.app")
    p_launch.add_argument("--run-dir", required=True)
    p_launch.add_argument("--mode", choices=["background", "window"], default="background")
    p_launch.add_argument("--locked", action="store_true", help="Disable wrapper auto-unlock")
    p_launch.add_argument("--preserve-defaults", action="store_true", help="Keep E2E defaults across relaunch")
    p_launch.add_argument("--no-activate", action="store_true", help="Do not bring TermVault E2E to the foreground on launch")
    p_launch.add_argument("--simulated-terminal", action="store_true", help="Use headless pty-host terminal backend (implies --no-activate)")
    p_launch.set_defaults(func=cmd_launch_app)

    p_pty = sub.add_parser("pty-host", help="Run single-threaded headless PTY terminal host for non-intrusive E2E")
    p_pty.add_argument("--run-dir", required=True)
    p_pty.add_argument("--socket", required=True)
    p_pty.set_defaults(func=cmd_pty_host)

    p_screen = sub.add_parser("check-screen", help="Check whether macOS session screen is locked")
    p_screen.set_defaults(func=cmd_check_screen)

    p_inspect = sub.add_parser("inspect-windows", help="Inspect on-screen TermVault E2E window count and Z-order")
    p_inspect.add_argument("--run-dir", required=True)
    p_inspect.add_argument("--compare-bundle-id", default="", help="Optional bundle ID for Z-order comparison")
    p_inspect.set_defaults(func=cmd_inspect_windows)

    p_stage = sub.add_parser("stage-clipboard", help="Stage synthetic secret into concealed clipboard via memory")
    p_stage.add_argument("--run-dir", required=True)
    p_stage.add_argument("--kind", choices=["master", "ephemeral_ssh_key", "clear"], required=True)
    p_stage.set_defaults(func=cmd_stage_clipboard)

    p_trigger = sub.add_parser("trigger", help="Trigger one case from e2e/cases/catalog.json")
    p_trigger.add_argument("--run-dir", required=True)
    p_trigger.add_argument("--case", required=True)
    p_trigger.add_argument(
        "--backend",
        choices=["auto", "simulated", "ghostty-applescript", "manual"],
        default="auto",
    )
    p_trigger.add_argument("--no-activate", action="store_true", help="Do not activate TermVault E2E in window triggers")
    p_trigger.set_defaults(func=cmd_trigger)

    p_verify = sub.add_parser("verify", help="Verify case marker, klist, logs, and secret hygiene")
    p_verify.add_argument("--run-dir", required=True)
    p_verify.add_argument("--case", required=True)
    p_verify.add_argument("--timeout", type=float, default=15.0)
    p_verify.set_defaults(func=cmd_verify)

    p_clean = sub.add_parser("cleanup", help="Stop E2E processes and remove temp sandbox")
    p_clean.add_argument("--run-dir", required=True)
    p_clean.add_argument("--keep-logs", action="store_true")
    p_clean.set_defaults(func=cmd_cleanup)

    p_preflight = sub.add_parser("preflight", help="Validate syntax, probes, screen lock, and orphan sandboxes")
    p_preflight.add_argument("--clean-orphans", action="store_true", help="Clean verified inactive orphan /tmp/tv-e2e.* dirs and PIDs")
    p_preflight.add_argument("--stale-seconds", type=float, default=1800.0, help="Idle age threshold before an unlocked sandbox with live PIDs is considered orphan")
    p_preflight.set_defaults(func=cmd_preflight)

    p_select = sub.add_parser("select-suite", help="Select minimal L2 E2E suite and live L3 blind spots from changed files")
    p_select.add_argument("--base", default="main", help="Git base ref for diff (default: main)")
    p_select.add_argument("--files", nargs="*", default=None, help="Explicit file list instead of git diff")
    p_select.add_argument("--no-diff-hunks", action="store_true", help="Skip git diff hunk inspection and use conservative fallback")
    p_select.add_argument("--format", choices=["text", "json"], default="text")
    p_select.set_defaults(func=cmd_select_suite)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())

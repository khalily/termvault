#!/usr/bin/env python3
"""TermVault isolated E2E test harness (stdlib Python 3 only).

Subcommands:
  prepare      Build isolated fixtures, loopback KDC/SSH, and optional TermVault E2E.app
  probe        Run headless L2 PTY auth probes and vaultcore JSON-RPC verification
  headless     Run prepare --no-app -> probe -> cleanup
  launch-app   Start TermVault E2E.app with 6-layer isolation
  trigger      Trigger one catalog test case in Ghostty (auto/applescript/manual)
  verify       Assert marker file, optional klist, log evidence, and zero secret leaks
  cleanup      Stop all processes, close E2E Ghostty window, clear prefs and temp dir
"""

from __future__ import annotations

import argparse
import errno
import fcntl
import json
import os
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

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
    tmp = run_dir / "manifest.json.tmp"
    tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    tmp.replace(run_dir / "manifest.json")


def all_derived_secrets(run_id: str) -> List[str]:
    labels = ["master"]
    for case in load_catalog()["cases"]:
        entry = case.get("entry")
        if entry and entry.get("secret_label"):
            labels.append(entry["secret_label"])
    return [derive_secret(run_id, label) for label in sorted(set(labels))]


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


def build_core_binaries() -> Tuple[Path, Path]:
    bin_dir = CORE_DIR / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    vaultcore = bin_dir / "vaultcore"
    fixture_bin = bin_dir / "tv-e2e-fixture"
    run_checked(["go", "build", "-o", str(vaultcore), "./cmd/vaultcore"], cwd=CORE_DIR)
    run_checked(["go", "build", "-o", str(fixture_bin), "./cmd/tv-e2e-fixture"], cwd=CORE_DIR)
    return vaultcore, fixture_bin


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
    os.chmod(macos_dir / "TermVault", 0o755)
    os.chmod(helpers_dir / "vaultcore", 0o755)

    plist = app_bundle / "Contents" / "Info.plist"
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleIdentifier", "-string", E2E_BUNDLE_ID, str(plist)])
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleName", "-string", E2E_APP_NAME, str(plist)])
    run_checked(["/usr/bin/plutil", "-replace", "CFBundleDisplayName", "-string", E2E_APP_NAME, str(plist)])

    run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(helpers_dir / "vaultcore")])
    run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(app_bundle)])
    run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app_bundle)])
    print(f"[prepare] built isolated {cfg} app bundle: {app_bundle}")
    return app_bundle


def create_synthetic_vault(run_dir: Path, run_id: str, fixture_bin: Path) -> Path:
    vault_path = run_dir / "fixture.kdbx"
    entries = []
    for case in load_catalog()["cases"]:
        entry = case.get("entry")
        if not entry:
            continue
        entries.append(
            {
                "title": entry["title"],
                "username": entry["username"],
                "password": derive_secret(run_id, entry["secret_label"]),
                "url": entry.get("url", ""),
                "tags": entry.get("tags", []),
                "notes": entry.get("notes", ""),
            }
        )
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
    proc.stdin.write((ecs_pw + "\n").encode("utf-8"))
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
                "  plain)",
                "    /bin/stty icanon echo 2>/dev/null || true",
                '    /usr/bin/touch "$root/plain.ok"',
                '    echo "TERMVAULT_PLAIN_READY"',
                "    /bin/sleep 4",
                "    ;;",
                "  *)",
                '    echo "Usage: smoke.sh {kinit|direct_kinit|ssh|plain}" >&2',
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
                f'exec /usr/bin/python3 "{SCRIPT_DIR / "vaultcore_wrapper.py"}" "$@"',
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

    run_id = uuid.uuid4().hex
    data_dir = run_dir / "data"
    tmux_tmpdir = run_dir / "tmux-tmp"
    (run_dir / "case_offsets").mkdir(parents=True, mode=0o700, exist_ok=True)
    (run_dir / "results").mkdir(parents=True, mode=0o700, exist_ok=True)
    data_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    tmux_tmpdir.mkdir(parents=True, mode=0o700, exist_ok=True)

    vaultcore_bin, fixture_bin = build_core_binaries()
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
            if not sent and b"password:" in output.lower():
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


def _probe_vaultcore_rpc(run_dir: Path, manifest: Dict[str, Any]) -> None:
    probe_data = run_dir / "probe-data"
    probe_data.mkdir(parents=True, mode=0o700, exist_ok=True)
    run_id = manifest["run_id"]
    proc = subprocess.Popen(
        [manifest["core_bin"], "--data-dir", str(probe_data)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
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
        print("[probe] vaultcore JSON-RPC unlock and injection plan passed")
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


def cmd_launch_app(args: argparse.Namespace) -> int:
    run_dir = Path(args.run_dir).resolve()
    manifest = load_manifest(run_dir)
    if not manifest.get("app_bundle"):
        raise SystemExit("[launch-app] run_dir was prepared with --no-app")

    if _is_prod_termvault_running():
        sys.stderr.write(
            "[launch-app] notice: production TermVault (io.termvault.app) is running; "
            "isolated TermVault E2E uses separate bundle ID, data dir, vault, and disabled hotkey\n"
        )

    subprocess.run(
        ["/usr/bin/defaults", "delete", E2E_BUNDLE_ID],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    err_log = run_dir / "termvault.err.log"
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
        }
    )

    executable = Path(manifest["app_bundle"]) / "Contents" / "MacOS" / "TermVault"
    try:
        proc = subprocess.Popen(
            [str(executable), "--background"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=err_fh,
            env=env,
            start_new_session=True,
        )
    finally:
        err_fh.close()

    deadline = time.monotonic() + 12.0
    ready = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            tail = err_log.read_text(encoding="utf-8", errors="replace")[-2000:] if err_log.is_file() else ""
            raise RuntimeError(f"TermVault E2E exited early ({proc.returncode}): {tail}")
        if err_log.is_file():
            content = err_log.read_text(encoding="utf-8", errors="replace")
            if "Started kernel TTY prompt watcher" in content:
                ready = True
                break
        time.sleep(0.1)

    if not ready:
        tail = err_log.read_text(encoding="utf-8", errors="replace")[-2000:] if err_log.is_file() else ""
        raise RuntimeError(f"TermVault E2E did not become ready within 12s: {tail}")

    manifest["app_pid"] = proc.pid
    save_manifest(run_dir, manifest)
    print(f"APP_READY=true pid={proc.pid} bundle_id={E2E_BUNDLE_ID} log={err_log}")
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


def _close_ghostty_window(window_id: Optional[str]) -> None:
    if not window_id:
        return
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
    subprocess.run(
        [OSASCRIPT_BIN, "-e", script],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=10,
    )


def _record_case_offset(run_dir: Path, case_id: str) -> None:
    err_log = run_dir / "termvault.err.log"
    offset = err_log.stat().st_size if err_log.is_file() else 0
    out = run_dir / "case_offsets" / f"{case_id}.json"
    out.write_text(json.dumps({"log_offset": offset, "started_at": time.time()}) + "\n", encoding="utf-8")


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

    smoke_sh = run_dir / "smoke.sh"

    if trigger == "direct_kinit":
        cmd = f'/bin/bash "{smoke_sh}" direct_kinit'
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

    tmux_bin = find_executable("tmux")
    if not tmux_bin:
        raise RuntimeError("tmux not found")

    subcmd_map = {
        "tmux_kinit": "kinit",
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
        if args.backend == "manual":
            print("TRIGGER_MODE=manual")
            print(f"RUN_IN_GHOSTTY={manual_cmd}")
            return 3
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
        if args.backend != "manual":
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


def _has_visible_app_window(pid: int) -> bool:
    """Return True if pid owns an on-screen HUD or main window (excluding status bar items)."""
    script = (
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
            "import AppKit; print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? \"\")",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        raise RuntimeError(f"frontmost bundle check failed: {res.stderr.strip()}")
    return res.stdout.strip()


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

    frontmost_bundle_ok: Optional[bool] = None
    observed_frontmost_bundle_id: Optional[str] = None
    expected_frontmost = verify_cfg.get("assert_frontmost_bundle_id")
    if expected_frontmost:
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

    err_log = run_dir / "termvault.err.log"
    log_slice = ""
    if err_log.is_file():
        with open(err_log, "rb") as fh:
            fh.seek(log_offset)
            log_slice = fh.read().decode("utf-8", errors="replace")

    matched_lines: List[str] = []
    for needle in verify_cfg.get("log_must_contain", []):
        if needle not in log_slice:
            failures.append(f"log missing expected text: {needle}")
        else:
            for line in log_slice.splitlines():
                if needle in line and line not in matched_lines:
                    matched_lines.append(line)

    for forbidden in verify_cfg.get("log_must_not_contain", []):
        if forbidden in log_slice:
            failures.append(f"log contained forbidden text: {forbidden}")

    leaked = assert_no_secret_leaks(
        [
            run_dir / "termvault.err.log",
            run_dir / "manifest.json",
            run_dir / "kdc.log",
            run_dir / "ssh-server.log",
        ],
        all_derived_secrets(manifest["run_id"]),
    )
    if leaked:
        failures.append(f"plaintext synthetic secret leaked in: {leaked}")

    result = {
        "case_id": case["id"],
        "passed": len(failures) == 0,
        "marker_ok": marker_ok,
        "klist_ok": klist_ok,
        "no_hud_window_ok": no_hud_window_ok,
        "frontmost_bundle_ok": frontmost_bundle_ok,
        "observed_frontmost_bundle_id": observed_frontmost_bundle_id,
        "matched_log_lines": matched_lines,
        "failures": failures,
    }
    out = run_dir / "results" / f"{case['id']}.json"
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
    run_dir = Path(args.run_dir).resolve()
    if not run_dir.exists():
        print(f"[cleanup] run_dir already absent: {run_dir}")
        return 0
    if str(REPO_ROOT) in str(run_dir):
        raise SystemExit("[cleanup] refusing to remove path inside repository")

    manifest_path = run_dir / "manifest.json"
    manifest: Dict[str, Any] = {}
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    _close_ghostty_window(manifest.get("direct_ghostty_window_id"))
    _close_ghostty_window(manifest.get("ghostty_window_id"))
    _kill_pid(manifest.get("app_pid"), "TermVault E2E")

    tmux_bin = find_executable("tmux")
    if tmux_bin and manifest.get("tmux_tmpdir"):
        subprocess.run(
            [tmux_bin, "kill-server"],
            env=_tmux_env(manifest),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    _kill_pid(manifest.get("kdc_pid"), "kdc")
    _kill_pid(manifest.get("ssh_pid"), "ssh-server")

    subprocess.run(
        ["/usr/bin/defaults", "delete", E2E_BUNDLE_ID],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    if args.keep_logs:
        for pattern in (
            "fixture.kdbx",
            "mkey",
            "principal*",
            "*.ccache",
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
        print(f"[cleanup] processes stopped; sanitized logs retained at {run_dir}")
    else:
        shutil.rmtree(run_dir, ignore_errors=True)
        print(f"[cleanup] stopped processes and removed {run_dir}")
    return 0


def cmd_headless(_args: argparse.Namespace) -> int:
    run_dir = Path(tempfile.mkdtemp(prefix="tv-e2e.", dir="/tmp")).resolve()
    try:
        prep_args = argparse.Namespace(run_dir=str(run_dir), no_app=True, release=False)
        rc = cmd_prepare(prep_args)
        if rc != 0:
            return rc
        return cmd_probe(argparse.Namespace(run_dir=str(run_dir)))
    finally:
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
    p_launch.set_defaults(func=cmd_launch_app)

    p_trigger = sub.add_parser("trigger", help="Trigger one case from e2e/cases/catalog.json")
    p_trigger.add_argument("--run-dir", required=True)
    p_trigger.add_argument("--case", required=True)
    p_trigger.add_argument(
        "--backend",
        choices=["auto", "ghostty-applescript", "manual"],
        default="auto",
    )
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

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())

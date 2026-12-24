"""Shared synthetic secret and environment helpers for TermVault E2E tests."""

from __future__ import annotations

import hashlib
import os
import shutil
import socket
import time
from pathlib import Path
from typing import Iterable, List, Optional


DEFAULT_EXTRA_BIN_DIRS = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
)


def derive_secret(run_id: str, label: str) -> str:
    """Derive a deterministic synthetic credential in memory for one E2E run."""
    if not run_id or not label:
        raise ValueError("run_id and label must be non-empty")
    payload = f"{run_id}/TermVault-Synthetic/{label}".encode("utf-8")
    return hashlib.sha256(payload).hexdigest()[:24] + "Aa-!"


def find_executable(
    name: str, extra_paths: Iterable[str] = DEFAULT_EXTRA_BIN_DIRS
) -> Optional[str]:
    """Resolve an executable from PATH first, then standard macOS directories."""
    found = shutil.which(name)
    if found:
        return found
    for directory in extra_paths:
        candidate = os.path.join(directory, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def pick_free_port(host: str = "127.0.0.1") -> int:
    """Allocate an ephemeral local TCP port."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((host, 0))
        return int(sock.getsockname()[1])


def wait_for_tcp(host: str, port: int, timeout: float = 10.0) -> bool:
    """Wait until a TCP listener accepts connections."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=0.5):
                return True
        except OSError:
            time.sleep(0.1)
    return False


def assert_no_secret_leaks(paths: Iterable[Path], secrets: Iterable[str]) -> List[str]:
    """Return file paths that contain any synthetic secret in plaintext."""
    non_empty = [s.encode("utf-8") for s in secrets if s]
    if not non_empty:
        return []
    offending: List[str] = []
    for path in paths:
        if not path.is_file():
            continue
        data = path.read_bytes()
        if any(secret in data for secret in non_empty):
            offending.append(str(path))
    return offending

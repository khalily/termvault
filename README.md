# TermVault

English | [简体中文](README.zh-CN.md)

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20(arm64%20%7C%20x86__64)-informational.svg)](https://www.apple.com/macos/)
[![CI](https://github.com/khalily/termvault/actions/workflows/ci.yml/badge.svg)](https://github.com/khalily/termvault/actions/workflows/ci.yml)

A native macOS password, TOTP, and SSH private key manager crafted for terminal workflows (**Ghostty-first**, with support for **tmux**, **iTerm2**, **Terminal.app**, **Orca**, and more). TermVault reads and writes KeePassXC-compatible **KDBX 4.0** databases (`terminal.kdbx`) directly with zero migration.

> **Full Product Manual**: Read the complete [**User Guide (English)**](docs/user-guide.md) | [**产品使用手册（中文）**](docs/user-guide.zh-CN.md)

## Screenshots

| Main Vault & Live TOTP | Quick Access HUD & Three-State Guard | SSH Key & KeeAgent Details |
| --- | --- | --- |
| ![Main window](docs/assets/main-window.png) | ![Quick Access HUD](docs/assets/quick-access-hud.png) | ![SSH Key detail](docs/assets/ssh-key-detail.png) |

## Key Features

- **Focused on Terminal Credentials**: Manage terminal passwords with live `otpauth://` TOTP countdowns alongside SSH private keys via a built-in OpenSSH `IdentityAgent`.
- **Three-State Anti-Leak Guard**:
  - **Local password prompt** (`ICANON=1, ECHO=0` or Secure Input): `↩` injects directly.
  - **Remote SSH / `tmux` raw session** (`ICANON=0, ECHO=0`): High-contrast target banner; `↩` injects after confirmation, `⌘C` copies concealed.
  - **Local normal shell** (`ICANON=1, ECHO=1`): Hard-blocks direct injection; `↩` falls back to concealed clipboard (`ConcealedType` + 30s auto-clear).
- **100% KeePassXC KDBX 4.0 Zero-Migration**: Native support for `otp`, `<AutoType>` sequences, `KeeAgent.settings` XML + binary key attachments, `<History>`, and recycle bin.
- **In-App Vault Creation & Switching**: Create a brand-new KDBX 4.0 vault directly from the unlock screen or Settings (defaults to iCloud Drive `Vault/terminal.kdbx`, falling back to `~/Documents/TermVault/terminal.kdbx` when iCloud is unavailable).
- **Dual-Tier Touch ID Unlock**: Seals the master key with Secure Enclave P-256 ECIES when available, falling back to local login Keychain (never synced to iCloud Keychain) gated by `LAContext`.
- **iCloud Atomic Sync & Conflict Merge**: Round-trip integrity verification before write, `NSFileCoordinator` atomic replacement, `.old.kdbx` + rolling `0600` snapshots, and lossless conflict merging.
- **Apple Silicon & Intel Releases**: Prebuilt `arm64` and `x86_64` archives for macOS 14+.

## Quick Start

### 1. Download from GitHub Releases

Download the archive matching your Mac (`arm64` for Apple Silicon, `x86_64` for Intel) from [Releases](https://github.com/khalily/termvault/releases):

- `TermVault-vX.Y.Z-macos-{arm64,x86_64}.zip` — macOS app bundle
- `tv-vX.Y.Z-macos-{arm64,x86_64}.tar.gz` — `tv` CLI tool
- `SHA256SUMS.txt` — SHA-256 checksums

Because open-source releases are currently ad-hoc signed, remove the quarantine attribute before first launch:

```bash
ditto -x -k TermVault-v0.1.0-macos-arm64.zip /Applications/
xattr -cr /Applications/TermVault.app
open /Applications/TermVault.app
```

*(Replace `arm64` with `x86_64` on Intel Macs.)*

### 2. First Run

- **No existing `.kdbx`?** Click **新建密码库… (Create New Vault…)** on the unlock screen, pick a save location, set a master password (optional `.keyx` key file), and optionally enable Touch ID.
- **Already using KeePassXC?** Click **选择已有 .kdbx 文件… (Choose Existing .kdbx…)** to open your existing database directly.

### 3. Enable Built-In SSH Agent (Optional)

Add the following to `~/.ssh/config`:

```sshconfig
Host *
    IdentityAgent "~/Library/Application Support/TermVault/ssh-agent.sock"
```

### 4. Use the `tv` CLI (Optional)

```bash
tv list --type password
tv get bastion.example.com --field otp
tv ssh-list
tv status
```

## Build from Source

Requirements: macOS 14+, Go (version in [`core/go.mod`](core/go.mod)), Swift 6.0+ (Xcode Command Line Tools or Xcode).

```bash
make check                                      # Run hygiene, gofmt, go vet, Go (-race), Swift, and E2E unit tests
make build                                      # Build for the current Mac architecture
TERMVAULT_ARCH=x86_64 make build                # Cross-compile for Intel (x86_64)
TERMVAULT_SIGN_IDENTITY=- make build            # Force ad-hoc signing
make install                                    # Install /Applications/TermVault.app, ~/.local/bin/tv, and LaunchAgent
```

Optional environment variables: `TERMVAULT_ARCH` (`arm64` / `x86_64`), `TERMVAULT_SIGN_IDENTITY` (signing certificate or `-` for ad-hoc), `TERMVAULT_BUNDLE_ID` (default `io.termvault.app`), `TERMVAULT_VAULT_PATH` (default vault path override).

## AI-Native Engineering & Testing

This repository includes optional AI agent and Orca workflow configs (`AGENTS.md`, `CLAUDE.md`, `orca.yaml`, `.agents/skills/`, and [`e2e/`](e2e/)). **External contributors do not need Orca or any AI tools** — `make check` and the headless loopback suite (`make e2e-l2-headless`) run completely standalone. See [`docs/e2e-testing.md`](docs/e2e-testing.md) for the full L1/L2/L3 test pyramid.

## Governance & Documentation

- [User Guide (English)](docs/user-guide.md) / [产品使用手册（中文）](docs/user-guide.zh-CN.md)
- [Contributing Guide](CONTRIBUTING.md)
- [Security Policy](SECURITY.md)
- [Changelog](CHANGELOG.md)
- [Release & Branch Protection Guide](docs/RELEASE.md)
- [Agent Workflow Spec](AGENTS.md)
- [License (MIT)](LICENSE)

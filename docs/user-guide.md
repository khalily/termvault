# TermVault User Guide

English | [简体中文](user-guide.zh-CN.md)

This manual covers installation, vault setup, daily workflows, SSH Agent integration, the `tv` CLI, iCloud sync, keyboard shortcuts, and troubleshooting for TermVault on macOS 14+.

> **Note on UI Language**: TermVault's macOS interface is currently localized in Simplified Chinese. English menu/button translations are shown in parentheses throughout this guide.

## Table of Contents

1. [Installation & First Run](#1-installation--first-run)
2. [Vault Initialization & Unlocking](#2-vault-initialization--unlocking)
3. [Terminal Passwords & TOTP Management](#3-terminal-passwords--totp-management)
4. [Quick Access HUD & Three-State Guard](#4-quick-access-hud--three-state-guard)
5. [Built-In OpenSSH Agent](#5-built-in-openssh-agent)
6. [`tv` CLI Reference](#6-tv-cli-reference)
7. [iCloud Sync, Snapshots & Conflict Merge](#7-icloud-sync-snapshots--conflict-merge)
8. [Keyboard Shortcuts & Troubleshooting](#8-keyboard-shortcuts--troubleshooting)

---

## 1. Installation & First Run

### Option A: GitHub Releases (Prebuilt)

Check your Mac architecture with `uname -m` (`arm64` = Apple Silicon, `x86_64` = Intel), then download the matching files from [GitHub Releases](https://github.com/khalily/termvault/releases):

- `TermVault-vX.Y.Z-macos-arm64.zip` or `TermVault-vX.Y.Z-macos-x86_64.zip`
- `tv-vX.Y.Z-macos-arm64.tar.gz` or `tv-vX.Y.Z-macos-x86_64.tar.gz`
- `SHA256SUMS.txt`

Verify checksums and install:

```bash
shasum -a 256 -c SHA256SUMS.txt --ignore-missing
ditto -x -k TermVault-v0.1.0-macos-arm64.zip /Applications/
xattr -cr /Applications/TermVault.app
mkdir -p ~/.local/bin
tar -xzf tv-v0.1.0-macos-arm64.tar.gz -C ~/.local/bin
chmod +x ~/.local/bin/tv
open /Applications/TermVault.app
```

> **Gatekeeper note**: Current open-source releases use ad-hoc signing (`TERMVAULT_SIGN_IDENTITY=-`). `xattr -cr /Applications/TermVault.app` clears the downloaded quarantine flag so macOS allows launch.

### Option B: Build & Install from Source

```bash
make build                                # Current architecture (or set TERMVAULT_ARCH=x86_64)
make install                              # Installs app, ~/.local/bin/tv, and LaunchAgent
```

`scripts/install.sh` automatically registers a LaunchAgent at `~/Library/LaunchAgents/io.termvault.app.plist` that starts TermVault with `--background` at login.

### Uninstalling

```bash
launchctl bootout "gui/$(id -u)/io.termvault.app" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/io.termvault.app.plist
rm -rf /Applications/TermVault.app ~/.local/bin/tv
# Optional: remove local app state (does NOT touch your .kdbx vault)
rm -rf ~/Library/Application\ Support/TermVault
```

---

## 2. Vault Initialization & Unlocking

TermVault operates directly on standard **KDBX 4.0** files, 100% compatible with KeePassXC.

### Default Vault Location

- If `TERMVAULT_VAULT_PATH` is set, it always takes priority.
- Otherwise, TermVault uses the last saved vault path.
- For brand-new installs with no saved vault, TermVault defaults to:
  - `~/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx` (when iCloud Drive exists), or
  - `~/Documents/TermVault/terminal.kdbx` (local fallback when creating a new vault without iCloud Drive).

### Creating a New Vault

1. On the unlock screen, click **新建密码库… (Create New Vault…)** (or open **设置 / Settings** → **iCloud 同步与快照备份** → **新建密码库…**).
2. Choose a `.kdbx` destination and database name (default `TermVault`). Existing files are never overwritten.
3. Enter and confirm a master password. Optionally attach a `.keyx` / `.key` key file.
4. Keep **启用 Touch ID 快速解锁** checked if you want biometric unlock on this Mac.
5. Click **创建并解锁 (Create & Unlock)**. TermVault writes the new KDBX 4.0 file with `0600` permissions, verifies it via an in-memory round-trip decode, creates the standard `Root` group with Recycle Bin enabled, and unlocks immediately.

### Opening or Switching Vaults

- Unlock screen: click **选择已有 .kdbx 文件…** or **切换密码库…**.
- Settings: click **切换密码库…** (automatically locks the active vault before switching).

### Dual-Tier Touch ID & Auto-Lock

- **Tier 1 (`SecureEnclave`)**: When hardware supports Secure Enclave, the master password is encrypted with a P-256 ECIES key bound to `.biometryCurrentSet`.
- **Tier 2 (`LoginKeychain+LAContext`)**: Falls back to the local macOS login Keychain (`kSecAttrSynchronizable = false`, never synced to iCloud Keychain) gated by `LAContext`.
- Configure auto-lock in **设置** (`5`, `15`, `30`, `60` minutes, or `0` = never / only on lock screen or sleep). Default is **15 minutes**.
- You can reset cached biometric credentials anytime via **重置并清除 Touch ID 缓存**.

---

## 3. Terminal Passwords & TOTP Management

Use the toolbar **新建 (New)** menu (or `⌘N`) to add a terminal password entry:

- **Fields**: Title, Username, Password (with built-in random generator and strength indicator), TOTP (`otpauth://` URI or Base32 secret), Auto-Type Sequence, Host URL / match keywords, Tags (comma/semicolon-separated), Favorite flag, Notes.
- **Built-in Auto-Type Presets**:
  - `{PASSWORD}{ENTER}` — Password + Enter
  - `{PASSWORD}{TOTP}{ENTER}` — Password + 6-digit OTP + Enter
  - `{PASSWORD}{ENTER}{DELAY 1500}{TOTP}{ENTER}` — Password + Enter → wait 1.5s → OTP + Enter
- **Supported Sequence Tokens**: `{PASSWORD}`, `{USERNAME}`, `{TOTP}`, `{ENTER}`, `{TAB}`, and `{DELAY <ms>}` (case-insensitive).
- **Live TOTP Countdown**: Both the detail view and Quick Access HUD automatically refresh active 6-digit OTP codes with countdown rings.
- **History & Recycle Bin**: Updating entries preserves previous revisions in KDBX `<History>`. Deleting moves entries to the KDBX Recycle Bin (**回收站**), where they can be restored cleanly.

---

## 4. Quick Access HUD & Three-State Guard

Press the global hotkey **`⌥⌘\`** (customizable presets in Settings: `⌥⌘\`, `⌥⌘Space`, `⌥⌘K`, `⌃⌥P`) or enable automatic popup when a password prompt is detected.

### Supported Terminals

TermVault recognizes **Ghostty**, **iTerm2**, **Terminal.app**, **Orca**, **VS Code**, **Cursor**, **Warp**, **WezTerm**, **Alacritty**, **Kitty**, and **T3 Code**, as well as sessions inside **`tmux`** (invoked with `tmux -u` so UTF-8 works even under minimal LaunchAgent environments).

### Three-State Anti-Leak Guard

| State | Detection Signal | Banner | Primary Action (`↩`) |
| --- | --- | --- | --- |
| 🟢 **Local Password Prompt** | `ICANON=1, ECHO=0` or macOS Secure Event Input | Safe local prompt | Directly injects credentials via auto-type sequence |
| 🟡 **Remote SSH / `tmux` Raw** | `ICANON=0, ECHO=0` (raw PTY) | High-contrast target window + command | Injects into active terminal/pane after confirmation |
| 🔴 **Local Normal Shell** | `ICANON=1, ECHO=1` | Blocked warning | Hard-blocks injection; copies password concealed to clipboard |

All concealed copies set `org.nspasteboard.ConcealedType`, `TransientType`, and `AutoGeneratedType` (so clipboard managers skip them) and automatically clear after **30 seconds** if unchanged.

### Optional Accessibility Read-Only Inspection (Direct non-`tmux` SSH)

For direct SSH sessions without `tmux` (where the local PTY stays in raw mode), TermVault can optionally read the trailing lines of the focused terminal via macOS Accessibility **only when permission is already granted**. Background polling never triggers an OS permission prompt; you can explicitly grant it in **设置 → 远程终端内容识别（辅助功能） → 前往授权**. Matched text is truncated in memory (max 4096 UTF-16 chars) and never logged or written to disk.

---

## 5. Built-In OpenSSH Agent

TermVault embeds an OpenSSH-compatible agent serving keys stored inside `terminal.kdbx` using standard **`KeeAgent.settings` XML** attachments (100% interoperable with KeePassXC + KeeAgent).

### Configure `~/.ssh/config`

```sshconfig
Host *
    IdentityAgent "~/Library/Application Support/TermVault/ssh-agent.sock"
```

### Managing SSH Keys

- Click **新建 → 导入 / 生成 SSH 密钥** (or `⇧⌘N`) to generate a new key pair or import an OpenSSH private key (via file picker or clipboard).
- Toggle KeeAgent flags per key: allow use, add at open, remove at close, and confirm before use.
- Copy public keys directly from the detail view or via `⌘⇧C` in Quick Access.
- Set the global signing authorization policy in **设置 → SSH Agent**:
  - `always` (每次签名都弹出 Touch ID 确认 — **default for new installs**) — prompt on every SSH signing operation.
  - `session` (解锁会话内免重复确认) — approve once per unlock session (existing user settings are preserved, with an explicit risk notice shown in Settings).
- Signing approval sheets display the kernel-inspected caller process chain and resolved executable path.

---

## 6. `tv` CLI Reference & Zero-Trust Access Control

`tv` communicates with the running `TermVault.app` over the local Unix socket `~/Library/Application Support/TermVault/cli.sock` (override with `TERMVAULT_CLI_SOCK`).

### Security Model (Settings → `tv` CLI Access Control)

- **Hard rejection of non-`tv` binaries**: `vaultcore` verifies the peer executable path, filesystem permissions, Mach-O header, and code signature via pure-Go kernel `sysctl` calls. Any non-`tv` process attempting `list`, `get`, or `backup` directly over `cli.sock` is hard-rejected without prompting.
- **Three authorization policies**:
  - `always` (**default, recommended**): Every `list`, `get`, or `backup` prompts a dedicated authorization sheet showing the caller chain and real executable path, confirmed via Touch ID or master password.
  - `tty_session` (**5-minute TTY session cache**): Grants a non-renewing 5-minute approval scoped to the same interactive TTY and shell/tmux anchor. Triggers re-authentication if more than 5 unique entries are accessed within 60 seconds, never caches headless (no-TTY) callers, and clears immediately on vault lock/switch or via the Settings revoke button.
  - `disabled`: Stops listening and removes `cli.sock`.
- **SSH key passphrase protection**: `tv get <ssh-entry> --field password` is always refused; SSH keys are used exclusively through the built-in SSH Agent.

```text
tv list [--type password|ssh]        List entry summaries without secrets (requires approval)
tv get <name|uuid> [--field ...]     Print password | username | otp (prompts Touch ID by default)
tv ssh-list                          List managed SSH public keys and fingerprints
tv status                            Show lock state, CLI policy, vault path, counts, and sockets
tv lock                              Lock vault, clear in-memory keys, and revoke CLI sessions
tv backup                            Create an immediate 0600 snapshot in Backups/ (requires approval)
```

Examples:

```bash
# Copy a password via pipe without printing to screen
tv get bastion.example.com | pbcopy

# Fetch current TOTP code (flags work before or after the entry name)
tv get bastion.example.com --field otp

# Print SSH key fingerprints managed by TermVault
tv ssh-list
```

---

## 7. iCloud Sync, Snapshots & Conflict Merge

- **Atomic Writes (`0600`)**: Every modification encodes the full database, performs an in-memory round-trip decode verifying entry and binary attachment counts, saves `<name>.old.kdbx`, and atomically replaces the target under `NSFileCoordinator`.
- **Rolling Snapshots**: Local backups are stored in `~/Library/Application Support/TermVault/backups/` (keeps the latest 10 `.kdbx` snapshots with `0600` permissions). Manual or CLI backups also write to `<vault-dir>/Backups/`.
- **Conflict Detection & Lossless Merge**: TermVault monitors `NSFileVersion` conflicts and sibling conflict copies (e.g., `*冲突*.kdbx`, `*conflict*.kdbx`, `<stem> *.kdbx`). When detected, the sidebar displays a warning badge and lets you merge entries losslessly while preserving `<History>`; resolved sibling files are archived in the local backup directory instead of silently deleted.

---

## 8. Keyboard Shortcuts & Troubleshooting

### Main Window Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | New terminal password / TOTP |
| `⇧⌘N` | Import or generate SSH key |
| `⌘F` | Focus search field |
| `⌘,` | Open Settings |
| `⌘L` | Lock vault |

### Quick Access HUD Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥⌘\` (default) | Toggle Quick Access HUD globally |
| `↑` / `↓` | Select candidate entry |
| `↩` | Safe inject (🟢/🟡) or concealed copy (🔴) |
| `⌘C` | Concealed copy password (30s auto-clear) |
| `⌥⌘C` | Concealed copy TOTP code |
| `⌘T` | Inject TOTP code only |
| `⌘⇧C` | Copy SSH public key |
| `Esc` | Dismiss HUD and restore focus to previous app |

### Troubleshooting

- **Ghostty AppleScript automation error (`-1743`)**: Open **System Settings → Privacy & Security → Automation** and allow **TermVault** to control **Ghostty**.
- **Direct non-`tmux` SSH prompt not popping up**: Check **System Settings → Privacy & Security → Accessibility** and ensure **TermVault** is enabled, then confirm **自动弹出** is on in Settings.
- **After reinstalling `/Applications/TermVault.app`**: Re-check TCC permissions (Accessibility & Automation) since ad-hoc signatures change the CDHash on each rebuild. If Touch ID unlock stops recognizing the previous keychain item, unlock with master password and reset Touch ID in Settings.
- **Runtime diagnostics (read-only & redacted)**: From a source checkout run `make diag-runtime`, or inspect `~/Library/Logs/TermVault.err.log` (OSLog subsystem: `io.termvault.app`).
- **Environment variable overrides**:
  - `TERMVAULT_VAULT_PATH`: Override default `.kdbx` path.
  - `TERMVAULT_DATA_DIR`: Redirect app state (`backups/`, `ssh-agent.sock`, `cli.sock`, `sealed-master.json`).
  - `TERMVAULT_CLI_SOCK`: Override socket path used by `tv` CLI.
  - `TERMVAULT_DISABLE_HOTKEY=1`: Disable global hotkey registration (useful for isolated tests).

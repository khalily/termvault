# TermVault

[English](README.md) | 简体中文

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20(arm64%20%7C%20x86__64)-informational.svg)](https://www.apple.com/macos/)
[![CI](https://github.com/khalily/termvault/actions/workflows/ci.yml/badge.svg)](https://github.com/khalily/termvault/actions/workflows/ci.yml)

专为 macOS 终端（**Ghostty 优先**，同时兼容 **tmux**、**iTerm2**、**Terminal.app**、**Orca** 等）打造的原生密码、TOTP 与 SSH 私钥管理工具，直接读写与 KeePassXC 100% 双向兼容的 **KDBX 4.0** 密码库（`terminal.kdbx`），零迁移成本。

> **完整产品文档**：阅读 [**产品使用手册（中文）**](docs/user-guide.zh-CN.md) | [**User Guide (English)**](docs/user-guide.md)

## 界面预览

| 主界面与实时 TOTP | Quick Access 悬浮面板与三态守卫 | SSH 密钥与 KeeAgent 详情 |
| --- | --- | --- |
| ![主界面](docs/assets/main-window.png) | ![Quick Access 面板](docs/assets/quick-access-hud.png) | ![SSH 密钥详情](docs/assets/ssh-key-detail.png) |

## 核心特性

- **聚焦终端两大场景**：终端密码 + 实时 `otpauth://` 动态验证码、SSH 私钥托管（内置 OpenSSH `IdentityAgent`）。
- **三态防明文误输守卫**：
  - 🟢 **本地密码框**（`ICANON=1, ECHO=0` 或 Ghostty 安全输入）：`↩` 直接注入；
  - 🟡 **远端 SSH / `tmux` Raw 会话**（`ICANON=0, ECHO=0`）：顶栏高对比显示目标窗口与命令，`↩` 直接注入，`⌘C` 隐匿复制；
  - 🔴 **本地普通命令行**（`ICANON=1, ECHO=1`）：硬拦截直接注入，`↩` 仅隐匿复制（标记 `ConcealedType` + 30 秒自动清空）。
- **`terminal.kdbx` 零迁移**：原生兼容 `otp`、`<AutoType>` 注入序列、`KeeAgent.settings` XML 与私钥附件、`<History>` 及回收站。
- **应用内新建与切换密码库**：解锁页与设置页内置「新建密码库…」（默认 iCloud `Vault/terminal.kdbx`，无 iCloud 时回退 `~/Documents/TermVault/terminal.kdbx`）与「切换密码库…」。
- **Touch ID 双层解锁**：优先使用 Secure Enclave P-256 ECIES 密封，不支持时回退至本地登录钥匙串（不同步至 iCloud Keychain）并由 `LAContext` 生物识别门控。
- **iCloud 同步与原子备份**：写前内存往返校验、`NSFileCoordinator` 原子替换、`.old.kdbx`、本地/iCloud 滚动 `0600` 快照与无损冲突合并。
- **Apple Silicon 与 Intel 双架构发布**：同时提供 macOS 14+ 的 `arm64` 与 `x86_64` 预编译包。

## 快速上手

### 1. 从 GitHub Releases 下载

前往 [Releases](https://github.com/khalily/termvault/releases) 下载对应架构的安装包（Apple Silicon 选 `arm64`，Intel Mac 选 `x86_64`）：

- `TermVault-vX.Y.Z-macos-{arm64,x86_64}.zip` — macOS 应用包
- `tv-vX.Y.Z-macos-{arm64,x86_64}.tar.gz` — `tv` 命令行工具
- `SHA256SUMS.txt` — SHA-256 校验清单

当前开源 Release 默认采用 ad-hoc 签名，首次启动前请先移除隔离属性：

```bash
ditto -x -k TermVault-v0.1.0-macos-arm64.zip /Applications/
xattr -cr /Applications/TermVault.app
open /Applications/TermVault.app
```

（Intel Mac 请将文件名中的 `arm64` 替换为 `x86_64`。）

### 2. 首次启动

- **还没有 `.kdbx`？** 在解锁页点击「**新建密码库…**」，选择保存位置、设置主密码（可选附加 `.keyx` 密钥文件），并可勾选启用 Touch ID 直接进入。
- **已有 KeePassXC 密码库？** 点击「**选择已有 .kdbx 文件…**」直接打开。

### 3. 启用内置 SSH Agent（可选）

在 `~/.ssh/config` 中添加：

```sshconfig
Host *
    IdentityAgent "~/Library/Application Support/TermVault/ssh-agent.sock"
```

### 4. 使用 `tv` CLI（可选）

```bash
tv list --type password
tv get bastion.example.com --field otp
tv ssh-list
tv status
```

## 源码构建

环境要求：macOS 14+、Go（版本见 [`core/go.mod`](core/go.mod)）、Swift 6.0+（Xcode Command Line Tools 或 Xcode）。

```bash
make check                                      # 运行脱敏/格式/vet、Go (-race)、Swift 与 E2E 单元测试
make build                                      # 构建当前 Mac 架构的 TermVault.app 与 tv CLI
TERMVAULT_ARCH=x86_64 make build                # 交叉编译 Intel (x86_64) 版本
TERMVAULT_SIGN_IDENTITY=- make build            # 强制使用 ad-hoc 签名
make install                                    # 安装 /Applications/TermVault.app、~/.local/bin/tv 与 LaunchAgent
```

常用环境变量：`TERMVAULT_ARCH`（`arm64` / `x86_64`）、`TERMVAULT_SIGN_IDENTITY`（签名证书或 `-`）、`TERMVAULT_BUNDLE_ID`（默认 `io.termvault.app`）、`TERMVAULT_VAULT_PATH`（覆盖默认密码库路径）。

## AI 原生研发与测试说明

仓库保留了维护者使用的可选 AI Agent 与 Orca 工作流文件（`AGENTS.md`、`CLAUDE.md`、`orca.yaml`、`.agents/skills/` 与 [`e2e/`](e2e/)）。**外部贡献者无需安装 Orca 或任何 AI 工具**，仅需 `make check` 与无头回环测试 `make e2e-l2-headless` 即可完成验证与贡献。详情见 [`docs/e2e-testing.md`](docs/e2e-testing.md)。

## 开源治理与文档

- [产品使用手册（中文）](docs/user-guide.zh-CN.md) / [User Guide (English)](docs/user-guide.md)
- [贡献指南（CONTRIBUTING.md）](CONTRIBUTING.md)
- [安全政策（SECURITY.md）](SECURITY.md)
- [变更日志（CHANGELOG.md）](CHANGELOG.md)
- [发版手册（docs/RELEASE.md）](docs/RELEASE.md)
- [Agent 开发规范（AGENTS.md）](AGENTS.md)
- [开源协议（LICENSE）](LICENSE)

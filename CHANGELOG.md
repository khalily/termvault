# 变更日志

本文件记录 TermVault 的重要变更，格式遵循 [Keep a Changelog 1.1.0](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### 新增

- 建立 GitHub 开源软件治理体系：MIT 协议、中文社区文档（`CONTRIBUTING.md`、`SECURITY.md`、`CHANGELOG.md`、`docs/RELEASE.md`）、`.editorconfig`、Issue/PR 模板、Dependabot 与 `CODEOWNERS`。
- 新增本地与 CI 共享的可执行质量与脱敏门禁 [`scripts/check-hygiene.sh`](scripts/check-hygiene.sh)，并在 `Makefile` 中增加 `fmt`、`lint`、`check`、`setup-hooks` 目标。
- 新增 GitHub Actions CI（`PR Title` 校验 + `macos-15` 检查与构建）和基于 `v*.*.*` Tag 的自动发版工作流。
- 精简重构 `AGENTS.md`，并新增 `CLAUDE.md` 与 `.github/copilot-instructions.md` 统一跨 Agent 开发规范入口。

### 变更

- 对 `core/internal/kdbx/keeagent.go` 执行 `gofmt` 格式化以对齐仓库门禁（无逻辑变更）。

## [0.1.0] - 2026-12-24

### 新增

- **Go 核心引擎（`vaultcore`）与 CLI（`tv`）**：支持 KDBX 4.0 读写、KeePassXC 双向兼容、`otpauth://` TOTP 计算、`KeeAgent.settings` XML 解析与序列化、冲突无损合并、敏感内存清零以及内置 OpenSSH `IdentityAgent`。
- **macOS SwiftUI 应用（`TermVault.app`）**：支持 Touch ID 双层解锁（Secure Enclave / 登录钥匙串 + `LAContext`）、iCloud Drive 原子同步与滚动备份、Quick Access 悬浮面板及主库管理界面。
- **Ghostty / tmux 三态防明文误输守卫**：通过内核级 TTY 状态探测与 tmux 活跃窗格解析，避免将密码误输入本地普通命令行。
- **开源合规基础**：统一中立标识 `TermVaultIdentifiers`（`io.termvault.app`），支持 `TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID` 与 `TERMVAULT_VAULT_PATH` 环境变量及动态 CLI 探测。

[Unreleased]: https://github.com/khalily/termvault/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/khalily/termvault/releases/tag/v0.1.0

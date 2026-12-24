# 变更日志

本文件记录 TermVault 的重要变更，格式遵循 [Keep a Changelog 1.1.0](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### 新增

- 建立 GitHub 开源软件治理体系：MIT 协议、中文社区文档（`CONTRIBUTING.md`、`SECURITY.md`、`CHANGELOG.md`、`docs/RELEASE.md`）、`.editorconfig`、Issue/PR 模板、Dependabot 与 `CODEOWNERS`。
- 新增本地与 CI 共享的可执行质量与脱敏门禁 [`scripts/check-hygiene.sh`](scripts/check-hygiene.sh)，并在 `Makefile` 中增加 `fmt`、`lint`、`check`、`setup-hooks` 目标。
- 新增 GitHub Actions CI（`PR Title` 校验 + `macos-15` 检查与构建）和基于 `v*.*.*` Tag 的自动发版工作流。
- 精简重构 `AGENTS.md`，并新增 `CLAUDE.md` 与 `.github/copilot-instructions.md` 统一跨 Agent 开发规范入口。
- 新增 `TERMVAULT_DATA_DIR`、`TERMVAULT_DISABLE_HOTKEY` 支持，并让显式设置的 `TERMVAULT_VAULT_PATH` 优先于持久化 `tv.vaultPath`，实现测试进程与正式环境的完整目录与热键隔离。
- 新增 6 层隔离式 E2E 测试体系：Go 合成夹具 CLI（`core/cmd/tv-e2e-fixture`）、无头与桌面编排器（`e2e/harness.py`、`e2e/vaultcore_wrapper.py`、`e2e/cases/catalog.json`）、Codex Computer Use 执行协议（`e2e/CODEX_TEST_PROMPT.md`）及测试指南（`docs/e2e-testing.md`），并在 `Makefile` 新增 `build-e2e-fixture`、`test-e2e-headless`、`e2e-prepare`、`e2e-cleanup` 目标。

### 修复

- 修复 `ps` 输出含无效 UTF-8 时终端密码提示不弹窗。
- 修复 `--background` 后台启动时隐藏主窗口在应用激活阶段抢占 Quick Access 焦点的问题，并在 Quick Access 搜索框补充回车提交兜底。
- 修复 LaunchAgent 精简环境（无 UTF-8 locale）下 `tmux list-clients` 将制表符替换为下划线导致 tmux 内密码提示不弹窗。
- 修复锁库状态下触发 Touch ID 解锁时 Quick Access 因系统弹窗失焦被提前关闭且解锁后未重新弹出的问题。
- 修复注入完成及 Esc 关闭 Quick Access 后未通过协作激活交还焦点，导致直连 Ghostty 窗口残留安全输入锁标记且需点击才能继续输入的问题。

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

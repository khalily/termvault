# 贡献指南

感谢关注并参与 TermVault 开源项目。本文档说明开发环境、GitHub Flow 分支策略、提交规范、编码与测试要求以及 PR 审核标准。

## 开发环境

- **操作系统**：macOS 14.0+（Apple Silicon 或 Intel）
- **Go**：版本与 [`core/go.mod`](core/go.mod) 保持一致
- **Swift / Xcode**：Swift 6.0+（Xcode Command Line Tools 或 Xcode）
- **可选 CLI 工具**：`tmux`（终端注入测试）、`keepassxc-cli`（KDBX 双向兼容测试）、`shellcheck`（Shell 脚本静态检查）

目录概览：

```text
core/     # Go 核心引擎（vaultcore JSON-RPC 服务、tv CLI、KDBX/KeeAgent/TOTP/SSH Agent）
app/      # macOS SwiftUI 应用（TermVaultCore、TermVaultApp、TermVaultAppTests）
scripts/  # 打包、安装与开源脱敏/质量门禁脚本
docs/     # 运维与发版手册
.github/  # Issue/PR 模板、CI/Release Actions 工作流与 Dependabot 配置
```

## 标准 GitHub Flow 流程

> **说明**：仓库中的 `AGENTS.md`、`CLAUDE.md`、`orca.yaml` 与 `.agents/skills/` 为维护者使用的可选 AI Agent / Orca 工作流配置；外部贡献者无需安装 Orca 或任何 AI 工具，只需运行 `make check`（及无头回环测试 `make e2e-l2-headless`）即可完整参与开发与提交 PR。

本项目遵循标准 GitHub Flow，所有改动均须通过 Pull Request 合并：

1. **同步主干并切出特性分支**：禁止直接向 `main` 提交或推送。分支命名遵循 `<type>/<short-slug>`，例如：
   - `feat/ssh-confirm-timeout`
   - `fix/kdbx-merge-history`
   - `docs/install-guide`
   - `chore/bump-dependencies`
2. **TDD 实现与变更日志**：
   - 核心逻辑改动遵循 Red → Green → Refactor。
   - 用户可见的新增、变更、修复或安全更新，须在同一 PR 中记录到 [`CHANGELOG.md`](CHANGELOG.md) 的 `[Unreleased]` 对应小节。
3. **本地质量门禁**：提交 PR 前须运行：
   ```bash
   make check
   ```
   若改动涉及构建脚本、`app/Resources/Info.plist` 或发布流程，还须确认：
   ```bash
   TERMVAULT_SIGN_IDENTITY=- make build
   ```
4. **提交 Pull Request**：按 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) 填写变更摘要、验证证据、合并风险与开源安全自检。
5. **CI 与人工 Review**：等待 `PR Title` 与 `Check & Build (macOS)` 全部通过并完成人工 Review 后，使用 **Squash and merge** 合并入 `main`。

## Commit Message 与 PR 标题规范

提交信息与 PR 标题须遵循 [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/)：

```text
<type>(<scope>): <imperative summary>

[optional body]

[optional footer]
```

- **首行要求**：长度不超过 72 个字符，使用英文祈使语气（如 `add` 而非 `added`），结尾**不加**句号。
- **允许的 `type`**：`feat`、`fix`、`docs`、`style`、`refactor`、`perf`、`test`、`build`、`ci`、`chore`、`revert`。
- **破坏性变更**：在 `:` 前加 `!`（如 `feat(rpc)!: remove legacy field`），或在 footer 写 `BREAKING CHANGE: ...`。
- **推荐的 `scope`**：`core`、`app`、`kdbx`、`sshagent`、`totp`、`rpc`、`ui`、`terminal`、`sync`、`security`、`scripts`、`ci`、`docs`、`deps`、`repo`。
- **关联 Issue**：在 footer 使用 `Closes #123` 或 `Refs #123`。

## 编码、安全与脱敏要求

- **数据隔离**：严禁读取、修改或提交真实密码库 `terminal.kdbx`；所有 KDBX 与兼容测试必须在临时目录使用合成 fixture。
- **凭据安全**：密码、私钥与 TOTP 严禁经由子进程 `argv` 传递或写入 `TVLog` / `os.Logger`。
- **标识与路径**：Bundle ID、OSLog subsystem、Keychain service 与 LaunchAgent label 统一通过 `TermVaultIdentifiers`（默认 `io.termvault.app`）维护；签名身份、Bundle ID 与默认密码库路径支持环境变量 `TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID`、`TERMVAULT_VAULT_PATH`。
- **测试 fixture**：域名仅使用 RFC 2606 保留域（如 `example.com`、`bastion.example.com`、`EXAMPLE.COM`），用户名使用通用占位名（`alice`、`bob`、`deploy`），密钥使用运行时临时生成密钥或公开 RFC 测试向量。
- **代码格式**：Go 代码须经过 `gofmt`（可运行 `make fmt`）并通过 `go vet ./...` 与 `go test -race ./...`；文件缩进与换行符遵循 [`.editorconfig`](.editorconfig)。

## 可选本地 Git 钩子

仓库提供 [`.githooks/pre-commit`](.githooks/pre-commit)（阻止直提 `main` 并运行 `scripts/check-hygiene.sh`）与 [`.githooks/commit-msg`](.githooks/commit-msg)（校验 Conventional Commits 格式）。由于设置 `core.hooksPath` 会替代原有 `.git/hooks/`，项目不默认修改你的本地 Git 配置；如需启用，请显式执行：

```bash
make setup-hooks
```

提交前请确认本地 Git 提交作者为你的公开开源身份，避免携带工作邮箱或公司信息。

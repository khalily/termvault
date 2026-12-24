# TermVault 仓库规范

本文件是所有 AI Agent 与维护者在 TermVault 仓库内协作的唯一真相源（Single Source of Truth）。

## 安全与数据隔离红线

- 真实 iCloud 密码库 `~/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx` 全程隔离：所有 KDBX 读写与兼容测试必须在临时目录使用合成 fixture，严禁读取、修改或外泄真实密码库。
- 密码、私钥与 TOTP 仅通过管道、`stdin` 或内存传递，严禁经由子进程 `argv`（如 `osascript -e`、`tmux send-keys`）传递，亦严禁写入 `TVLog` / `os.Logger`。

## 开源合规与脱敏规范

- **统一中立标识**：Bundle ID、`os.Logger` subsystem、`DispatchQueue` label、Keychain service 与 `LaunchAgent` label 统一使用 `io.termvault.app`，并集中通过 `TermVaultIdentifiers` 维护。
- **环境配置化与动态探测**：代码签名身份、Bundle ID 与默认密码库路径通过环境变量（`TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID`、`TERMVAULT_VAULT_PATH`）或运行时自动探测获取，缺省时安全回退（如 ad-hoc 签名）；外部 CLI（`tmux`、`keepassxc-cli` 等）优先从 `PATH` 与多架构标准目录动态查找。
- **脱敏与合成 Fixture**：源码、脚本、测试、文档与注释仅使用通用占位信息——域名使用 RFC 2606 保留域（如 `example.com`、`bastion.example.com`、`EXAMPLE.COM`），用户名使用 `alice`/`bob`/`deploy`，密钥与 TOTP 仅使用运行时临时生成密钥或公开 RFC 测试向量；禁止写入真实姓名、邮箱、公司域名、云实例名、Apple Team ID、本机绝对路径、设备序列号或内网 IP。
- **公开提交身份**：提交前确认仓库 `user.name` / `user.email` 为公开开源身份，且无敏感文件（`.kdbx`、`.pem`、`.key`、`.env`、`.p12`）进入暂存区或历史。

## 标准 GitHub Flow 开发闭环

每个开发任务按以下顺序推进，每步满足完成判据后再进入下一步：

1. **分支隔离**：确认当前位于基于最新 `main` 切出的短期分支 `<type>/<short-slug>`（如 `feat/ssh-confirm-timeout`、`fix/kdbx-merge-history`）；禁止直接向 `main` 提交或推送。
2. **TDD 实现与变更记录**：核心逻辑改动遵循 Red → Green → Refactor；用户可见的新增、变更、修复或安全更新同步追加到 [`CHANGELOG.md`](CHANGELOG.md) 的 `[Unreleased]` 小节。
3. **统一门禁（完成判据）**：运行 `make check` 全部通过（涵盖 `scripts/check-hygiene.sh`、`gofmt`、`go vet`、`go test -race` 与 `swift test`）；若修改构建脚本、`app/Resources/Info.plist` 或发布流程，额外运行 `TERMVAULT_SIGN_IDENTITY=- make build` 并确认签名校验通过。
4. **规范提交**：使用 Conventional Commits 1.0.0（`<type>(<scope>): <imperative summary>`，首行 ≤ 72 字符且结尾不加句号）；如需本地钩子强制拦截，可由维护者显式执行 `make setup-hooks`。
5. **PR 交付**：按 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) 撰写 PR（含变更摘要、验证证据、合并风险与安全自检），关联 Issue（`Closes #N` / `Refs #N`），待 `PR Title` 与 `Check & Build (macOS)` CI 全绿并完成人工 Review 后 **Squash and merge**。

## 按需参考文档

仅在对应分支触发时加载以下文档，保持常驻上下文精简：

- 涉及分支策略、Commit `scope`、编码细节或撰写 PR → 阅读 [`CONTRIBUTING.md`](CONTRIBUTING.md) 与 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md)
- 涉及密码库安全边界、漏洞上报、Keychain 或权限模型 → 阅读 [`SECURITY.md`](SECURITY.md)
- 涉及版本升级、更新变更日志、打 Tag 发版或配置 GitHub 分支保护 → 阅读 [`docs/RELEASE.md`](docs/RELEASE.md) 与 [`CHANGELOG.md`](CHANGELOG.md)

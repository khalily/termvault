# TermVault 仓库规范

本文件是所有 AI Agent 与维护者在 TermVault 仓库内协作的唯一真相源（Single Source of Truth）。

## 开源合规与脱敏规范

- **统一中立标识**：Bundle ID、`os.Logger` subsystem、`DispatchQueue` label、Keychain service 与 `LaunchAgent` label 统一使用 `io.termvault.app`，并集中通过 `TermVaultIdentifiers` 维护。
- **环境配置化与动态探测**：代码签名身份、Bundle ID 与默认密码库路径通过环境变量（`TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID`、`TERMVAULT_VAULT_PATH`）或运行时自动探测获取，缺省时安全回退（如 ad-hoc 签名）；外部 CLI（`tmux`、`keepassxc-cli` 等）优先从 `PATH` 与多架构标准目录动态查找。
- **脱敏与合成 Fixture**：源码、脚本、测试、文档与注释仅使用通用占位信息——域名使用 RFC 2606 保留域（如 `example.com`、`bastion.example.com`、`EXAMPLE.COM`），用户名使用 `alice`/`bob`/`deploy`，密钥与 TOTP 仅使用运行时临时生成密钥或公开 RFC 测试向量；禁止写入真实姓名、邮箱、公司域名、云实例名、Apple Team ID、本机绝对路径、设备序列号或内网 IP。
- **公开提交身份**：提交前确认仓库 `user.name` / `user.email` 为公开开源身份，且无敏感文件（`.kdbx`、`.pem`、`.key`、`.env`、`.p12`）进入暂存区或历史。

## 标准 GitHub Flow 开发闭环

每个开发任务按以下顺序推进，每步满足完成判据后再进入下一步：

1. **分支隔离**：确认当前位于基于最新 `main` 切出的短期分支 `<type>/<short-slug>`（如 `feat/ssh-confirm-timeout`、`fix/kdbx-merge-history`）；禁止直接向 `main` 提交或推送。
2. **TDD 实现与变更记录**：核心逻辑改动遵循 Red → Green → Refactor；用户可见的新增、变更、修复或安全更新同步追加到 [`CHANGELOG.md`](CHANGELOG.md) 的 `[Unreleased]` 小节。
3. **统一门禁与分层验收（L1 / L2 静默 / L3 真机确认）**：运行 **L1** `make check`（涵盖 `scripts/check-hygiene.sh`、`gofmt`、`go vet`、`go test -race`、`swift test` 与 `test-e2e-unit`），涉及核心或 E2E 同步跑 **L2a** 无头回环（`make e2e-l2-headless` / 兼容别名 `make test-e2e-headless`）；修改构建脚本、`app/Resources/Info.plist` 或发布流程时额外跑 `TERMVAULT_SIGN_IDENTITY=- make build` 校验签名。随后自动运行 `make e2e-select-suite`：
   - **L2b 后台静默模拟 GUI**：若 `suite != "none"` 且本线程尚未针对当前相关改动快照通过对应套件（或 `all`），自动运行 `make e2e-preflight`——未锁屏且在 Orca 环境下**直接后台静默执行 L2b**（不弹确认卡片；`terminal_hud` 跑 `make e2e-l2-bg-hud`，`app_window` 按 [`.agents/skills/tv-e2e/SKILL.md`](.agents/skills/tv-e2e/SKILL.md) 与 [`e2e/ORCA_L3_PROTOCOL.md`](e2e/ORCA_L3_PROTOCOL.md) 走后台 `orca computer`），仅在 `FAIL` 或 TCC `BLOCKED` 时中断上报；若屏幕已锁定（退出码 `4`），记为 `L2_DEFERRED_LOCKED` 并在回复中注明，不阻塞特性分支迭代。
   - **L3 真机前台验收（盲区触发 + 测前确认卡片）**：查看 `select-suite` 的 `NEEDS_LIVE_L3`（`needs_live_l3`）。仅当命中模拟测不到的真机盲区（真实 Ghostty AppleScript、AX 读屏、全局热键、真实 `.floating`/`.modalPanel` 焦点交还、签名/TCC/Touch ID 或真机脚本）且本线程未针对当前改动快照验证过真机 L3 时，先简洁列出盲区文件与原因，再通过 **`ask_question` 弹出交互式确认卡片**询问是否运行 `make e2e-l3-live`（`bash scripts/run-live-l3.sh --yes`）；**未经用户确认（或用户主动点击 `orca.yaml` 项目快捷指令 / 调用 `/tv-live-e2e`），严禁擅自运行 `--terminal-backend ghostty`**。若用户暂不运行，记为 `L3_LIVE_DEFERRED_BY_USER`。
4. **规范提交与合并前门禁**：使用 Conventional Commits 1.0.0（`<type>(<scope>): <imperative summary>`，首行 ≤ 72 字符且结尾不加句号）；本地钩子通过 `make setup-hooks`（或 `./scripts/worktree-setup.sh`）激活。合并前检查：① diff > 200 行或触及安全/权限/密码库核心时，先委派 1 次独立只读 review 审 diff 并修复有效问题；② 重新核对当前相关改动快照（含未提交变更）是否已通过 `select-suite` 对应 **L2b** 套件（未验且未锁屏直接后台静默补跑，不弹卡片）；③ 若 `needs_live_l3 == true` 且尚未通过真机 L3（也未获用户明确豁免），合并前通过 `ask_question` 卡片询问补跑 `make e2e-l3-live` 还是豁免本次合并。
5. **交付与安装同步**：无 Git Remote 时确认主干干净在 `main` 后执行 `--ff-only` 合并并删已合并短期分支；配置 `origin` 后按 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) 提 PR（含变更摘要、验证证据、合并风险与安全自检，关联 `Closes #N` / `Refs #N`），待 `PR Title` 与 `Check & Build (macOS)` CI 全绿并完成人工 Review 后 **Squash and merge**。合并改动常驻 App 行为后，提醒或按需运行 `make install` 并用 `make diag-runtime` 核验。

## macOS 运行时排障与权限边界

- **排障入口**：首选只读脱敏命令 `make diag-runtime`（固定日志 `~/Library/Logs/TermVault.err.log`，`os.Logger` subsystem 为 `io.termvault.app`）；复杂或跨环境故障走 `/diagnosing-bugs`。
- **隐性环境约束**：LaunchAgent 精简环境无 UTF-8 locale，调 `tmux` 必加 `-u`；测试与隔离目录必用 `TERMVAULT_DATA_DIR`（`NSHomeDirectory()` 忽略 `$HOME`）；重装 `/Applications/TermVault.app` 后核对 TCC 权限状态。
- **权限变更前对齐**：新增 TCC 权限（Accessibility / Automation）、调整 Keychain/Touch ID 策略或改动注入安全边界前，先给出方案与权衡待确认，并同步更新 [`SECURITY.md`](SECURITY.md)。

## 按需参考文档

仅在对应分支触发时加载以下文档，保持常驻上下文精简：

- 涉及分支策略、Commit `scope`、编码细节或撰写 PR → 阅读 [`CONTRIBUTING.md`](CONTRIBUTING.md) 与 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md)
- 涉及密码库安全边界、漏洞上报、Keychain 或权限模型 → 阅读 [`SECURITY.md`](SECURITY.md)
- 涉及版本升级、更新变更日志、打 Tag 发版或配置 GitHub 分支保护 → 阅读 [`docs/RELEASE.md`](docs/RELEASE.md) 与 [`CHANGELOG.md`](CHANGELOG.md)
- 涉及桌面端到端（E2E / Computer Use）测试、真机 L3 验收或新增回归场景 → 阅读 [`.agents/skills/tv-e2e/SKILL.md`](.agents/skills/tv-e2e/SKILL.md)、[`.agents/skills/tv-live-e2e/SKILL.md`](.agents/skills/tv-live-e2e/SKILL.md)、[`e2e/ORCA_L3_PROTOCOL.md`](e2e/ORCA_L3_PROTOCOL.md)、[`docs/e2e-testing.md`](docs/e2e-testing.md) 与回退协议 [`e2e/CODEX_TEST_PROMPT.md`](e2e/CODEX_TEST_PROMPT.md)

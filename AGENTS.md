# TermVault 仓库规范

本文件是所有 AI Agent 与维护者在 TermVault 仓库内协作的唯一真相源（Single Source of Truth）。

## 开源合规与脱敏规范

- **统一中立标识**：Bundle ID、`os.Logger` subsystem、`DispatchQueue` label、Keychain service 与 `LaunchAgent` label 统一使用 `io.termvault.app`，并集中通过 `TermVaultIdentifiers` 维护。
- **环境配置化与动态探测**：代码签名身份、Bundle ID 与默认密码库路径通过环境变量（`TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID`、`TERMVAULT_VAULT_PATH`）或运行时自动探测获取，缺省时安全回退（如 ad-hoc 签名）；外部 CLI（`tmux`、`keepassxc-cli` 等）优先从 `PATH` 与多架构标准目录动态查找。
- **脱敏与合成 Fixture**：源码、脚本、测试、文档与注释仅使用通用占位信息——域名使用 RFC 2606 保留域（如 `example.com`、`bastion.example.com`、`EXAMPLE.COM`），用户名使用 `alice`/`bob`/`deploy`，密钥与 TOTP 仅使用运行时临时生成密钥或公开 RFC 测试向量；禁止写入真实姓名、邮箱、公司域名、云实例名、Apple Team ID、本机绝对路径、设备序列号或内网 IP。
- **公开提交身份**：提交前确认仓库 `user.name` / `user.email` 为公开开源身份，且无敏感文件（`.kdbx`、`.pem`、`.key`、`.env`、`.p12`）进入暂存区或历史。

## 标准 GitHub Flow 开发闭环

每个开发任务在当前 worktree 按以下顺序连续推进，每步满足完成判据后自动进入下一步（仅在明确标注的交互审批节点暂停等待用户）：

1. **分支隔离**：确认当前位于基于最新 `main` 切出的短期分支 `<type>/<short-slug>`（如 `feat/ssh-confirm-timeout`、`fix/kdbx-merge-history`）；禁止直接向 `main` 提交或推送。
2. **TDD 实现与变更记录**：核心逻辑改动遵循 Red → Green → Refactor；用户可见的新增、变更、修复或安全更新同步追加到 [`CHANGELOG.md`](CHANGELOG.md) 的 `[Unreleased]` 小节。
3. **统一门禁、Review 与分层验收（L1 / L2 静默 / 独立 Review / L3 审批）**：
   - 运行 **L1** `make check`（涵盖 `scripts/check-hygiene.sh`、`gofmt`、`go vet`、`go test -race`、`swift test` 与 `test-e2e-unit`），涉及核心或 E2E 同步跑 **L2a** 无头回环（`make e2e-l2-headless` / 兼容别名 `make test-e2e-headless`）；修改构建脚本、`app/Resources/Info.plist` 或发布流程时额外跑 `TERMVAULT_SIGN_IDENTITY=- make build` 校验签名。
   - **独立只读 Review**：diff > 200 行或触及安全/权限/密码库核心时，委派 1 次独立只读 review 审 diff，修复有效问题并复跑受影响门禁。
   - 自动运行 `make e2e-select-suite`：
     - **L2b 后台静默模拟 GUI**：若 `suite != "none"` 且本线程尚未针对当前相关改动快照通过对应套件（或 `all`），自动运行 `make e2e-preflight`——未锁屏且在 Orca 环境下**直接后台静默执行 L2b**（不弹确认卡片；`terminal_hud` 跑 `make e2e-l2-bg-hud`，`app_window` 按 [`.agents/skills/tv-e2e/SKILL.md`](.agents/skills/tv-e2e/SKILL.md) 与 [`e2e/ORCA_L3_PROTOCOL.md`](e2e/ORCA_L3_PROTOCOL.md) 走后台 `orca computer`），仅在 `FAIL` 或 TCC `BLOCKED` 时中断上报；若屏幕已锁定（退出码 `4`），记为 `L2_DEFERRED_LOCKED` 并在回复中注明，不阻塞特性分支迭代。
     - **L3 真机前台验收（审批门控 + 测完自动续跑）**：查看 `select-suite` 的 `NEEDS_LIVE_L3`（`needs_live_l3`）。仅当命中真机盲区（真实 Ghostty AppleScript、AX 读屏、全局热键、真实 `.floating`/`.modalPanel` 焦点交还、签名/TCC/Touch ID 或真机脚本）且本线程未针对当前改动快照验证过真机 L3 时，先简洁列出盲区文件与原因，再通过 **`ask_question` 提交 L3 审批卡片**询问是否运行 `make e2e-l3-live`（`bash scripts/run-live-l3.sh --yes`）；**未经用户审批（或用户主动点击 `orca.yaml` 快捷指令 / 调用 `/tv-live-e2e`），严禁擅自运行 `--terminal-backend ghostty`**。用户审批通过并跑完真机 L3（或明确豁免记为 `L3_LIVE_DEFERRED_BY_USER`）后，**自动继续执行第 4–5 步，不再停顿等待二次确认**。
4. **合并前门禁收口与直接提交**：开发测试（L1/L2 及必要的真机 L3 或明确豁免）、独立 review 与合并前检查（本地钩子通过 `make setup-hooks` 或 `./scripts/worktree-setup.sh` 激活、核对公开 `user.name`/`user.email` 且暂存区无敏感文件）全部通过后，**直接执行 `git commit`**（Conventional Commits 1.0.0：`<type>(<scope>): <imperative summary>`，首行 ≤ 72 字符且结尾不加句号；缺陷修复在正文注明已证实的根因假设）。
5. **PR 提交审批、CI 跟踪就绪与一键合并提醒**：
   - 无 Git Remote 时：确认主干干净在 `main` 后执行 `--ff-only` 合并并删已合并短期分支。
   - 已配置 `origin` 时：第 4 步提交完成后，立即通过 **`ask_question` 发起提交 PR 审批**（附分支名、commit 列表、拟用 PR 标题与验证结论）。审批通过后，推送分支并按 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) 创建 PR（含变更摘要、验证证据、合并风险与安全自检，关联 `Closes #N` / `Refs #N`）。PR 创建后自动等待并轮询 CI 与可合并状态（如 `gh pr checks --watch` 与 `mergeStateStatus`），待 `PR Title` 与 `Check & Build (macOS)` 全绿且 PR 状态变为 **Ready** 后，立即提醒用户一键 **Squash and merge**（附 PR 链接与状态摘要；不代为合并）。合并改动常驻 App 行为后，提醒或按需运行 `make install` 并用 `make diag-runtime` 核验。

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

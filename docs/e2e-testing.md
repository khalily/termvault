# 隔离式 E2E 与 Codex Computer Use 测试指南

本文档说明 TermVault 的三层测试体系、6 层安全隔离机制，以及如何在 T3 Code 会话内由 AGY 开发完成后直接委托 Codex 执行 macOS 桌面端到端（Computer Use）测试并持续沉淀回归用例。

## 三层测试金字塔

| 层级 | 命令 / 入口 | 依赖 | 作用 |
| --- | --- | --- | --- |
| **L1 单元门禁** | `make check` | Go / Swift / shell | CI 必跑。覆盖 `scripts/check-hygiene.sh`、`gofmt`、`go vet`、`go test -race`（含 `tv-e2e-fixture`）与 `swift test`（含 `TTYInspector` UTF-8 回归和隔离环境变量单测）。 |
| **L2 无头回环集成** | `make test-e2e-headless` | macOS Heimdal `kdc`/`kadmin`、Go、Python 3 | 零 GUI、零 TCC。自动在临时目录生成合成 KDBX 4.0、启动动态端口回环 KDC 与 Go SSH Server、通过 PTY 验证真实 `kinit` / `ssh` 密码认证，并用 `vaultcore` JSON-RPC 校验解锁与注入计划。 |
| **L3 桌面真机 E2E** | [`e2e/CODEX_TEST_PROMPT.md`](../e2e/CODEX_TEST_PROMPT.md) + `e2e/harness.py` | Ghostty 1.4、`tmux`、T3 Code 委托 Codex（`cua_repl`） | 在 T3 Code 内由 AGY 通过 `delegate_task` 委托 Codex 操作隔离版 `TermVault E2E.app`，核对 Quick Access 弹窗横幅与首位匹配条目后回车注入，校验产物标记与日志证据并全量清理。 |

## 6 层安全隔离机制

所有 L2/L3 测试均严格隔离于用户日常环境之外：

1. **独立 App 标识**：测试构建产物为 `TermVault E2E.app`（`CFBundleIdentifier=io.termvault.app.e2e`），与正式版 `TermVault.app`（`io.termvault.app`）互不覆盖。
2. **显式数据目录隔离**：macOS 的 `homeDirectoryForCurrentUser` 与 `NSHomeDirectory()` 会忽略 `$HOME`；因此通过 `TERMVAULT_DATA_DIR` 将 `VaultCoreClient`、`BiometricKeyStore`、`ICloudVaultCoordinator` 全部指向临时沙盒目录。
3. **强制合成库路径与白名单代理**：非空 `TERMVAULT_VAULT_PATH` 优先于 `UserDefaults` 中的 `tv.vaultPath`；`TERMVAULT_CORE_BIN` 指向 [`e2e/vaultcore_wrapper.py`](../e2e/vaultcore_wrapper.py)，校验 `--data-dir` 并拦截任何指向沙盒目录之外的 `vault.open` / `vault.merge_file`。
4. **全局热键禁抢占**：测试进程设置 `TERMVAULT_DISABLE_HOTKEY=1`，避免与正在运行的正式版 TermVault 抢占 `⌥⌘\` 热键。
5. **独立终端会话与动态端口回环服务**：所有测试 `tmux` 会话运行在独立 `TMUX_TMPDIR` 下；回环 KDC 与 SSH 服务监听 `127.0.0.1` 动态端口，合成凭据仅在内存中派生并经 `stdin` 传递，结束时自动扫描日志确保零明文泄露。
6. **Computer Use 护栏**：[`e2e/CODEX_TEST_PROMPT.md`](../e2e/CODEX_TEST_PROMPT.md) 限制 `cua_repl` 仅可交互 `TermVault E2E`，禁止向 Ghostty 发键鼠输入，按回车前必须核对弹窗目标与合成条目一致，结束必运行 `cleanup`。

## 在 T3 Code 中协作的工作流

1. 在 T3 Code 中使用 **AGY** 完成开发，并在同一分支先通过 `make check` 和 `make test-e2e-headless`。
2. 直接在会话中让 AGY 委托 Codex 执行桌测（例如：「让 Codex 跑一下 E2E 测试」），AGY 会通过 `delegate_task` 将任务委托给 `codex`（推荐 `gpt-6.2-sol`，`reasoningEffort: medium`），指示其按 [`e2e/CODEX_TEST_PROMPT.md`](../e2e/CODEX_TEST_PROMPT.md) 运行 `e2e/cases/catalog.json` 中的用例并返回结构化报告。
3. 若任一用例失败，AGY 读取 Codex 返回的证据与保留的脱敏日志修复代码，重新走 L1 → L2 → L3 闭环。

## 持续沉淀新测试用例

每次修复终端探测、弹窗排序或注入逻辑 Bug 时，按以下顺序将回归用例永久沉淀到仓库：

1. **先补 L1 单测**：在 `app/Tests/TermVaultAppTests/` 或 `core/` 下用 Red → Green 方式覆盖根因。
2. **注册声明式 E2E 用例**：编辑 [`e2e/cases/catalog.json`](../e2e/cases/catalog.json)，按现有字段新增用例：
   - `id`、`title`、`tier`（`cua_required` 或 `cua_optional`）
   - `trigger`（若需要新的终端场景，同步在 `e2e/harness.py` 的 `smoke.sh` 和 `cmd_trigger` 中添加分支）
   - `entry`（可选，定义需在合成 KDBX 中创建的条目；使用 RFC 2606 域名与 `alice` 等占位名）
   - `cua`（给 Codex 的弹窗预期、横幅文案、首位条目与允许动作）
   - `verify`（产物标记、`klist` 校验、`termvault.err.log` 必含/禁含文本）
3. **验证并随 PR 提交**：跑通 `make check`、`make test-e2e-headless` 与一次 Codex L3 实测后，随功能或修复 PR 一并合并。

## 常用命令

```bash
# L1 门禁（CI 同步）
make check

# L2 无头回环集成测试
make test-e2e-headless

# 单独准备与清理 L3 沙盒
make e2e-prepare
make e2e-cleanup RUN_DIR=/tmp/termvault-e2e.XXXXXX
```

## 常见问题

- **Ghostty AppleScript 返回权限错误（`-1743`）**：`harness.py trigger --backend auto` 会输出 `TRIGGER_MODE=manual` 与单行命令并返回退出码 `3`。可在系统设置 → 隐私与安全性 → 自动化 中允许控制 Ghostty 后重跑，或在需要时显式使用 `--backend manual` 由人工在前台 Ghostty 启动单行命令后让 Codex 继续核对 `TermVault E2E` 弹窗。
- **需要排查失败日志**：使用 `python3 e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs` 停止全部进程并删除 `.kdbx` / 密钥缓存 / 测试 App，仅保留脱敏日志与 `results/*.json`。

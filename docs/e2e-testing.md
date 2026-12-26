# 隔离式 E2E 与真机 L3 测试指南

本文档说明 TermVault 重构后的三层测试体系（**L1 单元门禁 / L2 全自动零打扰 E2E [L2a + L2b] / L3 真机前台验收**）、6 层安全隔离机制、Diff 真机盲区自动检测与测前确认流程，以及如何通过项目快捷指令一键运行真机测试。

## 三层测试金字塔

| 层级 | 命令 / 入口 | 依赖 | 是否抢前台 | 作用与执行策略 |
| --- | --- | --- | :---: | --- |
| **L1 单元门禁** | `make check` | Go / Swift / shell | 否 | CI 必跑。覆盖 `scripts/check-hygiene.sh`、`gofmt`、`go vet`、`go test -race`（含 `tv-e2e-fixture`）、`swift test` 与 `test-e2e-unit`。 |
| **L2a 无头回环集成** | `make e2e-l2-headless`（兼容 `make test-e2e-headless`） | macOS Heimdal `kdc`/`kadmin`、Go、Python 3 | 否 | 零 GUI、零 TCC、锁屏/无头 CI 可跑。生成合成 KDBX 4.0、启动动态端口回环 KDC 与 Go SSH Server、通过 PTY 验证真实 `kinit` / `ssh` / `direct_ssh_remote_kinit` 并校验 `vaultcore` JSON-RPC。 |
| **L2b 后台静默模拟 GUI** | `make e2e-l2-bg-hud` / `make e2e-l2-bg-auto`（兼容 `e2e-orca-hud` / `e2e-orca-auto`）+ [`e2e/ORCA_L3_PROTOCOL.md`](../e2e/ORCA_L3_PROTOCOL.md) | 已解锁 macOS 会话、`tmux`、Orca `orca computer` | **否（`layer=-1`）** | 开发内循环全自动静默执行（不弹确认卡片；锁屏记 `L2_DEFERRED_LOCKED`）：**`app_window`（12 条 `cua_window`）** 覆盖主窗口全部功能与子弹窗；**`terminal_hud`（5 条 `cua_required`，默认 `--terminal-backend simulated`）** 通过 `pty-host` 覆盖后台密码框自动弹窗、直写注入、主窗隐藏与防明文误输。 |
| **L3 真机前台验收** | `make e2e-l3-live` / `bash scripts/run-live-l3.sh` / `/tv-live-e2e` / `orca.yaml` 项目快捷指令 | 已解锁 macOS 会话、真实 Ghostty、Automation/AX TCC | **会（短暂前台）** | **专留给 L2b 模拟盲区**：真实 Ghostty AppleScript `osascript`、AX 屏尾读取、Carbon 全局热键、真实 `.floating`/`.modalPanel` 焦点交还及正式版避让恢复（`--terminal-backend ghostty --manage-prod-app`）。仅在 **diff 命中盲区且用户通过 `ask_question` 卡片确认**，或人工点击快捷指令时运行。 |

## Diff 真机盲区自动检测与测前确认

`make e2e-select-suite`（`python3 -B e2e/harness.py select-suite`）会同时计算：

1. **L2b 最小必要套件**（`suite` / `l2_suite`：`none` / `terminal_hud` / `app_window` / `all`）。
2. **L3 真机盲区**（`needs_live_l3`、`live_l3_scopes`、`live_l3_matched_files`、`live_l3_reasons`、`manual_checks`）：
   - **`ghostty_hud`**：`GhosttyBridge.swift`、`TerminalAccessibilityReader.swift`、`HotKeyManager.swift`、`TerminalPromptWatcher.swift`、`E2ERuntimeConfig.swift`，以及 `AppModel.swift` / `SequenceExecutor.swift` / `TTYInspector.swift` 中触及真实 Ghostty/AX/前台/热键/焦点交还的 diff hunk。
   - **`panel_focus`**：`QuickAccessPanel.swift`、`SSHAuthSheet.swift`、`TermVaultApp.swift`，以及 `AppModel.swift` / `AccessibleControls.swift` / `QuickAccessView.swift` / `MainVaultView.swift` 中触及激活策略、窗口层级或前置激活的 hunk。
   - **`install_tcc`**：`app/Resources/Info.plist`、`scripts/package-app.sh`、`scripts/install.sh`、`Identifiers.swift`、`BiometricKeyStore.swift` 与 `AppModel.swift` 中触及 `bioStore` 的 hunk（附带 `manual_checks` 人工核对提示）。
   - **`live_harness`**：`scripts/run-live-l3.sh` 及 `e2e/harness.py` / `e2e/orca_l3.py` / `e2e/cases/catalog.json` 中触及 Ghostty / `osascript` / 正式版避让恢复逻辑的 hunk。
   - 纯 Go `core/` 业务、普通表单/样式/文案、单测与 `*.md` 文档均返回 `needs_live_l3=false`，日常迭代零弹窗打扰。

当 L1 + L2 跑绿后若 `needs_live_l3=true`，Agent 必须先列出命中的盲区文件、原因与前台影响，并通过 `ask_question` 弹出确认卡片由用户决定立即运行 `bash scripts/run-live-l3.sh --yes`、延后（`L3_LIVE_DEFERRED_BY_USER`）或仅输出人工冒烟清单。

## 项目快捷指令（一键人工触发真机测试）

仓库在三个入口均提供指向 [`scripts/run-live-l3.sh`](../scripts/run-live-l3.sh) 的一键快捷指令：

- **Orca UI 点击式快捷指令（[`orca.yaml`](../orca.yaml) `commands:`）**：信任审批一次后可在 Orca 界面一键点击「真机 L3 测试 (Ghostty)」、「检测真机测试盲区」、「后台 L2 模拟 HUD 测试」与「正式版运行态诊断」。
- **对话斜杠指令**：`/tv-live-e2e`（[`.agents/skills/tv-live-e2e/SKILL.md`](../.agents/skills/tv-live-e2e/SKILL.md)）或 `/tv-e2e live`。
- **终端命令**：`make e2e-l3-live`（等价于 `bash scripts/run-live-l3.sh`，含 3 秒倒计时提示；跳过倒计时或追加打包校验请直接调用 `bash scripts/run-live-l3.sh --yes` / `--build-verify`）、`make e2e-l3-check`（只读盲区与环境预检，零抢屏、不清理沙盒）。

## 6 层安全隔离机制

所有 L2/L3 测试均严格隔离于用户日常环境之外：

1. **独立 App 标识**：测试构建产物为 `TermVault E2E.app`（`CFBundleIdentifier=io.termvault.app.e2e`），与正式版 `TermVault.app`（`io.termvault.app`）互不覆盖。
2. **显式数据目录隔离**：macOS 的 `homeDirectoryForCurrentUser` 与 `NSHomeDirectory()` 会忽略 `$HOME`；因此通过 `TERMVAULT_DATA_DIR` 将 `VaultCoreClient`、`BiometricKeyStore`、`ICloudVaultCoordinator` 全部指向临时沙盒目录。
3. **强制合成库路径与白名单代理**：非空 `TERMVAULT_VAULT_PATH` 优先于 `UserDefaults` 中的 `tv.vaultPath`；`TERMVAULT_CORE_BIN` 指向 [`e2e/vaultcore_wrapper.py`](../e2e/vaultcore_wrapper.py)，校验 `--data-dir` 并拦截任何指向沙盒目录之外的 `vault.open`、`vault.reload`、`vault.backup` 与 `vault.merge_file`（返回 `-32099`）。支持 `TERMVAULT_E2E_AUTO_UNLOCK=0` 以锁定态启动。
4. **全局热键禁抢占**：测试进程设置 `TERMVAULT_DISABLE_HOTKEY=1`，避免与正在运行的正式版 TermVault 抢占 `⌥⌘\` 热键。
5. **独立终端会话与动态端口回环服务**：所有测试 `tmux` 会话运行在独立 `TMUX_TMPDIR` 下；回环 KDC 与 SSH 服务监听 `127.0.0.1` 动态端口，合成凭据仅在内存中派生并经 `stdin` 或隐匿剪贴板（`stage-clipboard`）传递，结束时自动清空残留秘钥剪贴板并扫描日志确保零明文泄露。
6. **Computer Use 护栏**：[`e2e/CODEX_TEST_PROMPT.md`](../e2e/CODEX_TEST_PROMPT.md) 限制 `cua_repl` 仅可交互 `TermVault E2E`，禁止向 Ghostty 或系统文件选择器/Finder/Touch ID 弹窗发键鼠输入，按回车前必须核对弹窗目标与合成条目一致，结束必运行 `cleanup`（同步清理隔离 Keychain 服务 `io.termvault.app.e2e.masterkey`）。

## 有意排除的边界

以下交互依赖物理硬件或外部系统 UI，不在 L3 自动点击范围内：

- 物理 Touch ID 指纹认证弹窗（解锁测试会先取消勾选「启用 Touch ID 快速解锁」并使用密码流程）。
- 系统 `NSOpenPanel` / Finder（如「从文件导入…」、「在 Finder 中显示」、「打开备份目录」、「选择密钥文件」）。私钥导入通过运行时临时生成 Ed25519 私钥并经 `stage-clipboard` 隐匿剪贴板粘贴验证。

## 持续沉淀新测试用例

每次修复终端探测、弹窗排序、主窗口 UI 或注入逻辑 Bug 时，按以下顺序将回归用例永久沉淀到仓库：

1. **先补 L1 单测**：在 `app/Tests/TermVaultAppTests/` 或 `core/` 下用 Red → Green 方式覆盖根因。
2. **注册声明式 E2E 用例**：编辑 [`e2e/cases/catalog.json`](../e2e/cases/catalog.json)，按所属 `suite`（`app_window` 或 `terminal_hud`）和 `tier`（`cua_window` / `cua_required` / `cua_optional`）新增条目，使用 RFC 2606 域名、`alice`/`bob`/`deploy` 占位名与公开 RFC 6238 测试向量 `JBSWY3DPEHPK3PXP`。
3. **验证并随 PR 提交**：跑通 `make check`、`make e2e-l2-headless` 与 L2b 后台静默模拟验收（命中真机盲区时经确认补跑 L3 真机验收）后，随功能或修复 PR 一并合并。

## 常用命令

```bash
# L1 门禁（CI 同步）
make check

# L2a 无头回环集成测试
make e2e-l2-headless

# L2b 预检、套件/真机盲区路由与 Orca 后台无打扰执行
make e2e-preflight
make e2e-select-suite
make e2e-orca-check
make e2e-orca-dryrun
make e2e-l2-bg-hud
make e2e-l2-bg-auto

# L3 真机盲区预检（零抢屏）与一键真机前台验收
make e2e-l3-check
make e2e-l3-live

# 检查 macOS 会话是否解锁（退出码 4 表示锁屏）
python3 -B e2e/harness.py check-screen

# 单独准备、以主窗口模式启动与清理 L3 沙盒
make e2e-prepare
python3 -B e2e/harness.py launch-app --run-dir /tmp/tv-e2e.XXXXXX --mode window
python3 -B e2e/harness.py stage-clipboard --run-dir /tmp/tv-e2e.XXXXXX --kind master
make e2e-cleanup RUN_DIR=/tmp/tv-e2e.XXXXXX
```

## 常见问题

- **Codex `cua.getApp()` 返回 `-10005: cgWindowNotFound`**：先运行 `python3 e2e/harness.py check-screen`。若返回 `SCREEN_LOCKED=true`（退出码 `4`），说明 macOS 屏幕已锁定（`com.apple.loginwindow` 遮蔽窗口捕获）；解锁屏幕后重试即可。
- **Ghostty AppleScript 返回权限错误（`-1743`）**：`harness.py trigger --backend auto` 会输出 `TRIGGER_MODE=manual` 与单行命令并返回退出码 `3`。可在系统设置 → 隐私与安全性 → 自动化 中允许控制 Ghostty 后重跑。
- **需要排查失败日志**：使用 `python3 e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs` 停止全部进程并删除 `.kdbx` / 密钥缓存 / `Backups` / 测试 App，仅保留脱敏日志与 `results/*.json`。
- **直连 Ghostty（非 `tmux`）用例被正式版抢焦点**：`direct_ssh_remote_kinit` / `direct_ghostty_kinit` 不受 `TMUX_TMPDIR` 隔离，若正式版 `io.termvault.app` 同时在跑可能抢先弹出 HUD 并拦截回车；执行前可先临时 `launchctl bootout "gui/$(id -u)/io.termvault.app"` 暂停正式版，完成后立即 `launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/io.termvault.app.plist"` 恢复。

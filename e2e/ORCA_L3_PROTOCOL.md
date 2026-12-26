# TermVault Orca 后台 L2b 与真机 L3 E2E 执行协议

本协议定义 TermVault 在 **Orca** 环境下的两类桌面端到端执行规范（保留原文件名以维持文档链接兼容）：

- **L2b 后台静默模拟层（Run A `app_window` + Run B `terminal_hud --terminal-backend simulated`）**：使用后台无打扰 `orca computer` 驱动隔离版 **`TermVault E2E`**（`io.termvault.app.e2e`，`LSUIElement=true`、`layer=-1`），不抢占前台窗口、键盘焦点或鼠标指针，开发内循环全自动执行、不弹确认卡片。
- **L3 真机前台验收层（`terminal_hud --terminal-backend ghostty --manage-prod-app`）**：专留给模拟终端与 `layer=-1` 覆盖不到的真实 Ghostty AppleScript、AX 屏尾读取、真实 `.floating`/`.modalPanel` 焦点交还及正式版避让恢复，**必须经 `ask_question` 卡片确认或由用户显式点击 `orca.yaml` 项目快捷指令 / `/tv-live-e2e` 后执行**。

> 非 Orca 环境回退通道：[`e2e/CODEX_TEST_PROMPT.md`](CODEX_TEST_PROMPT.md)。

## 6 层安全护栏（与 Codex 协议完全一致）

1. **只操作隔离测试应用**：`orca computer` 的 `--app` 仅允许 **`io.termvault.app.e2e`**；严禁操作正式版 `io.termvault.app`、Ghostty 或 Finder。
2. **严禁抢夺前台焦点**：全程禁止传递 `--restore-window`；若某操作返回 `background_unavailable` 或需要前台，停止并上报，绝不自行切换前台。
3. **禁止触发外部系统弹窗**：严禁点击「在 Finder 中显示」、「打开备份目录」、「从文件导入…」、「选择密钥文件 (.keyx)」、「为当前已解锁库启用 Touch ID」、「使用 Touch ID 解锁」。
4. **敏感凭据仅走 `stdin` 或隐匿剪贴板**：文本写入优先使用 `set-value --value-stdin` / `type-text --text-stdin` 或 `python3 -B e2e/harness.py stage-clipboard --run-dir "$RUN_DIR" --kind <master|ephemeral_ssh_key>` + `hotkey --key CmdOrCtrl+V`，严禁经由 `argv` 或报告明文输出。
5. **回车前必须核对弹窗目标**：终端 HUD 正向用例发送 `press-key --key Return` 前，先核验横幅文案与首位条目与 `e2e/cases/catalog.json` 一致；不一致则立即中止并保留脱敏日志。
6. **结束必清理**：通过时运行 `cleanup --run-dir "$RUN_DIR"`；失败或中断时运行 `cleanup --run-dir "$RUN_DIR" --keep-logs`。

## L2b · Run B：`terminal_hud` 后台一键执行（默认无打扰模拟终端）

默认采用 **`--terminal-backend simulated`**：通过单线程本地 PTY 宿主（`e2e/harness.py pty-host` + `0600` Unix socket）跑通真实的 `TerminalPromptWatcher`、`TTYInspector`（`/bin/ps`、`tcgetattr`、隔离 `tmux`）、`QuickAccessPanel` / `QuickAccessView`、回环 KDC / SSH 与 `orca computer` 后台 AX 按键，**零 Ghostty 窗口、零前台抢占、与正式版 `io.termvault.app` 零冲突**；`E2ERuntimeConfig` 硬限定仅 `.e2e` Bundle ID 生效，部署到正式版 `/Applications/TermVault.app` 100% 保持原生产行为。

开发内循环默认命令（含 `--allow-locked-defer`，锁屏时静默延后为 `L2_DEFERRED_LOCKED`、零 LLM 消耗、零弹窗打断）：

```bash
make e2e-l2-bg-hud
```

合并 / 发版严格门禁（不加 `--allow-locked-defer`，锁屏时返回退出码 `4`）：

```bash
python3 -B e2e/orca_l3.py run --suite terminal_hud
```

## L3 真机前台验收协议（测前卡片确认 / 一键快捷指令）

仅当 `make e2e-select-suite` 输出 `NEEDS_LIVE_L3=true`（命中真实 Ghostty、AX、热键、焦点层级、签名/TCC/Touch ID 或真机脚本盲区），且用户通过 `ask_question` 确认卡片同意，或用户主动触发快捷指令时，才允许运行真机前台模式：

```bash
# 只读预检盲区、锁屏状态、Orca 能力与 Ghostty（零抢屏）
make e2e-l3-check

# 一键运行真机前台 L3（默认带 3 秒倒计时提示，自动暂停并在 finally 中恢复正式版）
make e2e-l3-live

# 卡片确认后或 /tv-live-e2e 调用（跳过倒计时）
bash scripts/run-live-l3.sh --yes
```

> 严禁在未经用户确认的情况下由 Agent 自行调用 `--terminal-backend ghostty`。手动真机运行不传 `--allow-locked-defer`，锁屏时明确返回退出码 `4`。

## L2b · Run A：`app_window` 后台 Agent 驱动执行（12 条）

1. 启动隔离主窗口会话：
   ```bash
   python3 -B e2e/orca_l3.py run --suite app_window --allow-locked-defer
   ```
   - 若返回 `L3_STATUS=DEFERRED_LOCKED`：记录延后状态，不阻塞当前开发迭代。
   - 若返回 `L3_STATUS=SESSION_READY`：读取输出中的 `run_dir`。
2. 按 `e2e/cases/catalog.json` 顺序对全部 `suite == "app_window"` 用例循环执行：
   - 触发：`python3 -B e2e/harness.py trigger --run-dir "$RUN_DIR" --case "<case_id>" --no-activate`
   - 工具栏新建入口：macOS `ToolbarItemGroup` 仍将含 `plus` 图标的菜单暴露为 `menu button 添加`，但其 `Secondary Actions` 提供「新建终端密码 / TOTP」与「导入 / 生成 SSH 密钥」（可用 `perform-secondary-action` 后台直达，亦可用 `hotkey --key CmdOrCtrl+N` / `CmdOrCtrl+Shift+N`）。
   - 浮窗 `NSPanel` 定位：`orca computer list-windows` 会过滤 `layer > 0` 浮窗（`Quick Access`、`SSH 签名授权请求`）；配合 `--no-activate` 时，`BackgroundWindowParker` 会在浮窗打开期间自动停泊主窗口，直接调用 `get-app-state --app io.termvault.app.e2e --no-screenshot` 即可读取并操作当前浮窗，关闭/拒绝/允许后主窗口会自动在后台恢复（`orderBack`）。
   - 交互：使用后台 `orca computer`（`get-app-state --no-screenshot`、`wait --text`、`click --element-index`、`set-value --value-stdin`、`type-text --element-index --text-stdin`、`perform-secondary-action`、`press-key`、`hotkey --key CmdOrCtrl+V`）逐步完成 `cua.steps`（解锁前先取消勾选「启用 Touch ID 快速解锁（重启后依然有效）」）。
   - 校验：`python3 -B e2e/harness.py verify --run-dir "$RUN_DIR" --case "<case_id>"`
3. 清理：全部通过执行 `cleanup --run-dir "$RUN_DIR"`，有失败执行 `cleanup --run-dir "$RUN_DIR" --keep-logs`。

## 状态码约定

| 状态 | 退出码 | 含义 |
| --- | :---: | --- |
| `PASS` | `0` | 全部用例通过并已清理沙盒 |
| `SKIPPED_NONE` | `0` | 改动未触及 UI/终端/E2E 运行时路径 |
| `DEFERRED_LOCKED` | `0` | 加了 `--allow-locked-defer` 且当前锁屏，已静默延后 |
| `SESSION_READY` | `0` | `app_window` 沙盒就绪，等待后台 `orca computer` 驱动 |
| `FAIL` | `1` | 断言或环境校验失败（已保留脱敏日志） |
| `BLOCKED` | `3` / `4` / `5` | 缺 Ghostty Automation（3）、锁屏且未允许延后（4）、不支持后台输入（5） |

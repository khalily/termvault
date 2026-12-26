# TermVault Orca 后台 L3 E2E 执行协议

本协议是 TermVault 在 **Orca** 环境下的默认桌面端到端（L3）执行规范，使用后台无打扰的 `orca computer` 驱动隔离版 **`TermVault E2E`**（`io.termvault.app.e2e`），不抢占用户前台窗口、键盘焦点或鼠标指针。

> 非 Orca 环境回退通道：[`e2e/CODEX_TEST_PROMPT.md`](CODEX_TEST_PROMPT.md)。

## 6 层安全护栏（与 Codex 协议完全一致）

1. **只操作隔离测试应用**：`orca computer` 的 `--app` 仅允许 **`io.termvault.app.e2e`**；严禁操作正式版 `io.termvault.app`、Ghostty 或 Finder。
2. **严禁抢夺前台焦点**：全程禁止传递 `--restore-window`；若某操作返回 `background_unavailable` 或需要前台，停止并上报，绝不自行切换前台。
3. **禁止触发外部系统弹窗**：严禁点击「在 Finder 中显示」、「打开备份目录」、「从文件导入…」、「选择密钥文件 (.keyx)」、「为当前已解锁库启用 Touch ID」、「使用 Touch ID 解锁」。
4. **敏感凭据仅走 `stdin` 或隐匿剪贴板**：文本写入优先使用 `set-value --value-stdin` / `type-text --text-stdin` 或 `python3 -B e2e/harness.py stage-clipboard --run-dir "$RUN_DIR" --kind <master|ephemeral_ssh_key>` + `hotkey --key CmdOrCtrl+V`，严禁经由 `argv` 或报告明文输出。
5. **回车前必须核对弹窗目标**：终端 HUD 正向用例发送 `press-key --key Return` 前，先核验横幅文案与首位条目与 `e2e/cases/catalog.json` 一致；不一致则立即中止并保留脱敏日志。
6. **结束必清理**：通过时运行 `cleanup --run-dir "$RUN_DIR"`；失败或中断时运行 `cleanup --run-dir "$RUN_DIR" --keep-logs`。

## Run B：`terminal_hud` 后台一键执行（默认无打扰模拟终端）

默认采用 **`--terminal-backend simulated`**：通过单线程本地 PTY 宿主（`e2e/harness.py pty-host` + `0600` Unix socket）跑通真实的 `TerminalPromptWatcher`、`TTYInspector`（`/bin/ps`、`tcgetattr`、隔离 `tmux`）、`QuickAccessPanel` / `QuickAccessView`、回环 KDC / SSH 与 `orca computer` 后台 AX 按键，**零 Ghostty 窗口、零前台抢占、与正式版 `io.termvault.app` 零冲突**；`E2ERuntimeConfig` 硬限定仅 `.e2e` Bundle ID 生效，部署到正式版 `/Applications/TermVault.app` 100% 保持原生产行为。

开发内循环默认命令（含 `--allow-locked-defer`，锁屏时静默延后、零 LLM 消耗、零弹窗打断）：

```bash
make e2e-orca-hud
```

合并 / 发版严格门禁（不加 `--allow-locked-defer`，锁屏时返回退出码 `4`）：

```bash
python3 -B e2e/orca_l3.py run --suite terminal_hud
```

如需显式跑真实 Ghostty 窗口回归（会激活 Ghostty），传 `--terminal-backend ghostty`；其中直连用例（`direct_ssh_remote_kinit`）如遇正式版 `io.termvault.app` 干扰，可加 `--manage-prod-app`（脚本会在 `finally` 中无条件 `launchctl bootstrap` 恢复）。

## Run A：`app_window` 后台 Agent 驱动执行（12 条）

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

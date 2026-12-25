# TermVault Codex Computer Use E2E 执行协议

本文件定义 T3 Code 中由 AGY 委托 Codex 子代理执行桌面端到端（L3）测试的标准步骤、安全护栏与报告格式，覆盖双套件：

- **`terminal_hud` 套件**（`tier == "cua_required"`，5 条）：后台模式 Ghostty + 隔离 `tmux` 密码框自动弹窗、直写注入、后台主窗口打开时不随悬浮 HUD 弹出、明文防误输，以及直连 Ghostty（非 `tmux`）远端 SSH `kinit` 密码提示自动识别与 AppleScript 注入。
- **`app_window` 套件**（`tier == "cua_window"`，12 条）：主窗口三栏导航、搜索、密码详情/显隐重置/隐匿复制、新建与编辑（含 KDBX 历史）、软删除与恢复、SSH 密钥生成与导入编辑、工具栏 Quick Access HUD、设置与快照备份、SSH Agent 签名授权拒绝/允许、冲突副本无损合并以及锁库/解锁闭环。

## 安全护栏（必须全程遵守）

1. **只操作隔离测试应用**：Computer Use (`cua_repl`) 仅允许查看、聚焦或向 **`TermVault E2E`**（Bundle ID：`io.termvault.app.e2e`）发送按键；**严禁**点击或输入正式版 **`TermVault`**（`io.termvault.app`）。
2. **禁止通过 Computer Use 操作 Ghostty 或系统外部弹窗**：
   - 终端侧窗口与命令统一由 `python3 e2e/harness.py trigger` 驱动，不要用 `cua_repl` 给 Ghostty 发键鼠输入。
   - 严禁点击会拉起 Finder、`NSOpenPanel` 或真实 Touch ID 的控件：「在 Finder 中显示」、「打开备份目录」、「从文件导入…」、「选择密钥文件 (.keyx)」、「为当前已解锁库启用 Touch ID」、「使用 Touch ID 解锁」。
3. **禁止接触真实数据**：不得读取、引用或修改用户真实 iCloud 密码库及真实 `~/Library/Application Support/TermVault` 目录；全部凭据必须由 `e2e/harness.py` 在临时目录内存派生。
4. **回车前必须核对弹窗目标**：终端 HUD 正向用例每次按 `Return` 前，先用 `cua_repl` 读取 `TermVault E2E` 面板（截图或 Accessibility 文本），确认安全横幅含预期提示且首位条目与 `e2e/cases/catalog.json` 中的合成条目一致；否则**不得**按回车，记为失败并记录原因。
5. **零敏感信息与 Touch ID 安全**：
   - 最终报告与日志中严禁出现密码、私钥、主密码、TOTP 数值或完整进程表；仅引用 `Detected prompt` / `Injected entry=` 等脱敏状态日志和计数。
   - 合成库中 `bastion-totp` 使用公开 RFC 6238 测试向量（`JBSWY3DPEHPK3PXP`），`cua.getApp()` / `getAXState()` 内部快照中呈现该合成 6 位 TOTP 预览属于预期 UI 行为，不视为凭据泄露，**不得**因此中断或跳过用例（仅需确保最终 Markdown 报告不抄录该数字）。
   - 主密码与临时 SSH 私钥统一通过 `python3 e2e/harness.py stage-clipboard --run-dir "$RUN_DIR" --kind <master|ephemeral_ssh_key>` 经内存写入隐匿剪贴板，再用 `Cmd+V` 粘贴。
   - 在 `UnlockView` 执行密码解锁前，必须先**取消勾选**「启用 Touch ID 快速解锁（重启后依然有效）」，避免触发系统生物识别或写入钥匙串。
6. **结束必清理**：无论全部通过还是中途失败，结束前必须在 `finally` 语义下运行 `python3 e2e/harness.py cleanup --run-dir "$RUN_DIR"`（如有失败可加 `--keep-logs` 保留脱敏日志供 AGY 排查）。

## 前置检查

开始任意 L3 套件前，先检查 macOS 会话是否处于锁屏状态：

```bash
python3 e2e/harness.py check-screen
```

- 若返回退出码 **`4`**（输出 `SCREEN_LOCKED=true`），**立即停止并上报 `BLOCKED`**（锁屏时 `com.apple.loginwindow` 会覆盖桌面，导致 `cua.getApp()` 返回 `-10005: cgWindowNotFound`）；严禁尝试绕过锁屏。

## Run A：`app_window` 应用窗口全场景套件（12 条）

1. 读取 `e2e/cases/catalog.json`，筛选 `suite == "app_window"`（`tier == "cua_window"`）的全部 12 条用例。
2. 准备独立沙盒与自检：
   ```bash
   python3 e2e/harness.py prepare
   python3 e2e/harness.py probe --run-dir "$RUN_DIR"
   ```
3. 以窗口模式启动隔离版 `TermVault E2E.app`（自动解锁合成库）：
   ```bash
   python3 e2e/harness.py launch-app --run-dir "$RUN_DIR" --mode window
   ```
4. 按 `catalog.json` 顺序逐条执行每条 `window_*` 用例（因前后存在状态依赖，如新建 → 删除 → 冲突合并 → 锁库解锁）：
   - `python3 e2e/harness.py trigger --run-dir "$RUN_DIR" --case "<case_id>"`
   - 使用 `cua_repl` 对 `io.termvault.app.e2e` 按用例 `cua.steps` 逐步执行并核对截图/AX 文本；单次 `cua_repl` 调用控制在 ≤ 2 次点击与 ≤ 3 次 `getAXState()`，避免触发 10 MRTR rounds 上限导致会话重置。遇到缺失或异常的 AX 标签需在报告中注明。
   - `python3 e2e/harness.py verify --run-dir "$RUN_DIR" --case "<case_id>"`
5. 清理沙盒：
   - 全部通过：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR"`
   - 存在失败：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs`

## Run B：`terminal_hud` 终端 HUD 回归套件（5 条）

> 与 Run A 使用**各自独立的 `RUN_DIR`**，避免主窗口状态与设置改动干扰后台零窗口断言。
>
> 直连 Ghostty（非 `tmux`）用例（`direct_ssh_remote_kinit` / `direct_ghostty_kinit`）不受 `TMUX_TMPDIR` 隔离；若正式版 `TermVault`（`io.termvault.app`）同时运行可能抢先弹出 HUD 并抢焦点，执行前需先临时 `launchctl bootout "gui/$(id -u)/io.termvault.app"` 暂停正式版，完成后立即 `launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/io.termvault.app.plist"` 恢复。

1. 读取 `e2e/cases/catalog.json`，筛选 `suite == "terminal_hud"` 且 `tier == "cua_required"` 的用例：`kinit_tmux_autofill`、`ssh_tmux_autofill`、`plain_echo_blocked`、`kinit_hud_hides_background_main_window`、`direct_ssh_remote_kinit`。
2. 准备隔离沙盒并运行 L2 探针：
   ```bash
   python3 -B e2e/harness.py prepare
   python3 -B e2e/harness.py probe --run-dir "$RUN_DIR"
   ```
3. 以后台模式启动隔离版 `TermVault E2E.app`：
   ```bash
   python3 -B e2e/harness.py launch-app --run-dir "$RUN_DIR" --mode background
   ```
4. 按顺序执行每条用例：
   - 触发终端侧场景（默认 `--backend auto`）：
     ```bash
     python3 -B e2e/harness.py trigger --run-dir "$RUN_DIR" --case "<case_id>" --backend auto
     ```
     - 若返回码为 `3`（输出 `TRIGGER_MODE=manual` 与原因），**立即停止并如实上报**需要人工授予 Ghostty Automation 权限或人工在 Ghostty 执行输出的单行命令。
   - **正向弹窗用例**（`cua.expect_popup == true`）：
     - 每次 `trigger` 返回 `PROMPT_READY=true` 后，重新调用 `let app = await cua.getApp('io.termvault.app.e2e')` 获取最新 Quick Access 面板句柄（避免复用已关闭面板的旧句柄导致 `-10005: timeoutReached`）。
     - 若 `cua.expect_only_hud_window == true`（如 `kinit_hud_hides_background_main_window`），按回车前额外运行 `python3 -B e2e/harness.py inspect-windows --run-dir "$RUN_DIR"` 确认 `main_window_count == 0` 且 `hud_window_count == 1`。
     - 核对横幅：若用例含 `cua.expect_banner_contains`，确认包含该文本；若含 `cua.expect_banner_contains_any`（如 `direct_ssh_remote_kinit` 兼容 `direct-ax` 的 `"检测到无回显密码框"` 与 `direct-title` 的 `"远端会话 Raw 模式"`），确认命中其中至少一项；并确认首位高亮条目为 `cua.expect_top_entry`（`"kinit"` 或 `"ecs"`）。
     - **TCC 授权拦截处理（`direct_ssh_remote_kinit`）**：若隔离版 `io.termvault.app.e2e` 未获 Accessibility 与 Ghostty Automation 授权导致无弹窗或出现系统授权弹窗，立即停止并上报 `BLOCKED`（附脱敏 `axTrusted` 启动日志与具体原因），**严禁**死循环重试或自行授予系统权限。
     - 确认一致后发送一次 `Return` 键。
   - **负向防误输用例**（`cua.expect_popup == false`，如 `plain_echo_blocked`）：
     - `TermVault E2E` 在 `--background` 且未弹窗时处于零窗口状态；**不要**对其调用 `app.getAXState()` 或 `app.getScreenshot()`（否则触发 `-10005: timeoutReached`）。
     - 直接运行 `verify`（轮询 `CGWindowListCopyWindowInfo` 断言零 HUD/主窗口弹出，并校验日志无误触发）；如需补充检查仅调用 `await cua.getState()`。
   - 校验产物与日志：
     ```bash
     python3 e2e/harness.py verify --run-dir "$RUN_DIR" --case "<case_id>"
     ```
5. 执行清理：
   - 全部通过：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR"`
   - 存在失败：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs`

## 返回报告格式

请严格按以下 Markdown 结构返回结果：

- **总体结论**：`PASS` / `FAIL` / `BLOCKED`（若因锁屏退出码 4 或权限退出码 3 中断，写 `BLOCKED` 并附精确报错）
- **Run A（`app_window`）用例明细表**：

| 用例 ID | 状态 | UI 观察结果（TermVault E2E） | 关键校验结果 | 备注 |
| --- | --- | --- | --- | --- |

- **Run B（`terminal_hud`）用例明细表**：

| 用例 ID | 状态 | UI 观察结果（TermVault E2E） | 关键日志证据 | 备注 |
| --- | --- | --- | --- | --- |

- **L2 探针与泄露扫描**：简要说明 `probe` 是否通过及是否有任何敏感信息泄露告警。
- **清理确认**：说明每次 `cleanup` 命令输出与是否保留了脱敏日志。

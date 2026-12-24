# TermVault Codex Computer Use E2E 执行协议

本文件定义 T3 Code 中由 AGY 委托 Codex 子代理执行桌面端到端（L3）测试的标准步骤、安全护栏与报告格式。

## 安全护栏（必须全程遵守）

1. **只操作隔离测试应用**：Computer Use (`cua_repl`) 仅允许查看、聚焦或向 **`TermVault E2E`**（Bundle ID：`io.termvault.app.e2e`）发送按键；**严禁**点击或输入正式版 **`TermVault`**（`io.termvault.app`）。
2. **禁止通过 Computer Use 操作 Ghostty**：终端侧窗口与命令统一由 `python3 e2e/harness.py trigger`（Ghostty AppleScript + 独立 `TMUX_TMPDIR`）驱动，不要用 `cua_repl` 给 Ghostty 发键鼠输入。
3. **禁止接触真实数据**：不得读取、引用或修改用户真实 iCloud 密码库及真实 `~/Library/Application Support/TermVault` 目录；全部凭据必须由 `e2e/harness.py` 在临时目录内存派生。
4. **回车前必须核对弹窗目标**：每次按 `Return` 前，先用 `cua_repl` 读取 `TermVault E2E` 面板（截图或 Accessibility 文本），确认安全横幅含预期提示且首位条目与 `e2e/cases/catalog.json` 中的合成条目一致；否则**不得**按回车，记为失败并记录原因。
5. **零敏感信息输出**：报告中严禁出现密码、私钥、主密码、TOTP 或完整进程表；仅引用 `Detected prompt` / `Injected entry=` 等脱敏状态日志和计数。
6. **结束必清理**：无论全部通过还是中途失败，结束前必须在 `finally` 语义下运行 `python3 e2e/harness.py cleanup --run-dir "$RUN_DIR"`（如有失败可加 `--keep-logs` 保留脱敏日志供 AGY 排查）。

## 标准执行步骤

1. 读取 `e2e/cases/catalog.json`，筛选待跑用例（默认运行所有 `tier == "cua_required"` 的用例：`kinit_tmux_autofill`、`ssh_tmux_autofill`、`plain_echo_blocked`）。
2. 准备隔离沙盒与构建 `TermVault E2E.app`（`prepare` 仅写入 `.gitignore` 覆盖的构建缓存 `core/bin/`、`app/.build/` 及临时目录 `/tmp/tv-e2e.XXXXXX`，不会修改任何受跟踪仓库文件，直接执行即可，无需复制仓库）：
   ```bash
   python3 e2e/harness.py prepare
   ```
   记录输出的 `RUN_DIR=<path>`。
3. 先跑无头回环自检（L2）：
   ```bash
   python3 e2e/harness.py probe --run-dir "$RUN_DIR"
   ```
4. 启动隔离版 `TermVault E2E.app`：
   ```bash
   python3 e2e/harness.py launch-app --run-dir "$RUN_DIR"
   ```
5. 按顺序执行每条用例：
   - 触发终端侧场景（默认 `--backend auto`）：
     ```bash
     python3 e2e/harness.py trigger --run-dir "$RUN_DIR" --case "<case_id>" --backend auto
     ```
     - 若返回码为 `3`（输出 `TRIGGER_MODE=manual` 与原因），**立即停止并如实上报**需要人工授予 Ghostty Automation 权限或人工在 Ghostty 执行输出的单行命令，不要尝试绕过权限。
   - **正向弹窗用例**（`cua.expect_popup == true`，如 `kinit_tmux_autofill`、`ssh_tmux_autofill`）：
     - 使用 `cua_repl` 等待并检查 `TermVault E2E` Quick Access 面板弹出（约 1~4 秒内出现）。
     - 核对横幅包含 `cua.expect_banner_contains`（`"检测到无回显密码框"`）且首位高亮条目为 `cua.expect_top_entry`（`"kinit"` 或 `"ecs"`）。
     - 确认一致后，趁面板处于焦点且终端提示尚未超时，立即向 `TermVault E2E` 面板发送一次 `Return` 键。
   - **负向防误输用例**（`cua.expect_popup == false`，如 `plain_echo_blocked`）：
     - `TermVault E2E` 以 `--background` 运行且正确未弹窗时处于零窗口状态；**不要**对它调用 `app.getAXState()` 或 `app.getScreenshot()`（否则 `cua_repl` 会阻塞等待窗口出现并触发 `-10005: timeoutReached`）。
     - 改为直接运行下面的 `verify` 命令（内部会在 `cua.wait_seconds` 期间轮询 `CGWindowListCopyWindowInfo` 断言零 HUD/主窗口弹出，并校验 `termvault.err.log` 无 `Detected prompt` / 注入日志）；如需补充状态检查，仅调用不会抢占前台焦点的 `await cua.getState()` 确认 `TermVault E2E` 仍在运行。
   - 校验产物与日志：
     ```bash
     python3 e2e/harness.py verify --run-dir "$RUN_DIR" --case "<case_id>"
     ```
6. 执行清理：
   - 全部通过：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR"`
   - 存在失败：`python3 e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs`（在报告中给出保留的脱敏日志目录）

## 返回报告格式

请严格按以下 Markdown 结构返回结果：

- **总体结论**：`PASS` / `FAIL` / `BLOCKED`（若因权限返回码 3 中断，写 `BLOCKED` 并附精确报错）
- **用例明细表**：

| 用例 ID | 状态 | UI 观察结果（TermVault E2E） | 关键日志证据 | 备注 |
| --- | --- | --- | --- | --- |

- **L2 探针与泄露扫描**：简要说明 `probe` 是否通过及是否有任何敏感信息泄露告警。
- **清理确认**：说明 `cleanup` 命令输出与是否保留了脱敏日志。

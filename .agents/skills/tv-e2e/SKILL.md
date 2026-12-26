---
name: tv-e2e
description: Run TermVault isolated L2b background simulated desktop E2E tests via Orca Computer Use (with Codex fallback), then check diff-aware L3 real-machine blind spots and ask before running live Ghostty tests. Use when verifying UI or terminal changes, invoking /tv-e2e [terminal_hud|app_window|all|live], or before merging/releasing desktop changes.
---

执行 TermVault 隔离式 **L2b 后台静默模拟桌面 E2E**；默认走 **Orca 后台无打扰 `orca computer` 主通道**（[`e2e/ORCA_L3_PROTOCOL.md`](../../../e2e/ORCA_L3_PROTOCOL.md) + [`e2e/orca_l3.py`](../../../e2e/orca_l3.py)），非 Orca 环境回退至 [`e2e/CODEX_TEST_PROMPT.md`](../../../e2e/CODEX_TEST_PROMPT.md)。

若用户显式指定 `/tv-e2e live`，直接按 [`.agents/skills/tv-live-e2e/SKILL.md`](../tv-live-e2e/SKILL.md) 执行真机前台 L3。

## 执行步骤

1. **路由最小必要 L2b 套件与真机盲区**
   - 若用户显式指定 `terminal_hud`、`app_window` 或 `all`，直接采用该套件，但仍运行 `select-suite` 收集 `needs_live_l3` / `live_l3_reasons` / `manual_checks`。
   - 否则运行 `python3 -B e2e/harness.py select-suite --format json`。
   - **完成判据**：若结果为 `suite == "none"`，运行 `make check && make e2e-l2-headless` 后直接跳到第 6 步核对 `needs_live_l3`。

2. **秒级预检与锁屏处理（L2b 不弹同步确认卡片）**
   - 运行 `python3 -B e2e/harness.py preflight --clean-orphans`。
   - 退出码 `4`（`SCREEN_LOCKED=true`）：在开发内循环记为 `L2_DEFERRED_LOCKED` 并在汇报中说明，不阻塞特性分支迭代；若为合并/发版硬验收则上报 `BLOCKED`。
   - 退出码 `1` 或 `2`：先排查修复；仅退出码 `0` 进入下一步。

3. **L1 + L2a 本地门禁**
   - 运行 `make check && make e2e-l2-headless`。

4. **默认主通道：L2b Orca 后台静默模拟 E2E（严禁 `--restore-window`）**
   - **`terminal_hud`（Run B）**：直接执行确定性脚本（默认 `--terminal-backend simulated`，零 Ghostty 窗口、零焦点抢占、与正式版零冲突）：
     ```bash
     make e2e-l2-bg-hud
     ```
     （等价于 `python3 -B e2e/orca_l3.py run --suite terminal_hud --allow-locked-defer`，仅操作 `io.termvault.app.e2e`，回车前自动核验横幅与首位条目。）
   - **`app_window`（Run A）**：执行 `python3 -B e2e/orca_l3.py run --suite app_window --allow-locked-defer` 拉起沙盒后，按 [`e2e/ORCA_L3_PROTOCOL.md`](../../../e2e/ORCA_L3_PROTOCOL.md) 在后台通过 `orca computer` 顺序完成 12 条主窗口用例（敏感输入走 `--value-stdin` / `--text-stdin` 或 `stage-clipboard`）。
   - **`all`**：使用各自独立 `RUN_DIR` 顺序完成 Run B 与 Run A。

5. **兼容回退（仅非 Orca 环境）**
   - 若 `orca computer capabilities --json` 不可用，按 [`e2e/CODEX_TEST_PROMPT.md`](../../../e2e/CODEX_TEST_PROMPT.md) 委托 Codex 子代理执行。

6. **清理、真机 L3 盲区卡片确认与汇报**
   - 全部通过：`cleanup --run-dir "$RUN_DIR"` 后运行 `preflight --clean-orphans` 确认零孤儿。
   - 失败 / `BLOCKED` / 超时：`cleanup --run-dir "$RUN_DIR" --keep-logs` 后仅运行只读 `preflight` 并附脱敏日志路径。
   - 若 `needs_live_l3 == true` 且本线程未针对当前改动快照通过真机 L3：**严禁擅自运行 `--terminal-backend ghostty`**；先简洁列出命中的盲区文件、原因与前台影响，再调用 `ask_question` 弹出交互式确认卡片，提供选项：立即运行 `bash scripts/run-live-l3.sh --yes`、暂不运行（记为 `L3_LIVE_DEFERRED_BY_USER` 并提示可点击 `orca.yaml` 快捷指令或 `/tv-live-e2e`）、或仅输出人工冒烟检查清单。
   - 输出简洁结论（`PASS` / `DEFERRED_LOCKED` / `FAIL` / `BLOCKED`）、用例明细表、泄露扫描、清理确认及真机盲区状态。

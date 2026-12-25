---
name: tv-e2e
description: Run TermVault isolated L3 Codex Computer Use E2E tests. Use when verifying UI or terminal changes, when explicitly invoking /tv-e2e [terminal_hud|app_window|all], or before merging or releasing desktop changes.
---

执行 TermVault 隔离式 L3 桌面端到端验收；所有安全护栏、Run A/B 操作细节与报告模板以 [`e2e/CODEX_TEST_PROMPT.md`](../../../e2e/CODEX_TEST_PROMPT.md) 为准。

## 执行步骤

1. **路由最小必要套件**
   - 若用户显式指定 `terminal_hud`、`app_window` 或 `all`，直接采用该套件。
   - 否则运行 `python3 -B e2e/harness.py select-suite --format json`。
   - **完成判据**：若结果为 `suite == "none"`，运行 `make check && make test-e2e-headless` 后结束并说明跳过 L3 的原因；否则进入下一步。

2. **秒级预检与锁屏拦截**
   - 运行 `python3 -B e2e/harness.py preflight --clean-orphans`。
   - **完成判据**：退出码 `4`（`SCREEN_LOCKED=true`）立即终止并上报 `BLOCKED`；退出码 `1` 或 `2` 先排查修复后再继续；仅退出码 `0` 进入下一步。

3. **本地门禁**
   - 运行 `make check && make test-e2e-headless`。
   - **完成判据**：全部通过，确认零语法错误与 L2 回环回归后再进入 L3。

4. **委托 Codex 执行对应 Run**
   - 若当前线程尚未调用 `orchestrator_capabilities`，先调用一次确认 `codex` / `gpt-6.2-sol` 可用。
   - 调用 `delegate_task`（`role: "test"`, `isolation: "shared"`, `mode: "async"`, `target: { providerInstanceId: "codex", model: "gpt-6.2-sol" }`），要求严格遵循 [`e2e/CODEX_TEST_PROMPT.md`](../../../e2e/CODEX_TEST_PROMPT.md) 的 6 层隔离与安全护栏：
     - `app_window` → 仅执行 Run A
     - `terminal_hud` → 仅执行 Run B
     - `all` → 使用各自独立的 `RUN_DIR` 顺序执行 Run A 与 Run B
   - **完成判据**：发出委托后结束当前轮等待异步通知（不要轮询 `task_status`）。

5. **异常兜底清理与汇报**
   - 若为 `PASS`：确认对本次 `RUN_DIR` 执行 `python3 -B e2e/harness.py cleanup --run-dir "$RUN_DIR"` 后，运行 `python3 -B e2e/harness.py preflight --clean-orphans` 确认零孤儿。
   - 若为 `FAIL`、`BLOCKED`、503 或超时：先对本次 `RUN_DIR` 执行 `python3 -B e2e/harness.py cleanup --run-dir "$RUN_DIR" --keep-logs`（停止全部测试进程并写入 `.keep-logs` 保留标记），随后仅运行只读 `python3 -B e2e/harness.py preflight` 确认零孤儿进程（不会删除已标记 `.keep-logs` 的排障日志目录），并在报告中给出保留日志目录路径。
   - **完成判据**：按 [`e2e/CODEX_TEST_PROMPT.md`](../../../e2e/CODEX_TEST_PROMPT.md) 的报告格式输出用例明细表、泄露扫描与清理确认。

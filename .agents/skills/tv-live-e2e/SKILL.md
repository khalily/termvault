---
name: tv-live-e2e
description: Run TermVault real-machine foreground L3 E2E tests in real Ghostty (auto pausing and restoring production TermVault.app). Use when invoking /tv-live-e2e or explicitly verifying Ghostty AppleScript, Accessibility AX, real panel focus, or TCC/install behavior.
---

执行 TermVault **L3 真机前台验收**（真实 Ghostty 窗口 + 自动暂停并恢复正式版 `io.termvault.app`）。仅在用户显式调用 `/tv-live-e2e`、点击 `orca.yaml` 项目快捷指令，或在 `ask_question` 确认卡片中同意后执行。

## 执行步骤

1. **展示本次 diff 真机盲区与人工核对项**
   - 运行 `python3 -B e2e/harness.py select-suite --format json`。
   - 简洁列出 `live_l3_scopes`、`live_l3_reasons` 与 `manual_checks`（若有）。

2. **执行一键真机脚本**
   - 默认运行（用户显式触发，可跳过 3 秒倒计时）：
     ```bash
     bash scripts/run-live-l3.sh --yes
     ```
   - 若用户传入 `--check-only` 或 `--build-verify`，原样透传对应参数。
   - **锁屏处理**：退出码 `4`（`SCREEN_LOCKED=true`）时停止并明确告知需解锁屏幕，不静默延后为成功。

3. **清理与结果汇报**
   - 若本次传入了 `--check-only`：脚本仅执行只读预检且不会触发前台窗口或清理沙盒，直接汇报盲区与环境状态并结束（勿再跑 `preflight --clean-orphans` 或读取 `PROD_APP_RUNNING`）。
   - 完整真机运行通过时：运行 `python3 -B e2e/harness.py preflight --clean-orphans` 确认零孤儿。
   - 完整真机运行失败 / `BLOCKED` / 中断时：仅运行只读 `python3 -B e2e/harness.py preflight`，保留脱敏日志路径。
   - 输出简洁汇总：
     - 总结论（`PASS` / `FAIL` / `BLOCKED`）
     - 逐用例明细表（来自报告）
     - 正式版 `io.termvault.app` 恢复运行确认（`PROD_APP_RUNNING`）
     - 若存在 `manual_checks`，列出仍需人工核对的事项（如物理 Touch ID 或 `make install && make diag-runtime`）
   - 若本次真机 L3 是在开发闭环中触发且结果为 `PASS`，立即按 [`AGENTS.md`](../../../AGENTS.md) 第 4–5 步自动续跑后续流程（直接提交代码并发起 PR 提交审批），不在此中断等待。

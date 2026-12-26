# 变更日志

本文件记录 TermVault 的重要变更，格式遵循 [Keep a Changelog 1.1.0](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### 新增

- 建立 GitHub 开源软件治理体系：MIT 协议、中文社区文档（`CONTRIBUTING.md`、`SECURITY.md`、`CHANGELOG.md`、`docs/RELEASE.md`）、`.editorconfig`、Issue/PR 模板、Dependabot 与 `CODEOWNERS`。
- 新增本地与 CI 共享的可执行质量与脱敏门禁 [`scripts/check-hygiene.sh`](scripts/check-hygiene.sh)，并在 `Makefile` 中增加 `fmt`、`lint`、`check`、`setup-hooks` 目标。
- 新增 GitHub Actions CI（`PR Title` 校验 + `macos-15` 检查与构建）和基于 `v*.*.*` Tag 的自动发版工作流。
- 精简重构 `AGENTS.md`，并新增 `CLAUDE.md` 与 `.github/copilot-instructions.md` 统一跨 Agent 开发规范入口。
- 新增 `TERMVAULT_DATA_DIR`、`TERMVAULT_DISABLE_HOTKEY` 支持，并让显式设置的 `TERMVAULT_VAULT_PATH` 优先于持久化 `tv.vaultPath`，实现测试进程与正式环境的完整目录与热键隔离。
- 新增 6 层隔离式 E2E 测试体系：Go 合成夹具 CLI（`core/cmd/tv-e2e-fixture`，支持 TOTP、SSH 密钥、回收站、临时密钥生成与 SSH Agent 验签）、无头与桌面编排器（`e2e/harness.py`、`e2e/vaultcore_wrapper.py`、`e2e/cases/catalog.json`）、Codex Computer Use 执行协议（`e2e/CODEX_TEST_PROMPT.md`）及测试指南（`docs/e2e-testing.md`），并在 `Makefile` 新增 `build-e2e-fixture`、`test-e2e-headless`、`e2e-prepare`、`e2e-cleanup` 目标。
- 新增 12 条主应用窗口声明式 E2E 用例（`suite: "app_window"`，`tier: "cua_window"`），覆盖侧栏导航与搜索、密码详情/显隐重置/隐匿复制、新建与编辑（含历史版本）、删除与恢复、SSH 密钥生成与导入编辑、工具栏 Quick Access HUD、设置与快照备份、SSH Agent 授权拒绝/允许、冲突副本无损合并及锁库解锁；`harness.py` 新增 `launch-app --mode window --locked --preserve-defaults`、`check-screen`、`inspect-windows`、`stage-clipboard`，并新增 `kinit_hud_hides_background_main_window` 回归用例。
- 加固 `e2e/vaultcore_wrapper.py` 沙盒白名单至 `vault.reload` 与 `vault.backup`，并在 `harness.py cleanup` 中防御性清理隔离 Keychain 项与残留秘钥剪贴板。
- 新增 E2E 秒级预检、智能套件路由与单元测试（`e2e/harness.py` `preflight` / `select-suite`、`e2e/test_harness_utils.py` 与 `Makefile` `e2e-preflight` / `e2e-select-suite` / `test-e2e-unit`），统一改用 `python3 -B` 消除 `__pycache__`。
- 新增脱敏运行时诊断脚本（`scripts/diag-runtime.sh` / `make diag-runtime`）、Worktree 初始化脚本（`scripts/worktree-setup.sh`）与项目级 Skill（`.agents/skills/tv-e2e/SKILL.md`），并在 `AGENTS.md` / `SECURITY.md` 补全 macOS 运行时排障铁律、可选 Accessibility 只读边界及当轮/合并前 L3 自动路由门禁。
- 新增直连 Ghostty（非 `tmux`）远端 SSH `kinit` 回归用例 `direct_ssh_remote_kinit`（扩展 `core/cmd/tv-e2e-fixture` 支持公钥登录 PTY 远端密码提示模拟，接入 L2 无头探针、L3 `terminal_hud` 必测用例、`expect_banner_contains_any` / `log_must_contain_any` 断言与 `*.pub` 清理）。
- 新增 Orca 后台无打扰 L3 E2E 执行器（`e2e/orca_l3.py`、`e2e/test_orca_l3.py`、`e2e/ORCA_L3_PROTOCOL.md`、`orca.yaml` 与 `Makefile` `e2e-orca-*` 目标），移除 `AGENTS.md` 中的同步 `ask_question` L3 确认弹窗门禁，改为未锁屏直接后台静默执行、锁屏记为 `L3_DEFERRED_LOCKED`。
- 新增主窗口标准 macOS 快捷键（`⌘N` 新建终端密码、`⇧⌘N` 导入/生成 SSH 密钥、`⌘F` 聚焦搜索框、`⌘,` 打开设置、`⌘L` 锁定密码库）与工具栏「新建」菜单自定义无障碍操作（`toolbar-new-menu`），便于键盘与后台无障碍自动化操作。
- 新增 E2E 隔离启动与触发 `--no-activate` 模式（`TermVaultApp`、`e2e/harness.py`、`e2e/orca_l3.py`），并扩展 `inspect-windows` 的 `panel_window_count` 与脱敏 `SSH authorization sheet requested` 日志标记以兼容主窗最小化/后台场景。
- 新增无打扰模拟终端 L3 E2E 模式（`E2ERuntimeConfig` 硬限定仅 `io.termvault.app.e2e` 生效，`io.termvault.app` 正式版硬禁用）：默认 `--terminal-backend simulated` 通过单线程本地 PTY 宿主（`e2e/harness.py pty-host` + `0600` Unix socket `e2e-terminal.sock`）提供真实 `/dev/ttysXXX`、`/bin/ps`、`tcgetattr` 与隔离 `tmux` 链路；E2E 隔离包设 `LSUIElement=true` 与 `.accessory` 策略，主窗、SwiftUI Sheet、`QuickAccessPanel` 与 `SSHAuthPanel` 均锁定次正常窗口层 `layer = -1` + `orderBack(nil)` 且不触发 `NSApp.activate` 或 Ghostty AppleScript 抢屏，`cmd_verify` 额外校验 `min_target_z > compare_normal_z` 防止视觉 Z 序抢占（原 `--terminal-backend ghostty` 保留为显式可选模式）。
- 新增 Diff 感知真机 L3 盲区检测与一键真机快捷指令：`e2e/harness.py select-suite` 新增路径级与 diff hunk 级盲区评估（`l2_suite` / `needs_live_l3` / `live_l3_scopes` / `live_l3_matched_files` / `live_l3_reasons` / `live_l3_command` / `manual_checks`），`e2e/orca_l3.py` 在 `--dry-run` 与 Markdown 报告透传推荐信息；新增 `scripts/run-live-l3.sh`（支持 `--check-only`、`--yes`、`--build-verify`）、`orca.yaml` 原生 `commands:` 点击式项目快捷指令、`.agents/skills/tv-live-e2e/SKILL.md`（`/tv-live-e2e`）及 `Makefile` 的 `e2e-l2-*` / `e2e-l3-*` 目标（完整保留旧目标兼容别名）。

### 修复

- 修复 `ps` 输出含无效 UTF-8 时终端密码提示不弹窗。
- 修复 `--background` 后台启动时隐藏主窗口在应用激活阶段抢占 Quick Access 焦点的问题，并在 Quick Access 搜索框补充回车提交兜底。
- 修复 LaunchAgent 精简环境（无 UTF-8 locale）下 `tmux list-clients` 将制表符替换为下划线导致 tmux 内密码提示不弹窗。
- 修复锁库状态下触发 Touch ID 解锁时 Quick Access 因系统弹窗失焦被提前关闭且解锁后未重新弹出的问题。
- 修复注入完成及 Esc 关闭 Quick Access 后未通过协作激活交还焦点，导致直连 Ghostty 窗口残留安全输入锁标记且需点击才能继续输入的问题。
- 修复 `PasswordEditorSheet` 注入序列预设 `Picker` 存在重复 `tag` 的问题，并在切换条目时通过 `.id(sec.uuid)` 重置密码明文显隐状态。
- 修复主窗口详情页查看 TOTP 条目时倒计时与动态码未随时间自动刷新的问题，并补充异步详情加载的条目切换与锁库防乱序保护。
- 修复终端密码框或 SSH 签名授权从后台唤醒悬浮面板时 `NSApp.activate` 将已打开的主窗口一并拉到 Ghostty 上方的问题（新增 `BackgroundWindowParker` 暂存与失焦静默归位，主动点击菜单栏或 Dock 时恢复前置）。
- 为删除条目、密码显隐、备注、私钥 PEM 文本区及 Quick Access 关闭按钮补充显式 Accessibility 标签与提示，并确保非 `--background` 启动时主窗口主动激活前置。
- 修复非 tmux 的直连 SSH 远程会话中执行 `kinit` / `sudo` / `passwd` 等命令时因本地 TTY 处于 raw 模式而无法自动弹窗的问题（新增静默授权门控的辅助功能屏幕尾部识别与 Ghostty 聚焦标签页标题回退，补齐手动 `⌥⌘\` `.remoteRawSession` 支持与 `promptHint` 候选排序加权，并在设置页提供辅助功能授权状态与入口）。
- 修复 `tmux` 远程会话密码提示探测仅检查末尾 3 行导致命令退出后状态不重置、以及远端状态栏遮挡提示识别的问题（改为基于 `#{cursor_y}` 精准截取光标行及上一折行）。
- 新增 AppKit AX 同步表单/搜索/下拉选择器/编辑器控件（`AccessibleControls.swift`）及浮窗 `NSPanel` 标题与无障碍角色元数据（`Quick Access` / `SSH 签名授权请求`），提升后台无障碍写入稳定性（注：macOS `ToolbarItemGroup` 仍按 `plus` 图标呈现「添加」，现已补充自定义无障碍操作与快捷键）。
- 修复从后台打开的 Quick Access 面板执行隐匿复制/复制公钥或关闭 SSH 签名授权面板后未交还前台激活权、导致 `BackgroundWindowParker` 停泊的主窗口未在后台自动归位的问题。
- 修复 Orca 内置终端（`com.stablyai.orca`）中运行 `kinit` 等密码命令时不自动弹窗的问题（补齐 Orca Bundle ID 识别与独立守护进程 `orca-terminal-host` 进程树回溯，排除 `orca-provider-exec` AI 会话 PTY 与浏览器 Secure Event Input 误触，并修正 Quick Access 面板的应用名与直写/隐匿复制提示）。

### 变更

- 对 `core/internal/kdbx/keeagent.go` 执行 `gofmt` 格式化以对齐仓库门禁（无逻辑变更）。
- 重构三层测试金字塔职责为 **L1（单元与静态门禁）/ L2（全自动零打扰 E2E：L2a 无头回环 + L2b 后台静默模拟 GUI）/ L3（真机前台验收）**：L1 与 L2 在开发内循环全自动静默执行，L3 仅在命中模拟盲区且经 `ask_question` 卡片确认或用户手动点击快捷指令时触发，严禁未经确认运行 `--terminal-backend ghostty`。

## [0.1.0] - 2026-12-24

### 新增

- **Go 核心引擎（`vaultcore`）与 CLI（`tv`）**：支持 KDBX 4.0 读写、KeePassXC 双向兼容、`otpauth://` TOTP 计算、`KeeAgent.settings` XML 解析与序列化、冲突无损合并、敏感内存清零以及内置 OpenSSH `IdentityAgent`。
- **macOS SwiftUI 应用（`TermVault.app`）**：支持 Touch ID 双层解锁（Secure Enclave / 登录钥匙串 + `LAContext`）、iCloud Drive 原子同步与滚动备份、Quick Access 悬浮面板及主库管理界面。
- **Ghostty / tmux 三态防明文误输守卫**：通过内核级 TTY 状态探测与 tmux 活跃窗格解析，避免将密码误输入本地普通命令行。
- **开源合规基础**：统一中立标识 `TermVaultIdentifiers`（`io.termvault.app`），支持 `TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID` 与 `TERMVAULT_VAULT_PATH` 环境变量及动态 CLI 探测。

[Unreleased]: https://github.com/khalily/termvault/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/khalily/termvault/releases/tag/v0.1.0

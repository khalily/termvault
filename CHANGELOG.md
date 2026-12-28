# 变更日志

本文件记录 TermVault 的重要变更，格式遵循 [Keep a Changelog 1.1.0](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### 修复

- 修复在直连终端（如 Ghostty）中通过 SSH 登录远端机器后再进入远端 `tmux` 执行 `kinit` 等密码命令时不触发自动弹窗的问题：在无 AX 光标偏移时识别并剥离远端 `tmux` 单行/双行状态栏（含默认、Powerline、`oh-my-tmux`、圆角标签及自定义状态栏）并按水平/垂直分屏窗格网格提取活动提示行，同时将 AX 屏尾默认读取上限提升至 16384 字符以覆盖大窗口分屏视口，支持嵌套本地 `tmux` 结合 `#{cursor_x}` 解析远端垂直分屏窗格，以及 `tmux` `set-titles`（`<session>:<index>:<cmd>`）标题回退匹配。

## [0.2.0] - 2026-12-28

### 安全

- **加固 `cli.sock` 零信任授权边界**：新增纯 Go 内核级进程溯源与 live-PID 代码签名校验（`core/internal/peer`）及 CLI 授权状态机（`core/internal/cliauth`）。所有非官方 `tv` 二进制直连敏感命令（`list` / `get` / `backup`）在 `vaultcore` 侧一律硬拒绝且不弹窗；禁止通过 `tv get` 导出 SSH 私钥条目的口令；默认策略设为 `always`（每次敏感命令弹窗 + Touch ID 确认，新增 `CLIAuthSheet` 展示调用链与真实路径），设置页同时支持 `disabled`（关闭并删除 `cli.sock`）与 `tty_session`（同交互终端 5 分钟硬 TTL、60 秒超过 5 个唯一条目强制重验、无 TTY 后台进程不走缓存、锁库/换库自动清空及一键撤销）。
- **SSH Agent 新装默认策略调整为 `always`**：新安装默认每次 SSH 签名均弹出确认与 Touch ID（并在授权窗补充展示调用链与可执行路径），保留已有用户的 `tv.sshPolicy` 配置，并在设置页选择 `session` 时展示风险提示。
- **统一签名 `tv` CLI 与 `vaultcore` 二进制**：`scripts/package-app.sh` 为 `build/tv`（`<CFBundleIdentifier>.cli`）与 `vaultcore`（`<CFBundleIdentifier>.vaultcore`）施加一致签名并执行 `codesign --verify --strict` 校验。

### 变更

- 新增本地 `pre-push` 钩子与统一 `pre-merge` 门禁脚本及测试，并将 CI/Release 工作流升级至 `actions/checkout@v7` 与 `actions/setup-go@v7`。

## [0.1.0] - 2026-12-26

首个公开发布版本，面向 macOS 14+（Apple Silicon `arm64` 与 Intel `x86_64`）。

### 新增

- **Go 核心引擎（`vaultcore`）与 CLI（`tv`）**：支持 KDBX 4.0 读写、KeePassXC 双向兼容、`otpauth://` TOTP 计算、`KeeAgent.settings` XML 解析与序列化、冲突无损合并、敏感内存清零以及内置 OpenSSH `IdentityAgent`；Go 模块路径规范化为 `github.com/khalily/termvault/core` 并完成 `go mod tidy`。
- **macOS SwiftUI 应用（`TermVault.app`）**：支持 Touch ID 双层解锁（Secure Enclave / 登录钥匙串 + `LAContext`）、iCloud Drive 原子同步与滚动备份、Quick Access 悬浮面板及主库管理界面，新增深色终端盾锁风格应用图标（`AppIcon.icns`）。
- **应用内新建与切换密码库**：`vaultcore` 新增 `vault.create` RPC（拒绝覆盖已有文件、内存往返校验、`0600` 原子写入，并同步纳入 `e2e/vaultcore_wrapper.py` 沙盒路径拦截），在解锁页与设置页提供「新建密码库…」（默认 iCloud `Vault/terminal.kdbx`，无 iCloud 时回退 `~/Documents/TermVault/terminal.kdbx`，支持主密码二次确认、`.keyx` 与可选 Touch ID）和「切换密码库…」。
- **Ghostty / tmux / Orca 三态防明文误输守卫**：通过内核级 TTY 状态探测、tmux 活跃窗格解析与可选辅助功能只读屏尾识别，区分本地密码框（允许直写）、远端 SSH/tmux Raw 会话（高对比确认）与本地普通命令行（硬拦截并转为 30 秒隐匿剪贴板复制）。
- **Apple Silicon + Intel 双架构发布流水线**：`Makefile` 与 `scripts/package-app.sh` 支持 `TERMVAULT_ARCH=arm64|x86_64`（含 `lipo -archs` 与 `codesign --verify --deep --strict` 校验）；CI 与 Release 工作流同步构建并发布 `arm64` 与 `x86_64` 双架构产物及统一 `SHA256SUMS.txt`。
- **双语文档与脱敏界面截图**：新增英文主入口 [`README.md`](README.md)、中文 [`README.zh-CN.md`](README.zh-CN.md)、双语产品使用手册（[`docs/user-guide.md`](docs/user-guide.md) / [`docs/user-guide.zh-CN.md`](docs/user-guide.zh-CN.md)）及基于隔离式合成密码库截取的界面预览图（`docs/assets/`）。
- **开源治理与隔离式 E2E 测试体系**：建立 MIT 协议、中文社区文档（`CONTRIBUTING.md`、`SECURITY.md`、`docs/RELEASE.md`）、`.editorconfig`、Issue/PR 模板、Dependabot、`CODEOWNERS`、脱敏/质量门禁 [`scripts/check-hygiene.sh`](scripts/check-hygiene.sh)、运行时诊断脚本 `scripts/diag-runtime.sh`，以及三层测试体系（L1 `make check` / L2a 无头回环 / L2b 后台静默模拟 GUI / L3 真机确认门控）与 `TERMVAULT_DATA_DIR` / `TERMVAULT_DISABLE_HOTKEY` 隔离机制。
- **主窗口快捷操作与无障碍元数据**：新增 `⌘N` 新建终端密码、`⇧⌘N` 导入/生成 SSH 密钥、`⌘F` 聚焦搜索、`⌘,` 打开设置、`⌘L` 锁定密码库，以及工具栏「新建」菜单自定义无障碍操作与 AppKit AX 同步控件（`AccessibleControls.swift`）。

### 修复

- 修复 `ps` 输出含无效 UTF-8、LaunchAgent 精简环境无 UTF-8 locale（`tmux -u`）、以及非 `tmux` 直连 SSH 远程会话和 Orca 内置终端（`com.stablyai.orca`）中密码提示探测失败的问题。
- 修复 `tmux` 远程会话提示探测未按 `#{cursor_y}` 截取光标上下文导致命令退出后状态不重置或被状态栏遮挡的问题。
- 修复 `--background` 后台启动主窗抢焦点、后台唤醒悬浮面板拉起已打开主窗（新增 `BackgroundWindowParker`）、Touch ID 弹窗导致 Quick Access 提前关闭、以及注入/关闭/复制后未交还前台激活权导致 Ghostty 残留安全输入锁或主窗未归位的问题。
- 修复 `PasswordEditorSheet` 注入序列预设 `Picker` 重复 `tag`、切换条目未重置密码显隐状态，以及主窗口 TOTP 倒计时未自动刷新的问题。
- 为删除条目、密码显隐、备注、私钥 PEM 文本区及 Quick Access 关闭按钮补充显式 Accessibility 标签与提示，确保非 `--background` 启动主窗主动前置。

[Unreleased]: https://github.com/khalily/termvault/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/khalily/termvault/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/khalily/termvault/releases/tag/v0.1.0

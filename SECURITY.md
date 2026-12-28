# 安全政策

TermVault 直接管理终端密码、TOTP 密钥与 SSH 私钥，我们将安全性与数据隔离视为最高优先级。

## 支持的版本

| 版本 | 是否提供安全更新 |
| --- | --- |
| `0.1.x` | 是 |

## 私密漏洞上报

**请勿在公开 Issue、Discussion 或 Pull Request 中披露安全漏洞、真实凭据、私钥或 `.kdbx` 文件。**

如发现安全隐患，请通过 GitHub **Security Advisories** 私密提交：

- [新建安全通告（Private Vulnerability Reporting）](https://github.com/khalily/termvault/security/advisories/new)

提交报告时建议附带：

1. 漏洞影响范围与受影响版本；
2. 最小化复现步骤（请使用临时目录与合成 fixture）；
3. 潜在影响评估及修复建议（如有）。

## 响应时间

- 维护者通常会在 **48 小时内**确认收到报告；
- 确认有效后，将尽快提供修复方案或缓解措施，并与报告者协调披露时机。

## 核心安全设计边界

- **测试与运行数据隔离**：研发与 CI 全程使用临时目录合成 KDBX fixture，不接触真实用户密码库。
- **零命令行/日志明文**：密码、私钥与 TOTP 仅通过管道、`stdin` 或进程内内存传递，不进入子进程 `argv` 或系统日志。
- **内存清零**：Go 核心引擎对敏感字节切片在释放前执行清零（`core/internal/mem`）。
- **Ghostty / tmux 三态防误输守卫**：区分本地密码框（允许注入）、远端 SSH/tmux Raw 会话（高对比确认）与本地普通命令行（硬拦截并转为隐匿剪贴板复制）。
- **本地钥匙串与 Touch ID 双层解锁**：优先使用 Secure Enclave P-256 ECIES 密封，不支持时回退至本地登录钥匙串（不同步至 iCloud Keychain）并由 `LAContext` 生物识别门控。
- **`cli.sock` 零信任授权与客户端校验**：
  - **内核级溯源与非 `tv` 硬拒绝**：通过 `LOCAL_PEERCRED` / `LOCAL_PEERPID` 与纯 Go XNU `sysctl`（`kern.proc.pid`、`kern.procargs2`）核验同 UID 进程真实可执行路径与祖先链；所有敏感命令（`list`、`get`、`backup`）强制要求对端为合法签名、非临时/下载目录、非 world-writable 的 Mach-O `tv` 二进制，非 `tv` 进程直连一律在 `vaultcore` 侧直接硬拒绝且不弹窗、不泄漏条目存在性。
  - **默认逐次确认与短时会话熔断**：CLI 默认策略为 `always`（每次敏感命令均弹窗并走 Touch ID / 主密码确认）；可选 `disabled`（停止监听并删除 `cli.sock`）或 `tty_session`（仅限含真实 TTY 与 Shell/tmux 祖先锚点的同终端会话 5 分钟硬 TTL，不自动续期、60 秒内访问超过 5 个不同条目强制重验、无 TTY 后台进程永不走缓存，锁库或换库自动清空）。
  - **禁止导出 SSH 私钥口令**：即使授权通过，`tv get <ssh条目> --field password` 一律被核心引擎拒绝，SSH 私钥仅通过内置 SSH Agent 签名使用。
- **SSH Agent 零信任默认策略**：新安装默认策略为 `always`（每次签名均弹出包含调用链与真实路径的确认窗口并走 Touch ID），保留已有用户的历史配置并在设置页对 `session` 模式显示显式风险提示。
- **可选辅助功能（Accessibility）只读边界**：非 `tmux` 直连 SSH 远程会话的密码提示识别严格受 `AXIsProcessTrusted()` 门控；后台轮询仅使用系统已有授权并从不主动弹窗请求，仅当用户在设置页显式点击「前往授权」时才主动发起系统授权请求；授权后优先按范围读取聚焦终端尾段，在小视口或区间读取不可用时可能先读取完整 `AXValue` 再在内存截断为最多 4096 UTF-16 字符的快照用于提示行匹配，原文绝不写入日志或落盘，未授权时静默安全降级。
- **文件权限与原子写入**：本地快照、冲突备份及保存的 `.kdbx` 文件统一使用 `0600` 权限，写入前执行内存往返校验并通过 `NSFileCoordinator` 原子替换。

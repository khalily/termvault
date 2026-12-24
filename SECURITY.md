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
- **文件权限与原子写入**：本地快照、冲突备份及保存的 `.kdbx` 文件统一使用 `0600` 权限，写入前执行内存往返校验并通过 `NSFileCoordinator` 原子替换。

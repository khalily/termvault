# TermVault 仓库规范

## 安全红线与数据隔离

- 严禁读取、修改或外泄真实 iCloud 密码库 `~/Library/Mobile Documents/com~apple~CloudDocs/Vault/terminal.kdbx`；所有 KDBX 读写与兼容测试必须在临时目录使用合成 fixture。
- 密码、私钥、TOTP 严禁经由子进程 `argv`（如 `osascript -e`、`tmux send-keys`）传递，亦严禁写入 `TVLog` / `os.Logger`。

## 开源合规与脱敏规范

- 禁止在源码、脚本、测试、文档与注释中硬编码个人信息与公司信息：包括真实姓名/用户名、个人或工作邮箱、公司/内网域名、云厂商具体业务实例名、Apple Team ID、签名证书完整名称、本机绝对路径（如 `/Users/<name>/...`）、设备序列号/主机名及内网 IP 等。
- 命名空间与标识规范：Bundle ID、`os.Logger` subsystem、Keychain service、`LaunchAgent` label 统一使用项目中立标识 `io.termvault.app`，并集中通过 `TermVaultIdentifiers` 维护，严禁散落硬编码个人或组织反向域名。
- 签名与外部依赖配置化：代码签名身份、Bundle ID、默认密码库路径必须通过环境变量（`TERMVAULT_SIGN_IDENTITY`、`TERMVAULT_BUNDLE_ID`、`TERMVAULT_VAULT_PATH`）或运行时自动探测获取，缺省时安全回退（如 ad-hoc 签名）；外部 CLI 工具（`tmux`、`keepassxc-cli` 等）优先从 `PATH` 与多架构标准目录动态查找。
- 测试与合成 Fixture 规范：域名仅使用 RFC 2606 保留域（如 `example.com`、`bastion.example.com`、`EXAMPLE.COM`），用户名使用通用占位名（`alice`、`bob`、`deploy`），私钥与 TOTP 仅使用运行时生成的临时密钥或公开 RFC 测试向量。
- 开源提交与发布前自检：提交及公开推送前需检索工作区与提交历史（如 `git grep` / `git log`），确认无敏感凭据、无个人/公司标识残留、无 `.kdbx`/`.pem`/`.key`/`.env`/`.p12` 文件，并确认 Git 提交作者已切换为公开开源身份。

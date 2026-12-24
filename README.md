# TermVault

专为 macOS 终端（Ghostty 优先）打造的原生密码与 SSH 私钥管理工具，直接读写 iCloud Drive 中的 `terminal.kdbx`（KDBX 4.0，与 KeePassXC 100% 零迁移双向兼容）。

## 核心特性

- **聚焦两大场景**：终端密码 + TOTP 动态验证码、SSH 私钥托管（内置 OpenSSH `IdentityAgent`）。
- **Touch ID 自动解锁**：打包脚本自动探测本机 `Apple Development` / `Developer ID Application` 证书签名（未找到时回退到 ad-hoc 签名），支持 Secure Enclave 密封与登录钥匙串双层回退，重启/`⌘Q` 后仍可指纹解锁。
- **Ghostty 三态防明文误输守卫**：
  - 🟢 本地密码框（`ICANON=1, ECHO=0` 或 Ghostty 安全输入）：`↩` 直接注入；
  - 🟡 远端 SSH / `tmux` Raw 会话（`ICANON=0, ECHO=0`）：顶栏高对比显示目标窗口与命令，`↩` 直接注入，`⌘C` 隐匿复制；
  - 🔴 本地普通命令行（`ICANON=1, ECHO=1`）：硬拦截直接注入，`↩` 仅隐匿复制（标记 `ConcealedType` + 30 秒自动清空）。
- **`terminal.kdbx` 零迁移**：原生兼容 `otp`（`otpauth://`）、`<AutoType>`、`KeeAgent.settings` XML 与私钥附件、`<History>`。
- **iCloud 同步与原子备份**：写前内存往返校验、`NSFileCoordinator` 原子替换、`terminal.old.kdbx`、本地/iCloud 滚动快照与无损冲突合并。

## 常用命令

```bash
make build    # 编译 Go 核心引擎、tv CLI 与签名后的 TermVault.app
make test     # 运行 Go (-race) 与 Swift 全部单元测试
make install  # 安装 /Applications/TermVault.app、~/.local/bin/tv 与 LaunchAgent
```

可选环境变量：`TERMVAULT_SIGN_IDENTITY`（指定签名证书或 `-` 强制 ad-hoc）、`TERMVAULT_BUNDLE_ID`（覆盖 `CFBundleIdentifier` 与 `LaunchAgent` label，默认 `io.termvault.app`）、`TERMVAULT_VAULT_PATH`（覆盖默认密码库路径）。

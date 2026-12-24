## 变更摘要

<!-- 关联 Issue：Closes # 或 Refs # -->
<!-- 请用最小化的文件树 / 调用树 / diff 片段 / Mermaid 说明核心改动 -->

## 验证证据

- **变更前**：<!-- 失败测试输出 / 问题现象 -->
- **变更后**：<!-- `make check` / `TERMVAULT_SIGN_IDENTITY=- make build` 关键结果或截图 -->

## 合并风险（Merge Danger）

- **可逆性（Door）**：`two-way`（可安全回滚） / `one-way`（涉及数据格式 / Keychain / KDBX 迁移，请说明回退策略）
- **影响半径（Blast Radius）**：<!-- 如 kdbx / sshagent / totp / terminal / ui / scripts / ci -->

## 开源合规与安全自检

- [ ] 已在独立特性分支开发并通过 `make check`
- [ ] 未读取、修改或提交真实 `terminal.kdbx`、私钥、凭据或其他敏感文件
- [ ] 未硬编码个人/公司信息、签名证书或本机绝对路径（标识统一通过 `TermVaultIdentifiers` 维护）
- [ ] 密码、私钥、TOTP 未经由子进程 `argv` 传递或写入 `TVLog` / `os.Logger`
- [ ] 用户可见变更已同步记录到 `CHANGELOG.md` 的 `[Unreleased]`

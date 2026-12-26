# 发版与仓库配置手册

本文档面向维护者与 Agent，说明 TermVault 的版本发布流程以及 GitHub 仓库保护规则推荐配置。

## 发版前检查清单

1. **确认工作区基于最新 `main` 且脱敏干净**：
   - 在独立发版分支（如 `chore/release-0.2.0`）执行修改，禁止直接在 `main` 提交。
   - 检查提交历史与工作区不存在敏感文件、真实凭据、个人或公司硬编码信息。
2. **同步版本号**：
   - 更新 `app/Resources/Info.plist` 中的 `CFBundleShortVersionString`（SemVer，例如 `0.2.0`）与递增 `CFBundleVersion`（例如 `2`）。
   - 在 [`CHANGELOG.md`](../CHANGELOG.md) 中将 `[Unreleased]` 下的条目归档到 `## [0.2.0] - YYYY-MM-DD`，并更新底部比较链接。
3. **运行完整本地门禁与 CI 等价双架构构建**：
   ```bash
   make check
   TERMVAULT_SIGN_IDENTITY=- TERMVAULT_ARCH=arm64 make build
   TERMVAULT_SIGN_IDENTITY=- TERMVAULT_ARCH=x86_64 make build
   ```
4. **通过 PR 合并到 `main`**，等待 CI 状态检查全部通过。

## 推送 Tag 触发自动发版

合并后切回最新 `main`，创建并推送 annotated tag（必须与 `Info.plist` 的 `CFBundleShortVersionString` 匹配，格式为 `vX.Y.Z`）：

```bash
git checkout main
git pull --ff-only
git tag -a v0.2.0 -m "Release v0.2.0"
git push origin v0.2.0
```

推送后 [`.github/workflows/release.yml`](../.github/workflows/release.yml) 会自动在 `macos-15` runner 上：

1. 校验 Tag 版本号与 `app/Resources/Info.plist` 一致；
2. 运行 `make check`；
3. 分别执行 `TERMVAULT_SIGN_IDENTITY=- TERMVAULT_ARCH=arm64 make build` 与 `TERMVAULT_SIGN_IDENTITY=- TERMVAULT_ARCH=x86_64 make build`（均含 `lipo -archs` 架构断言与 `codesign --verify --deep --strict`）；
4. 生成并上传 4 个架构包与统一校验清单至 GitHub Release：
   - `TermVault-v0.2.0-macos-arm64.zip`
   - `TermVault-v0.2.0-macos-x86_64.zip`
   - `tv-v0.2.0-macos-arm64.tar.gz`
   - `tv-v0.2.0-macos-x86_64.tar.gz`
   - `SHA256SUMS.txt`

> **说明**：当前自动发版工作流默认采用 ad-hoc 签名（`TERMVAULT_SIGN_IDENTITY=-`）。如需在 CI 中启用 Developer ID 签名与 Apple 公证（Notarization），可在仓库 Secrets 配置证书后扩展 `release.yml`。

## 发布后核对

- 在 GitHub Releases 页面确认产物齐全且 `SHA256SUMS.txt` 校验匹配；
- 下载压缩包校验解压结构与 `codesign --verify --deep --strict`。

## GitHub 仓库推荐设置清单

首次推送到 `https://github.com/khalily/termvault` 后，建议在仓库 Settings 中一次性完成以下配置：

1. **General → Pull Requests**：
   - 仅保留 **Allow squash merging**（与 Conventional Commits 保持一致）；
   - 开启 **Automatically delete head branches**。
2. **Branches → Branch protection rule（`main`）**：
   - 开启 **Require a pull request before merging**；
   - 开启 **Require status checks to pass before merging**，并必选 `PR Title` 与 `Check & Build (macOS)`；
   - 开启 **Require conversation resolution before merging**；
   - 保持禁止 Force push 与删除 `main` 分支。
3. **Code security and analysis**：
   - 开启 **Private vulnerability reporting**（与 [`SECURITY.md`](../SECURITY.md) 及 Issue 模板链接保持一致）；
   - 开启 **Dependabot alerts** 与 **Dependabot security updates**（配合 [`.github/dependabot.yml`](../.github/dependabot.yml)）。

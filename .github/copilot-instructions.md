# GitHub Copilot 仓库指引

请先阅读并严格遵守根目录的 [`AGENTS.md`](../AGENTS.md)（唯一真相源）。

- 所有改动从 `main` 切出短期分支 `<type>/<short-slug>` 开发，并按 [`.github/PULL_REQUEST_TEMPLATE.md`](PULL_REQUEST_TEMPLATE.md) 提交 PR。
- 提交信息与 PR 标题遵循 Conventional Commits 1.0.0（详见 [`CONTRIBUTING.md`](../CONTRIBUTING.md)）。
- 完成变更后务必运行 `make check`（涉及脚本、`Info.plist` 或打包流程时补充 `TERMVAULT_SIGN_IDENTITY=- make build`）。
- 严格遵守安全与开源脱敏红线，禁止接触真实 `terminal.kdbx` 或输出任何凭据到 `argv`/日志。

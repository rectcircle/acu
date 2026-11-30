## 发布流程

1. 更新 `CHANGELOG.md`，提交并推送代码，再推送版本标签（如 `v0.1.5`）。
2. 标签触发 Release 工作流，只创建草稿，不得公开发布或更新 Homebrew。
3. 草稿需包含 `.tar.gz`、`.dmg` 及各自的 `.sha256`。产物命名为 `ACU-<版本>-<操作系统>-<架构>.<后缀>`；macOS 通用包使用 `macos-universal`。
4. 将草稿交给用户验证并停止。只有用户明确授权发布后，才能手动运行 Release 工作流发布；发布前校验两个产物及其 SHA-256，之后更新 Homebrew Cask。

准备草稿、CI 成功或用户验证完成都不代表发布授权。未经用户明确授权，不得发布。

## 下载分发

GitHub Release 为正式产物来源。公开后同步 Homebrew、实际构建号和官网下载清单，由 Netlify Git 部署更新官网。
社区代理前缀集中在 `website/download-proxies.json`，官网和 Release 表格由 `scripts/release.py` 生成。
仅接受公开正式版本并完整校验四资产，旧版本不得覆盖官网新版本。夸克分发已停用，不再上传或创建分享；历史公开目录保持原样。

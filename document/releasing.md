# GitHub 发布与社区加速下载

1. 更新 CHANGELOG 和版本号，运行测试，提交并推送代码，再推送版本标签。
2. 标签仅触发草稿构建，包含通用版 DMG、tar.gz 和各自 SHA-256。交给用户验证并停止。
3. 只有用户明确授权后，手动运行 Release 工作流，填写 tag。工作流先校验四资产及 GitHub digest，再公开原草稿，不重新构建。
4. 发布后生成 Release 下载表格及安装包 SHA-256；Homebrew 工作流同步 Cask、实际构建号及官网静态下载清单并提交 main，由 Netlify Git 部署更新官网。

```sh
# 仅在用户明确授权发布后执行
gh workflow run release.yml --ref main -f version=vX.Y.Z
```

社区加速前缀集中维护于 `website/download-proxies.json`，链接由原始 GitHub URL 拼接。
官网 `downloads.json` 和 HTML 中文精简下载入口由同一脚本生成，不依赖访客实时请求 GitHub API；中文入口仅展示两个 DMG 社区链接和 SHA-256；无 JavaScript 时仍可下载。
只接受公开正式版本并完整校验四资产，旧版本不会覆盖官网新版本；草稿不更新官网。

## 失败恢复

公开已成功但 Cask、构建号或官网下载更新失败时，单独运行 Update Homebrew Cask 工作流，填写对应 tag。
该工作流重新下载校验产物，更新 Release 下载表格并提交元数据；不要重复运行 Release 发布入口。
Netlify 部署失败时从其控制台重试部署 main，不重新发布应用。

本地更新某个公开版本的 Release 描述和官网数据：

```sh
python3 scripts/release.py verify vX.Y.Z --output build/public-vX.Y.Z
python3 scripts/release.py downloads vX.Y.Z --assets build/public-vX.Y.Z
```

夸克分发已停用。历史脚本及其测试仅保留供追溯，无工作流调用，不再同步凭据、上传文件或创建分享。已公开网盘目录保持原样。

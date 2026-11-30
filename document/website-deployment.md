# ACU 产品落地页部署

页面源码位于 `website/`，使用原生 HTML / CSS / JavaScript，无 npm 依赖或构建步骤。网站部署与 macOS 应用的版本标签、Release 和 Homebrew Cask 更新独立。

## 本地预览

在仓库根目录运行：

```sh
python3 -m http.server 4173 --bind 127.0.0.1 --directory website
```

打开 <http://127.0.0.1:4173>。网页演示不会开启电脑保护；命令复制需要 localhost 或 HTTPS 安全上下文。

## 部署方案

```text
访客 → https://acu.rectcircle.cn
     → Cloudflare 橙云代理（边缘 HTTPS）
     → Netlify（自定义域名 HTTPS 源站）
     → website/ 静态页面

DNS：CNAME acu → <实际站点名称>.netlify.app
```

DNS 继续由 Cloudflare 管理，只配置 `acu` 子域名，无需迁移 `rectcircle.cn` 的名称服务器。Netlify 必须绑定 `acu.rectcircle.cn`，才能按这个 Host 提供页面和有效源站证书。此方案不使用 Cloudflare Worker、Wrangler 或回源环境变量。

## 1. 配置 Netlify

用户决定上线后，在 Netlify 导入本仓库，选择网站生产分支，使用根目录的 `netlify.toml`：

| 项目 | 设置 |
| --- | --- |
| Base directory | 仓库根目录（留空） |
| Build command | 留空 |
| Publish directory | `website` |
| 配置文件 | 根目录 `netlify.toml` |

取得实际生产站点地址 `https://<实际站点名称>.netlify.app`。在 **Domain management → Production domains** 添加 `acu.rectcircle.cn`，将其设为主域名；不选择 Netlify DNS。若面板要求验证域名所有权，按其给出的记录完成验证。

`netlify.toml` 提供响应安全头与缓存再验证；未知路径由 `website/404.html` 返回 404，没有 SPA 通配回写。

## 2. 配置 Cloudflare CNAME

在 Cloudflare 的 `rectcircle.cn` 区域中添加或更新这一条记录：

| 项目 | 值 |
| --- | --- |
| Type | `CNAME` |
| Name | `acu` |
| Target | `<实际站点名称>.netlify.app` |
| TTL | Auto |
| Proxy status（初始） | DNS only（灰云） |

Target 使用 Netlify 分配的实际生产主机名，不含 `https://`、路径或末尾斜线，不使用 Deploy Preview 地址。若 `acu` 已有同名 A / AAAA / CNAME 记录，先确认用途，再替换为目标 CNAME；不要保留冲突记录。

先保持灰云，让 Netlify 完成 DNS 验证，并在 **Domain management → HTTPS** 为 `acu.rectcircle.cn` 签发证书。确认源站证书有效后，将 CNAME 切换为 **Proxied（橙云）**。

Cloudflare 的 SSL/TLS 加密模式使用 **Full (strict)**；如区域内其他站点使用不同模式，可通过该主机名的配置规则单独设置。不要使用 Flexible。访客到 Cloudflare 使用边缘证书，Cloudflare 到 Netlify 使用匹配 `acu.rectcircle.cn` 的有效源站证书。

若启用 HTTP 到 HTTPS 跳转，使用 Cloudflare 的 Always Use HTTPS 或该主机名的等效重定向规则。

## 3. 维护与发布

- 后续网站修改沿用 Netlify 的 Git 部署流程，不需要推送应用版本标签，也不触发应用 Release 或更新 Cask。
- 保持 Netlify 的自定义域名绑定与证书有效。若代理阻碍域名验证或证书续期，暂时切回灰云，按 Netlify 面板指引处理后再恢复橙云。
- 上线后地址应保持 `acu.rectcircle.cn`，静态资源和中英切换均从该域名加载；页面已使用此域名的 canonical、分享链接与 sitemap。
- 本次只准备本地文件；提交、推送、Netlify 发布及 Cloudflare DNS 变更均未执行。

## 官方参考

- [Netlify 文件配置](https://docs.netlify.com/build/configure-builds/file-based-configuration/)
- [Netlify 外部 DNS 的 CNAME 接入](https://docs.netlify.com/manage/domains/configure-domains/configure-external-dns/)
- [Netlify HTTPS 与证书](https://docs.netlify.com/manage/domains/secure-domains-with-https/https-ssl/)
- [Cloudflare Full (strict) 源站证书要求](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/full-strict/)

## 下载版本同步

`website/downloads.json` 保存最近同步的公开正式版、四个资产的原始地址、大小和 SHA-256。
`scripts/release.py downloads` 在验证资产后生成清单及 `index.html` 中文精简下载入口，并更新 DMG 主按钮。
社区加速前缀统一配置在 `website/download-proxies.json`；更换后重新运行生成命令并提交。
发布后的自动提交进入 main，触发既有 Netlify Git 部署。访客不需要访问 GitHub API，JavaScript 禁用时仍可使用下载表格。
旧版本恢复不会让官网降级；生成或部署失败时官网保留此前版本，可单独重试。

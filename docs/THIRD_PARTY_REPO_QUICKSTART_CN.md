# 5 分钟快速新建与托管 PlaidBox 第三方签名软件源指南

PlaidBox 采用完全开放、去中心化的 **`TeslaRepoIndex v2`** 静态软件源协议：**不需要任何动态后端或数据库**，只要把 `tesla_app_sdk.py repo-build` 生成的静态目录放上 **GitHub Pages、Cloudflare Pages / R2、阿里云 OSS 或任意 Nginx 静态服务器**，车主就能一键订阅、自动验签并接收应用版本更新。

> [!IMPORTANT]
> ### 合规前提：Tesla Root Access Program 授权声明
> 请仅面向已通过特斯拉官方 **Tesla Root Access Program** 合法获得授权访问证书的车辆提供合规应用。请勿在第三方源中分发恶意软件、越狱/提权工具或任何干扰行车安全控制域的载荷；第三方源中若包含与官方源冲突的 `app_id`，车机端会自动触发 **Source-Pinning 防劫持拦截**。

---

## 1. 第三方源安全模型（为什么纯静态托管也能防劫持？）

PlaidBox 在车机端内置了三层离线密码学防护，即使你的静态源托管在公共对象存储或 CDN 上也无法被中间人篡改：

1. **ECDSA P-256 离线签名链**：
   - 你的私钥 `.key` 永远只保留在本地电脑或 CI Secret 中，绝不上架服务器。
   - `repo-build` 对 `index.json`（含所有 `.tpkg.tar.gz` 的 `sha256`、`size_bytes`、版本与兼容性声明）生成 `index.json.sig`，并输出公钥 `repo.pub`。
2. **TOFU 首次信任公钥钉扎（Trust On First Use）**：
   - 车主首次订阅你的源时，车机自动计算 `repo.pub` 的 DER SHA-256 指纹并永久钉扎在 `/opt/games/usr/appstore/state/sources.json`。
   - 此后每次同步若签名不匹配或公钥被偷换，车机直接拒绝更新并告警。
3. **Source-Pinning & Key-Pinning 防跨源冒充**：
   - 已安装应用自动绑定来源源 ID 与开发者公钥指纹；其他源或离线包若试图用同名 `app_id` 覆盖已装应用，车机自动拦截，保护 `/opt/games/var` 中的用户隐私数据。

---

## 2. 三条命令极速生成你的签名软件源

仅需本仓库自带的 [`sdk/tesla_app_sdk.py`](../sdk/tesla_app_sdk.py)（零 pip 依赖，仅需 Python 3 + `openssl`）：

### 第 1 步：生成你的离线 ECDSA P-256 签名密钥对（仅首次执行）

```bash
python3 sdk/tesla_app_sdk.py keygen -o ~/plaidbox-keys --name myrepo
```

执行后会生成：
- `~/plaidbox-keys/myrepo.key`：**绝密私钥**，请离线加密备份，**严禁提交到任何 Git 仓库**！
- `~/plaidbox-keys/myrepo.pub`：公开公钥（`repo-build` 会自动复制到输出目录）。
- 终端打印的 **64 位 SHA-256 公钥指纹**：建议公布在你的源主页或车友群中，方便车主核对。

### 第 2 步：打包并签名你的全部应用（支持同源多版本并存）

```bash
mkdir -p ./pkgs
export COPYFILE_DISABLE=1

# 打包并嵌入离线签名（可重复执行，同一 app_id 可在 ./pkgs 中同时保留多个历史或跨平台版本）
python3 sdk/tesla_app_sdk.py pack ./workspace/mydev.dash -o ./pkgs --sign-key ~/plaidbox-keys/myrepo.key
python3 sdk/tesla_app_sdk.py pack ./workspace/mydev.hud  -o ./pkgs --sign-key ~/plaidbox-keys/myrepo.key
```

### 第 3 步：构建静态软件源目录与兼容性审计报告

```bash
python3 sdk/tesla_app_sdk.py repo-build ./pkgs \
  -o ./public-repo \
  --repo-id my-community \
  --repo-name "我的车友精品源" \
  --maintainer "YourName" \
  --base-url "https://<你的域名或Pages地址>/my-repo" \
  --sign-key ~/plaidbox-keys/myrepo.key

# （可选）自动生成一份跨平台/跨固件兼容性审计 Markdown 表
python3 sdk/tesla_app_sdk.py repo-report ./public-repo/index.json -o ./public-repo/COMPATIBILITY.md
```

生成后的 `./public-repo/` 目录可直接部署到任意静态 Web 服务：

```text
public-repo/
├── index.json            # 软件源元数据与全部应用清单（含 SHA-256、兼容画像与下载 URL）
├── index.json.sig        # index.json 的 ECDSA P-256 Base64 签名
├── repo.pub              # 软件源公开验签公钥
├── icons/                # 自动提取的商店展示高清图标 (<app_id>.png)
└── pkgs/                 # 所有签名后的 <app_id>-<version>.tpkg.tar.gz 安装包
```

> **重要**：`--base-url` 必须与你最终对外暴露的公网访问路径前缀完全一致（不含末尾 `/`），否则车机解析 `pkgs/...` 和 `icons/...` URL 时会出现 404。

---

## 3. 四种静态托管方案（任选其一，全部开箱即用）

### 方案 A：GitHub Pages + GitHub Actions 自动建源（免费、推荐）

1. 在 GitHub 新建一个公开仓库（例如 `my-plaidbox-repo`），在仓库 **Settings → Secrets and variables → Actions** 中新增 Secret：
   - Name: `REPO_SIGNING_KEY`
   - Value: 粘贴你本地 `~/plaidbox-keys/myrepo.key` 的完整 PEM 内容。
2. 在仓库 **Settings → Pages** 中将 Source 设为 **GitHub Actions**。
3. 在仓库中添加 `.github/workflows/publish-repo.yml`，以后每次推送新应用代码，GitHub 自动打包、离线签名并上线 Pages：

```yaml
name: Build & Publish PlaidBox Signed Repo

on:
  push:
    branches: [ main ]
  workflow_dispatch:

permissions:
  contents: read
  pages: write
  id-token: write

jobs:
  build-and-deploy:
    runs-on: ubuntu-22.04
    environment:
      name: github-pages
      url: ${{ steps.deployment.outputs.page_url }}
    steps:
      - uses: actions/checkout@v4

      - name: Fetch PlaidBox SDK
        run: |
          curl -fsSL https://raw.githubusercontent.com/jiahao2333/PlaidBox/main/sdk/tesla_app_sdk.py -o /tmp/tesla_app_sdk.py

      - name: Pack & Sign Apps into TeslaRepoIndex v2
        env:
          REPO_SIGNING_KEY: ${{ secrets.REPO_SIGNING_KEY }}
        run: |
          set -euo pipefail
          printf '%s\n' "$REPO_SIGNING_KEY" > /tmp/repo.key
          chmod 600 /tmp/repo.key
          mkdir -p /tmp/pkgs public-repo
          for app_dir in apps/*; do
            [ -f "$app_dir/tpkg.json" ] || continue
            python3 /tmp/tesla_app_sdk.py pack "$app_dir" -o /tmp/pkgs --sign-key /tmp/repo.key
          done
          python3 /tmp/tesla_app_sdk.py repo-build /tmp/pkgs \
            -o public-repo \
            --repo-id "${{ github.repository_owner }}-repo" \
            --repo-name "${{ github.repository_owner }} 车友源" \
            --maintainer "${{ github.repository_owner }}" \
            --base-url "https://${{ github.repository_owner }}.github.io/${{ github.event.repository.name }}" \
            --sign-key /tmp/repo.key
          rm -f /tmp/repo.key

      - uses: actions/upload-pages-artifact@v3
        with:
          path: public-repo

      - id: deployment
        uses: actions/deploy-pages@v4
```

上线后，你的车机订阅地址就是：
`https://<用户名>.github.io/<仓库名>/index.json`

---

### 方案 B：Cloudflare Pages / Cloudflare R2（国内访问更稳）

直接将 `./public-repo/` 上传至 Cloudflare Pages 或 R2 公开存储桶即可。

> **关键缓存策略（防止更新后验签失败！）**：
> 如果 `index.json` 与 `index.json.sig` 被 CDN 缓存到不同版本，车机验签会立即报错。请在 Cloudflare Pages 根目录创建 `_headers` 文件（或在 R2 / CDN 规则中配置）：
> ```text
> /index.json
>   Cache-Control: no-cache, no-store, must-revalidate
> /index.json.sig
>   Cache-Control: no-cache, no-store, must-revalidate
> /repo.pub
>   Cache-Control: public, max-age=3600
> /pkgs/*
>   Cache-Control: public, max-age=31536000, immutable
> ```

---

### 方案 C：自有 VPS（Nginx / Caddy 极简配置）

将 `./public-repo/` 同步到服务器 `/var/www/plaidbox-repo` 后，配置如下 Nginx `location`：

```nginx
server {
    listen 443 ssl http2;
    server_name repo.example.com;

    root /var/www/plaidbox-repo;

    location ~ ^/(index\.json|index\.json\.sig|repo\.pub)$ {
        add_header Cache-Control "no-cache, no-store, must-revalidate" always;
        add_header Access-Control-Allow-Origin "*" always;
    }

    location /pkgs/ {
        add_header Cache-Control "public, max-age=31536000, immutable" always;
        add_header Access-Control-Allow-Origin "*" always;
    }
}
```

---

### 方案 D：手机热点 / 局域网临时调试源（零公网服务器）

车机与笔记本连入同一 Wi-Fi / 手机热点后：

```bash
# 假设笔记本局域网 IP 为 172.20.10.2
python3 sdk/tesla_app_sdk.py repo-build ./pkgs \
  -o ./lan-repo \
  --repo-id dev-lan \
  --repo-name "本机调试源" \
  --base-url "http://172.20.10.2:8088" \
  --sign-key ~/plaidbox-keys/myrepo.key

python3 -m http.server 8088 --directory ./lan-repo --bind 0.0.0.0
```
车机订阅地址：`http://172.20.10.2:8088/index.json`

---

## 4. 如何在车机 PlaidBox 商店中订阅你的第三方源

### 方式 1：手机扫码投送（LAN Drop · 最方便，免在车屏手敲长链接）
1. 在车机打开 **PlaidBox 应用商店 → 左侧「源库」**；
2. 点击 **「开启 120 秒手机扫码配对」**（需手机与车机处于同一局域网/热点）；
3. 手机扫码打开配对页，选择「添加软件源」，粘贴你的 `https://.../index.json` 并提交；
4. 在车机屏幕核对 6 位 SAS 验证码后点击确认，商店即刻完成首次拉取、ECDSA 验签与 TOFU 公钥钉扎。

### 方式 2：车屏直接添加
在商店 **「源库」** 页面直接输入 `https://.../index.json` 并点击 **「添加并同步」**。

---

## 5. 常见建源排错速查

| 现象 / 报错信息 | 常见原因 | 解决方案 |
| :--- | :--- | :--- |
| `ECDSA 签名校验失败` | CDN 缓存了旧的 `index.json` 或旧的 `index.json.sig`，两者不匹配 | 给 `index.json` 和 `index.json.sig` 配置 `Cache-Control: no-cache` 并刷新 CDN 缓存 |
| `TOFU 公钥指纹不一致` | 你重新执行了 `keygen` 更换了签名私钥，触发了防劫持拦截 | 保持使用同一把私钥签名；如确需轮换密钥，通知车主在商店删除旧源后重新订阅 |
| `Source-Pinning 防劫持拦截` | 第三方源中声明的 `app_id` 与官方源或车主已绑定其他源的 `app_id` 冲突 | 为自己的应用使用独立的 `<vendor>.<app>` 命名空间前缀 |
| `图标不显示或下载 404` | `repo-build` 时传入的 `--base-url` 与实际托管 URL 路径不一致 | 用实际公网访问路径重新运行 `repo-build` 并完整同步 `icons/` 与 `pkgs/` 目录 |
| `未签名源默认落位 L1` | 未使用 `--sign-key` 签名，车机出于安全将未签名源应用默认降级至 `L1` | 始终使用 `keygen` 生成的私钥在 `pack` 与 `repo-build` 时完成离线签名 |

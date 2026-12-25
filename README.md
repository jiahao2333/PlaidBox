<div align="center">

# PlaidBox

**Tesla INFOZ (AMD Ryzen) & MCU2 (Intel Atom) 零补丁纯 Chromium 车机应用商店、权限桥接运行时与开放开发者 SDK**

[![Version](https://img.shields.io/badge/Version-v2.9.8-3b82f6?style=flat-square)](realcar-appstore/current_version)
[![Patch](https://img.shields.io/badge/Rootfs-100%25%20Zero%20Patch-10b981?style=flat-square)](#核心架构与零补丁设计)
[![Security](https://img.shields.io/badge/Crypto-ECDSA%20P--256%20%2B%20TOFU-8b5cf6?style=flat-square)](SECURITY.md)
[![ABI](https://img.shields.io/badge/C11%20ABI-GLIBC%20%E2%89%A4%202.34%20%7C%20Zero%20AVX2-06b6d4?style=flat-square)](.github/workflows/ci.yml)
[![License](https://img.shields.io/badge/License-AGPL--3.0-dc2626?style=flat-square)](LICENSE)

[快速安装](#-一条指令实车安装与重启恢复) · [软件开发指南](docs/APP_DEVELOPMENT_GUIDE_CN.md) · [快速自建第三方源](docs/THIRD_PARTY_REPO_QUICKSTART_CN.md) · [工具箱自定义工坊指南](https://github.com/jiahao2333/PlaidBox-Apps/blob/main/docs/TOOLBOX_CUSTOM_STUDIO_GUIDE_CN.md) · [官方应用仓库 (`PlaidBox-Apps`)](https://github.com/jiahao2333/PlaidBox-Apps) · [PR 与实车测试规范](CONTRIBUTING.md)

</div>

---

> [!IMPORTANT]
> ### 合规前提：请确保已通过 Tesla Root Access Program 获得官方授权证书
>
> **PlaidBox 是一套面向合法授权研究车辆与研发台架的零根分区补丁（Zero Rootfs Patch）应用容器、沙箱权限桥接运行时与开源 SDK。**
>
> - 使用或开发测试前，请**务必确保你已通过特斯拉官方 Tesla Root Access Program 合法申请并获得了对应车辆的专属授权访问证书（Researcher / Developer Root Access Certificate）**。
> - 本项目**不包含、不提供、亦不讨论**任何车机越狱漏洞利用（Jailbreak / Exploit）、未授权提权、`dm-verity` / `XPin` / AppArmor 绕过、固件破解或涉及车辆驾驶/制动/转向/动力控制域的操作。
> - **100% 可逆与零根分区修改**：绝不写入只读 SquashFS 根分区 `/`，仅使用 2 条内存 `tmpfs` 绑定挂载，随时一键卸载或重启即 100% 恢复原厂状态。

---

## ✨ 核心特性

- **🛡️ 100% 零根分区补丁 & 双层防变砖安全阀**
  - 运行期仅维持 **2 条可逆内存绑定挂载**（`/usr/tesla/UI/assets/web-apps` 与 `/etc/sandbox.d/vars`），彻底退役原生 X11 槽位篡改，完全兼容实车 `dm-verity`、AppArmor 与 `/opt/games/usr` 的 `noexec,nosymfollow` 属性。
  - 内置 **「连续 2 次启动异常自动熔断」** 与 **「U 盘根目录 `PLAIDBOX_SAFE_MODE` 物理紧急跳过开关」**，且全部 UI 刷新强制受 **P 驻车档安全联锁** 保护。
- **🧩 纯 Chromium 多形态生态 (`surfaces`) & L1–L4 四级权限引擎**
  - 支持 `dock`（底栏应用图标）、`statusbar`（屏幕顶部原生矢量微胶囊，基于 `XComposite` 自动避让原车定位箭头与隐私横幅）、`switch`（屏幕顶栏 `[≡ 开关 N/M]` 快捷控制中心）任意自由组合。
  - 无 `dock` 形态的无头插件实现 **`<0.5s` 免重启 `QtCar` 秒装秒卸**；内置 `runit` Subreaper 守护与 S3 锁车休眠唤醒自动恢复。
- **🔐 离线 ECDSA P-256 签名链 + TOFU 防劫持 + 手机扫码 LAN Drop**
  - 官方源与商店 A/B 热自升级（含 `--self-test` 预检与 5 秒看门狗自动回滚）强制校验硬编码离线公钥 `keys/appstore_official.pub`。
  - 开放 **`TeslaRepoIndex v2`** 静态协议，支持任意个人/社区 5 分钟自建第三方签名源，车机自动完成 **TOFU 公钥钉扎 + Source-Pinning / Key-Pinning 防劫持** 与按车型/固件画像自动选版。
- **⚡ 纯 C11 轻量守护进程，跨 AMD Ryzen (`infoz`) 与 Intel Atom (`ice`)**
  - 零 Python 车机依赖：守护进程 `appstore-daemon` 与顶栏渲染引擎 `plaidbox-statusbar` 均为纯 C11 编译产物，CI 自动审计 `max GLIBC <= 2.34` 且零 `AVX/AVX2` 非法指令。

---

## 🏗️ 核心架构与零补丁设计

```mermaid
flowchart LR
  subgraph CarUI["Tesla 原厂车机 UI (只读 SquashFS / 零改动)"]
    QtCar["QtCar 桌面 & 启动器"]
    Chrom["tesla-chromium WebApp 沙箱<br/>(chromium-nointernet / chromium)"]
    WS9010["原厂车辆总线 ws://localhost:9010"]
  end

  subgraph RAM["/run/appstore (内存 tmpfs · 重启 100% 还原原厂)"]
    M1["bind mount → /usr/tesla/UI/assets/web-apps"]
    M2["bind mount → /etc/sandbox.d/vars"]
    Daemon["appstore-daemon (C11 · :49509)<br/>setns 跨 3 个 NetNS 监听 + runit Subreaper"]
    StatusBar["plaidbox-statusbar (C11 · XComposite)<br/>顶栏多胶囊动态避让 + 快捷开关中心"]
    Ctl["appstore-ctl.sh (纯 Bash + 纯管道 jq)<br/>L1–L4 权限编排 / A/B 热升级 / 孤儿锁自愈"]
  end

  subgraph Persist["/opt/games (加密 NVMe 持久分区 · 跨重启/OTA 保留)"]
    Store["/opt/games/usr/appstore/<br/>商店本体 / 已装应用 / 签名公钥 / 状态"]
    Var["/opt/games/var/<br/>WebApp.* & Plugin.* 独立用户数据"]
  end

  M1 --> QtCar
  M2 --> Chrom
  Chrom <-->|"L2–L4 车辆信号"| WS9010
  Chrom <-->|"L3–L4 Host Bridge (:49509)"| Daemon
  Daemon <--> Ctl
  Ctl <--> StatusBar
  Ctl <--> Store
  Ctl <--> Var
```

### L1 ~ L4 四级权限模型一览

| 等级 | 执行环境 | 开放能力 (`permissions[]`) | 适用场景 |
| :---: | :--- | :--- | :--- |
| **`L1`** | `chromium-nointernet` 严格断网沙箱 | 零宿主机权限（未签名源默认落位） | 纯离线工具 |
| **`L2`** | 联网 `chromium` 沙箱 | `net.internet` + `vehicle.bridge_9010` | 影音/地图网页、基础车辆状态仪表 |
| **`L3`** | 同 `L2` + `TeslaAppStoreBridge` 令牌 | `vehicle.dv_read` + `/media` & `/mnt/usb` 只读 + `StatusBar API` | 车辆硬件画像、哨兵 U 盘浏览、顶栏胶囊 |
| **`L4`** | 同 `L3` + 宿主机 UID 0 桥接 + 伴生后台进程 | `host.root_exec` + `host.companion_service` | 工程工具箱、CarPlay、ZeroTier/Tailscale、真终端 |

---

## 🚀 一条指令实车安装与重启恢复

在已通过 **Tesla Root Access Program** 合法获得授权 root shell 且处于 **P 驻车档** 的 Tesla INFOZ / MCU2 车机上，执行同一条命令即可自动完成 **全新在线安装 / 平滑升级 / 重启后 3 秒免下载快速恢复**：

```bash
curl -fsSL https://plaidbox.lolis.in/install.sh | bash
```

| 常用参数 | 命令示例 | 说明 |
| :--- | :--- | :--- |
| **开启原车弹窗进度** | `curl -fsSL https://plaidbox.lolis.in/install.sh \| bash -s -- --popup` | 使用特斯拉原生屏幕弹窗实时提示下载、验签与激活进度 |
| **重启后快速恢复** | 与安装命令完全一致 | 检测到本地商店完整且版本一致时自动跳过下载，3 秒恢复挂载与服务 |
| **仅安装不刷 UI** | `curl -fsSL https://plaidbox.lolis.in/install.sh \| bash -s -- --no-reload` | 非 P 档或自动化场景下跳过 `QtCar` 刷新 |
| **使用自建服务器** | `curl -fsSL https://your-server/install.sh \| bash -s -- --url https://your-server` | 指向个人自建软件源节点 |
| **彻底卸载还原原厂** | `curl -fsSL https://plaidbox.lolis.in/install.sh \| bash -s -- --uninstall` | 卸载挂载、守护进程与持久目录，100% 恢复原厂状态 |

---

## 👨‍💻 开发者与第三方源极速上手

### 1. 4 条命令开发并签名你的车机应用

```bash
# 1) 生成离线 ECDSA P-256 签名密钥对（.key 私钥切勿提交到 Git！）
python3 sdk/tesla_app_sdk.py keygen -o ~/plaidbox-keys --name myrepo

# 2) 初始化应用脚手架（支持 dock / statusbar / switch 任意组合与 L1~L4 等级）
python3 sdk/tesla_app_sdk.py init-webapp mydev.tool -o ./ws --surfaces dock,switch --level L4

# 3) 打包并离线签名 .tpkg.tar.gz（自动按原厂 160x160 居中 82x82 规范归一化图标）
COPYFILE_DISABLE=1 python3 sdk/tesla_app_sdk.py pack ./ws/mydev.tool -o ./pkgs --sign-key ~/plaidbox-keys/myrepo.key

# 4) 生成任意静态托管可用的 TeslaRepoIndex v2 第三方签名软件源
python3 sdk/tesla_app_sdk.py repo-build ./pkgs -o ./public-repo \
  --repo-id my-repo --repo-name "我的车友源" \
  --base-url "https://your-user.github.io/my-repo" \
  --sign-key ~/plaidbox-keys/myrepo.key
```

### 2. 编译车机端 C11 守护进程

在 Ubuntu 22.04（`glibc <= 2.34`，安装 `libx11-dev`）下运行：

```bash
bash src/build_binaries.sh ./out
```

---

## 📚 完整文档与生态仓库导航

| 文档 / 仓库 | 内容说明 |
| :--- | :--- |
| **[车机软件开发完全指南](docs/APP_DEVELOPMENT_GUIDE_CN.md)** | `surfaces` 多形态、`tpkg.json` 规范、`L1–L4` 权限、`:9010` & Host Bridge API、顶栏/开关协议与**实车四大避坑铁律** |
| **[5 分钟新建第三方签名软件源](docs/THIRD_PARTY_REPO_QUICKSTART_CN.md)** | `TeslaRepoIndex v2` 签名链、GitHub Pages + Actions 自动发布模板、Cloudflare/Nginx 缓存配置与扫码订阅排错 |
| **[实车零补丁部署与固化原理指南](docs/TESLA_REAL_CAR_APPSTORE_GUIDE_CN.md)** | `/opt/games/usr` 持久性审计、S3 休眠恢复、双层防变砖安全阀与官方 Researcher SSH 启动边界 |
| **[权限体系与版本演进说明](docs/TESLA_APPSTORE_V2_DEV_AND_PERMISSIONS_CN.md)** | A/B 热自升级、多版本车型自动分流、应用日志诊断与兼容性报告生成 |
| **[工具箱「自定义工坊」与 `.tbpack.json` 指南](https://github.com/jiahao2333/PlaidBox-Apps/blob/main/docs/TOOLBOX_CUSTOM_STUDIO_GUIDE_CN.md)** | 1 分钟制作 DataValue 开关 / 多档位 / 后台守护卡片，支持 `$TB_LIB`、手机扫码工作台、链接订阅与顶栏子开关（v2.9.7+） |
| **[官方与极客应用合集 (`PlaidBox-Apps`)](https://github.com/jiahao2333/PlaidBox-Apps)** | 独立维护的 6 款实战级应用源码（工程工具箱、原生 CarPlay、ZeroTier、Tailscale、Root Cockpit、顶栏 HUD） |
| **[贡献指南与 PR 实车测试规范](CONTRIBUTING.md)** | **强制实车硬件验证要求**、Tesla Root Access Program 合规声明与代码审查清单 |

---

## 🗂️ 仓库目录结构

```text
PlaidBox/
├── src/                      # 纯 C11 商店核心守护进程 (appstore_daemon.c / plaidbox_statusbar.c)
├── realcar-appstore/         # 车机端控制器 (appstore-ctl.sh)、A/B 发行槽位与商店前端 WebApp
├── sdk/                      # 零依赖开发者 CLI 与建源工具链 (tesla_app_sdk.py)
├── sdk-samples/              # 2 款极简开发者教学示例 (hello.vehicle L3 Dock / hello.capsule L4 无头插件)
├── scripts/                  # 二合一实车安装脚本 (install.sh) 与可复现发版打包脚本 (build_release.py)
├── keys/                     # 公开验签公钥目录（仅含 .pub 公钥，零私钥）
├── docs/                     # 软件开发指南、第三方建源教程与实车架构审计文档
├── CONTRIBUTING.md           # PR 贡献规范与强制实车测试清单
├── SECURITY.md               # 安全架构与合规政策
└── .github/workflows/ci.yml  # 零私钥/零本机路径审计、C11 ABI 审计与 SDK 打包冒烟 CI
```

---

## 🤝 参与贡献

在提交 Pull Request 前，请务必阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 并确认：
1. 你已在**通过 Tesla Root Access Program 合法获得授权证书的实车**上完成了真实硬件验证；
2. 严格填写 PR 模板中的车型、MCU 平台、固件版本、P/D 档安全与卸载无残留测试结果；
3. 本地通过全部安全、脚本与 ABI 审计。

---

## 📄 开源协议（GNU AGPL-3.0 强传染协议）

本项目采用 **[GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE)** 强传染性开源协议：

- **反闭源套壳与倒卖保护**：任何对 PlaidBox 进行修改、二次打包分发（包括预装在硬件设备、刷机包或一键脚本中），或基于修改版提供网络交互服务的衍生项目，**必须以相同的 AGPL-3.0 协议完整公开全部修改后的源代码**，并保留原始版权与许可声明。
- **第三方独立应用边界说明**：独立开发者使用公开 SDK（`sdk/tesla_app_sdk.py`）打包，并通过标准 HTTP / WebSocket 接口（`:49509` / `:9010`）运行在 PlaidBox 商店之上的独立 `.tpkg` 应用，属于标准系统接口交互，**不强制受主程序 AGPL-3.0 传染约束**（但我们非常欢迎并鼓励社区应用同样开源共享）。

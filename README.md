# PlaidBox · Tesla INFOZ 零补丁纯 Chromium 车机应用商店客户端与开发者 SDK (v2.8)

PlaidBox 是一套面向 Tesla INFOZ (AMD Ryzen) 与 MCU2 (Intel Atom) 车机的**零系统根分区补丁（Zero Rootfs Patch）**第三方应用商店客户端、权限桥接运行时与开放开发者工具链。

---


## 一条指令实车安装 / 重启后快速重激活 (v2.8.1)

在已获取 root shell 权限且处于 **P 驻车档**的 Tesla INFOZ / MCU2 车机上，直接执行一条命令即可自动下载离线 ECDSA P-256 签名整包、完成验签并零根分区补丁激活（升级时自动保留已装应用与全部配置）：

```bash
curl -fsSL https://plaidbox.lolis.in/install.sh | bash
```

- **开启原车屏幕原生弹窗显示进度**：`curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --popup`（或直接 `curl -fsSL "https://plaidbox.lolis.in/install.sh?popup=1" | bash`）
- 车机重启后执行**同一条命令**即可自动免下载快速重新激活
- 仅安装不刷新车机 UI：`curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --no-reload`
- 彻底卸载还原原厂：`curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --uninstall`

---

## 核心特性

- **100% 零根分区（`/`）补丁 & 双层防变砖安全阀**
  - 仅使用 2 条可逆 tmpfs 内存挂载（`/usr/tesla/UI/assets/web-apps` 与 `/etc/sandbox.d/vars`），重启即还原原厂状态。
  - 开机自动激活内置「连续 2 次异常崩溃自动熔断」与「U 盘根目录 `PLAIDBOX_SAFE_MODE` 物理跳过开关」。
- **纯 Chromium WebApp + L1~L4 四级权限引擎 + 多形态插件**
  - 支持 `dock`（车屏启动器图标）、`statusbar`（车机顶栏自定义微胶囊，自动避让原车位置箭头）、`switch`（顶栏快捷开关中心）任意组合，无 Dock 形态实现**免刷新车机 UI 秒装秒卸**。
  - 最高支持 L4 Root 宿主机伴生守护进程与原生 `:9010` 车辆信号桥接，内置 `Root Cockpit v2.0`（四区三态触屏文件管理器 + `/dev/ptmx` 持久真终端）、`ZeroTier` 车载异地组网、`顶栏算力与网速微胶囊` 等 7 款示例应用源码。
- **离线 ECDSA P-256 签名链 + Source-Pinning 防劫持 + 手机扫码 LAN Drop**
  - 官方源硬编码 `keys/appstore_official.pub` 验签；第三方源采用 TOFU 公钥钉扎 + Source-Pinning 防止恶意源冒充覆盖。
  - 局域网扫码投送采用一次性临时端口、首包 IP 锁定、4 位 SAS 核验码与包内嵌签名校验。
- **开放软件源协议（`TeslaRepoIndex v2`）与双层商店版本护栏**
  - 支持官方签名源动态推送首页 Hero 多卡轮播与 A/B 热自升级（5 秒看门狗自动回滚）。
  - 支持应用包声明 `min_store_version` 与跨车型/固件/处理器兼容画像自动优选，老版商店自动拦截不兼容新包并引导升级。

---

## 目录结构

```text
PlaidBox/
├── src/                # 纯 C11 车机守护进程源码 (appstore-daemon / plaidbox-statusbar / cockpit-d)
├── realcar-appstore/   # 车机端 A/B 热自升级发行目录与商店 WebApp 前端
├── sdk/                # 开放开发者打包与静态签名建源 CLI 工具链 (tesla_app_sdk.py)
├── sdk-samples/        # 7 款官方与社区示例应用源码 (含 Root Cockpit v2.0 / ZeroTier)
├── keys/               # 公开验签公钥目录（仅含 .pub 公钥）
├── docs/               # 实车安装指南、开发者权限文档与跨车型兼容性报告
└── .github/workflows/  # 客户端语法、SDK 打包与零私钥安全审计 CI
```

---

## 第三方开发者快速上手

```bash
# 1. 生成你自己的离线 ECDSA P-256 签名密钥对（切勿提交 .key 私钥）
python3 sdk/tesla_app_sdk.py keygen -o ~/plaidbox-keys --name myrepo

# 2. 创建任意形态应用（支持 dock / statusbar / switch 组合）
python3 sdk/tesla_app_sdk.py init-webapp mydev.tool -o ./ws --surfaces dock,switch --level L4

# 3. 打包并离线签名 .tpkg.tar.gz
COPYFILE_DISABLE=1 python3 sdk/tesla_app_sdk.py pack ./ws/mydev.tool -o ./pkgs --sign-key ~/plaidbox-keys/myrepo.key

# 4. 生成任意静态托管可用的 TeslaRepoIndex v2 软件源（index.json + index.json.sig）
python3 sdk/tesla_app_sdk.py repo-build ./pkgs -o ./public-repo \
  --repo-id my-repo --repo-name "我的车友源" \
  --base-url "https://repo.example.com/my-repo" \
  --sign-key ~/plaidbox-keys/myrepo.key
```

### 编译车机端 C11 守护进程（AMD/Intel 通用）
参考 [src/build_binaries.sh](src/build_binaries.sh)，在 Ubuntu 22.04 (`glibc <= 2.34`) 环境中使用 `-march=x86-64 -mtune=generic -fcf-protection=none` 编译，确保 AMD Ryzen (`infoz`) 与 Intel Atom (`ice`) 零 AVX2 非法指令兼容。

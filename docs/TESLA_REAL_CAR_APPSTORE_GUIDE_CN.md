# PlaidBox（Tesla INFOZ 实车免补丁第三方 AppStore）部署与验证指南

> [!IMPORTANT]
> **合规前提（Tesla Root Access Program）**：请确保你已通过特斯拉官方 **Tesla Root Access Program** 合法获得本车专属授权访问证书后再部署或开发测试。最新开发指南请优先阅读 [车机软件开发完全指南](APP_DEVELOPMENT_GUIDE_CN.md) 与 [第三方源快速新建指南](THIRD_PARTY_REPO_QUICKSTART_CN.md)。


> **适用范围与安全边界声明**：本方案面向已获得测试车机 / 研发台架 root shell 权限的车主与开发者，提供**零二进制补丁（Zero Binary Patch）、零根分区修改（Zero SquashFS Write）、100% 内存挂载可逆**的第三方应用商店运行框架。本方案不包含任何实车越狱、权限提升、签名绕过或 `dm-verity` 破坏步骤，所有第三方应用均完整运行在 Tesla 原厂 `minijail0` + Kafel Seccomp + Cgroups + Network Namespace 沙箱体系内，严禁在行车状态下操作或修改驾驶控制/网关组件。

---

## 1. 为什么旧原型不能直接装实车？本次实车级审计修复清单

在将早期 QEMU 原型升级为实车可运行版本时，我们对全部代码进行了实车环境逐项审计并修复了 9 项关键差异：

| 审计项 | 早期 QEMU 原型问题 | 实车环境真实限制 | 本次零补丁可逆方案 |
| :--- | :--- | :--- | :--- |
| **`escalator` 白名单** | 修改了 `/usr/bin/escalator` 二进制 | 根分区为只读 `dm-verity` SquashFS，且实车启用了 AppArmor 强制模式 | **彻底移除 `escalator` 补丁**；原生应用自动复用未安装 `.ssq` 的原厂离线直连 X11 游戏槽位（`mambu` / `cadmium` / `carbonado` / `lime` / `teardrop`），直接走原厂 `start-game <slot>` |
| **`configure-chromium` 与 HTTP 路径校验** | 修改了 `/usr/bin/configure-chromium` 与 `chromium-webapp-http/run` | 原版 `configure-chromium` 调用 `realpath` 严格校验路径位于 `/usr/tesla/UI/assets/*` | **彻底移除脚本补丁**；以真实目录拷贝（非软链）合并到 `/run/appstore/merged-webapps` 并 `mount --bind` 到 `/usr/tesla/UI/assets/web-apps`，`realpath` 天然命中原厂白名单 |
| **`minijail0` 非递归绑定挂载** | 依赖修改后的 `chromium*.vars` 绑定 `/opt/games/usr/appstore` | `minijail0 -b/usr,/usr` 为非递归 `MS_BIND`，不会自动传播 `/usr` 下的子挂载点 | 仅在内存中复制 `/etc/sandbox.d/vars` 到 `/run/appstore/sandbox-vars` 并 `mount --bind` 覆盖，为 `chromium*.vars` 注入 `-b/run/appstore/merged-webapps,/usr/tesla/UI/assets/web-apps` |
| **原生应用图标目录** | 在 SquashFS 上新建 `/usr/tesla/UI/assets/appstore` | 实车只读 SquashFS 上无法 `mkdir` 创建新挂载点 | 合并图标到内存并挂载至原厂已存在的 `/usr/tesla/UI/assets/{day,night}/teslatari/games` |
| **车机无 Python 环境** | 依赖宿主机 Python 脚本操作 | 实车 INFOZ 系统仅内置 `bash` / `jq` / `tar` / `curl` / `socat` / `sqlite3`，**没有 `python` / `python3`** | 车机端控制器 `appstore-ctl.sh` 100% 纯 `/bin/bash` + `/usr/bin/jq`；本地后端 `appstore-daemon` 为纯 C11 编译产物（仅依赖 `libc.so.6`） |
| **`/opt/games/usr` 的 `noexec` 属性** | 直接执行 `/opt/games/usr` 下脚本/二进制会报 `EACCES` | 实车 `/opt/games/usr` 带 `nosuid,nodev,noexec` 挂载标志 | 控制器统一用 `/bin/bash .../appstore-ctl.sh` 执行；守护进程与原生应用二进制自动同步到具备 `exec` 权限的内存盘 `/run/appstore/{bin,mnt}` |
| **`runsv` 工作目录缓存** | 目录级 `mount --bind /etc/sv/<slot>` 对已启动的 `runsv` 进程不生效 | 开机已驻留的 `runsv <slot>` 持有旧目录 dentry | 改用文件级 `mount --bind` 精确覆盖 `/etc/sv/<slot>/run` 与 `/etc/sv/<slot>/finish`，`runsv` 立即生效且不破坏 `supervise/` |
| **实车硬件与指令集兼容** | 原生应用硬编码 `libqemu_eglpixmap`；Ubuntu 24.04 编译易引入 `GLIBC_2.38` | 实车为 AMD Ryzen + `amdgpu` + `glibc 2.41`（低版本固件可能为 `2.34+`） | 全量以 `-O2 -march=x86-64 -mtune=generic` 编译并通过 `objdump` 自动化审计：**最高符号 `GLIBC_2.34`，`bad_isa=0`**，动态识别实车 `amdgpu` 与 QEMU |
| **行车安全联锁** | 随时允许 `sv restart qtcar` | 行车中重启 `QtCar` 会导致中控黑屏 2–3 秒 | `appstore-ctl.sh` 与前端 UI 双重 **P 档驻车联锁**：非 `P` 档自动拒绝刷新车机 UI |

---

## 2. 发布包结构与校验（v2.6.0 P1 存储 GC + 三态昼夜同步 + 顶栏隐私显隐精简版）

构建产物位于：
- 发布包：[plaidbox-infoz-cn-v2.6.tar.gz](../scripts/build_release.py)（约 `584 KB`，彻底清除历史原生 X11 残留，自包含所有脚本、纯 C11 守护进程、`plaidbox-statusbar v2.6.0`、PlaidBox v2.6 前端及官方源/极客源离线内嵌签名包镜像，零私钥、零软链、零 `._*` 污染，完整兼容 `nosymfollow`）
- 校验文件：[plaidbox-infoz-cn-v2.6.tar.gz.sha256](../scripts/build_release.py)
- 开源软件源跨平台/跨版本兼容性审计报告：[REPO_COMPATIBILITY_REPORT_CN.md](REPO_COMPATIBILITY_REPORT_CN.md)

解压至 `/opt/games/usr/` 后形成单一自包含目录 `/opt/games/usr/appstore/`（v2.6 运行期仅保留 **2 条纯 WebApp 内存挂载**：`/usr/tesla/UI/assets/web-apps` 与 `/etc/sandbox.d/vars`；全面具备 P0 并发锁/守护自愈/5 层 LAN-Drop 防劫持，以及 P1 全目录数据与缓存 GC、车机日/夜自动同步与顶栏胶囊隐私显隐）：

```text
/opt/games/usr/appstore/
├── current_version              # 当前激活版本（2.6.0，支持 A/B 原子热升级至 2.6.1 与自动回滚）
├── .bundle_version              # 种子版本防覆盖标记
├── bin/
│   ├── appstore-ctl.sh          # A/B 版本薄分发入口
│   ├── plaidbox-boot-hook.sh    # 开机安全自启入口（含 U 盘物理安全阀 + 2/2 连续崩溃熔断）
│   ├── appstore-daemon          # 纯 C11 守护进程 (127.0.0.1:49509, 单实例锁 + 顶栏看门狗 + 5层LAN-Drop + 存储GC/偏好API)
│   └── plaidbox-statusbar       # 纯 C11 顶栏多胶囊 + 快捷开关中心 + 隐私显隐 + QtCar昼夜采样守护进程
├── releases/
│   └── 2.6.0/                   # 完整版本槽位（控制器、双守护进程、前端、内置离线签名包镜像）
├── rollbacks/                   # 单应用升级前自动留存的 N-1 上一版快照（支持抽屉一键秒回退）
├── keys/
│   └── official.pub             # 官方 ECDSA P-256 验签公钥（不含私钥）
├── state/
│   ├── autostart.json           # 开机自启开关与防变砖崩溃计数状态
│   ├── installed.json           # 已装应用与 L1~L4 授权等级 / Bridge Token / switch_enabled
│   ├── ui_prefs.json            # 三态主题偏好 (auto/day/night) 与顶栏胶囊隐私显隐配置
│   └── sources.json             # 订阅软件源列表与 TOFU 公钥指纹钉扎
├── webapps/                     # 持久化已安装纯 Chromium WebApp（含 appstore.hub 主程序）
├── services/                    # 持久化已安装 L4 伴生后台服务（如 ZeroTier）
└── local-repos/                 # 内置离线验签镜像源（断网可直接安装）
```

---

## 3. 实车部署、使用与 100% 一键回滚步骤

> **前提**：请确保车辆处于 **P 驻车档** 且电量充足。以下所有操作仅写入持久数据分区 `/opt/games/usr/appstore/` 与内存 `/run/appstore/`，**绝不触碰根分区 `/`**。

### 3.0 推荐方式：一条指令在线安装（v2.8.0 起支持）

```bash
curl -fsSL https://plaidbox.lolis.in/install.sh | bash
```

脚本仅依赖车机原厂自带的 `curl`、`openssl`、`tar`、`jq`（零 Python / 零 wget），会自动从官方服务器拉取整包与 `.sig` 签名、使用离线 ECDSA P-256 公钥验签、零数据丢失安装至 `/opt/games/usr/appstore`，并在 P 档安全联锁下自动激活。

### 3.1 离线上传并激活（方式 A：直接车机 SSH）

```bash
# 1. 从电脑上传发布包至车机 /tmp
scp -O 2026/dist/plaidbox-infoz-cn-v2.6.tar.gz root@<车机IP>:/tmp/

# 2. 在车机 SSH 中解压到 /opt/games/usr 并激活内存挂载（零根分区改动）
ssh root@<车机IP> '
  mkdir -p /opt/games/usr &&
  tar -xzf /tmp/plaidbox-infoz-cn-v2.6.tar.gz -C /opt/games/usr &&
  rm -f /tmp/plaidbox-infoz-cn-v2.6.tar.gz &&
  /bin/bash /opt/games/usr/appstore/bin/plaidbox-boot-hook.sh &&
  /bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh reload-ui
'
```

### 3.2 上传并激活（方式 B：使用宿主机 CLI `appstore_cli.py`）

```bash
# 一键推送发布包到实车并激活（默认端口 22，可按需指定密钥）
TESLA_SSH_HOST=root@<车机IP> TESLA_SSH_PORT=22 TESLA_SSH_KEY=~/.ssh/id_ed25519 \
  ./2026/scripts/appstore_cli.py deploy-bundle --reload

# 查看实车运行状态、P 档联锁与活跃内存挂载
TESLA_SSH_HOST=root@<车机IP> TESLA_SSH_PORT=22 \
  ./2026/scripts/appstore_cli.py status
```

### 3.3 车机触屏操作
1. 点击底部应用启动器（`...`），打开蓝色图标 **「应用商店」**。
2. 确认顶部两盏状态灯均为绿色：
   - `● WS :9010 已连接`（原厂 `ChromiumWebAppAdapter` 车辆桥接正常）
   - `● 守护进程 :49509 在线 (免补丁)`（本地 `appstore-daemon` 通过 `setns(CLONE_NEWNET)` 成功接入）
3. 直接在触屏点击 **「安装」** 安装 `车辆状态仪表`（网页应用）或 `触控与帧率实验室`（原生 X11 应用），随后在 **P 档** 下点击右上角 **「刷新车机 UI」**。
4. 网页应用可在 **应用启动器** 中打开；原生应用可在 **游戏厅（Arcade）** 中打开并点击应用内红色 `Exit to Car UI` 按钮或车机顶栏关闭按钮优雅退出。

### 3.4 100% 瞬间回滚与 OTA 升级安全

- **不重启立即恢复 100% 原厂状态**：
  ```bash
  /bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh disable
  /bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh reload-ui
  ```
  验证：`mount | grep appstore` 输出为空，且 `/usr/tesla/UI/assets/web-apps`、`/usr/tesla/UI/assets/games.json`、`/etc/sandbox.d/vars`、`/opt/games/mnt/*`、`/etc/sv/*` 全部恢复为原厂只读文件。
- **直接重启车机（或双滚轮重启）**：因为所有挂载点均存在于内存 `/run/appstore` 中，**任何一次重启都会自动清空所有挂载，系统 100% 回到原厂出厂状态**，因此完全不会干扰官方 OTA 升级或造成变砖风险。
- **彻底清理持久文件**：
  ```bash
  /bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh uninstall-all
  ```

---

## 4. 自定义应用打包规范（如何打包你自己的 App 给商店安装）

### 4.1 网页应用包（`<vendor>.<app>.tar.gz`）
压缩包顶层包含单一目录 `<vendor>.<app>/`（必须仅含小写字母、连字符、单点分隔）：
- `webapp.json`（`"url": "http://127.0.0.1:49508/"`、`"showInLauncher": true`、`"allowedUrls"`）
- `config`（`CHROMIUM_CONFIG_X11_WINDOW_NAME="WebApp.<vendor>.<app>"`，`CHROMIUM_CONFIG_SANDBOX_PROFILE="chromium-nointernet"` 或联网 profile）
- `websocket.json`（可选：声明允许的 `:9010` 消息名）
- `icon.png`（256×256 PNG）
- `http/index.html`（及静态 JS/CSS/资源）

### 4.2 原生 X11/GLES 应用包（`<app_id>.tar.gz`）
压缩包顶层包含单一目录 `<app_id>/`：
- `manifest.json`：`{"id":"myapp","title":"My App","windowName":"MyApp","version":"1.0.0","enabledInDriveShiftState":false}`
- `bin/<app_id>`：标准 `x86-64` Linux ELF（推荐 `-march=x86-64 -mtune=generic`，最高符号 `<= GLIBC_2.34`，窗口标题读取 `$APPSTORE_WINDOW_NAME` / `$TIDK_WINDOW_NAME`，尺寸读取 `$TIDK_WINDOW_WIDTH` / `$TIDK_WINDOW_HEIGHT`）
- `art/<app_id>_{arcade_logo,logo,screenshot}.png`（游戏厅展示图）

通过 CLI 安装任意自定义 `.tar.gz` 包：
```bash
./2026/scripts/appstore_cli.py install ./my_custom_app.tar.gz --reload
```

---

## 5. 实车固化机制深度解析：`/opt` 数据持久性审计与官方 Researcher SSH 启动边界

在 Tesla INFOZ（MCU3）上，“固化”拆为 **「数据/应用的磁盘持久化」** 与 **「冷开机自动挂载触发」** 两个独立层面。以下结论均基于对 `2025.45.32.1` 实车固件镜像的全盘逆向与脚本审计。

### 5.1 写在 `/opt/games/usr` 下，重启或 OTA 会不会丢数据？（固件级审计：**不会丢**）

首先区分 `/opt` 底下不同子目录的真实存储介质（来自固件 `/etc/fstab`）：

| 目录路径 | 底层设备 / 类型 | 挂载标志 | 断电/重启后 | 系统 OTA 后 |
| :--- | :--- | :--- | :--- | :--- |
| `/opt`、`/opt/media-webapp`、`/opt/tesla-wmpf`、`/opt/baidu`、`/opt/aispeech` | 只读根分区 `/`（`SquashFS` + `dm-verity`） | `ro` | 不变（不可写） | 随 A/B 根分区切换更新 |
| `/opt/games/run`、`/opt/games/mnt/webapps` | 内存盘 `tmpfs` | `rw,nosymfollow,noexec` | **清空**（纯运行时缓存） | **清空** |
| **`/opt/games/usr`**（PlaidBox 主目录） | **`/dev/mapper/tlc-appsusr.crypt`（~4 GB 加密 NVMe `ext4`）** | `rw,nosymfollow,noexec,nosuid,nodev` | **永久保留** | **永久保留** |
| **`/opt/games/var`**（已装应用独立数据/缓存） | **`/dev/mapper/slc-appsvar.crypt`（~1 GB 加密 NVMe `ext4`）** | `rw,nosymfollow,noexec,nosuid,nodev` | **永久保留** | **永久保留** |

> **`nosymfollow` 兼容验证**：实车 `/opt/games/usr` 带 `nosymfollow` 标志；`PlaidBox v2.6` 目录树与发布包内 **0 个符号链接、0 个 `._*` 残留**，全部采用普通目录与文件拷贝，完全不受 `nosymfollow` 影响。

我们对全固件 `/etc`、`/sbin`、`/usr/sbin`、`/usr/bin`、`/usr/local/bin` 检索了所有涉及 `/opt/games/usr` 的清理与配额脚本：
- **`/sbin/clean-disk`**：磁盘低空间清理仅针对白名单 `ALLOWED_DIRS` 中的可丢弃缓存（`/opt/games/usr/tcpdump`、`/opt/games/usr/streamcache`），**绝不会碰 `/opt/games/usr/appstore`**。
- **`/usr/local/bin/update-cleanup-tasks`**：OTA 升级后清理仅删除临时下载残留（`iris-cache.ssq.*`、`*.download*`、`*.reconstituted`、`patch`、`staging/*.download*`），**绝不会碰 `/opt/games/usr/appstore`**；且 OTA 本身只切换 A/B 只读根分区 `/`，持久数据分区 `tlc-appsusr.crypt` 原封不动。
- **`/etc/quota-rules.d/*`**：仅对 `/home` 下的更新器用户设置配额，不涉及 `/opt/games/usr`。
- **全固件唯一会清空 `/opt/games/usr/appstore` 的脚本**：`/usr/bin/factory-reset.sh` 第 69 行（`find /opt/games/usr -mindepth 1 -maxdepth 1 ! -path /opt/games/usr/breakout-overlays ! -name \*.ssq -exec rm -rf {} \;`）——**仅在车主手动点击车机「恢复出厂设置（Factory Reset）」时才会触发**。

### 5.2 实车冷开机启动边界（以 Tesla 官方 Researcher Root-Access SSH 车为例）

通过特斯拉官方安全研究项目开通的 SSH，在固件 `/etc/ssh/sshd_config_prod`（第 69–72 行）中由 `Match Address 192.168.90.200` + `ssh_ca_researcher_access_prod.pub` + `/sbin/authorized_researchers`（校验 `/var/etc/researcher_id` 与 `/bin/amd-id`）授权登录。在这类**量产熔断硬件 + 官方 SSH** 的实车上，**不借助外部设备或硬改芯片无法实现“纯车内冷开机自动挂载”**，也无法通过改写 `/opt` 下原车应用做成“点图标激活钩子”，原因如下：

1. **三道系统级冷开机锁定**：
   - **只读根分区 `dm-verity`**：所有 `runit` 启动脚本（`/etc/runit/1`、`/etc/sv/*`）均在签名 SquashFS `/` 中，修改任意字节都会导致校验失败并触发 A/B 回退；且量产镜像内 `/usr/bin/is-demoted` 硬编码 `exit 1`，未签名覆盖加载器 `/sbin/run-overlay` 与 `/sbin/run-signed-overlay` 均已从量产包中移除，原厂未内置 `crond` 或 `/var` 开机脚本钩子。
   - **内核 `XPin` 执行钉扎 LSM**：`/etc/runit/1` 在挂载 `/var` 之前即开启 `/usr/bin/xpin enforce`，内核直接拒绝从非 `dm-verity` 分区（`/var`、`/opt/games/usr`、`/run`）执行 ELF 或脚本，除非祖先进程命中 `/etc/exceptions.xpin` 的 `inherit` 白名单（例如 **`inherit /usr/sbin/sshd`**）。
     - **重大利好**：通过官方 `sshd` 激活 PlaidBox 时，`appstore-daemon`、`plaidbox-statusbar` 与 `L4` 伴生服务（如 `zerotier.one`）全部**自动继承 `sshd` 的 XPin 豁免权**，实车畅通无阻；所有纯 Chromium WebApp 均由原厂 `tesla-chromium` 渲染，天然合法放行，且已彻底退役原生 X11 游戏槽位包。
   - **Researcher CA 仅认外部诊断 IP**：`/etc/ssh/sshd_config_prod` 中 `ssh_ca_researcher_access_prod.pub` 仅匹配来源地址 `192.168.90.200`，连本机 `127.0.0.1` 回环都不生效。
2. **为何不能改 `/opt` 原有应用做“点一下激活”的钩子**：
   - `/opt/media-webapp`、`/opt/tesla-wmpf` 等原车应用全部位于只读 SquashFS `/` 分区，不可写入。
   - 可写的 `/opt/games/usr/*.ssq` 游戏镜像由 `/usr/bin/game-loader --load` 强制使用 `/opt/games/keys/verity-games-prod.pub` 验签，改动任意字节即拒绝挂载。
   - 即使应用进程启动，原厂 `/etc/sv/<app>/run` 也将其隔离在 `RunSandbox`（`minijail0` + `chroot` + 低权限非 root UID + `Kafel` Seccomp）中，没有宿主机 `UID 0`、`mount --bind` 与 `setns()` 权限，无法激活商店挂载层。

### 5.3 不挂任何外置硬件的实车最简使用方式

- **日常锁车/过夜无需任何操作（S3 内存挂起）**：MCU3 平时锁车休眠是 **S3 Suspend-to-RAM**，内核不重启、`/run/appstore` 内存挂载与 `appstore-daemon` 持续存活，激活一次可连续使用数周直到下一次系统 OTA，上车直接点击屏幕 `PlaidBox` 图标即可使用。
- **仅在双滚轮硬重启或 OTA 升级重启后（3 秒一键恢复）**：所有应用、源配置与存档均完好保存在 `/opt/games/usr/appstore/`；在常用的笔记本或手机 SSH 快捷指令中通过 `192.168.90.200` 执行一行命令即可满血恢复（同时自动继承 `sshd` XPin 豁免权并经过双层防变砖安全阀）：
  ```bash
  /bin/bash /opt/games/usr/appstore/bin/plaidbox-boot-hook.sh && sv restart qtcar
  ```
- **如需冷重启也完全无人值守**：可在车载以太网诊断口接入固定 IP `192.168.90.200` 的便携路由 / 树莓派伴侣节点，探测到冷重启后自动 SSH 触发上述命令；若实车拥有持久化 Root 通道（如 Modchip / 工程降级板），只需在对应开机脚本末尾追加一行 `/bin/bash /opt/games/usr/appstore/bin/plaidbox-boot-hook.sh &` 即可实现零补丁开机自启。

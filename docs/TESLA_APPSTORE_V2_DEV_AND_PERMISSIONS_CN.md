# PlaidBox（Tesla INFOZ 第三方应用商店 v2.5）：多形态生态、多版本分流、P0 并发与内网防劫持加固指南

> **架构原则**：在保持 **100% 零根分区补丁（Zero SquashFS Write）、零二进制修改（Zero Binary Patch）、仅 2 条纯 WebApp 内存挂载一键可逆回滚** 的前提下，全面聚焦 **多形态纯 Chromium + 无头插件生态（`surfaces` 任意组合：`dock` / `statusbar` / `switch`）+ 顶栏快捷开关中心 & 实时胶囊（`plaidbox-statusbar`）+ L4 Root 伴生后台服务**，非底栏插件免重启 `QtCar` 秒级热装，天然跨 AMD Ryzen（`infoz`）与 Intel Atom（`ice`）平台。

---

## 一、四级权限体系（L1 ~ L4）与能力清单

在 Tesla INFOZ 车机上，普通 `minijail0 + Kafel` 沙箱会拦掉 `socket`、`clone3`、`epoll_pwait2`、`/media` 访问等大量系统调用，导致 Go / Rust / SDL2 / 模拟器或车机诊断工具直接闪退。

v2.3 控制器（[appstore-ctl.sh](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/realcar-appstore/releases/2.3.0/bin/appstore-ctl.sh)）、纯 C11 守护进程（[appstore_daemon.c](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/src/appstore_daemon.c)）与顶栏多胶囊/快捷开关守护进程（[plaidbox_statusbar.c](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/src/plaidbox_statusbar.c)）内置了 **L1 ~ L4 四级纯 Chromium & 无头插件混合执行引擎**（自 v2.2 起已正式退役第三方原生 X11 游戏槽位包）；车主可在安装抽屉或“已装”页随时升降任意应用的权限等级：

| 权限等级 | 网页应用（WebApp）执行环境 | 典型适用场景 |
| :--- | :--- | :--- |
| **`L1` 断网严格沙箱** | `chromium-nointernet` 断网沙箱，无 Host Bridge 令牌 | 纯离线小工具、不可信未签名第三方源（默认落位） |
| **`L2` 增强联网/车载桥接** | 切换至联网 `chromium` 沙箱 + `:9010` 车辆 WebSocket 信号 | 影音/地图网页、车辆状态仪表（`carinfo.dash`）、在线工具 |
| **`L3` 总线/U盘只读 + 顶栏胶囊** | 同 `L2` + 签发 `TeslaAppStoreBridge` 令牌，开放 `vehicle.dv_read`、`/media` & `/opt/games/usr` 只读、本车软硬件画像与顶栏 `StatusBar API` | 硬件与画像监控（`bench.mon`）、哨兵 U 盘视频浏览器（`sentry.viewer`） |
| **`L4` 满血 Root 宿主特权** | 同 `L3` + **开放 `/api/v2/bridge/exec`（UID 0 执行命令或自带 `backend/helper.sh`）** + **自动拉起 `service/run` 伴生后台常驻服务** + 顶栏胶囊交互面板 | **ZeroTier 异地虚拟局域网（`zerotier.one`）**、满血车机终端（`root.cockpit`）、CAN/总线诊断、内网穿透与外接硬件驱动 |

### 细粒度能力声明字段（`tpkg.json` 的 `permissions[]`）

- `net.internet`：允许外网与局域网通信（WebApp 切入 `chromium` 命名空间，Daemon 通过 `setns(CLONE_NEWNET)` 同时向 `chromium-nointernet` 与 `chromium` 两个命名空间暴露 `127.0.0.1:49509`）。
- `vehicle.bridge_9010`：订阅原厂 `ws://localhost:9010` 车辆事件（昼夜模式、档位、语言、方向盘滚轮等）。
- `vehicle.dv_read`：允许通过 Host Bridge 调用宿主机 `/usr/local/bin/get-local-dv` 读取全量车辆 DataValue。
- `fs.usb_media` / `fs.persistent_rw`：访问 `/media`（外接 U 盘/哨兵记录）与 `/opt/games/usr`（大容量持久化存储）。
- `host.root_exec`（仅 `L4`）：允许通过 `window.TeslaAppStoreBridge.execHost()` 在宿主机以 `UID 0` 执行诊断命令或应用自带的 `backend/helper.sh`。
- `host.companion_service`（仅 `L4`）：自动将应用包内 `service/run` 复制到具备 `exec` 权限的 `/run/appstore/services/<app_id>/` 并以后台守护进程常驻运行（卸载应用或执行 `appstore-ctl.sh disable` 时自动全部停止清理）。
- `drive.allow_in_drive`：允许在 `D` 档行车期间保持窗口前台显示。

> **安全底线**：即使在 `L4` 满血 Root 模式下，根分区 `/` 仍为只读 SquashFS，刷新车机 UI 仍受 **P 驻车档联锁** 保护，且执行 `appstore-ctl.sh disable` 或重启车机后所有挂载与伴生服务 100% 清零恢复原厂状态。

---

## 二、4 条命令自制高权限应用并发布为自定义第三方源

使用本仓库自带的零依赖开发者工具 [tesla_app_sdk.py](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/sdk/tesla_app_sdk.py)（仅需 Python 3 标准库 + `openssl`）：

### 第 1 步：生成你的第三方软件源 ECDSA P-256 签名密钥

```bash
./2026/sdk/tesla_app_sdk.py keygen -o ./my-keys --name myrepo
# 输出：
#   Private key : ./my-keys/myrepo.key  （仅留在你电脑上签名用，绝不上传！）
#   Public key  : ./my-keys/myrepo.pub
#   SHA-256 FP  : <64位指纹>（车机首次添加源时自动 TOFU 钉扎防劫持）
```

### 第 2 步：一键初始化你想要的应用模板（3 种形态任选）

#### 形态 A：L4 满血混合网页应用（最推荐：HTML5 写界面 + Root 宿主机桥接 + 伴生后台服务）

```bash
./2026/sdk/tesla_app_sdk.py init-webapp mydev.tool \
  -o ./workspace \
  --title-ascii "Dev Tool" \
  --name-zh "我的满血车机工具" \
  --level L4 \
  --allow-in-drive
```

> **三条车机硬约束（SDK 已自动校验/归一化）**：
> 1. WebApp 的 `app_id` 必须严格符合 `<vendor>.<app>`（**仅限小写字母与连字符 `-`，不能含数字或下划线**，受原厂 `/etc/sandbox/sandbox.bash:167` 正则限制）。
> 2. `webapp.json` 的 `title` 必须为纯 ASCII（原厂 Qt4 按 Latin-1 解析图标名）；中文名写在 `tpkg.json` 的 `name` 和 `http/index.html` 中。
> 3. **原厂底栏图标安全边距规范**：特斯拉原厂 `1920×1200` 图标（如 `icon_bluetooth.png`）为 `160×160` RGBA PNG，但有效圆角主体仅占居中 **`80×80 ~ 82×82`**（四周各留 **25% 透明安全边距**）。开发者直接放入普通满铺方形图标即可，`tesla_app_sdk.py pack` 会自动保留原满铺图作为 `store_icon.png`（商店卡片用），并将 `icon.png` 自动归一化为 `160×160`（居中 `82×82` 抗锯齿圆角主体），保证底栏与启动器图标和原车应用 1:1 齐平。

在你的 `http/index.html` 中引入商店自动注入的 `./appstore-bridge.js`，即可直接调用宿主机高权限能力：

```html
<script src="./appstore-bridge.js"></script>
<script>
  // 1. 查看授权等级、CPU/内存与伴生服务心跳
  const info = await window.TeslaAppStoreBridge.getSystemInfo();

  // 2. 读取实车全量 DataValue 信号（需 L3/L4）
  const dv = await window.TeslaAppStoreBridge.readDataValues([
    'VAPI_gear', 'GUI_locale', 'VAPI_countryCode', 'GUI_temperatureUnits'
  ]);

  // 3. 浏览外接 U 盘 /media 或 /opt/games/usr 目录（需 L3/L4）
  const files = await window.TeslaAppStoreBridge.listFiles('/media');

  // 4. 以 UID 0 (root) 执行命令或运行你打包在 backend/helper.sh 里的后端逻辑（需 L4）
  const res1 = await window.TeslaAppStoreBridge.execHost('id && df -h /opt/games/usr');
  const res2 = await window.TeslaAppStoreBridge.execHost(null, 'my-helper-arg');
</script>
```

#### 形态 B：L3 / L4 原生 X11 应用（C / C++ / Go / Rust / SDL2 / 模拟器）

```bash
./2026/sdk/tesla_app_sdk.py init-native mygame \
  -o ./workspace \
  --title-ascii "MyGame" \
  --name-zh "我的原生工具" \
  --level L4
# 将编译好的 Linux x86_64 ELF（推荐 -march=x86-64，最高符号 <= GLIBC_2.34）放入 ./workspace/mygame/bin/mygame
```

#### 形态 C：纯 L4 宿主机后台常驻服务（无界面，例如内网穿透 / 遥测转发 / 局域网媒体服务）

```bash
./2026/sdk/tesla_app_sdk.py init-service mytunnel \
  -o ./workspace \
  --name-zh "车机后台穿透服务"
# 编辑 ./workspace/mytunnel/service/run（可为 bash 脚本或 x86_64 ELF 二进制）
```

### 第 3 步：校验并打包为 `.tpkg.tar.gz`

```bash
./2026/sdk/tesla_app_sdk.py pack ./workspace/mydev.tool -o ./my-pkgs
```

### 第 4 步：一键生成并签名静态软件源目录

```bash
./2026/sdk/tesla_app_sdk.py repo-build ./my-pkgs \
  -o ./public-repo \
  --repo-id my-community \
  --repo-name "我的极客软件源" \
  --maintainer "MyName" \
  --base-url "https://your-user.github.io/tesla-repo" \
  --sign-key ./my-keys/myrepo.key
```

将 `./public-repo/` 推送到 **GitHub Pages、Cloudflare R2、阿里云 OSS，或局域网电脑 `python3 -m http.server 8080`**，然后在车机商店左侧点击 **「源库」 -> 开启 120 秒手机扫码配对（LAN Drop）**，手机扫码把 `https://.../index.json` 推送到车机确认，即可完成订阅、TOFU 公钥验签并一键安装！

---

## 三、实车部署、热自升级与一键回滚命令速查

发布包位于：[plaidbox-infoz-cn-v2.5.tar.gz](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/dist/plaidbox-infoz-cn-v2.5.tar.gz)（`844 KB`，含 `2.5.0` 完整运行时、官方源与极客源离线签名包镜像及全部 P0 安全加固，纯 `x86-64`、`max GLIBC=2.34`、`bad_simd=0`、`keys=0`、`symlinks=0`）。

```bash
# 1. 部署 v2.5.0 到实车或本地 QEMU（自动激活零补丁内存挂载并重启 QtCar）
./2026/scripts/appstore_cli.py deploy-bundle --reload

# 2. 命令行订阅自定义第三方源 / 安装 L4 应用 / 触发热自升级 / 回滚
./2026/scripts/appstore_cli.py add-source "https://your-site/repo/index.json"
./2026/scripts/appstore_cli.py install root.cockpit --source geek-community --level L4 --reload
./2026/scripts/appstore_cli.py self-update
./2026/scripts/appstore_cli.py rollback

# 3. 100% 恢复原厂（清空全部内存挂载与伴生后台服务）
./2026/scripts/appstore_cli.py disable --reload
```

---

## 四、v2.1 新增特性：防变砖安全阀、异步下载测速、应用日志与缓存清理

### 1. 开机自动激活 + 双层物理防变砖安全阀

PlaidBox v2.1 提供独立的免补丁实车开机入口脚本 [plaidbox-boot-hook.sh](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/realcar-appstore/bin/plaidbox-boot-hook.sh)（内部调用 `appstore-ctl.sh boot-enable`），严格遵循**“先判安全阀、再计数落盘、最后才挂载”**的防变砖设计：

- **安全阀 #1 · 连续启动异常自动熔断（`2/2`）**：
  - 每次 `boot-enable` 在挂载任何 RAM Overlay 之前，先把 `/opt/games/usr/appstore/state/autostart.json` 中的 `crash_count` 加 `1` 并 `sync` 落盘。
  - 挂载完成后，后台启动 **20 秒健康自检看门狗**（`confirm-boot-healthy`）；确认 `:49509/api/v2/status` 返回 `ok: true` 且 `Xorg`/`QtCar` 存活后，自动将 `crash_count` 归零并标记 `boot_confirmed: true`。
  - 若连续 2 次开机未能通过 20 秒健康确认（例如未来 OTA 固件变动导致兼容异常），第 3 次开机会自动熔断（`safe_mode_tripped: true`），**零挂载跳过商店**，保证原厂车机 100% 正常进系统。
- **安全阀 #2 · U 盘物理强制安全模式（`PLAIDBOX_SAFE_MODE`）**：
  - **实车应急救援步骤**：在电脑上往任意 FAT32/exFAT U 盘根目录创建一个空文件 `PLAIDBOX_SAFE_MODE`（或 `PLAIDBOX_SAFE_MODE.txt`，大小写不敏感），插入手套箱/中控 USB 口后重启车机。
  - 控制器会自动扫描 Tesla `mounterd` 挂载路径（`/mnt/media/*`、`/media/*`、`/run/media/*`）以及尚未挂载的可移动块设备（只读探测 `/sys/block/sd*` 分区后立即卸载），一旦命中即刻跳过全部挂载，恢复 100% 原厂系统。
- **实车开机自启接入方式**（无需改动只读 SquashFS）：
  ```bash
  # 在你的实车持久化开机钩子（如 @reboot / rc.local / 自定义脚本）中执行：
  /bin/bash /opt/games/usr/appstore/bin/plaidbox-boot-hook.sh

  # 应急解除熔断并强制恢复挂载：
  /bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh enable --force
  ```
- **车屏管理界面**：点击左侧导航栏 **「安全阀」** 盾牌按钮，可实时查看开关状态、`crash_count / max_crashes` 熔断计数、U 盘安全阀检测状态并一键重置计数。
- **API 端点**：`GET /api/v2/autostart`、`POST /api/v2/autostart/set`（支持 `enabled`、`max_crashes`、`reset_breaker`）。

### 2. 大包异步下载实时进度条与网速（KB/s · MB/s）

- **API 端点**：
  - `POST /api/v2/jobs/install`：立即完成 Source-Pinning 防劫持校验并拉起后台下载工作进程（`<50ms` 返回 `{ok: true, job_id, app_id}`；可选 `rate_limit` 用于限速调试）。
  - `GET /api/v2/jobs`：返回 `/run/appstore/jobs/*.json` 实时任务列表（含 `phase`、`phase_label`、`percent`、`downloaded_bytes`、`total_bytes`、`speed_bps`、`speed_human`、`done`、`ok`、`message`；已完成任务 120 秒后自动清理）。
- **前端体验**：安装点击后，商店 Bento 卡片与右侧抽屉同步以 `250ms` 轮询渲染渐变进度条，实时展示 `正在下载 (KB/KB) · 百分比 · 实时网速 -> SHA-256 校验中 (92%) -> 解压并挂载应用 (96%) -> 安装完成 (100%)`；断网时自动无缝回退至离线内置验签镜像包。

### 3. 车屏内置「应用运行日志查看器 & 重启伴生服务 & 一键清理应用数据」

在任意已安装应用的右侧抽屉中，新增 **「运行诊断、日志与数据管理」** 面板：

- `POST /api/v2/apps/logs`：聚合展示应用持久化缓存占用（`data_size_kb`）、L4 伴生服务运行状态与 PID / 心跳、`/var/log/appstore-svc-<app_id>.log`、原生应用槽位日志及 WebApp 进程状态。
- `POST /api/v2/apps/clear-logs`：一键清空应用伴生服务日志。
- `POST /api/v2/apps/restart-service`：免重启车机 UI，在线热重启 L4 伴生后台服务并返回新 PID。
- `POST /api/v2/apps/clear-data`：仅清理 `/opt/games/var/WebApp.<app_id>`（或原生应用 `/opt/games/var/<slot>`）下的缓存与配置数据并返回释放字节数（`freed_kb`）；内置安全防呆，**拒绝清理商店自身 `appstore.hub`（HTTP 403）**。

---

## 五、实车 `/opt/games/usr` 持久性保障与官方 Researcher SSH 运行说明

- **数据与已装应用跨重启、跨 OTA 永久保留**：`/opt/games/usr`（`/dev/mapper/tlc-appsusr.crypt`，约 4 GB 加密 NVMe `ext4`）与 `/opt/games/var`（`/dev/mapper/slc-appsvar.crypt`，约 1 GB）均为实车物理持久化分区（PlaidBox 目录内零符号链接，100% 兼容 `nosymfollow`）。全固件清理脚本审计确认，`/sbin/clean-disk`、`/usr/local/bin/update-cleanup-tasks` 及 `/etc/quota-rules.d/*` **均不会删除 `/opt/games/usr/appstore`**，仅车主手动执行车机「恢复出厂设置」（`/usr/bin/factory-reset.sh`）才会清空该目录。
- **官方 Researcher SSH 车的内核 `XPin` 与运行特点**：
  - 实车通过官方 `sshd`（`192.168.90.200`）激活 PlaidBox 时，`appstore-daemon` 与 L4 伴生服务天然继承 `/etc/exceptions.xpin` 中 `inherit /usr/sbin/sshd` 的执行豁免权；原生 X11 槽位中 `/etc/exceptions.xpin` 已原生放行 `teardrop` 与 `lime`。
  - 日常锁车休眠（S3 Suspend-to-RAM）不断电、挂载常驻不掉；仅在双滚轮硬重启或 OTA 重启后，通过官方 SSH 执行一次 `/bin/bash /opt/games/usr/appstore/bin/plaidbox-boot-hook.sh && sv restart qtcar` 即可 3 秒完整恢复。
- 关于为何量产熔断车无法用 `/sbin/run-overlay` 或改造 `/opt` 原车应用自启的完整固件逆向证据，详见 [TESLA_REAL_CAR_APPSTORE_GUIDE_CN.md](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/docs/TESLA_REAL_CAR_APPSTORE_GUIDE_CN.md) 第 5 节。

---

## 六、v2.2 重大升级：纯 Chromium 生态、系统顶栏胶囊（ZeroTier）与多车型/固件兼容审计

### 1. 彻底退役第三方原生 X11 槽位包（极简 2 条内存挂载）

- 取消 `games.json`、`/etc/sv/<slot>/{run,finish}`、`/opt/games/mnt/<slot>` 与游戏图标目录挂载，车机侧仅保留 **2 条零补丁内存挂载**：`/usr/tesla/UI/assets/web-apps` 与 `/etc/sandbox.d/vars`。
- `tesla_app_sdk.py` 与 `appstore-ctl.sh` 均已拒绝新安装 `type == "native"` 包，并用纯 Chromium `L3` 版硬件与画像监控应用 **`bench.mon v2.0.0`** 替代原原生演示应用。
- **跨处理器天然免疫**：纯 WebApp 运行在车机原厂自带的 `tesla-chromium` 中，天然跨越 **AMD Ryzen（`infoz`）与 Intel Atom（`ice`）**；若 `L4` 伴生服务携带自编译 ELF 二进制，`tesla_app_sdk.py pack` 会通过 `objdump` 自动扫描 **AVX2 / FMA / BMI2** 指令并在检测到时给出跨平台告警（避免在不支持 AVX2 的 Intel Atom 上触发 `SIGILL`）。

### 2. 方案 1：系统顶部状态栏实时胶囊守护进程（`plaidbox-statusbar v2.2.2`）与 `zerotier.one v1.1.0`

- **架构原理**：纯 C11 + `libX11` + `evdev` 守护进程 [plaidbox_statusbar.c](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/src/plaidbox_statusbar.c)（`~47 KB`、`max_GLIBC = 2.34`、`bad_simd = 0`）：
  - **零补丁合成白名单**：窗口设置 `WM_NAME = "TeslaTest"`，天然命中实车原厂 `/etc/compton/center-display.conf` 合成白名单。
  - **原厂级矢量排版与零溢出**：运行时 `dlopen` 实车自带 `/usr/lib/libcairo.so.2`，自动调用 Tesla 原厂 **`Universal Sans` + `Noto Sans CJK SC`** 抗锯齿矢量字体渲染中英文，绘制前通过 `cairo_text_extents` 精确测量像素宽并按 UTF-8 字符边界自动省略截断，杜绝任何文字溢出。
  - **原生状态栏动态碰撞避让（防遮挡位置箭头/隐私横幅）**：通过 `dlopen` 加载 `/usr/lib/libXcomposite.so.1`（实车读取 `QtCar` 离屏窗口缓冲，台架回退扫描根窗口），每 `350ms` 扫描 `x = 750..1780` 顶部状态栏区域：
    - 当原车出现手机访问位置箭头（`➤`）、`XX访问了位置` 隐私提示、驾驶员档案或分屏导致时间/温度左移时，胶囊会在保留 `±18px` 安全边距后**自动右移至最近空闲区**；
    - 极端拥挤时自动降级为极简短标（`compact`）→ 纯圆点（`dot_only`）→ 临时隐身避让，横幅消失后平滑归位；
    - 实车 XComposite 模式下直接复制底层原车顶栏像素作画布，实现 `frameless`（原生无边框融合）与半透明胶囊的像素级贴合。
  - **触屏弹窗内置 16 进制键盘**：直接监听 `/dev/input/touch`，点击顶栏胶囊弹出 `376×228` 快捷卡片（`[暂停/启动组网]`、`[修改网络 ID]`、`[关闭]`），点击 `[修改网络 ID]` 即刻原地展开 `376×368` **车载触屏 16 进制键盘**，无需离开当前导航页即可修改并加入新的 16 位 ZeroTier 网络。
- **完整可自定义样式 Schema**（`/run/appstore/statusbar/<app_id>.json` 与 `TeslaAppStoreBridge.setStatusBar(...)`）：
  - `theme`：`auto`（原车日/夜自适应）| `frameless`（原生无边框融合）| `dark_glass` | `light_glass` | `cyber_tint`
  - `display_mode`：`full`（前缀+IP）| `ip_only` | `compact`（仅前缀）| `dot_only`（隐身纯圆点）
  - `label`（支持中文/英文前缀，如 `"ZT"` / `"家里内网"`）、`dot`（`green`/`blue`/`cyan`/`amber`/`purple`/`red`/`#RRGGBB`）、`bg_color`/`text_color`/`border_color`、`radius`（`2..17`）、`show_dot`、`anchor`（`auto_left` / `auto_right`）。
- **首发旗舰应用 `zerotier.one v1.1.0`（`L4`）**：
  - 应用内自带 **「触屏 16 进制键盘 + 常用网络收藏夹」** 与 **「顶栏胶囊样式工作台」**（修改后 `< 0.5s` 实时同步到屏幕顶部状态栏）；实车检测到内置 `/dev/net/tun` + `zerotier-one` 自动拉起真实虚拟局域网并配置可逆 `iptables`，QEMU 台架自动进入透明仿真预览模式。

### 3. 开源软件源多车型 / 固件版本兼容性声明与 `repo-report` 审计报告

- 每个应用的 `tpkg.json` 可声明轻量级 `compatibility` 字段（`platforms`、`fw_min`、`fw_max`、`min_chromium`、`vehicles`、`orientations`）。
- 车机端 `appstore-ctl.sh` 自动探测本车硬件与系统画像（`platform`、`firmware_version`、`chromium_major`、`glibc_version`、`vehicle_model`、`screen_orientation`、`region`），展示于商店顶栏，并在应用抽屉输出逐项核对清单；对不匹配应用默认返回 **HTTP `409`** 拦截，勾选“强制尝试安装（`force_compat: true`）”后方可放行。
- 商店「特权SDK」页内置 **「开源软件源多车型/固件兼容模拟台」**（调用 `POST /api/v2/debug/mock-profile`），可一键模拟老款 **Intel Atom（`ice` · 竖屏 Model S · `v2023.44.30`）** 实时验证跨车型/跨版本告警与拦截效果。
- **一键生成开源软件源审计报告**：
  ```bash
  ./2026/sdk/tesla_app_sdk.py repo-report \
    ./2026/repos/official-v2/index.json \
    ./2026/repos/geek-community-v2/index.json \
    -o ./2026/docs/REPO_COMPATIBILITY_REPORT_CN.md \
    --json ./2026/docs/repo-compatibility-report.json
  ```
  完整审计报告见 [REPO_COMPATIBILITY_REPORT_CN.md](file:///Users/chenjiahao/Downloads/Tesla_OS_On_QEMU/2026/docs/REPO_COMPATIBILITY_REPORT_CN.md)。

---

## 七、v2.3 重大升级：多形态自由组合（`surfaces`）、零重载无头插件与顶栏快捷开关中心

### 1. 多形态挂载表面（`surfaces`）任意组合与零重载安装

为了避免仅有单个开关或单个状态栏微件的工具在底栏/应用启动器里产生无意义的“空壳图标”，`PlaidBox v2.3` 在 `tpkg.json` 引入声明式 **`surfaces`** 字段（取值可为 `["dock", "statusbar", "switch"]` 的**任意非空子集**）：

| 形态组合 | 底栏图标 | 顶栏胶囊 | 开关中心 / 开关台 | 安装/卸载是否需重启 `QtCar` | 典型应用示例 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| `["dock"]` | ✅ | — | — | 是（P 档刷 UI） | `carinfo.dash`、`bench.mon`、`sentry.viewer` |
| `["statusbar"]` | **无（0 图标污染）** | ✅ | — | **否（`<0.5s` 秒级热装）** | **`sys.hud`**（顶栏实时算力与网速微胶囊） |
| `["switch"]` | **无（0 图标污染）** | — | ✅ | **否（`<0.5s` 秒级热装）** | **`ssh.keepalive`**（SSH 局域网调试保活开关） |
| `["statusbar", "switch"]` | **无（0 图标污染）** | ✅ | ✅ | **否（`<0.5s` 秒级热装）** | 轻量无头状态监控+一键开关组合插件 |
| `["dock", "switch"]` | ✅ | — | ✅ | 是 | **`root.cockpit v1.1.0`**（含伴生守护开关） |
| `["dock", "statusbar", "switch"]` | ✅ | ✅ | ✅ | 是 | **`zerotier.one v1.2.0`**（全形态满血示范） |

- **无头插件免重启机制**：当应用包不包含 `"dock"` 时，开发者**无需提供 `webapp.json` 或 `http/index.html`**，`appstore-ctl.sh` 会自动跳过 `/run/appstore/merged-webapps` 拷贝并在安装/卸载响应中返回 `needs_ui_reload: false`，同时立即拉起伴生服务并同步顶栏胶囊与开关状态，**全程无需重启 `QtCar`**。

### 2. 顶栏「PlaidBox 快捷开关中心」+ 商店「开关台」双入口

针对实车原厂「设置」左侧菜单写死在只读 `QtCar` 二进制中的客观限制，`PlaidBox v2.3` 采用 **100% 跨分辨率、OTA 防弹** 的双入口开关体验：

- **入口 1 · 屏幕顶部状态栏 `[≡ 开关 N/M]` 下拉控制中心**：
  - 由 `plaidbox-statusbar v2.3.0` 原生矢量渲染，常驻屏幕顶部状态栏空闲区（自带碰撞避让，自动与 `sys.hud`、`zerotier.one` 等胶囊横向拼排）。
  - 无论车主正在看全屏地图、听歌还是打开任意全屏 App，**1 次点击**顶栏 `[≡ 开关 N/M]` 即可弹出 `412px` 宽原生风格 **「PlaidBox 快捷开关中心」**，直接触控滑块开关任意已装插件的后台服务。
- **入口 2 · PlaidBox 商店左侧独立「开关台」标签页**：
  - 汇总展示全部声明了 `"switch"` 形态的插件、形态徽章（`仅开关` / `全形态` / `底栏+开关`）、实时副标题状态与一键拨动开关，与顶栏快捷开关中心双向实时同步。

### 3. 开发者 Switch API 与无头插件打包命令

- **运行时状态目录**：`/run/appstore/switches/<app_id>.json`（含 `app_id`、`title`、`subtitle`、`enabled`、`updated_at`）。
- **插件后端协议（`backend/helper.sh`）**：只需实现 `switch-status` 与 `switch-toggle [on|off|toggle]` 两个子命令并输出上述 JSON 即可接入顶栏控制中心与商店「开关台」。
- **Daemon HTTP API**：
  - `GET /api/v2/switches`：获取全部已装开关插件实时状态列表。
  - `POST /api/v2/switches/toggle`：JSON 入参 `{"app_id":"ssh.keepalive","action":"toggle"}`（`on` / `off` / `toggle`）。
- **SDK 打包命令**：
  ```bash
  # 打包纯状态栏微件（无需 webapp.json，支持 --surfaces 任意组合）
  ./2026/sdk/tesla_app_sdk.py pack ./2026/sdk-samples/sys.hud -o ./out

  # 打包纯开关无头插件
  ./2026/sdk/tesla_app_sdk.py pack ./2026/sdk-samples/ssh.keepalive -o ./out

  # 初始化新项目时显式声明多形态
  ./2026/sdk/tesla_app_sdk.py init-webapp mydev.plugin -o ./workspace \
    --title-ascii "My Plugin" --name-zh "我的多形态插件" --level L4 \
    --surfaces dock,statusbar,switch
  ```

---

## 八、v2.4 重大升级：严格 SemVer、同源多版本按车型自动选版、无损热升级与单应用一键回退

### 1. 严格 SemVer 版本比较与同源多版本按车型/固件自动分流

- **严格 SemVer（`ver_cmp > 0`）**：`appstore-ctl.sh` 与 `tesla_app_sdk.py` 统一支持标准语义化版本与预发布后缀（如 `1.3.0 > 1.3.0-beta > 1.2.0`），彻底避免手动侧载高版本测试包时出现误报“可更新”。
- **同源多版本共存（`tesla_app_sdk.py repo-build`）**：软件源的 `pkgs/` 目录支持同时存放同一 `app_id` 的多个发行版本（例如同时发布适配老款 Intel Atom / 竖屏 `2023.12+` 的 `root.cockpit v1.0.0` 与专供 AMD Ryzen `infoz` `2024.14+` 的 `root.cockpit v1.2.0`），`repo-build` 自动按 `(app_id ASC, SemVer DESC)` 排序并始终采用最高版本的图标。
- **车机端按软硬件画像自动优选**：`cmd_catalog_json` 按 `app_id` 聚合源内全部版本后，自动挑选**本车兼容的最高版本**作为默认安装/升级目标；若最新整体版本不兼容本车（例如 Intel MCU2 竖屏车机），会自动回退匹配兼容的最高版本并标记 `auto_pinned_for_compat: true`，同时在应用抽屉的「源内多版本列表」中保留全部版本供用户查看更新说明或手动指定 `target_version` 切换。

### 2. 无损热升级（数据/权限/令牌保留 + 伴生服务自动热重启）

- **零配置丢失**：升级仅替换程序目录 `/opt/games/usr/appstore/webapps/<app_id>`，持久化数据 `/opt/games/var/WebApp.<app_id>` 与 `/opt/games/var/Plugin.<app_id>` 100% 完整保留。
- **权限与 `bridge_token` 无缝沿用**：升级时默认沿用车主已授予的 `permission_level` 并**复用原有 `bridge_token`**，已打开的 WebApp 无需重新鉴权。
- **L4 伴生后台服务自动热重启**：升级替换代码前自动 `stop_service_one` 停止旧版后台守护，替换完毕后由 `cmd_sync` 拉起新版 `service/run`（新 PID 即时生效）。
- **智能免刷 UI**：对无头插件（`!has_dock`）或升级前后 `webapp.json`/`config`/`icon.png` 未发生变更的已装 WebApp，自动返回 `needs_ui_reload: false`，免重启 `QtCar` 即刻生效。

### 3. 一键全部更新、更新日志与单应用 N-1 一键回退

- **一键全部更新（`POST /api/v2/jobs/update-all`）**：商店左侧「已装」图标在有兼容新版本时自动亮起更新徽点，目录顶栏提供 **「一键全部更新 (N)」** 按钮，并发拉起全部兼容更新的异步下载进度条并保留各自授权等级。
- **单应用 N-1 自动备份与回退（`POST /api/v2/apps/rollback`）**：每次应用版本变更前自动将上一版代码与元数据备份至 `/opt/games/usr/appstore/rollbacks/<app_id>/`；在应用抽屉点击 **「回退至 vX.Y.Z」** 即可秒级无损降级并热重启伴生服务，同时完整保留用户数据与当前授权。

---

## 九、v2.5 P0 级稳定性与内网防劫持加固（并发互斥、自愈守护、生命周期回收与 5 层 LAN-Drop 安全体系）

### 1. 并发与守护进程加固（P0-1 ~ P0-4）

- **全局状态互斥锁（`flock`）**：`appstore-ctl.sh` 对全部状态变更与挂载同步持有 `/run/appstore/state.lock` 排他锁，所有临时文件统一使用 `.tmp.$$`，批量更新并发下载、串行落盘，杜绝丢记录竞态。
- **双守护单实例锁 + 看门狗自愈 + 生命周期钩子**：`appstore-daemon` 与 `plaidbox-statusbar` 各自持有内核级排他锁防双开；daemon 每 3 秒巡检顶栏并在崩溃后指数退避拉活；伴生服务以 `setsid` 独立进程组运行，停止/卸载前先触发 `on-stop` / `on-uninstall` 钩子再按 `-PGID` 彻底回收进程树。

---

## 十、v2.6 P1 精细化治理升级（全目录数据/缓存 GC、三态昼夜自动同步与顶栏胶囊隐私显隐）

### 1. 应用数据全目录治理与缓存 GC（P1-1）

- **全量数据目录识别**：`appstore-ctl.sh` 的 `list_app_data_dirs` 统一发现并统计应用的 `/opt/games/var/WebApp.<id>`、`/opt/games/var/Plugin.<id>` 与 `/opt/games/var/service-<id>` 全部持久化目录；「一键清理应用数据」会自动先暂停再重启对应 L4 伴生服务并清空全部目录。
- **卸载可选同步清除数据**：`POST /api/v2/apps/remove` 支持 `{"app_id":"...","wipe_data":true}`（CLI 支持 `app-remove <id> --wipe-data`），应用抽屉提供「卸载时同时清除应用数据、插件配置与日志」勾选项（默认保留数据，勾选则彻底擦除数据目录与伴生服务日志并返回释放容量）。
- **自动化包缓存裁剪与一键存储 GC**：每次安装成功后自动裁剪超额包缓存；新增 `GET /api/v2/storage` 与 `POST /api/v2/storage/gc`（默认清理 `cache/pkgs/*`、`staging/*`、macOS `._*` 残留、已卸载应用的孤儿回滚与除 `CUR_VER`/`PREV_VER` 外的历史商店版本，可选勾选清空全部回滚快照或已卸载 PlaidBox 应用遗留数据，并严格保护原厂内置 WebApp 数据目录）。

### 2. 车机日/夜模式自动同步与高对比度主题引擎（P1-2）

- **双源车机昼夜感知**：`plaidbox-statusbar` 每 350ms 采样 QtCar XComposite 离屏顶栏真实亮度（`luma > 135 => day`）并原子写入 `/run/appstore/ui_theme.json`；商店前端同时监听原厂 `:9010` `DayModeChanged` WebSocket 与 `/api/v2/status` 返回的 `ui_theme`，实现开屏即同步且无惧 `:9010` 延迟。
- **三态全局主题偏好（`POST /api/v2/prefs/set`）**：`$STATE_DIR/ui_prefs.json`（镜像至 `/run/appstore/ui_prefs.json`）支持 `theme_mode = "auto" | "day" | "night"`，同步驱动商店 WebUI、顶栏胶囊/下拉面板以及应用内 `window.TeslaAppStoreBridge.getTheme()`；同时全面加固日间模式下核验码 `.sas-badge`、URL 蓝字与告警红字对比度。

### 3. 顶栏胶囊隐私显隐开关与原生 X11 死代码彻底清理（P1-3）

- **三处零摩擦隐私显隐入口（`POST /api/v2/statusbar/visibility`）**：
  1. 轻触任意顶栏胶囊，点击弹出面板右上角 **「隐藏胶囊」** 按钮（乘客上车一键隐身 ZeroTier IP / CPU，后台服务不断网）；
  2. 点击顶栏 **「开关 X/Y」** 控制中心，在底部 **「顶栏胶囊隐私显隐」** 列表中轻触任意胶囊即可原地恢复显示或隐藏（若仅装纯顶栏胶囊且全部隐藏，顶栏自动保留 38px 极简滑块图标入口）；
  3. 商店左侧 **「开关台」** 顶部新增「顶栏状态胶囊与隐私显隐」专区，支持单胶囊显隐与「一键隐私隐藏全部胶囊 / 恢复全部显示」。
- **彻底清理历史废弃 X11 原生残留**：移除 `appstore-ctl.sh` 中的 `sync_native_apps`/`SLOTS_FILE`/`NATIVE_DIR`、`sdk/tesla_app_sdk.py` 的 `init-native`、废弃的 `tesla_native_app.c`/`touchlab_native_app.c` 与旧版 v1 `realcar-appstore/repo/`，实车发布包瘦身至 **`584 KB`**（`0` 私钥、`0` 软链、`0` `._*`、`0` 原生残留）。
- **双守护进程内核单实例锁 + 崩溃自愈 + `QtCar` 重绑**：`appstore-daemon` 与 `plaidbox-statusbar` 在 `main()` 入口分别使用 `flock(LOCK_EX | LOCK_NB)` 锁定 `/run/appstore/{daemon,statusbar}.lock`（`O_CLOEXEC`），杜绝双实例叠画；`appstore-daemon` 每 3 秒巡检顶栏锁并在崩溃时按退避策略自动拉起；`plaidbox-statusbar` 定期探测 `QtCar` 窗口有效性，重启 `QtCar` 后自动重绑 XComposite 离屏画布。
- **通用开关状态跨 `sync` / 重启持久化**：`installed.json` 持久化记录 `switch_enabled`，用户手动关闭后执行 `cmd_sync` 或重启激活绝不擅自重启该服务。
- **标准插件生命周期清理钩子与进程组彻底回收**：`L4` 伴生服务统一经 `setsid` 启动为独立进程组；升级、回退、卸载或 `disable` 前自动调用 `backend/helper.sh on-stop / on-uninstall`（或 `service/stop`），并向 `-PGID` 整棵进程树发信号回收，杜绝孤儿 `ping` / `zerotier-one` / `iptables` 残留。

### 2. 手机扫码局域网投送（LAN-Drop）与离线包 5 层内网防劫持体系（P0-5）

由于局域网私有 IP（如 `192.168.x.x`）无法签发公信 CA HTTPS 证书，PlaidBox 在纯 HTTP 局域网投送通道上构建了 **5 层纵深防劫持闭环**：

1. **会话层防抢占（IP 钉扎 + 单次待确认锁 + 自动关口）**：`:49510` 仅在开启扫码后开放 120 秒（128-bit 随机令牌）；首个扫码手机的 IP 自动绑定至该会话（同网段其他 IP 访问直接返回 `HTTP 403`）；一旦存在待确认项，立即拒绝二次上传覆盖（`HTTP 409`）；车屏确认接收后立刻自动关闭 `:49510`。
2. **传输层双屏防掉包核验码（纯 JS SHA-256 + 6 位 SAS 码）**：手机扫码页内置纯 JS SHA-256（不依赖 HTTPS-only 的 `crypto.subtle`），上传前在手机本地算出文件/URL 哈希与 6 位可读核验码（如 `A7F3-9C`）并随 `X-Client-SHA256` 发送；车机独立计算校验，若传输途中被中间人篡改立刻拦截销毁，同时在车屏醒目展示同一 6 位核验码供车主双屏肉眼核对。
3. **包级内嵌 ECDSA P-256 离线签名（`tesla_app_sdk.py pack --sign-key`）**：支持在单个 `.tpkg.tar.gz` 内嵌 `tpkg.manifest.json`（全文件哈希清单）+ `.sig` + `tpkg.pub`，车机完全离线即可通过 `openssl` 验签并自动溯源匹配 `official.pub`、已订阅源钉扎公钥或首次自签名 TOFU 钉扎。
4. **Source-Pinning & Key-Pinning 防身份冒充偷数据**：严禁离线包覆盖 `appstore.hub`/`appstore.core`；官方源命名空间应用只认 `official.pub` 签名；车机已装应用若带公钥指纹，离线升级包必须同一私钥签名才允许覆盖并继承 `/opt/games/var/` 隐私数据；未签名离线包默认强制锁死 `L1` 断网严格沙箱。
5. **解压前归档安全审计（防 Tar-Slip / 软链 / 解压炸弹）**：先用 `tar -tzvf` 逐条拦截符号链接、硬链接、特殊设备文件、绝对路径与 `..` 路径穿越，并核验解压总体积（`<= 96 MB`）与 `/opt/games/usr` 剩余空间余量（`>= 64 MB`）。

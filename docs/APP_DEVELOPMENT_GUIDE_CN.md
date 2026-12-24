# PlaidBox 车机软件开发完全指南

> [!IMPORTANT]
> ### 合规前提：Tesla Root Access Program 授权声明
> 开发与实机测试 PlaidBox 应用前，你**必须确保已通过特斯拉官方 Tesla Root Access Program 合法申请并获得了对应测试车辆的官方授权访问证书（Researcher / Developer Root Access Certificate）**。
>
> - PlaidBox 仅在合法授权环境中提供零根分区补丁（Zero Rootfs Patch）的纯 Chromium 应用容器与权限桥接，不包含也不接受任何越狱、提权或安全机制绕过方案。
> - 严禁干扰车辆驾驶、转向、制动、动力与 Autopilot/FSD 控制域；严禁向只读根分区 `/` 写入任何文件。

---

## 目录

1. [架构概览与 3 种应用形态 (`surfaces`)](#1-架构概览与-3-种应用形态-surfaces)
2. [5 分钟创建你的第一个车机应用](#2-5-分钟创建你的第一个车机应用)
3. [应用包目录结构与 `tpkg.json` 完整规范](#3-应用包目录结构与-tpkgjson-完整规范)
4. [`L1 ~ L4` 四级权限沙箱与细粒度能力](#4-l1--l4-四级权限沙箱与细粒度能力)
5. [前端 API：原厂 `:9010` 总线与 `TeslaAppStoreBridge`](#5-前端-api原厂-9010-总线与-teslaappstorebridge)
6. [顶栏微胶囊 (`StatusBar`) 与快捷开关中心 (`Switch`) 开发协议](#6-顶栏微胶囊-statusbar-与快捷开关中心-switch-开发协议)
7. [实车底层四大避坑铁律（必读）](#7-实车底层四大避坑铁律必读)
8. [打包、签名、侧载调试与日志排错](#8-打包签名侧载调试与日志排错)

---

## 1. 架构概览与 3 种应用形态 (`surfaces`)

PlaidBox 已全面采用 **纯 Chromium WebApp + 无头插件 + L4 宿主机伴生守护进程** 架构（零原生 X11 槽位污染，仅 2 条可逆内存挂载），天然跨 **AMD Ryzen (`infoz`)** 与 **Intel Atom (`ice`)** 车机运行。

在 `tpkg.json` 中通过 `surfaces` 字段自由声明应用的展示入口（支持 3 种形态任意非空组合）：

| 形态组合 (`surfaces`) | 底部启动器图标 | 屏幕顶栏微胶囊 | 顶栏快捷开关中心 | 安装/卸载是否需刷新 `QtCar` | 适用场景示例 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| `["dock"]` | ✅ | — | — | 是（P 档刷新 UI） | 车辆仪表盘、影音/地图网页、诊断前端（如 `sdk-samples/hello.vehicle`） |
| `["statusbar"]` | **无** | ✅ | — | **否（`<0.5s` 秒级热装）** | 纯顶栏监控微件（CPU/温度/网速/电耗） |
| `["switch"]` | **无** | — | ✅ | **否（`<0.5s` 秒级热装）** | 纯后台保活/开关类工具（0 图标污染） |
| `["statusbar", "switch"]` | **无** | ✅ | ✅ | **否（`<0.5s` 秒级热装）** | 顶栏状态指示 + 一键启停（如 `sdk-samples/hello.capsule`） |
| `["dock", "switch"]` | ✅ | — | ✅ | 是 | 带前端工作台的 L4 工具（文件管理、终端等） |
| `["dock", "statusbar", "switch"]` | ✅ | ✅ | ✅ | 是 | 全形态旗舰应用（工具箱、异地组网、无线投屏等） |

> **提示**：不包含 `"dock"` 的无头插件无需提供 `webapp.json` 和 `http/index.html`，商店会自动跳过 WebApp 合并拷贝并在 `<0.5s` 内热加载生效。

---

## 2. 5 分钟创建你的第一个车机应用

仓库内置零外部依赖的开发者工具 [`sdk/tesla_app_sdk.py`](../sdk/tesla_app_sdk.py)（仅需 Python 3 标准库 + `openssl`）：

```bash
# 1. 初始化一个带底栏图标的 L3 WebApp（支持读取车辆信号与 U 盘）
python3 sdk/tesla_app_sdk.py init-webapp mydev.dash \
  -o ./workspace \
  --title-ascii "My Dash" \
  --name-zh "我的车机仪表" \
  --summary "展示车辆实时信号与昼夜主题自适应" \
  --level L3 \
  --surfaces dock

# 或：初始化一个免重启 QtCar 的 L4 顶栏胶囊 + 开关无头插件
python3 sdk/tesla_app_sdk.py init-webapp mydev.hud \
  -o ./workspace \
  --title-ascii "My HUD" \
  --name-zh "我的顶栏状态插件" \
  --level L4 \
  --surfaces statusbar,switch

# 2. 校验并打包为 .tpkg.tar.gz（macOS 下建议加 COPYFILE_DISABLE=1 避免 ._* 残留）
COPYFILE_DISABLE=1 python3 sdk/tesla_app_sdk.py pack ./workspace/mydev.dash -o ./out
```

你也可以直接参考本仓库中的两份官方极简示范源码：
- Dock WebApp（`L3`）：[`sdk-samples/hello.vehicle/`](../sdk-samples/hello.vehicle/)
- 无头顶栏 + 开关插件（`L4`）：[`sdk-samples/hello.capsule/`](../sdk-samples/hello.capsule/)

更多大型实战级应用（工程工具箱、原生 CarPlay、ZeroTier、Tailscale、Root Cockpit 等）源码已独立托管于：[`jiahao2333/PlaidBox-Apps`](https://github.com/jiahao2333/PlaidBox-Apps)。

---

## 3. 应用包目录结构与 `tpkg.json` 完整规范

### 标准包目录结构

```text
<app_id>/
├── tpkg.json            # [必填] 包元信息、权限等级、形态、兼容性与版本
├── icon.png             # [必填] 图标（放入普通方形 PNG 即可，SDK 自动归一化）
├── store_icon.png       # [自动生成] 商店卡片展示用满铺高清图标
├── webapp.json          # [dock 形态必填] 原厂 Chromium 启动配置
├── config               # [dock 形态必填] X11 窗口名与沙箱 Profile
├── websocket.json       # [可选] 声明订阅的原厂 :9010 WebSocket 消息白名单
├── http/
│   └── index.html       # [dock 形态必填] WebApp 前端入口（支持静态 JS/CSS/WASM）
├── backend/
│   └── helper.sh        # [可选/L4] 宿主机特权脚本（switch-*/statusbar-*/execHost 回调）
├── service/
│   ├── run              # [可选/L4] 伴生常驻后台守护进程入口
│   └── stop             # [可选/L4] 停止/卸载前优雅清理钩子
└── bin/                 # [可选/L4] 自带 Linux x86_64 ELF 二进制（需符合 ABI 基线）
```

### 三条车机硬约束（`tesla_app_sdk.py pack` 自动校验）

1. **`app_id` 正则约束**：所有包含 `dock` 形态的应用 ID 必须严格匹配 `^[a-z][a-z-]*\.[a-z][a-z-]*$`（**只能包含小写英文字母、连字符 `-` 和一个点 `.`，严禁包含数字或下划线**，受特斯拉原厂 `/etc/sandbox/sandbox.bash` 正则限制）。
2. **`webapp.json` 纯 ASCII 标题约束**：`webapp.json` 中的 `title` 字段必须为纯 ASCII 可打印字符（原厂 Qt4 启动器按 Latin-1 解析图标名称）；中文应用名写在 `tpkg.json` 的 `name` 与网页内。
3. **原厂底栏 `160×160` 图标安全边距自动归一化**：
   - 特斯拉原厂底栏图标画布为 `160×160` RGBA PNG，但有效圆角图标仅位于居中 **`82×82`** 区域（四周留白约 24.4% 透明边距）。
   - 开发者只需放入普通的满铺方形 `icon.png`，执行 `tesla_app_sdk.py pack` 时会自动把原图保存为 `store_icon.png`（供商店卡片展示），并将 `icon.png` 超采样缩放归一化为原厂 1:1 比例的居中 `82×82` 圆角图标，保证在底栏中与原车应用大小完全齐平。

### `tpkg.json` 完整字段示例

```json
{
  "schema": "tesla-appstore-tpkg/v2",
  "app_id": "mydev.dash",
  "type": "webapp",
  "surfaces": ["dock", "statusbar", "switch"],
  "name": "我的车机仪表",
  "version": "1.0.0",
  "min_store_version": "2.9.0",
  "category": "tools",
  "author": "YourName",
  "summary": "一句话功能简介（显示在商店卡片）",
  "changelog": "v1.0.0: 首个实车验证版本",
  "permission_level": "L3",
  "permissions": [
    "net.internet",
    "vehicle.bridge_9010",
    "vehicle.dv_read",
    "fs.usb_media",
    "fs.persistent_rw"
  ],
  "allow_in_drive": false,
  "switch_meta": {
    "title": "我的快捷开关",
    "subtitle_on": "后台服务运行中",
    "subtitle_off": "已暂停"
  },
  "compatibility": {
    "platforms": ["infoz", "ice"],
    "fw_min": "2024.14",
    "fw_max": "",
    "min_chromium": 110,
    "vehicles": ["3", "y", "s", "x", "ct"],
    "orientations": ["landscape", "portrait"]
  }
}
```

> **多车型/固件兼容分流**：车机端 `appstore-ctl.sh` 会自动探测当前车辆的处理器平台（`infoz` AMD / `ice` Intel）、固件版本、Chromium 主版本、车型与横竖屏。当你的软件源中存在同一 `app_id` 的多个 SemVer 版本时，商店会自动为每台车优选**兼容当前车辆画像的最高版本**；若不兼容默认拦截并返回 HTTP `409`（车主可主动勾选“强制尝试安装”）。

---

## 4. `L1 ~ L4` 四级权限沙箱与细粒度能力

车主在安装或“已装应用”抽屉中拥有最终授权裁决权，可随时升降任意应用的权限等级：

| 等级 | 网络命名空间与沙箱环境 | 默认开放的 `permissions[]` 能力 | 典型场景 |
| :--- | :--- | :--- | :--- |
| **`L1`** | `chromium-nointernet`（严格断网，无 Bridge 令牌） | `[]` | 离线计算器/小工具、未签名第三方源默认降级落位 |
| **`L2`** | `chromium`（允许联网） | `net.internet`, `vehicle.bridge_9010` | 在线网页、影音/地图、基础车辆仪表 |
| **`L3`** | `chromium` + 签发 `TeslaAppStoreBridge` 令牌 | 同 `L2` + `vehicle.dv_read`, `fs.usb_media`, `fs.persistent_rw` | 全量 DataValue 读取、哨兵 U 盘浏览、顶栏状态推送 |
| **`L4`** | 同 `L3` + 宿主机 UID 0 执行桥接 + 伴生后台服务 | 同 `L3` + `host.root_exec`, `host.companion_service` | 工程工具箱、异地组网（ZeroTier/Tailscale）、原生 CarPlay、终端 |

- 可选附加权限 `drive.allow_in_drive`（对应 `tpkg.json` 的 `"allow_in_drive": true`）：允许在 D 档行车期间保持窗口前台显示（仅建议用于导航、CarPlay、仪表等合理场景）。

---

## 5. 前端 API：原厂 `:9010` 总线与 `TeslaAppStoreBridge`

### 5.1 原厂车辆事件 WebSocket (`ws://localhost:9010`)

在 `websocket.json` 中声明需要订阅的原厂消息名后，前端可直接连接：

```js
const ws = new WebSocket('ws://localhost:9010');
ws.onmessage = (event) => {
  const msg = JSON.parse(event.data);
  // 常见事件：VAPI_gear（档位）、GUI_displayBrightness、昼夜模式、语言等
  console.log(msg.name, msg.value);
};
```

### 5.2 PlaidBox Host Bridge API (`./appstore-bridge.js`)

安装时 PlaidBox 会自动为 `L3` / `L4` WebApp 在其静态目录注入 `./appstore-bridge.js`（携带该应用专属随机 `bridge_token`，请求 `127.0.0.1:49509/api/v2/bridge/*`）。直接在 `http/index.html` 中引入即可使用：

```html
<script src="./appstore-bridge.js"></script>
<script>
  // 1. 获取应用授权等级、CPU/可用内存与伴生服务心跳 (L3/L4)
  const info = await window.TeslaAppStoreBridge.getSystemInfo();

  // 2. 获取车辆硬件画像 (platform / firmware_version / vehicle_model / orientation)
  const profile = await window.TeslaAppStoreBridge.getVehicleProfile();

  // 3. 获取车机当前昼夜主题偏好 (auto / day / night + 实车 QtCar 实时采样)
  const theme = await window.TeslaAppStoreBridge.getUiTheme();

  // 4. 批量读取实车全量 DataValue (底层调用 /usr/local/bin/get-local-dv，需 L3/L4)
  const dv = await window.TeslaAppStoreBridge.readDataValues([
    'VAPI_gear', 'GUI_locale', 'VAPI_countryCode', 'GUI_temperatureUnits'
  ]);

  // 5. 浏览外接 U 盘或持久化数据目录 (需 L3/L4)
  // 注意：2025.x 固件 U 盘多在 /media，2026.26+ 固件多在 /mnt/usb
  const usbFiles = await window.TeslaAppStoreBridge.listFiles('/mnt/usb');

  // 6. 推送或清除屏幕顶部状态栏微胶囊 (需 L3/L4)
  await window.TeslaAppStoreBridge.setStatusBar({
    label: '隧道',
    detail: '10.x.x.x',
    theme: 'frameless',
    dot: 'green',
    online: true
  });
  await window.TeslaAppStoreBridge.clearStatusBar();

  // 7. 宿主机特权执行 (仅 L4 + host.root_exec)
  // 推荐：调用打包在应用内的 backend/helper.sh 子命令（避免前端拼接 shell 命令）
  const r1 = await window.TeslaAppStoreBridge.execHost(null, 'status');
  // 或直接执行只读诊断命令
  const r2 = await window.TeslaAppStoreBridge.execHost('uname -a && df -h /opt/games/usr');
</script>
```

---

## 6. 顶栏微胶囊 (`StatusBar`) 与快捷开关中心 (`Switch`) 开发协议

### 6.1 顶栏微胶囊 JSON Schema (`/run/appstore/statusbar/<app_id>.json`)

`plaidbox-statusbar` 使用原生 C11 + `libcairo.so.2`（Tesla 原厂 `Universal Sans` + `Noto Sans CJK SC` 矢量字体）与 `libXcomposite.so.1` 动态像素避让（自动避开原车位置箭头、隐私提示与分屏时间栏）。应用后端或前端只需**原子写入** `/run/appstore/statusbar/<app_id>.json`（先写 `.tmp.$$` 再 `mv -f`）：

```json
{
  "app_id": "hello.capsule",
  "label": "CPU",
  "detail": "16% · 35°C",
  "theme": "auto",
  "display_mode": "full",
  "dot": "green",
  "show_dot": true,
  "online": true,
  "anchor": "auto_left",
  "updated_at": "2026-12-24T12:00:00+08:00"
}
```

- `theme`：`auto`（跟随原车日/夜）| `frameless`（像素级无边框融合）| `dark_glass` | `light_glass` | `cyber_tint`
- `display_mode`：`full`（前缀+详情）| `ip_only`（仅详情）| `compact`（仅前缀）| `dot_only`（极简圆点）
- `dot`：`green` | `blue` | `cyan` | `amber` | `purple` | `red` | `#RRGGBB`
- 点击顶栏胶囊触发弹窗动作时，商店会调用你的 `backend/helper.sh statusbar-<action>`。

### 6.2 快捷开关中心协议 (`/run/appstore/switches/<app_id>.json` & `backend/helper.sh`)

声明 `"switch"` 形态后，在 `backend/helper.sh` 中实现以下子命令即可同时接入**屏幕顶栏 `[≡ 开关 N/M]` 控制中心**与**商店「开关台」**：

- `switch-status`：检测当前服务/开关实际状态，并原子写出 `/run/appstore/switches/<app_id>.json`：
  ```json
  {
    "app_id": "hello.capsule",
    "title": "示例顶栏胶囊",
    "subtitle": "运行中",
    "enabled": true,
    "updated_at": "2026-12-24T12:00:00+08:00"
  }
  ```
- `switch-toggle` / `switch-on` / `switch-off`：执行启停动作、持久化状态到 `/opt/games/var/Plugin.<app_id>/` 并刷新上述 JSON。
- `on-stop` / `on-uninstall`：应用停止或卸载时彻底停止伴生进程并清理 `/run/appstore/statusbar/<app_id>.json` 与 `/run/appstore/switches/<app_id>.json`。

---

## 7. 实车底层四大避坑铁律（必读）

以下是 PlaidBox 在 2025.x 与 2026.26+ 多版本实车上踩坑沉淀出的**四条核心铁律**，开发任何 `L3/L4` 应用都必须严格遵守：

### 铁律 1：锁文件句柄隔离（杜绝 `/run/appstore/state.lock` 死锁）
Linux `flock(2)` 锁绑定在内核打开文件描述上而非 PID。尽管 PlaidBox v2.9.6 控制器已全面关闭向子进程传递的 `6>&- 7>&- 8>&- 9>&-` 并具备孤儿锁毫秒级自愈能力，但作为规范最佳实践，**所有 `backend/helper.sh` 和 `service/run` 顶部仍必须第一时间写上**：
```bash
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true
```
拉起常驻后台进程（如 `sshd`、隧道或守护二进制）时，务必使用 `</dev/null >> /var/log/appstore-svc-<app_id>.log 2>&1 &`，绝不继承父脚本的任意文件描述符。

### 铁律 2：Tesla AppArmor `usr.bin.jq` 纯管道限制与 `E2BIG` 防护
实车内核启用了 AppArmor 强制约束，`/usr/bin/jq` **被禁止直接 `open()` 磁盘上的普通文件**，直接执行 `jq . /opt/games/.../state.json` 会直接报错 `Permission denied`！
- **正确写法**：始终通过管道传入数据：`/bin/cat "$FILE" | /usr/bin/jq -r '.key'`，或直接复用 [`sdk-samples/hello.capsule/backend/helper.sh`](../sdk-samples/hello.capsule/backend/helper.sh) 中的纯管道 `jq()` 包装函数。
- **超大 JSON 防 `Argument list too long (E2BIG)`**：切勿把数十 KB 以上的 JSON 拼进 `--argjson` 命令行参数，请改为通过管道 `stdin` 配合 `jq -n '(input) as $big | ...'` 流式读取。

### 铁律 3：`/opt/games/usr` 的 `noexec,nosymfollow` 与零根分区修改
- 实车持久分区 `/opt/games/usr` 挂载带 `rw,nosymfollow,noexec,nosuid,nodev`：
  - **包内严禁任何符号链接（symlink）**；
  - 无法直接执行 `/opt/games/usr/...` 下的 ELF 二进制，必须先 `cp -f` 到具备执行权限的内存盘 `/run/appstore/services/<app_id>/` 再 `chmod 755` 启动；Shell 脚本统一通过 `/bin/bash <script>` 调用。
- 持久化配置与缓存只允许写入 `/opt/games/var/WebApp.<app_id>` 或 `/opt/games/var/Plugin.<app_id>`，**严禁对只读根分区 `/` 做任何写入或 remount**。

### 铁律 4：跨芯片 ELF ABI 与 2025.x / 2026.26+ 固件差异
- **C / C++**：在 `glibc <= 2.34` 环境（如 Ubuntu 22.04）编译，参数 `-O2 -march=x86-64 -mtune=generic -fcf-protection=none`，严禁引入 `GLIBC_2.38+` 符号（避免使用 C23 重定向的 `sscanf`/`strtol`/`strtoul`）和 `AVX/AVX2/FMA` 指令（避免在 Intel Atom MCU2 触发 `SIGILL`）。
- **Go**：务必静态编译并锁定 `x86-64-v1`：`CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=v1`。
- **Rust**：强烈推荐使用静态 musl：`RUSTFLAGS="-C target-cpu=x86-64 -C target-feature=+crt-static" cargo build --release --target x86_64-unknown-linux-musl`（0 系统动态库依赖）。
- **跨固件实车差异**：
  - 外接 U 盘挂载点：`2025.x` 常见于 `/media/*`，`2026.26+` 常见于 `/mnt/usb/*`，探测代码应同时兼容 `/mnt/usb`、`/mnt/media`、`/media`、`/run/media`。
  - 原厂屏幕弹窗 D-Bus（`com.tesla.CenterDisplayDbus.displayMessage`）：`2026.26+` 新增第 3 个参数 `"string:popup"`，需优先尝试 3 参数签名失败后回退 2 参数签名。
  - S3 休眠唤醒通知：每次车辆 S3 唤醒后，PlaidBox 会向 `/run/appstore/services/<app_id>/s3_resume` 与 `wake` 写入最新时间戳，L4 网络类伴生服务可监听该文件变化立即刷新网卡与连接。

---

## 8. 打包、签名、侧载调试与日志排错

### 8.1 离线签名打包
```bash
# 使用你的私钥对应用包进行 ECDSA P-256 离线签名（嵌入 tpkg.manifest.json + .sig + tpkg.pub）
COPYFILE_DISABLE=1 python3 sdk/tesla_app_sdk.py pack ./workspace/mydev.dash \
  -o ./pkgs \
  --sign-key ~/plaidbox-keys/myrepo.key
```

### 8.2 两种实车安装调试方式
1. **手机扫码 LAN Drop（推荐，无需数据线）**：
   - 在车机 PlaidBox 商店进入 **「源库」 → 「开启 120 秒手机扫码投送」**；
   - 手机扫码上传 `.tpkg.tar.gz`，在车机屏幕核对 6 位 SAS 安全码后一键安装。
2. **SSH 命令行快速侧载（开发迭代最快）**：
   ```bash
   scp -O ./pkgs/mydev.dash-1.0.0.tpkg.tar.gz root@<车机IP>:/tmp/
   ssh root@<车机IP> '/bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh install-archive /tmp/mydev.dash-1.0.0.tpkg.tar.gz L4'
   # 如为首次安装 dock 形态应用且处于 P 档，刷新一次车机桌面：
   ssh root@<车机IP> '/bin/bash /opt/games/usr/appstore/bin/appstore-ctl.sh reload-ui'
   ```

### 8.3 车屏内置诊断日志与热重启服务
- 在车机 PlaidBox 商店「已装」页点击你的应用，打开右侧抽屉即可直接：
  - 实时查看 `/var/log/appstore-svc-<app_id>.log`、伴生进程 PID/心跳与数据目录占用；
  - 一键 **「重启伴生服务」**（免刷新 `QtCar`）；
  - 一键 **「清空日志」** 或 **「清除应用数据」**。
- 商店级排错日志：`/var/log/appstore-daemon.log`、`/var/log/appstore-statusbar.log`、`/var/log/appstore-jobs.log`。

下一步：想把你的应用发布给其他车主一键订阅更新？请继续阅读 [《5 分钟快速新建与托管第三方签名软件源指南》](THIRD_PARTY_REPO_QUICKSTART_CN.md)。

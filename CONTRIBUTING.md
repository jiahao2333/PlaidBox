# PlaidBox 贡献指南与 PR 审核规范

欢迎为 **PlaidBox** 提交代码、文档改进或 Bug 修复！由于本项目直接运行在 Tesla 车载信息娱乐系统（INFOZ / MCU2）之上，所有 Pull Request（PR）都必须严格遵守本规范中的**合法授权前提**、**强制实车硬件测试要求**与**车机工程安全红线**。

---

## 一、合规红线（提交前必读）

1. **确保通过 Tesla Root Access Program 获得合法证书**
   - 贡献者必须确保自己在**通过特斯拉官方 Tesla Root Access Program 合法获得授权访问证书的车辆**（或合规离线研发台架）上进行开发与验证。
   - **严禁提交或讨论**任何越狱漏洞（Jailbreak / Exploit）、权限提升、`dm-verity` / `XPin` / AppArmor 绕过、或修改只读根分区 `/` 的内容。涉及此类内容的 PR / Issue 将被直接关闭。
2. **行车安全红线**
   - 严禁绕过 P 驻车档 UI 刷新安全联锁；严禁干扰或写入任何与驾驶、制动、转向、Autopilot/FSD 相关的总线与控制域。
3. **生态仓库分工**
   - **商店核心、C11 守护进程（`appstore-daemon` / `plaidbox-statusbar`）、控制器 `appstore-ctl.sh`、SDK 工具链（`tesla_app_sdk.py`）与文档** → 请提交到本仓库（`PlaidBox`）。
   - **具体业务应用（如工程工具箱、CarPlay、ZeroTier、Tailscale、Root Cockpit 等）** → 请提交到独立应用仓库 [`PlaidBox-Apps`](https://github.com/jiahao2333/PlaidBox-Apps)，或按照 [第三方源快速新建指南](docs/THIRD_PARTY_REPO_QUICKSTART_CN.md) 独立托管你自己的签名软件源。

---

## 二、强制实车硬件测试要求（Mandatory Real-Vehicle Verification）

> [!CAUTION]
> **未经真实车辆实机验证的代码 PR（包括控制器改动、C11 守护进程改动、顶栏渲染改动、安装脚本改动）原则上不予合入。**
>
> 仅凭静态阅读、桌面浏览器或容器环境无法暴露实车上的关键约束：Tesla AppArmor `usr.bin.jq` 纯管道限制、`/opt/games/usr` 的 `noexec`/`nosymfollow`、`XPin` 继承、XComposite 顶栏避让、D-Bus 跨固件差异（2025.x vs 2026.26+）以及 S3 锁车休眠唤醒。

你在发起 PR 时，**必须**在 PR 模板中完整如实填写：

1. **实车测试环境**：车型（Model 3 / Y / S / X / Cybertruck）、MCU 平台（`INFOZ` AMD Ryzen / `ICE` Intel Atom）、精确固件号（如 `2025.45.32.1` / `2026.26.200.11`）。
2. **核心链路实测通过项**：
   - 安装 / 热自升级（`prepare-self-update` → `commit-self-update`）及状态接口 `/api/v2/status` 正常返回；
   - P 驻车档 UI 刷新正常，非 P 档联锁生效；
   - S3 锁车休眠唤醒后守护进程、顶栏微胶囊与已装 L4 服务正常恢复；
   - 双滚轮硬重启后执行单行激活命令可 3 秒恢复且已装应用与数据零丢失；
   - 执行 `appstore-ctl.sh disable` 后 `mount | grep appstore` 为空，100% 恢复原厂状态。
3. **脱敏证据**：附上关键终端输出或车屏实拍图（提交前务必隐藏/打码 VIN、私钥、热点密码、内网 IP/Token）。

---

## 三、技术实现与代码审查清单

在推送分支前，请在本地运行以下检查（与 `.github/workflows/ci.yml` 保持一致）：

### 1. 零秘密与零本机路径审计
- 严禁提交 `*.key`、`*private*`、`.env`、`.DS_Store`、`._*` AppleDouble 文件。
- 严禁在文档或脚本中硬编码个人本机路径（如 `/Users/<name>/...`）、个人车辆 VIN 或管理后台密码。

### 2. Shell 脚本规范（`appstore-ctl.sh` / `install.sh` / `helper.sh`）
- 全部通过 `bash -n <script>` 语法检查，并兼顾 Bash 3.2+ 兼容性（避免未初始化空数组展开，写法 `${ARR[@]+"${ARR[@]}"}`）。
- **AppArmor 纯管道 `jq`**：禁止向 `/usr/bin/jq` 直接传磁盘文件路径参数；在 `appstore-ctl.sh` 与 `helper.sh` 中统一走纯管道 `jq()` 包装函数，避免触发 `Permission denied` 或 `Argument list too long (E2BIG)`。
- **锁文件句柄隔离**：任何从持有锁的上下文中启动子脚本或后台进程，都必须显式关闭 `6>&- 7>&- 8>&- 9>&-` 并重定向 `</dev/null`，防止后台进程继承 `/run/appstore/state.lock` 或 `job-worker.lock` 导致死锁。

### 3. C11 二进制编译与 ABI 规范（`src/*.c`）
- 必须使用 `bash src/build_binaries.sh` 在 `glibc <= 2.34` 环境编译（`-O2 -Wall -Wextra -Werror -std=gnu11 -march=x86-64 -mtune=generic -fcf-protection=none`）。
- 禁止调用会触发 `GLIBC_2.38+` 重定向的 C23 函数（如 `sscanf` / `strtol` / `strtoul`）。
- 必须通过 `--self-test`、`objdump -T`（最高符号 `<= GLIBC_2.34`）以及 `objdump -d`（零 `vmov`/`vpxor`/`vpadd`/`vfmadd`/`ymm`/`zmm` AVX2 指令）。

### 4. 提交信息规范
推荐使用 [Conventional Commits](https://www.conventionalcommits.org/)：
- `feat(daemon): ...` / `fix(appstore): ...` / `docs(sdk): ...` / `ci: ...`

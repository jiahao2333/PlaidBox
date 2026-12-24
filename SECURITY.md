# Security Policy · 安全与合规政策

## 1. 合法授权边界（Tesla Root Access Program）

**PlaidBox 是一套面向合法授权研究车辆的零根分区补丁（Zero Rootfs Patch）纯 Chromium 应用商店运行时与开发者 SDK。**

- 使用者与开发者**必须确保已通过特斯拉官方 Tesla Root Access Program 获得本车专属授权证书（Researcher / Developer Root Access Certificate）**，或仅在自有合法离线研发台架上运行。
- 本项目**不提供、不集成、也不协助讨论**任何越狱漏洞利用（Jailbreak / Exploit）、权限提升、`dm-verity` / `XPin` / AppArmor 绕过、固件破解或车辆动力学/驾驶控制域侵入。

## 2. PlaidBox 内置安全架构

| 防护层 | 实现机制 |
| :--- | :--- |
| **零系统分区篡改** | 仅对 `/usr/tesla/UI/assets/web-apps` 与 `/etc/sandbox.d/vars` 使用 2 条内存 `tmpfs` 绑定挂载，绝不写入只读 SquashFS `/`；重启车机或执行 `disable` 100% 瞬间还原原厂状态 |
| **离线公钥验签链** | 官方源与自升级包强制校验硬编码的 ECDSA P-256 公钥 `keys/appstore_official.pub`；第三方源采用 **TOFU 首次信任公钥钉扎 + Source-Pinning + Key-Pinning** 防止跨源劫持覆盖 |
| **LAN-Drop 五层防劫持** | 手机扫码投送采用一次性 120 秒临时端口、128-bit 随机令牌、首包 IP 锁定、6 位 SAS 人工核验码与离线包内签名检验 |
| **双层防变砖安全阀** | 开机自启内置「连续 2 次崩溃自动熔断」与「U 盘根目录 `PLAIDBOX_SAFE_MODE` 物理紧急跳过开关」 |
| **P 驻车安全联锁** | 所有触发 `QtCar` UI 刷新的操作强制校验当前处于 `P` 驻车档 |

## 3. 安全漏洞报告

如果你在 `appstore-daemon`、`plaidbox-statusbar`、`appstore-ctl.sh` 或 `tesla_app_sdk.py` 中发现安全漏洞（例如签名校验绕过、命令注入、沙箱逃逸或锁死锁风险）：

1. **请勿在公开 Issue 中直接贴出可利用细节**；
2. 请通过 GitHub **Security Advisories（私密漏洞报告）** 提交复现步骤、受影响版本与修复建议；
3. 严禁在报告中附带真实车辆 VIN、私钥 `.key`、Wi-Fi 明文密码或个人凭证。

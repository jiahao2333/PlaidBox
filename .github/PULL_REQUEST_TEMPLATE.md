## 变更概述

<!-- 清晰描述本 PR 解决的问题、改动范围与实现原理 -->

- **变更模块**：
  - [ ] 控制器 (`realcar-appstore/bin/appstore-ctl.sh`)
  - [ ] C11 守护进程 (`src/appstore_daemon.c` / `src/plaidbox_statusbar.c`)
  - [ ] 商店前端 (`realcar-appstore/webapps/appstore.hub/`)
  - [ ] 安装脚本 (`scripts/install.sh`)
  - [ ] 开发者 SDK / 示例模板 (`sdk/tesla_app_sdk.py` / `sdk-samples/`)
  - [ ] 文档 / CI (`docs/` / `README.md` / `.github/`)

---

## 🚗 实车硬件测试报告（代码改动 PR 必填，未经实机验证不予合入）

> 纯代码变更必须先在**真实 Tesla 车机**上实测通过后方可提交 PR（仅纯文档 typo 改动可标注“纯文档变更”）。

| 测试项 | 填写内容 / 实车测试结果 |
| :--- | :--- |
| **测试车型** | （例：Model Y / Model 3 / Model S / Model X） |
| **车机 MCU 平台** | （`INFOZ (AMD Ryzen)` / `ICE (Intel Atom MCU2)`） |
| **实车固件版本** | （例：`2025.45.32.1` / `2026.26.200.11`） |
| **安装 / 热升级验证** | （例：热升级或单行脚本激活成功，`/api/v2/status` 正常返回） |
| **P 档 / D 档安全联锁** | （例：P 档刷新 UI 正常；D 档安全联锁未被破坏） |
| **S3 休眠唤醒 / 硬重启恢复** | （例：锁车休眠唤醒后无掉线；双滚轮重启后 3 秒恢复，数据完整） |
| **一键还原原厂 (`disable`)** | （例：执行 `appstore-ctl.sh disable` 后 `mount \| grep appstore` 为空） |

- **实车验证日志 / 截图（请务必隐藏 VIN、密码、Token 等隐私信息）**：

```text
（粘贴脱敏后的实车测试日志或上传实拍图）
```

---

## ✅ 强制合规与工程检查清单（提交前请逐项确认）

### 1. 合规与合法授权声明
- [ ] 我确认已在**本人通过特斯拉官方 Tesla Root Access Program 合法获得授权证书**的车辆（或合规离线台架）上完成实机验证。
- [ ] 本次 PR **不包含**任何越狱漏洞利用、未授权提权、`dm-verity`/`XPin`/AppArmor 绕过、固件破解或车辆驾驶/动力控制总线相关内容。
- [ ] 本次 PR 已完成隐私与安全审查：零 `.key` 私钥、零密码/Token、零车辆 VIN、零本机路径（`/Users/...`）、零 `.DS_Store` / `._*`。

### 2. 零补丁与车机工程检查
- [ ] 严格保持 **100% 零根分区 `/` 写入**，仅使用内存挂载 `/run/appstore` 与持久化目录 `/opt/games`。
- [ ] 所有涉及子进程/后台守护启动的位置已正确关闭锁文件句柄（`6>&- 7>&- 8>&- 9>&-`），不引发 `/run/appstore/state.lock` 死锁。
- [ ] 所有 Shell 脚本已通过 `bash -n` 且 `jq` 严格遵守 Tesla AppArmor 纯管道规范。
- [ ] 若修改了前端 HTML/JS，已通过 `node --check` 校验。
- [ ] 若修改了 C11 源码，已通过 `--self-test`、最高符号 `<= GLIBC_2.34` 与零 `AVX/AVX2` 指令审计。

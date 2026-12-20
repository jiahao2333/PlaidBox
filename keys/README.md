# Signing Public Keys

本目录**仅保存公开验证公钥（`.pub`）**，用于车机端硬编码信任锚与文档校验：

- `appstore_official.pub`：PlaidBox 官方精选源及商店热自升级（`appstore.core`）ECDSA P-256 验签公钥
- `geek_community.pub`：车友极客高权限源（`geek-community`）ECDSA P-256 验签公钥

> **安全警告**：对应的 `.key` 私钥必须离线保管或在自部署服务器的 `/data/state/keys/`（`chmod 600`）中独立持久化，**严禁提交到任何 Git 仓库**。
>
> 生成新源密钥对命令：
> ```bash
> python3 sdk/tesla_app_sdk.py keygen -o /secure/offline/keys --name myrepo
> ```

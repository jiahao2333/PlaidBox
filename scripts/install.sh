#!/bin/bash
# PlaidBox Tesla INFOZ / MCU2 Zero-Patch One-Line Installer (v2.8.0)
# Usage:
#   curl -fsSL https://plaidbox.lolis.in/install.sh | bash
# Optional flags:
#   curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --no-reload
#   curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --uninstall
set -euo pipefail

main() {
    local BASE_URL="${PLAIDBOX_SERVER_URL:-https://plaidbox.lolis.in}"
    local STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
    local NO_RELOAD=0
    local UNINSTALL=0
    local BENCH_MODE=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --no-reload) NO_RELOAD=1 ;;
            --uninstall) UNINSTALL=1 ;;
            --bench)     BENCH_MODE=1 ;;
            --url)       shift; BASE_URL="${1:-$BASE_URL}" ;;
            -h|--help)
                echo "Usage: curl -fsSL https://plaidbox.lolis.in/install.sh | bash [-s -- --no-reload|--uninstall]"
                exit 0
                ;;
        esac
        shift || true
    done

    echo "============================================================"
    echo "  PlaidBox 车机零补丁应用商店 · 一键在线安装 (v2.8.0)"
    echo "  Server: $BASE_URL"
    echo "============================================================"

    if [ "$(id -u)" -ne 0 ]; then
        echo "[ERROR] 请使用 root 权限执行本安装脚本。" >&2
        exit 1
    fi

    if [ "$UNINSTALL" -eq 1 ]; then
        if [ -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
            /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" uninstall-all
        else
            rm -rf "$STORE_DIR"
            echo "PlaidBox 已卸载。"
        fi
        exit 0
    fi

    local ARCH
    ARCH="$(uname -m)"
    if [ "$ARCH" != "x86_64" ]; then
        echo "[ERROR] 仅支持 x86_64 架构车机 (AMD Ryzen INFOZ / Intel Atom MCU2)，当前: $ARCH" >&2
        exit 1
    fi

    for bin in curl openssl tar jq; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            echo "[ERROR] 缺少必需系统工具: $bin" >&2
            exit 1
        fi
    done

    if [ "$BENCH_MODE" -eq 0 ] && [ ! -d "/usr/tesla/UI/assets/web-apps" ]; then
        echo "[ERROR] 未检测到 Tesla 车机环境 (/usr/tesla/UI/assets/web-apps 不存在)。" >&2
        echo "        本脚本用于 Tesla INFOZ / MCU2 车机 root shell 中执行。" >&2
        exit 1
    fi

    local PARENT_DIR
    PARENT_DIR="$(dirname "$STORE_DIR")"
    mkdir -p "$PARENT_DIR"
    local FREE_MB
    FREE_MB="$(df -Pm "$PARENT_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || echo 999)"
    if [ "${FREE_MB:-0}" -lt 30 ]; then
        echo "[ERROR] 目标分区 $PARENT_DIR 剩余空间不足 (${FREE_MB} MB < 30 MB)。" >&2
        exit 1
    fi

    PLAIDBOX_INSTALL_TMP="$(mktemp -d /tmp/plaidbox-install.XXXXXX)"
    trap 'rm -rf "${PLAIDBOX_INSTALL_TMP:-}"' EXIT
    local TMP_DIR="$PLAIDBOX_INSTALL_TMP"

    local PUB_PEM="$TMP_DIR/official.pub"
    cat > "$PUB_PEM" <<'__PLAIDBOX_PUB_EOF__'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEASa/OVDEZJuKYEFm+2A810yCRafu
6/h9m2mIe4VgTY00u9kIdkeU1yHIjwE4G+Jz6TD51npnxDMkhsu754TXHg==
-----END PUBLIC KEY-----
__PLAIDBOX_PUB_EOF__

    local BUNDLE_URL="$BASE_URL/official-v2/installer/plaidbox-infoz-cn-latest.tar.gz"
    local SIG_URL="$BASE_URL/official-v2/installer/plaidbox-infoz-cn-latest.tar.gz.sig"
    local BUNDLE_TGZ="$TMP_DIR/bundle.tar.gz"
    local SIG_B64="$TMP_DIR/bundle.tar.gz.sig"
    local SIG_BIN="$TMP_DIR/bundle.sig"

    echo "==> [1/5] 下载官方签名安装包..."
    curl -fSL --connect-timeout 15 --retry 2 -o "$BUNDLE_TGZ" "$BUNDLE_URL"
    curl -fsSL --connect-timeout 15 --retry 2 -o "$SIG_B64" "$SIG_URL"

    echo "==> [2/5] 校验离线 ECDSA P-256 数字签名..."
    tr -d ' 	
' < "$SIG_B64" | openssl base64 -d -A > "$SIG_BIN"
    if ! openssl dgst -sha256 -verify "$PUB_PEM" -signature "$SIG_BIN" "$BUNDLE_TGZ" >/dev/null 2>&1; then
        echo "[ERROR] ECDSA P-256 验签失败！安装包可能被篡改或下载不完整，已终止安装。" >&2
        exit 1
    fi
    echo "    ECDSA P-256 签名验证通过。"

    echo "==> [3/5] 零数据丢失解压安装到 $STORE_DIR ..."
    mkdir -p "$TMP_DIR/stage"
    tar -xzf "$BUNDLE_TGZ" -C "$TMP_DIR/stage"

    local SRC_DIR=""
    if [ -d "$TMP_DIR/stage/appstore" ]; then
        SRC_DIR="$TMP_DIR/stage/appstore"
    elif [ -d "$TMP_DIR/stage/realcar-appstore" ]; then
        SRC_DIR="$TMP_DIR/stage/realcar-appstore"
    else
        echo "[ERROR] 压缩包结构异常，未找到 appstore 目录。" >&2
        exit 1
    fi

    # 若已安装旧版，先安全卸除内存挂载（绝不删除 state/、已装第三方 webapps/ 与 services/）
    if [ -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
        echo "    检测到已存在 PlaidBox，正在保留已装应用与配置并平滑升级..."
        /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" disable >/dev/null 2>&1 || true
    fi

    mkdir -p "$STORE_DIR" "$STORE_DIR/bin" "$STORE_DIR/keys" "$STORE_DIR/releases" "$STORE_DIR/webapps" "$STORE_DIR/state"

    cp -rf "$SRC_DIR/bin/." "$STORE_DIR/bin/"
    cp -rf "$SRC_DIR/keys/." "$STORE_DIR/keys/"
    cp -rf "$SRC_DIR/releases/." "$STORE_DIR/releases/"
    if [ -d "$SRC_DIR/webapps/appstore.hub" ]; then
        rm -rf "$STORE_DIR/webapps/appstore.hub"
        cp -a "$SRC_DIR/webapps/appstore.hub" "$STORE_DIR/webapps/appstore.hub"
    fi
    if [ -d "$SRC_DIR/local-repos" ]; then
        rm -rf "$STORE_DIR/local-repos"
        cp -a "$SRC_DIR/local-repos" "$STORE_DIR/local-repos"
    fi
    [ -f "$SRC_DIR/current_version" ] && cp -f "$SRC_DIR/current_version" "$STORE_DIR/current_version"
    [ -f "$SRC_DIR/.bundle_version" ] && cp -f "$SRC_DIR/.bundle_version" "$STORE_DIR/.bundle_version"

    chmod 755 "$STORE_DIR/bin/"* 2>/dev/null || true
    chmod 755 "$STORE_DIR/releases/"*/bin/* 2>/dev/null || true

    local INST_VER
    INST_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' 
' || echo 'v2.8.0')"

    echo "==> [4/5] 激活零补丁内存挂载与守护进程 (v$INST_VER)..."
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" enable

    echo "==> [5/5] 同步远端官方源与极客源..."
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" sync-sources >/dev/null 2>&1 || true

    if [ "$NO_RELOAD" -eq 0 ]; then
        echo "    检查驻车 P 档安全联锁并刷新车机 UI..."
        /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" reload-ui || echo "    [提示] 当前非 P 档或跳过 UI 刷新，驻车后可执行: /bin/bash $STORE_DIR/bin/appstore-ctl.sh reload-ui"
    fi

    echo ""
    echo "============================================================"
    echo "  PlaidBox v$INST_VER 安装并激活成功！（零根分区补丁）"
    echo "============================================================"
    echo "  安装目录: $STORE_DIR"
    echo "  点击车机底部启动器「PlaidBox / 应用商店」图标即可打开。"
    echo "  车机硬重启后一行恢复命令："
    echo "    /bin/bash $STORE_DIR/bin/plaidbox-boot-hook.sh && /bin/bash $STORE_DIR/bin/appstore-ctl.sh reload-ui"
}

main "$@"

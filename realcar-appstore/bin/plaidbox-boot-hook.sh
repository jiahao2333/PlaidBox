#!/bin/bash
# PlaidBox v2.8.6 Zero-Patch Real-Car Boot Autostart & Offline Reactivation Hook
# Safe to invoke from /etc/rc.local, cron @reboot, SSH shortcut, or custom boot script.
# Always goes through USB PLAIDBOX_SAFE_MODE + 2/2 Bootloop Circuit Breaker first.
# Optional flag: --popup (display progress via Tesla native DisplayMessagePopup)
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
LOG="/var/log/appstore-boot.log"
POPUP=0
for arg in "$@"; do
    if [ "$arg" = "--popup" ]; then
        POPUP=1
    fi
done

{
    echo "=== [PlaidBox boot-hook] $(date -Iseconds) (popup=$POPUP) ==="
    if [ ! -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
        echo "PlaidBox controller not found under $STORE_DIR; skipping."
        exit 0
    fi
    if [ "$POPUP" -eq 1 ]; then
        /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" popup "PlaidBox · 正在执行开机/重启后快速恢复激活..." "#60a5fa" || true
    fi
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" boot-enable
    if [ "$POPUP" -eq 1 ]; then
        CUR_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo "2.8.6")"
        /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" popup "✓ PlaidBox v${CUR_VER} 后台服务与内存挂载已恢复就绪" "#34d399" || true
    fi
} >> "$LOG" 2>&1 || true

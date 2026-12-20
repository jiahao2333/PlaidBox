#!/bin/bash
# PlaidBox v2.1 Zero-Patch Real-Car Boot Autostart Hook
# Safe to invoke from /etc/rc.local, cron @reboot, or a custom boot script.
# Always goes through USB PLAIDBOX_SAFE_MODE + 2/2 Bootloop Circuit Breaker first.
set -euo pipefail
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
LOG="/var/log/appstore-boot.log"

{
    echo "=== [PlaidBox boot-hook] $(date -Iseconds) ==="
    if [ ! -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
        echo "PlaidBox controller not found under $STORE_DIR; skipping."
        exit 0
    fi
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" boot-enable
} >> "$LOG" 2>&1 || true

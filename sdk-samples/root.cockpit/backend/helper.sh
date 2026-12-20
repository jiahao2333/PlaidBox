#!/bin/bash
set -euo pipefail

SVC_DIR="/run/appstore/services/root.cockpit"
INSTALLED_FILE="/opt/games/usr/appstore/state/installed.json"

case "${1:-}" in
    auth-token)
        if [ -f "$INSTALLED_FILE" ]; then
            jq -r '."root.cockpit".bridge_token // ""' "$INSTALLED_FILE" 2>/dev/null || true
        fi
        ;;
    on-stop|on-uninstall)
        if [ -f "$SVC_DIR/service.pid" ]; then
            pid="$(cat "$SVC_DIR/service.pid" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill -TERM -- "-$pid" 2>/dev/null || true
                kill -TERM "$pid" 2>/dev/null || true
                sleep 0.2
                kill -KILL -- "-$pid" 2>/dev/null || true
                kill -KILL "$pid" 2>/dev/null || true
            fi
        fi
        killall cockpit-d 2>/dev/null || true
        rm -f "$SVC_DIR/cockpit.lock" "$SVC_DIR/heartbeat.json" "$SVC_DIR/cockpit-d"
        echo "[root.cockpit] cleaned up cockpit-d and PTY sessions (${1})"
        ;;
    diagnostic-ping)
        echo "[helper] root.cockpit v2.0.0 uid=$(id -u) host=$(hostname) time=$(date -Iseconds)"
        ;;
    *)
        echo "[helper] uid=$(id -u) host=$(hostname) time=$(date -Iseconds) args=$*"
        ;;
esac

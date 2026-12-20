#!/bin/bash
# ssh.keepalive — Headless Switch-Only Plugin (Zero Dock Icon, Zero Dedicated TopBar Capsule!)
# Appears ONLY inside PlaidBox Top-Bar Quick Switch Control Center & Store 「开关台」!
set -euo pipefail

DATA_DIR="/opt/games/var/Plugin.ssh.keepalive"
CFG_FILE="$DATA_DIR/state.json"
SW_FILE="/run/appstore/switches/ssh.keepalive.json"
PID_FILE="/run/appstore/ssh-keepalive.pid"
mkdir -p "$DATA_DIR" /run/appstore/switches

init_cfg() {
    if [ ! -f "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        printf '{"enabled":true}\n' > "${CFG_FILE}.tmp.$$" && mv -f "${CFG_FILE}.tmp.$$" "$CFG_FILE"
    fi
}

get_gw() {
    ip route 2>/dev/null | awk '/^default/ {print $3; exit}' || echo "192.168.90.2"
}

apply_state() {
    init_cfg
    local en gw sub
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    [ "$en" = "true" ] || en="false"
    gw="$(get_gw)"
    [ -n "$gw" ] || gw="192.168.90.2"

    if [ "$en" = "true" ]; then
        local running=0
        if [ -f "$PID_FILE" ]; then
            local p
            p="$(cat "$PID_FILE" 2>/dev/null || true)"
            if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then running=1; fi
        fi
        if [ "$running" -eq 0 ]; then
            nohup /bin/bash -c "while true; do ping -c 1 -W 1 '$gw' >/dev/null 2>&1 || true; sleep 15; done" >/dev/null 2>&1 </dev/null &
            echo "$!" > "$PID_FILE"
        fi
        local curp
        curp="$(cat "$PID_FILE" 2>/dev/null || echo "?")"
        sub="网关 ${gw} 心跳保活运行中 (PID ${curp})"
    else
        if [ -f "$PID_FILE" ]; then
            local p
            p="$(cat "$PID_FILE" 2>/dev/null || true)"
            [ -n "$p" ] && kill "$p" 2>/dev/null || true
            rm -f "$PID_FILE"
        fi
        sub="已暂停局域网 SSH 保活心跳"
    fi

    local tmp="${SW_FILE}.tmp.$$"
    jq -n --arg id "ssh.keepalive" --arg tit "SSH 局域网调试保活" --arg sub "$sub" \
          --argjson en "$en" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$tmp"
    mv -f "$tmp" "$SW_FILE"

    jq -n --arg id "ssh.keepalive" --arg tit "SSH 局域网调试保活" --arg sub "$sub" --argjson en "$en" \
        '{ok:true, app_id:$id, title:$tit, subtitle:$sub, enabled:$en}'
}

CMD="${1:-switch-status}"
case "$CMD" in
    switch-status|status)
        apply_state
        ;;
    switch-toggle|toggle)
        init_cfg
        cur="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        nxt="true"; [ "$cur" = "true" ] && nxt="false"
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson e "$nxt" '.enabled = $e' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        apply_state
        ;;
    switch-on|on)
        init_cfg
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        apply_state
        ;;
    switch-off|off)
        init_cfg
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        apply_state
        ;;
    on-stop|on-uninstall)
        if [ -f "$PID_FILE" ]; then
            p="$(cat "$PID_FILE" 2>/dev/null || true)"
            if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
                pkill -TERM -P "$p" 2>/dev/null || true
                kill "$p" 2>/dev/null || true
                sleep 0.15
                pkill -KILL -P "$p" 2>/dev/null || true
                kill -9 "$p" 2>/dev/null || true
            fi
            rm -f "$PID_FILE"
        fi
        rm -f "$SW_FILE"
        jq -n '{ok:true, app_id:"ssh.keepalive", stopped:true}'
        ;;
    *)
        apply_state
        ;;
esac

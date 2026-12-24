#!/bin/bash
# PlaidBox Headless StatusBar + Switch Starter Helper (L4)
# Demonstrates the 3 mandatory real-car rules:
#   1. Close inherited lock FDs 6..9 immediately (prevents /run/appstore/state.lock deadlock)
#   2. Pure-pipe jq() wrapper (Tesla AppArmor usr.bin.jq blocks direct regular-file open)
#   3. Persistent user config in /opt/games/var/Plugin.<app_id>, zero rootfs writes
set -euo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

jq() {
    local args=() files=() filter_seen=0 has_null_in=0
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg|--argjson) args+=("$1" "${2:-}" "${3:-}"); shift 3 || break ;;
                --indent)        args+=("$1" "${2:-}"); shift 2 || break ;;
                --null-input)    has_null_in=1; args+=("$1"); shift ;;
                --) shift; if [ $# -gt 0 ]; then args+=("$1"); filter_seen=1; shift; fi; while [ $# -gt 0 ]; do files+=("$1"); shift; done; break ;;
                -?*) case "$1" in *n*) has_null_in=1 ;; esac; args+=("$1"); shift ;;
                *)   args+=("$1"); filter_seen=1; shift ;;
            esac
        else
            files+=("$1"); shift
        fi
    done
    if [ "${#files[@]}" -gt 0 ]; then
        /bin/cat "${files[@]}" | /usr/bin/jq "${args[@]}"
    elif [ "$has_null_in" -eq 1 ]; then
        printf '' | /usr/bin/jq "${args[@]}"
    else
        /usr/bin/jq "${args[@]}"
    fi
}

APP_ID="hello.capsule"
DATA_DIR="/opt/games/var/Plugin.${APP_ID}"
STATE_FILE="${DATA_DIR}/state.json"
SW_JSON="/run/appstore/switches/${APP_ID}.json"
SB_JSON="/run/appstore/statusbar/${APP_ID}.json"
mkdir -p "$DATA_DIR" /run/appstore/switches /run/appstore/statusbar

read_enabled() {
    if [ -f "$STATE_FILE" ]; then
        jq -r 'if .enabled == false then "false" else "true" end' "$STATE_FILE" 2>/dev/null || echo "true"
    else
        echo "true"
    fi
}

write_outputs() {
    local en="$1"
    local tmp_sw="${SW_JSON}.tmp.$$"
    local sub="顶栏示例胶囊运行中"
    [ "$en" = "true" ] || sub="已关闭顶栏示例胶囊"
    jq -n --arg id "$APP_ID" --arg tit "示例顶栏胶囊" --arg sub "$sub" --argjson en "$en" --arg ts "$(date -Iseconds)" \
        '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$tmp_sw" && mv -f "$tmp_sw" "$SW_JSON"

    if [ "$en" = "true" ]; then
        local load tmp_sb="${SB_JSON}.tmp.$$"
        load="$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0.00)"
        jq -n --arg id "$APP_ID" --arg det "Load ${load}" --arg ts "$(date -Iseconds)" \
            '{app_id:$id, label:"Demo", detail:$det, theme:"auto", dot:"cyan", online:true, updated_at:$ts}' > "$tmp_sb" && mv -f "$tmp_sb" "$SB_JSON"
    else
        rm -f "$SB_JSON"
    fi
}

ACT="${1:-switch-status}"
case "$ACT" in
    switch-status)
        write_outputs "$(read_enabled)"
        ;;
    switch-on|switch-off|switch-toggle|statusbar-toggle)
        cur="$(read_enabled)"
        nxt="$cur"
        case "$ACT" in
            switch-on)  nxt="true" ;;
            switch-off) nxt="false" ;;
            *)          [ "$cur" = "true" ] && nxt="false" || nxt="true" ;;
        esac
        jq -n --argjson en "$nxt" '{enabled:$en}' > "${STATE_FILE}.tmp.$$" && mv -f "${STATE_FILE}.tmp.$$" "$STATE_FILE"
        write_outputs "$nxt"
        ;;
    on-stop|on-uninstall)
        rm -f "$SB_JSON" "$SW_JSON"
        ;;
    *)
        echo "Usage: $0 {switch-status|switch-toggle|switch-on|switch-off|statusbar-toggle|on-stop|on-uninstall}"
        ;;
esac

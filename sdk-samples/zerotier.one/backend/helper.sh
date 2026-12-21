#!/bin/bash
# ZeroTier L4 Backend Helper v1.1.0
# Supports real /dev/net/tun + zerotier-one OR transparent QEMU Bench simulation,
# full custom topbar styles, saved networks, and in-popover hex-keypad join!
set -euo pipefail

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` pure-pipe confinement)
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
    local rc=0
    if [ "${#files[@]}" -gt 0 ]; then
        local f
        for f in "${files[@]}"; do
            if [ ! -r "$f" ]; then echo "jq: error: Could not open file $f" >&2; return 2; fi
        done
        if [ "${#files[@]}" -eq 1 ]; then
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    fi
    return "$rc"
}

DATA_DIR="/opt/games/var/WebApp.zerotier.one"
CFG_FILE="$DATA_DIR/config.json"
SB_FILE="/run/appstore/statusbar/zerotier.one.json"
SW_FILE="/run/appstore/switches/zerotier.one.json"
ZT_STATE="$DATA_DIR/zt-state"

mkdir -p "$DATA_DIR" "$ZT_STATE" /run/appstore/statusbar /run/appstore/switches

init_cfg() {
    if [ ! -s "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        local itmp="${CFG_FILE}.init.$$"
        cat > "$itmp" <<'EOF'
{
  "enabled": true,
  "network_id": "8056c2e21c000001",
  "show_topbar": true,
  "virtual_ip": "10.147.17.100",
  "node_id": "a9f4c210e8",
  "mode": "auto",
  "style": {
    "label": "ZT",
    "theme": "auto",
    "display_mode": "full",
    "dot": "green",
    "bg_color": "",
    "text_color": "",
    "border_color": "",
    "radius": 16,
    "show_dot": true,
    "anchor": "auto_left"
  },
  "saved_networks": [
    { "id": "8056c2e21c000001", "name": "默认测试内网" }
  ]
}
EOF
        mv -f "$itmp" "$CFG_FILE"
    else
        # Migrate v1.0 configs cleanly to include style & saved_networks
        if ! jq -e 'has("style") and has("saved_networks")' "$CFG_FILE" >/dev/null 2>&1; then
            local mtmp="${CFG_FILE}.mig.$$"
            jq '
                .style = ({
                    label:"ZT", theme:"auto", display_mode:"full", dot:"green",
                    bg_color:"", text_color:"", border_color:"", radius:16,
                    show_dot:true, anchor:"auto_left"
                } + (.style // {}))
                | .saved_networks = (.saved_networks // [{id:(.network_id // "8056c2e21c000001"), name:"默认测试内网"}])
            ' "$CFG_FILE" > "$mtmp" && mv -f "$mtmp" "$CFG_FILE"
        fi
    fi
}

find_zt_bin() {
    local p cand magic
    for p in /opt/games/usr/zerotier/zerotier-one /opt/games/usr/appstore/bin/zerotier-one /usr/sbin/zerotier-one /usr/bin/zerotier-one; do
        if [ -x "$p" ]; then echo "$p"; return 0; fi
    done
    # Auto-import static x86_64 ELF zerotier-one binary from attached USB drive if present
    for cand in /media/*/zerotier-one /media/*/*/zerotier-one; do
        [ -f "$cand" ] || continue
        magic="$(head -c 4 "$cand" 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)"
        if [ "$magic" = "7f454c46" ]; then
            mkdir -p /opt/games/usr/zerotier
            if cp -f "$cand" /opt/games/usr/zerotier/zerotier-one 2>/dev/null; then
                chmod 755 /opt/games/usr/zerotier/zerotier-one 2>/dev/null || true
                echo "/opt/games/usr/zerotier/zerotier-one"
                return 0
            fi
        fi
    done
    echo ""
}

has_tun_dev() {
    if [ -c /dev/net/tun ]; then return 0; fi
    if grep -qw "tun" /proc/misc 2>/dev/null; then
        mkdir -p /dev/net
        mknod /dev/net/tun c 10 200 2>/dev/null || true
        chmod 666 /dev/net/tun 2>/dev/null || true
        [ -c /dev/net/tun ] && return 0
    fi
    return 1
}

apply_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    iptables -C INPUT -i zt+ -j ACCEPT 2>/dev/null || iptables -I INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -C OUTPUT -o zt+ -j ACCEPT 2>/dev/null || iptables -I OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -C INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
}

clear_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    iptables -D INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -D OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -D INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
}

sync_runtime_and_topbar() {
    init_cfg
    local en nwid show_tb vip nid mode="qemu-bench" zt_bin="" real_ip=""
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    [ "$en" = "true" ] || en="false"
    nwid="$(jq -r '.network_id // "8056c2e21c000001"' "$CFG_FILE" 2>/dev/null || echo "8056c2e21c000001")"
    [ -n "$nwid" ] || nwid="8056c2e21c000001"
    show_tb="$(jq -r 'if .show_topbar == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    [ "$show_tb" = "false" ] || show_tb="true"
    vip="$(jq -r '.virtual_ip // "10.147.17.100"' "$CFG_FILE" 2>/dev/null || echo "10.147.17.100")"
    [ -n "$vip" ] || vip="10.147.17.100"
    nid="$(jq -r '.node_id // "a9f4c210e8"' "$CFG_FILE" 2>/dev/null || echo "a9f4c210e8")"
    [ -n "$nid" ] || nid="a9f4c210e8"
    zt_bin="$(find_zt_bin)"

    local st_lbl st_theme st_dmode st_dot st_bg st_txt st_bd st_rad st_sdot st_anchor
    st_lbl="$(jq -r '.style.label // "ZT"' "$CFG_FILE" 2>/dev/null || echo "ZT")"
    [ -n "$st_lbl" ] || st_lbl="ZT"
    st_theme="$(jq -r '.style.theme // "auto"' "$CFG_FILE" 2>/dev/null || echo "auto")"
    st_dmode="$(jq -r '.style.display_mode // "full"' "$CFG_FILE" 2>/dev/null || echo "full")"
    st_dot="$(jq -r '.style.dot // "green"' "$CFG_FILE" 2>/dev/null || echo "green")"
    st_bg="$(jq -r '.style.bg_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_txt="$(jq -r '.style.text_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_bd="$(jq -r '.style.border_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_rad="$(jq -r '.style.radius // 16' "$CFG_FILE" 2>/dev/null || echo 16)"
    [[ "$st_rad" =~ ^[0-9]+$ ]] || st_rad=16
    st_sdot="$(jq -r 'if .style.show_dot == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    [ "$st_sdot" = "false" ] || st_sdot="true"
    st_anchor="$(jq -r '.style.anchor // "auto_left"' "$CFG_FILE" 2>/dev/null || echo "auto_left")"

    if has_tun_dev && [ -n "$zt_bin" ]; then
        mode="real-tun"
        if [ "$en" = "true" ]; then
            apply_fw_rules
            if ! pgrep -f "zerotier-one.*$ZT_STATE" >/dev/null 2>&1; then
                nohup "$zt_bin" -d "$ZT_STATE" >/var/log/appstore-zt-daemon.log 2>&1 </dev/null &
                sleep 1
            fi
            if [ -n "$nwid" ]; then
                "$zt_bin" -q -D"$ZT_STATE" join "$nwid" >/dev/null 2>&1 || true
            fi
            real_ip="$(ip -4 addr show 2>/dev/null | awk '/inet .* zt/ {sub(/\/.*/, "", $2); print $2; exit}' || true)"
            [ -n "$real_ip" ] && vip="$real_ip"
        else
            pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
            clear_fw_rules
        fi
    fi

    if [ "$show_tb" = "true" ]; then
        local dot="gray" det="未连接" onl="false"
        if [ "$en" = "true" ]; then
            dot="$st_dot"
            det="$vip"
            onl="true"
        fi
        local tmp="${SB_FILE}.tmp.$$"
        jq -n --arg id "zerotier.one" --arg lbl "$st_lbl" --arg det "$det" \
              --arg tit "ZeroTier 车载异地组网" --arg sub "NET: ${nwid}" --arg nwid "$nwid" \
              --arg dot "$dot" --argjson onl "$onl" \
              --arg theme "$st_theme" --arg dmode "$st_dmode" --arg anchor "$st_anchor" \
              --arg bgc "$st_bg" --arg txtc "$st_txt" --arg bdc "$st_bd" \
              --argjson rad "$st_rad" --argjson sdot "$st_sdot" --arg ts "$(date -Iseconds)" \
              '{app_id:$id, label:$lbl, detail:$det, title:$tit, subtitle:$sub, nwid:$nwid, dot:$dot, online:$onl, theme:$theme, display_mode:$dmode, anchor:$anchor, bg_color:$bgc, text_color:$txtc, border_color:$bdc, radius:$rad, show_dot:$sdot, updated_at:$ts}' > "$tmp"
        mv -f "$tmp" "$SB_FILE"
    else
        rm -f "$SB_FILE"
    fi

    # Always synchronize Quick Switch Control Center state (/run/appstore/switches/zerotier.one.json)
    local sw_sub sw_tmp="${SW_FILE}.tmp.$$"
    if [ "$en" = "true" ]; then
        sw_sub="已连接 ${vip} · NET ${nwid}"
    else
        sw_sub="已暂停组网 · NET ${nwid}"
    fi
    jq -n --arg id "zerotier.one" --arg tit "ZeroTier 车载异地组网" --arg sub "$sw_sub" \
          --argjson en "$en" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$sw_tmp"
    mv -f "$sw_tmp" "$SW_FILE"

    local style_obj saved_arr
    style_obj="$(jq -c '.style // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"
    saved_arr="$(jq -c '.saved_networks // []' "$CFG_FILE" 2>/dev/null || echo '[]')"

    jq -n --argjson en "$en" --arg nwid "$nwid" --argjson stb "$show_tb" \
          --arg vip "$vip" --arg nid "$nid" --arg mode "$mode" \
          --argjson style "$style_obj" --argjson saved "$saved_arr" \
          --arg has_bin "$([ -n "$zt_bin" ] && echo true || echo false)" \
          --arg has_tun "$(has_tun_dev && echo true || echo false)" \
          '{ok:true, enabled:$en, online:$en, network_id:$nwid, show_topbar:$stb, virtual_ip:(if $en then $vip else "" end), node_id:$nid, mode:$mode, style:$style, saved_networks:$saved, tun_available:($has_tun == "true"), zerotier_bin_found:($has_bin == "true")}'
}

do_join_id() {
    local target_id
    target_id="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    if [[ "$target_id" =~ ^[0-9a-f]{16}$ ]]; then
        local oct=$(( (0x${target_id:14:2} % 200) + 20 ))
        local tmp="${CFG_FILE}.tmp.$$"
        jq --arg n "$target_id" --arg ip "10.147.17.${oct}" '
            .enabled = true
            | .network_id = $n
            | .virtual_ip = $ip
            | .saved_networks = (
                if ((.saved_networks // []) | map(.id) | index($n)) != null
                then (.saved_networks // [])
                else ((.saved_networks // []) + [{id:$n, name:("网络 " + ($n[0:6]) + "...")}])
                end
            )
        ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
    else
        jq -n '{ok:false, message:"Network ID 必须是 16 位十六进制字符（如 8056c2e21c000001）"}'
        exit 1
    fi
}

init_cfg
CMD="${1:-status}"
ARG="${2:-}"
if [ -z "$ARG" ] && [[ "$CMD" == *" "* ]]; then
    ARG="${CMD#* }"
    CMD="${CMD%% *}"
fi

# Support in-popover hex-keypad action: statusbar-join-<16hex>
if [[ "$CMD" == statusbar-join-* ]]; then
    do_join_id "${CMD#statusbar-join-}"
    exit 0
fi

case "$CMD" in
    status|switch-status)
        sync_runtime_and_topbar
        ;;
    toggle|statusbar-toggle|switch-toggle)
        cur="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        nxt="true"
        [ "$cur" = "true" ] && nxt="false"
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson e "$nxt" '.enabled = $e' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    switch-on)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    switch-off)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    join)
        do_join_id "$ARG"
        ;;
    leave)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    topbar)
        stb="true"
        [ "$ARG" = "off" ] || [ "$ARG" = "false" ] && stb="false"
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson s "$stb" '.show_topbar = $s' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    style-b64)
        # Base64-encoded JSON patch for .style (safe against spaces/Chinese/shell quoting)
        patch_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$patch_json" ] && echo "$patch_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            tmp="${CFG_FILE}.tmp.$$"
            jq --argjson p "$patch_json" '.style = ((.style // {}) + $p)' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            sync_runtime_and_topbar
        else
            jq -n '{ok:false, message:"无效样式参数"}'
            exit 1
        fi
        ;;
    save-net-b64)
        # Base64-encoded {"id":"...","name":"..."}
        net_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        nid_new="$(echo "$net_json" | jq -r '.id // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
        nname_new="$(echo "$net_json" | jq -r '.name // ""' 2>/dev/null | cut -c1-24)"
        if [[ "$nid_new" =~ ^[0-9a-f]{16}$ ]]; then
            [ -n "$nname_new" ] || nname_new="网络 ${nid_new:0:6}"
            tmp="${CFG_FILE}.tmp.$$"
            jq --arg id "$nid_new" --arg nm "$nname_new" '
                .saved_networks = (
                    ((.saved_networks // []) | map(select(.id != $id))) + [{id:$id, name:$nm}]
                )
            ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            do_join_id "$nid_new"
        else
            jq -n '{ok:false, message:"收藏网络 ID 必须是 16 位十六进制"}'
            exit 1
        fi
        ;;
    del-net)
        tmp="${CFG_FILE}.tmp.$$"
        jq --arg id "$ARG" '.saved_networks = ((.saved_networks // []) | map(select(.id != $id)))' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar
        ;;
    on-stop|on-uninstall)
        if [ -f "$ZT_STATE/zerotier-one.pid" ]; then
            zp="$(cat "$ZT_STATE/zerotier-one.pid" 2>/dev/null || true)"
            [ -n "$zp" ] && kill "$zp" 2>/dev/null || true
            rm -f "$ZT_STATE/zerotier-one.pid"
        fi
        clear_fw_rules
        rm -f "$SB_FILE" "$SW_FILE"
        jq -n '{ok:true, app_id:"zerotier.one", stopped:true}'
        ;;
    *)
        sync_runtime_and_topbar
        ;;
esac

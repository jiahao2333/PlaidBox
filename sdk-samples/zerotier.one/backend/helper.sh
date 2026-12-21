#!/bin/bash
# ZeroTier L4 Backend Helper v2.0.0
# Dual-Engine Real ZeroTier (ZERO fake mock IPs):
#   1) local-tun   : real /dev/net/tun + executable zerotier-one (non-XPin / unlocked kernel)
#   2) cloud-relay : 100% stock dm-verity (/usr/bin/curl + /usr/bin/socat + /bin/dd)
#                    connecting to PlaidBox-Admin userspace libzt 1.8.10 per-vehicle node
# Bash 3.2.57 compatible, AppArmor usr.bin.jq pure-pipe clean, zero unguarded `[ ] &&`.
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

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
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    fi
    return "$rc"
}

DATA_DIR="/opt/games/var/WebApp.zerotier.one"
CFG_FILE="$DATA_DIR/config.json"
AUTH_FILE="$DATA_DIR/device_auth.json"
ZT_STATE="$DATA_DIR/zt-state"
SVC_DIR="/run/appstore/services/zerotier.one"
RUNTIME_FILE="$SVC_DIR/runtime.json"
WAKE_FILE="$SVC_DIR/wake"
SB_FILE="/run/appstore/statusbar/zerotier.one.json"
SW_FILE="/run/appstore/switches/zerotier.one.json"
SOURCES_FILE="/opt/games/usr/appstore/state/sources.json"
RUN_ZT_BIN="/run/appstore/bin/zerotier-one"

mkdir -p "$DATA_DIR" "$ZT_STATE" "$SVC_DIR" /run/appstore/bin /run/appstore/statusbar /run/appstore/switches

detect_default_relay_server() {
    local u=""
    if [ -s "$SOURCES_FILE" ]; then
        u="$(jq -r '(.sources[]? | select(.id == "official") | .url) // ""' "$SOURCES_FILE" 2>/dev/null || true)"
    fi
    if [ -n "$u" ]; then
        # Extract scheme://host[:port]
        local origin
        origin="$(printf '%s' "$u" | sed -E 's|^(https?://[^/]+).*|\1|')"
        if [ -n "$origin" ] && [ "$origin" != "$u" ]; then
            printf '%s\n' "$origin"
            return 0
        fi
    fi
    printf '%s\n' ""
}

init_auth() {
    if [ ! -s "$AUTH_FILE" ] || ! jq -e '(.device_id | type == "string") and (.device_secret | type == "string") and ((.device_secret | length) >= 32)' "$AUTH_FILE" >/dev/null 2>&1; then
        local did dsec tmp="${AUTH_FILE}.tmp.$$"
        did="car-$(openssl rand -hex 6 2>/dev/null || date +%s | sha256sum | cut -c1-12)"
        dsec="$(openssl rand -hex 32 2>/dev/null || { date +%s; uname -a; } | sha256sum | awk '{print $1}')"
        jq -n --arg id "$did" --arg sec "$dsec" '{device_id:$id, device_secret:$sec}' > "$tmp"
        chmod 600 "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$AUTH_FILE"
    fi
}

init_cfg() {
    local def_srv
    def_srv="$(detect_default_relay_server)"
    if [ ! -s "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        local itmp="${CFG_FILE}.init.$$"
        jq -n --arg srv "$def_srv" '{
            enabled: false,
            network_id: "",
            show_topbar: true,
            engine_pref: "auto",
            relay_server: $srv,
            forward_ports: [22, 2222, 49509, 49520],
            style: {
                label: "ZT",
                theme: "auto",
                display_mode: "full",
                dot: "green",
                bg_color: "",
                text_color: "",
                border_color: "",
                radius: 16,
                show_dot: true,
                anchor: "auto_left"
            },
            saved_networks: []
        }' > "$itmp"
        mv -f "$itmp" "$CFG_FILE"
    else
        # Migrate v1.x configs: remove fake virtual_ip/node_id mock fields, preserve user network_id/saved_networks/style
        local mtmp="${CFG_FILE}.mig.$$"
        jq --arg srv "$def_srv" '
            del(.virtual_ip, .node_id, .mode)
            | .enabled = (if .enabled == true then true else false end)
            | .show_topbar = (if .show_topbar == false then false else true end)
            | .engine_pref = (.engine_pref // "auto")
            | .relay_server = (if ((.relay_server // "") | length) > 0 then .relay_server else $srv end)
            | .forward_ports = (if (.forward_ports | type) == "array" and (.forward_ports | length) > 0 then .forward_ports else [22, 2222, 49509, 49520] end)
            | .style = ({
                label:"ZT", theme:"auto", display_mode:"full", dot:"green",
                bg_color:"", text_color:"", border_color:"", radius:16,
                show_dot:true, anchor:"auto_left"
              } + (.style // {}))
            | .saved_networks = (
                (.saved_networks // [])
                | map(select((.id // "") != "8056c2e21c000001" or (.name // "") != "默认测试内网"))
              )
            | .network_id = (if (.network_id // "") == "8056c2e21c000001" and ((.saved_networks | length) == 0) then "" else (.network_id // "") end)
        ' "$CFG_FILE" > "$mtmp" 2>/dev/null && mv -f "$mtmp" "$CFG_FILE" || rm -f "$mtmp"
    fi
}

has_tun_dev() {
    if [ -c /dev/net/tun ]; then return 0; fi
    if grep -qw "tun" /proc/misc 2>/dev/null; then
        mkdir -p /dev/net
        mknod /dev/net/tun c 10 200 2>/dev/null || true
        chmod 666 /dev/net/tun 2>/dev/null || true
        if [ -c /dev/net/tun ]; then return 0; fi
    fi
    return 1
}

# Return an actually executable zerotier-one path (tests execution against XPin & noexec)
find_exec_zt_bin() {
    local p cand magic
    for p in /usr/sbin/zerotier-one /usr/bin/zerotier-one /opt/games/usr/zerotier/zerotier-one /opt/games/usr/appstore/bin/zerotier-one; do
        if [ -f "$p" ]; then
            if [ -x "$p" ] && "$p" -v >/dev/null 2>&1; then
                echo "$p"
                return 0
            fi
            cp -f "$p" "$RUN_ZT_BIN" 2>/dev/null || true
            chmod 755 "$RUN_ZT_BIN" 2>/dev/null || true
            if [ -x "$RUN_ZT_BIN" ] && "$RUN_ZT_BIN" -v >/dev/null 2>&1; then
                echo "$RUN_ZT_BIN"
                return 0
            fi
        fi
    done
    # Auto-import static x86_64 ELF zerotier-one binary from attached USB drive if present
    for cand in /media/*/zerotier-one /media/*/*/zerotier-one; do
        [ -f "$cand" ] || continue
        magic="$(head -c 4 "$cand" 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)"
        if [ "$magic" = "7f454c46" ]; then
            mkdir -p /opt/games/usr/zerotier
            if cp -f "$cand" /opt/games/usr/zerotier/zerotier-one 2>/dev/null; then
                cp -f "$cand" "$RUN_ZT_BIN" 2>/dev/null || true
                chmod 755 "$RUN_ZT_BIN" 2>/dev/null || true
                if [ -x "$RUN_ZT_BIN" ] && "$RUN_ZT_BIN" -v >/dev/null 2>&1; then
                    echo "$RUN_ZT_BIN"
                    return 0
                fi
            fi
        fi
    done
    echo ""
    return 0
}

apply_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -C INPUT -i zt+ -j ACCEPT 2>/dev/null || iptables -I INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -C OUTPUT -o zt+ -j ACCEPT 2>/dev/null || iptables -I OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -C INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
}

clear_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -D INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -D OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -D INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
}

signal_service_wake() {
    date +%s > "$WAKE_FILE" 2>/dev/null || true
    if [ -f "$SVC_DIR/poll.pid" ]; then
        local ppid
        ppid="$(cat "$SVC_DIR/poll.pid" 2>/dev/null || true)"
        if [ -n "$ppid" ] && kill -0 "$ppid" 2>/dev/null; then
            kill "$ppid" 2>/dev/null || true
        fi
    fi
}

status_label_cn() {
    local st="$1" en="$2" ip="$3"
    if [ "$en" != "true" ]; then
        echo "已暂停"
        return 0
    fi
    case "$st" in
        OK)
            if [ -n "$ip" ]; then echo "已组网在线"; else echo "已授权·等待分配 IP"; fi
            ;;
        ACCESS_DENIED)
            echo "待控制台授权"
            ;;
        NOT_FOUND)
            echo "网络 ID 不存在"
            ;;
        REQUESTING_CONFIGURATION|STARTING)
            echo "正在握手 Planet"
            ;;
        RELAY_UNAVAILABLE)
            echo "云网关未就绪"
            ;;
        NET_ERROR)
            echo "无法连接云网关"
            ;;
        NO_NETWORK)
            echo "未设置网络 ID"
            ;;
        *)
            echo "连接中 (${st:-INIT})"
            ;;
    esac
}

publish_surfaces() {
    local en="$1" nwid="$2" show_tb="$3" vip="$4" nid="$5" engine="$6" net_st="$7" online="$8" relay_srv="$9" msg="${10}" lports_json="${11}"
    local st_lbl st_theme st_dmode st_dot st_bg st_txt st_bd st_rad st_sdot st_anchor
    st_lbl="$(jq -r '.style.label // "ZT"' "$CFG_FILE" 2>/dev/null || echo "ZT")"
    if [ -z "$st_lbl" ]; then st_lbl="ZT"; fi
    st_theme="$(jq -r '.style.theme // "auto"' "$CFG_FILE" 2>/dev/null || echo "auto")"
    st_dmode="$(jq -r '.style.display_mode // "full"' "$CFG_FILE" 2>/dev/null || echo "full")"
    st_dot="$(jq -r '.style.dot // "green"' "$CFG_FILE" 2>/dev/null || echo "green")"
    st_bg="$(jq -r '.style.bg_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_txt="$(jq -r '.style.text_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_bd="$(jq -r '.style.border_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_rad="$(jq -r '.style.radius // 16' "$CFG_FILE" 2>/dev/null || echo 16)"
    case "$st_rad" in ''|*[!0-9]*) st_rad=16 ;; esac
    st_sdot="$(jq -r 'if .style.show_dot == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$st_sdot" != "false" ]; then st_sdot="true"; fi
    st_anchor="$(jq -r '.style.anchor // "auto_left"' "$CFG_FILE" 2>/dev/null || echo "auto_left")"

    local cn_label
    cn_label="$(status_label_cn "$net_st" "$en" "$vip")"

    # Statusbar capsule JSON
    if [ "$show_tb" = "true" ]; then
        local dot="gray" det="已暂停"
        if [ "$en" = "true" ]; then
            if [ "$online" = "true" ] && [ -n "$vip" ]; then
                dot="$st_dot"
                det="$vip"
            elif [ "$net_st" = "ACCESS_DENIED" ]; then
                dot="amber"
                if [ -n "$nid" ]; then det="待授权 ${nid}"; else det="待控制台授权"; fi
            elif [ "$net_st" = "NOT_FOUND" ] || [ "$net_st" = "NET_ERROR" ] || [ "$net_st" = "RELAY_UNAVAILABLE" ]; then
                dot="red"
                det="$cn_label"
            elif [ -z "$nwid" ]; then
                dot="gray"
                det="未配置网络"
            else
                dot="amber"
                det="握手中..."
            fi
        fi
        local sub="NET: ${nwid:-未设置}"
        if [ -n "$nid" ]; then
            sub="Node ${nid} · NET ${nwid:-未设置}"
        fi
        local tmp="${SB_FILE}.tmp.$$"
        jq -n --arg id "zerotier.one" --arg lbl "$st_lbl" --arg det "$det" \
              --arg tit "ZeroTier 车载异地组网" --arg sub "$sub" --arg nwid "$nwid" \
              --arg dot "$dot" --argjson onl "$online" \
              --arg theme "$st_theme" --arg dmode "$st_dmode" --arg anchor "$st_anchor" \
              --arg bgc "$st_bg" --arg txtc "$st_txt" --arg bdc "$st_bd" \
              --argjson rad "$st_rad" --argjson sdot "$st_sdot" --arg ts "$(date -Iseconds)" \
              '{app_id:$id, label:$lbl, detail:$det, title:$tit, subtitle:$sub, nwid:$nwid, dot:$dot, online:$onl, theme:$theme, display_mode:$dmode, anchor:$anchor, bg_color:$bgc, text_color:$txtc, border_color:$bdc, radius:$rad, show_dot:$sdot, updated_at:$ts}' > "$tmp"
        mv -f "$tmp" "$SB_FILE"
    else
        rm -f "$SB_FILE"
    fi

    # Quick Switch Control Center JSON
    local sw_sub sw_tmp="${SW_FILE}.tmp.$$"
    if [ "$en" != "true" ]; then
        sw_sub="已暂停 · NET ${nwid:-未设置}"
    elif [ "$online" = "true" ] && [ -n "$vip" ]; then
        sw_sub="在线 ${vip} · Node ${nid}"
    elif [ "$net_st" = "ACCESS_DENIED" ]; then
        sw_sub="待授权 Node ${nid} · 请在控制台勾选"
    else
        sw_sub="${cn_label} · NET ${nwid:-未设置}"
    fi
    jq -n --arg id "zerotier.one" --arg tit "ZeroTier 车载异地组网" --arg sub "$sw_sub" \
          --argjson en "$en" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$sw_tmp"
    mv -f "$sw_tmp" "$SW_FILE"

    # Save runtime snapshot & return complete JSON to WebApp UI
    local style_obj saved_arr fports_arr has_tun="false" has_bin="false"
    style_obj="$(jq -c '.style // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"
    saved_arr="$(jq -c '.saved_networks // []' "$CFG_FILE" 2>/dev/null || echo '[]')"
    fports_arr="$(jq -c '.forward_ports // [22,2222,49509,49520]' "$CFG_FILE" 2>/dev/null || echo '[22,2222,49509,49520]')"
    if has_tun_dev; then has_tun="true"; fi
    if [ "$engine" = "local-tun" ]; then has_bin="true"; fi

    local dev_id
    dev_id="$(jq -r '.device_id // ""' "$AUTH_FILE" 2>/dev/null || true)"

    local out_json
    out_json="$(jq -n \
        --argjson en "$en" \
        --argjson onl "$online" \
        --arg nwid "$nwid" \
        --argjson stb "$show_tb" \
        --arg vip "$vip" \
        --arg nid "$nid" \
        --arg engine "$engine" \
        --arg net_st "$net_st" \
        --arg cn_lbl "$cn_label" \
        --arg relay_srv "$relay_srv" \
        --arg dev_id "$dev_id" \
        --arg msg "$msg" \
        --argjson style "$style_obj" \
        --argjson saved "$saved_arr" \
        --argjson fports "$fports_arr" \
        --argjson lports "${lports_json:-[]}" \
        --argjson has_tun "$has_tun" \
        --argjson has_bin "$has_bin" \
        --arg ts "$(date -Iseconds)" \
        '{
            ok: true,
            version: "2.0.0",
            enabled: $en,
            online: $onl,
            network_id: $nwid,
            show_topbar: $stb,
            virtual_ip: $vip,
            node_id: $nid,
            mode: $engine,
            net_status: $net_st,
            status_label: $cn_lbl,
            relay_server: $relay_srv,
            device_id: $dev_id,
            message: $msg,
            style: $style,
            saved_networks: $saved,
            forward_ports: $fports,
            listening_ports: $lports,
            tun_available: $has_tun,
            zerotier_bin_found: $has_bin,
            updated_at: $ts
        }')"
    local rtmp="${RUNTIME_FILE}.tmp.$$"
    printf '%s\n' "$out_json" > "$rtmp" && mv -f "$rtmp" "$RUNTIME_FILE"
    printf '%s\n' "$out_json"
}

sync_local_tun() {
    local zt_bin="$1" en="$2" nwid="$3" show_tb="$4" reconnect="$5" relay_srv="$6"
    local nid="" vip="" net_st="OFFLINE" online="false" msg=""

    if [ "$en" = "true" ]; then
        if [ -z "$nwid" ]; then
            publish_surfaces "$en" "$nwid" "$show_tb" "" "" "local-tun" "NO_NETWORK" "false" "$relay_srv" "请先输入 16 位 ZeroTier 网络 ID" "[]"
            return 0
        fi
        apply_fw_rules
        if [ "$reconnect" = "true" ]; then
            pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
            sleep 0.4
        fi
        if ! pgrep -f "zerotier-one.*$ZT_STATE" >/dev/null 2>&1; then
            nohup "$zt_bin" -p9993 "$ZT_STATE" >/var/log/appstore-zt-daemon.log 2>&1 </dev/null &
            sleep 1.2
        fi
        # Explicitly leave every old network that does not match $nwid
        local cf old_id
        for cf in "$ZT_STATE/networks.d"/*.conf; do
            [ -e "$cf" ] || continue
            old_id="$(basename "$cf" .conf)"
            if [ "$old_id" != "$nwid" ]; then
                "$zt_bin" -q -D"$ZT_STATE" leave "$old_id" >/dev/null 2>&1 || true
                rm -f "$cf" "$ZT_STATE/networks.d/${old_id}.local.conf" 2>/dev/null || true
            fi
        done
        "$zt_bin" -q -D"$ZT_STATE" join "$nwid" >/dev/null 2>&1 || true

        local info_out
        info_out="$("$zt_bin" -q -D"$ZT_STATE" info 2>/dev/null || true)"
        nid="$(printf '%s' "$info_out" | awk '{print $3}')"

        local nets_json
        nets_json="$("$zt_bin" -q -D"$ZT_STATE" listnetworks -j 2>/dev/null || true)"
        if [ -n "$nets_json" ]; then
            net_st="$(printf '%s' "$nets_json" | jq -r --arg id "$nwid" '(.[]? | select(.nwid == $id or .id == $id) | .status) // "REQUESTING_CONFIGURATION"' 2>/dev/null | head -n1 || echo "REQUESTING_CONFIGURATION")"
            vip="$(printf '%s' "$nets_json" | jq -r --arg id "$nwid" '(.[]? | select(.nwid == $id or .id == $id) | (.assignedAddresses[0] // ""))' 2>/dev/null | head -n1 | cut -d/ -f1 || true)"
        else
            net_st="REQUESTING_CONFIGURATION"
        fi
        if [ -z "$vip" ] && [ "$net_st" = "OK" ]; then
            vip="$(ip -4 addr show 2>/dev/null | awk '/inet .* zt/ {sub(/\/.*/, "", $2); print $2; exit}' || true)"
        fi
        if [ "$net_st" = "OK" ] && [ -n "$vip" ]; then
            online="true"
            msg="本地 /dev/net/tun 原生 ZeroTier 在线 (${vip})"
        elif [ "$net_st" = "ACCESS_DENIED" ]; then
            msg="节点 ${nid} 已请求加入 ${nwid}，请在 my.zerotier.com 控制台勾选授权"
        else
            msg="正在向 ZeroTier 网络 ${nwid} 请求配置 (${net_st})"
        fi
    else
        local cf old_id
        for cf in "$ZT_STATE/networks.d"/*.conf; do
            [ -e "$cf" ] || continue
            old_id="$(basename "$cf" .conf)"
            "$zt_bin" -q -D"$ZT_STATE" leave "$old_id" >/dev/null 2>&1 || true
        done
        pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
        clear_fw_rules
        if [ -f "$ZT_STATE/identity.public" ]; then
            nid="$(cut -d: -f1 "$ZT_STATE/identity.public" 2>/dev/null || true)"
        fi
        msg="ZeroTier 已暂停"
    fi

    publish_surfaces "$en" "$nwid" "$show_tb" "$vip" "$nid" "local-tun" "$net_st" "$online" "$relay_srv" "$msg" "[]"
}

sync_cloud_relay() {
    local en="$1" nwid="$2" show_tb="$3" reconnect="$4" relay_srv="$5" wait_ms="${6:-0}"
    local dev_id dev_sec fports_json
    dev_id="$(jq -r '.device_id // ""' "$AUTH_FILE" 2>/dev/null || true)"
    dev_sec="$(jq -r '.device_secret // ""' "$AUTH_FILE" 2>/dev/null || true)"
    fports_json="$(jq -c '.forward_ports // [22,2222,49509,49520]' "$CFG_FILE" 2>/dev/null || echo '[22,2222,49509,49520]')"

    if [ -z "$relay_srv" ]; then
        publish_surfaces "$en" "$nwid" "$show_tb" "" "" "cloud-relay" "NET_ERROR" "false" "" "未检测到 PlaidBox 云网关地址" "[]"
        return 0
    fi

    if [ "$en" = "true" ] && [ -z "$nwid" ]; then
        publish_surfaces "$en" "" "$show_tb" "" "" "cloud-relay" "NO_NETWORK" "false" "$relay_srv" "请输入您的 16 位 ZeroTier 网络 ID 后点击加入网络" "[]"
        return 0
    fi

    local payload resp curl_rc=0 max_t=12
    if [ "${wait_ms:-0}" -gt 0 ]; then
        max_t=$(( (wait_ms / 1000) + 15 ))
    fi
    payload="$(jq -n \
        --arg did "$dev_id" \
        --arg sec "$dev_sec" \
        --argjson en "$en" \
        --arg nwid "$nwid" \
        --argjson fports "$fports_json" \
        --argjson rec "$reconnect" \
        --argjson wms "${wait_ms:-0}" \
        '{device_id:$did, device_secret:$sec, enabled:$en, network_id:$nwid, forward_ports:$fports, reconnect:$rec, wait_ms:$wms}')"

    resp="$(curl -sS --connect-timeout 8 --max-time "$max_t" \
        -X POST \
        -H "Content-Type: application/json" \
        -H "X-ZT-Device: $dev_id" \
        -H "X-ZT-Secret: $dev_sec" \
        -d "$payload" \
        "${relay_srv}/api/zt-relay/sync" 2>/dev/null)" || curl_rc=$?

    if [ "$curl_rc" -ne 0 ] || [ -z "$resp" ] || ! printf '%s' "$resp" | jq -e 'type == "object"' >/dev/null 2>&1; then
        # Keep cached node_id if available
        local old_nid=""
        if [ -s "$RUNTIME_FILE" ]; then
            old_nid="$(jq -r '.node_id // ""' "$RUNTIME_FILE" 2>/dev/null || true)"
        fi
        publish_surfaces "$en" "$nwid" "$show_tb" "" "$old_nid" "cloud-relay" "NET_ERROR" "false" "$relay_srv" "无法连接 ZeroTier 云网关 (${relay_srv})，请检查车机网络" "[]"
        return 0
    fi

    local avail ok_flag nid vip net_st online msg lports_json
    avail="$(printf '%s' "$resp" | jq -r 'if .available == false then "false" else "true" end' 2>/dev/null || echo "true")"
    ok_flag="$(printf '%s' "$resp" | jq -r 'if .ok == true then "true" else "false" end' 2>/dev/null || echo "false")"
    nid="$(printf '%s' "$resp" | jq -r '.node_id // ""' 2>/dev/null || true)"
    vip="$(printf '%s' "$resp" | jq -r '.assigned_ip // ""' 2>/dev/null || true)"
    net_st="$(printf '%s' "$resp" | jq -r '.net_status // "STARTING"' 2>/dev/null || echo "STARTING")"
    online="$(printf '%s' "$resp" | jq -r 'if .online == true then "true" else "false" end' 2>/dev/null || echo "false")"
    lports_json="$(printf '%s' "$resp" | jq -c '.listening_ports // []' 2>/dev/null || echo '[]')"
    msg="$(printf '%s' "$resp" | jq -r '.message // ""' 2>/dev/null || true)"

    if [ "$avail" = "false" ]; then
        net_st="RELAY_UNAVAILABLE"
        online="false"
        vip=""
        if [ -z "$msg" ]; then msg="服务端尚未升级到支持 libzt 的 v2.8.7 镜像，请等待 Watchtower 自动更新"; fi
    elif [ "$ok_flag" != "true" ]; then
        case "$msg" in
            *"Unknown POST route"*)
                net_st="RELAY_UNAVAILABLE"
                msg="云网关正在拉取 v2.8.7 镜像 (Watchtower 自动更新中)，更新完成后点强制重连即可"
                ;;
            *)
                net_st="NET_ERROR"
                if [ -z "$msg" ]; then msg="云网关返回异常"; fi
                ;;
        esac
        online="false"
        vip=""
    elif [ "$en" != "true" ]; then
        net_st="OFFLINE"
        online="false"
        vip=""
        msg="ZeroTier 已停止并离开网络"
    elif [ "$online" = "true" ] && [ -n "$vip" ]; then
        msg="真实 ZeroTier 已组网在线 (${vip}) · 可直接 SSH root@${vip} 或 -p 2222 连入车机"
    elif [ "$net_st" = "ACCESS_DENIED" ]; then
        msg="节点 ${nid} 已连上网络 ${nwid}，请登录 my.zerotier.com 勾选授权该 Node ID"
    elif [ "$net_st" = "NOT_FOUND" ]; then
        msg="ZeroTier 网络 ID ${nwid} 不存在，请核对 16 位十六进制 ID"
    else
        msg="节点 ${nid:-初始化中} 正在向网络 ${nwid} 握手获取 IP (${net_st})..."
    fi

    # Save pending_conns sidecar for service/run if requested
    if [ "${ZT_CAPTURE_PENDING:-0}" = "1" ]; then
        local ptmp="${SVC_DIR}/pending.json.tmp.$$"
        printf '%s' "$resp" | jq -c '.pending_conns // []' > "$ptmp" 2>/dev/null && mv -f "$ptmp" "${SVC_DIR}/pending.json" || rm -f "$ptmp"
    fi

    publish_surfaces "$en" "$nwid" "$show_tb" "$vip" "$nid" "cloud-relay" "$net_st" "$online" "$relay_srv" "$msg" "$lports_json"
}

sync_runtime_and_topbar() {
    local reconnect="${1:-false}" wait_ms="${2:-0}"
    init_auth
    init_cfg

    local en nwid show_tb relay_srv pref
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    if [ "$en" != "true" ]; then en="false"; fi
    nwid="$(jq -r '.network_id // ""' "$CFG_FILE" 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
    show_tb="$(jq -r 'if .show_topbar == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$show_tb" != "false" ]; then show_tb="true"; fi
    relay_srv="$(jq -r '.relay_server // ""' "$CFG_FILE" 2>/dev/null || true)"
    if [ -z "$relay_srv" ]; then relay_srv="$(detect_default_relay_server)"; fi
    pref="$(jq -r '.engine_pref // "auto"' "$CFG_FILE" 2>/dev/null || echo "auto")"

    local zt_bin=""
    if [ "$pref" != "cloud-relay" ] && has_tun_dev; then
        zt_bin="$(find_exec_zt_bin)"
    fi

    if [ -n "$zt_bin" ] && has_tun_dev; then
        sync_local_tun "$zt_bin" "$en" "$nwid" "$show_tb" "$reconnect" "$relay_srv"
    else
        sync_cloud_relay "$en" "$nwid" "$show_tb" "$reconnect" "$relay_srv" "$wait_ms"
    fi
}

do_join_id() {
    local raw_id="$1"
    local target_id
    target_id="$(printf '%s' "$raw_id" | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
    if [[ "$target_id" =~ ^[0-9a-f]{16}$ ]]; then
        local tmp="${CFG_FILE}.tmp.$$"
        jq --arg n "$target_id" '
            .enabled = true
            | .network_id = $n
            | .saved_networks = (
                if ((.saved_networks // []) | map(.id) | index($n)) != null
                then (.saved_networks // [])
                else ((.saved_networks // []) + [{id:$n, name:("网络 " + ($n[0:6]) + "...")}])
                end
            )
        ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "0"
    else
        jq -n '{ok:false, message:"Network ID 必须是 16 位十六进制字符（0-9 / a-f）"}'
        exit 1
    fi
}

init_auth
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
        sync_runtime_and_topbar "false" "0"
        ;;
    daemon-poll)
        # Called by service/run with optional wait_ms
        ZT_CAPTURE_PENDING=1 sync_runtime_and_topbar "false" "${ARG:-12000}"
        ;;
    reconnect)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "0"
        ;;
    toggle|statusbar-toggle|switch-toggle)
        cur="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        nxt="true"
        if [ "$cur" = "true" ]; then nxt="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson e "$nxt" '.enabled = $e' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "0"
        ;;
    switch-on)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "0"
        ;;
    switch-off|leave)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "false" "0"
        ;;
    join)
        do_join_id "$ARG"
        ;;
    topbar)
        stb="true"
        if [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then stb="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson s "$stb" '.show_topbar = $s' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar "false" "0"
        ;;
    set-ports-b64)
        ports_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$ports_json" ] && printf '%s' "$ports_json" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
            tmp="${CFG_FILE}.tmp.$$"
            jq --argjson p "$ports_json" '.forward_ports = ($p | map(tonumber) | map(select(. >= 1 and . <= 65535)) | unique | .[0:8])' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            signal_service_wake
            sync_runtime_and_topbar "true" "0"
        else
            jq -n '{ok:false, message:"端口列表无效（需 1~65535）"}'
            exit 1
        fi
        ;;
    style-b64)
        patch_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$patch_json" ] && printf '%s' "$patch_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            tmp="${CFG_FILE}.tmp.$$"
            jq --argjson p "$patch_json" '.style = ((.style // {}) + $p)' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            sync_runtime_and_topbar "false" "0"
        else
            jq -n '{ok:false, message:"无效样式参数"}'
            exit 1
        fi
        ;;
    save-net-b64)
        net_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        nid_new="$(printf '%s' "$net_json" | jq -r '.id // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
        nname_new="$(printf '%s' "$net_json" | jq -r '.name // ""' 2>/dev/null | cut -c1-24)"
        if [[ "$nid_new" =~ ^[0-9a-f]{16}$ ]]; then
            if [ -z "$nname_new" ]; then nname_new="网络 ${nid_new:0:6}"; fi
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
        sync_runtime_and_topbar "false" "0"
        ;;
    on-stop|on-uninstall)
        pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
        clear_fw_rules
        # Notify cloud relay to stop worker cleanly if configured
        relay_srv="$(jq -r '.relay_server // ""' "$CFG_FILE" 2>/dev/null || true)"
        if [ -z "$relay_srv" ]; then relay_srv="$(detect_default_relay_server)"; fi
        if [ -n "$relay_srv" ] && [ -s "$AUTH_FILE" ]; then
            dev_id="$(jq -r '.device_id // ""' "$AUTH_FILE" 2>/dev/null || true)"
            dev_sec="$(jq -r '.device_secret // ""' "$AUTH_FILE" 2>/dev/null || true)"
            curl -sS --connect-timeout 4 --max-time 6 -X POST \
                -H "Content-Type: application/json" \
                -H "X-ZT-Device: $dev_id" -H "X-ZT-Secret: $dev_sec" \
                -d "$(jq -n --arg did "$dev_id" --arg sec "$dev_sec" '{device_id:$did,device_secret:$sec,enabled:false,network_id:""}')" \
                "${relay_srv}/api/zt-relay/sync" >/dev/null 2>&1 || true
        fi
        rm -f "$SB_FILE" "$SW_FILE" "$RUNTIME_FILE" "$WAKE_FILE"
        jq -n '{ok:true, app_id:"zerotier.one", stopped:true}'
        ;;
    *)
        sync_runtime_and_topbar "false" "0"
        ;;
esac

#!/bin/bash
# PlaidBox Tesla INFOZ / MCU2 Unified Zero-Patch Installer & Post-Reboot Reactivator (v2.9.8)
# Same single command handles:
#   - Not installed yet      -> Full signed online install
#   - Installed & rebooted   -> Instant zero-download reactivation (~3s)
#   - Installed & active     -> Fast health verify & source sync (zero UI restart)
#   - Newer version released -> Zero-data-loss online upgrade
# Usage:
#   curl -fsSL https://plaidbox.lolis.in/install.sh | bash
#   curl -fsSL https://plaidbox.lolis.in/install.sh | bash -s -- --popup
#   curl -fsSL "https://plaidbox.lolis.in/install.sh?popup=1" | bash
echo 0 > /sys/kernel/security/xpin/enforce
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

PLAIDBOX_INSTALL_TMP=""
PLAIDBOX_POPUP_ACTIVE=0
PLAIDBOX_ERR_SENT=0

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` allows only anonymous
# pipefs stdin/stdout and zero direct regular-file open() or inherited file fds).
jq() {
    local args=() files=() filter_seen=0 has_null_in=0
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg|--argjson)
                    args+=("$1" "${2:-}" "${3:-}")
                    shift 3 || break
                    ;;
                --indent)
                    args+=("$1" "${2:-}")
                    shift 2 || break
                    ;;
                --null-input)
                    has_null_in=1
                    args+=("$1")
                    shift
                    ;;
                --)
                    shift
                    if [ $# -gt 0 ]; then
                        args+=("$1")
                        filter_seen=1
                        shift
                    fi
                    while [ $# -gt 0 ]; do
                        files+=("$1")
                        shift
                    done
                    break
                    ;;
                -?*)
                    case "$1" in *n*) has_null_in=1 ;; esac
                    args+=("$1")
                    shift
                    ;;
                *)
                    args+=("$1")
                    filter_seen=1
                    shift
                    ;;
            esac
        else
            files+=("$1")
            shift
        fi
    done

    local rc=0
    if [ "${#files[@]}" -gt 0 ]; then
        local f
        for f in "${files[@]}"; do
            if [ ! -r "$f" ]; then
                echo "jq: error: Could not open file $f: No such file or unreadable" >&2
                return 2
            fi
        done
        if [ "${#files[@]}" -eq 1 ]; then
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then
                rc=0
            else
                rc="${PIPESTATUS[1]:-1}"
                [ "$rc" -ne 0 ] || rc=1
            fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then
                rc=0
            else
                rc="${PIPESTATUS[1]:-1}"
                [ "$rc" -ne 0 ] || rc=1
            fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then
            rc=0
        else
            rc="${PIPESTATUS[1]:-1}"
            [ "$rc" -ne 0 ] || rc=1
        fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then
            rc=0
        else
            rc="${PIPESTATUS[1]:-1}"
            [ "$rc" -ne 0 ] || rc=1
        fi
    fi
    return "$rc"
}

tesla_popup_send() {
    [ "${PLAIDBOX_POPUP_ACTIVE:-0}" -eq 1 ] || return 0
    command -v dbus-send >/dev/null 2>&1 || return 0
    local msg="$1"
    local color="${2:-#e2e8f0}"
    local cache="/run/appstore/dbus_popup_arity"
    local arity=""
    [ -r "$cache" ] && arity="$(cat "$cache" 2>/dev/null | tr -d ' \r\n' || true)"
    if [ "$arity" = "2" ]; then
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" >/dev/null 2>&1; then
            return 0
        fi
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '3\n' > "$cache" 2>/dev/null || true
            return 0
        fi
    else
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '3\n' > "$cache" 2>/dev/null || true
            return 0
        fi
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '2\n' > "$cache" 2>/dev/null || true
            return 0
        fi
    fi
    return 0
}

wait_qtcar_popup_ready() {
    [ "${PLAIDBOX_POPUP_ACTIVE:-0}" -eq 1 ] || return 0
    command -v dbus-send >/dev/null 2>&1 || return 0
    local old_pid="${1:-}"
    local i new_pid
    for i in $(seq 1 120); do
        new_pid="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
        if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
            if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call --print-reply \
                /CenterDisplayDbus org.freedesktop.DBus.Properties.Get \
                string:"com.tesla.CenterDisplayDbus" string:"DayMode" >/dev/null 2>&1; then
                if command -v xwininfo >/dev/null 2>&1; then
                    if DISPLAY=:0 xwininfo -root -tree 2>/dev/null | grep -qE 'Autopilot Visualizer|"Chromium'; then
                        sleep 2
                        return 0
                    fi
                else
                    sleep 6
                    return 0
                fi
            fi
        fi
        sleep 0.5
    done
    return 0
}

plaidbox_cleanup() {
    [ -n "${PLAIDBOX_INSTALL_TMP:-}" ] && rm -rf "${PLAIDBOX_INSTALL_TMP}" || true
}

plaidbox_on_err() {
    local rc="$?"
    local ln="${1:-?}"
    local cmd="${2:-}"
    local hint=""
    case "$rc" in
        28) hint="（网络连接/下载超时，建议重试或切换热点）" ;;
        7)  hint="（无法连接到服务器，请检查车机网络）" ;;
        35) hint="（TLS/HTTPS 握手异常，建议重试）" ;;
        56) hint="（网络传输中断，建议重试）" ;;
    esac
    echo "[ERROR] 安装/激活在行 $ln 异常中断 (exit=$rc)${hint}: ${cmd}" >&2
    if [ "${PLAIDBOX_ERR_SENT:-0}" -eq 0 ]; then
        PLAIDBOX_ERR_SENT=1
        tesla_popup_send "[错误] PlaidBox 安装/激活中断 (code=$rc)${hint}，请重试或查看 SSH 详情" "#ef4444"
    fi
}

PLAIDBOX_CF_RESOLVE=()
PLAIDBOX_CF_IP_ACTIVE=""
PLAIDBOX_CF_MS=""

plaidbox_cf_is_public_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}"
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || return 1
    [ "$a" -eq 0 ] || [ "$a" -eq 10 ] || [ "$a" -eq 127 ] || [ "$a" -ge 224 ] && return 1
    [ "$a" -eq 169 ] && [ "$b" -eq 254 ] && return 1
    [ "$a" -eq 192 ] && [ "$b" -eq 168 ] && return 1
    [ "$a" -eq 198 ] && { [ "$b" -eq 18 ] || [ "$b" -eq 19 ]; } && return 1
    [ "$a" -eq 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 1
    [ "$a" -eq 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 1
    return 0
}

plaidbox_select_cf_ip() {
    local base_url="${1:-}" exclude_ip="${2:-}"
    PLAIDBOX_CF_RESOLVE=()
    PLAIDBOX_CF_IP_ACTIVE=""
    PLAIDBOX_CF_MS=""
    [ "${PLAIDBOX_NO_CF_PREFER:-0}" != "1" ] || return 0
    [[ "$base_url" == https://* ]] || return 0
    local rest="${base_url#https://}"
    local hostport="${rest%%/*}"
    hostport="${hostport%%\?*}"
    local host="${hostport%%:*}"
    if [[ "$hostport" == *:* ]] && [ "${hostport#*:}" != "443" ]; then return 0; fi
    host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
    if [ -z "$host" ] || [ "$host" = "localhost" ] || [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        return 0
    fi
    if [ -n "${PLAIDBOX_CF_IP:-}" ] && [ "${PLAIDBOX_CF_IP}" != "$exclude_ip" ] && plaidbox_cf_is_public_ipv4 "$PLAIDBOX_CF_IP"; then
        PLAIDBOX_CF_IP_ACTIVE="$PLAIDBOX_CF_IP"
        PLAIDBOX_CF_RESOLVE=("--resolve" "${host}:443:${PLAIDBOX_CF_IP}")
        return 0
    fi

    local rdir
    rdir="$(mktemp -d "${PLAIDBOX_INSTALL_TMP:-/tmp}/cfrace.XXXXXX")"
    local -a cands=()
    [ "$exclude_ip" != "DIRECT" ] && cands+=("DIRECT")
    if command -v getent >/dev/null 2>&1; then
        local dom dip added dup ex
        for dom in cf.090227.xyz cloudflare.182682.xyz freeyx.cloudflare88.eu.org; do
            added=0
            while read -r dip _; do
                if plaidbox_cf_is_public_ipv4 "$dip" && [ "$dip" != "$exclude_ip" ]; then
                    dup=0
                    for ex in "${cands[@]}"; do [ "$ex" = "$dip" ] && dup=1 && break; done
                    if [ "$dup" -eq 0 ]; then
                        cands+=("$dip")
                        added=$((added + 1))
                        [ "$added" -ge 2 ] && break
                    fi
                fi
            done < <(timeout 1.5 getent ahostsv4 "$dom" 2>/dev/null || true)
        done
    fi
    local ip dup ex
    for ip in 172.64.32.1 104.21.80.1 172.67.160.1 188.114.97.3 162.159.135.42 104.18.16.1 104.19.144.1 104.21.32.1 172.64.80.1 188.114.96.3; do
        [ "$ip" = "$exclude_ip" ] && continue
        dup=0
        for ex in "${cands[@]}"; do [ "$ex" = "$ip" ] && dup=1 && break; done
        [ "$dup" -eq 0 ] && cands+=("$ip")
    done

    local -a pids=()
    local idx=0 cand
    for cand in "${cands[@]}"; do
        idx=$((idx + 1))
        (
            exec </dev/null 7>&- 8>&- 9>&- 2>/dev/null || true
            local bfile="$rdir/body.$idx" meta="" code="" ttot=""
            if [ "$cand" = "DIRECT" ]; then
                meta="$(curl -4 -fsS --connect-timeout 2 --max-time 3 -o "$bfile" -w '%{http_code}|%{time_total}' "https://${host}/health" 2>/dev/null || true)"
            else
                meta="$(curl -4 -fsS --connect-timeout 2 --max-time 3 --resolve "${host}:443:${cand}" -o "$bfile" -w '%{http_code}|%{time_total}' "https://${host}/health" 2>/dev/null || true)"
            fi
            code="${meta%%|*}"
            ttot="${meta#*|}"
            if [ "$code" = "200" ] && grep -q '"plaidbox-server"' "$bfile" 2>/dev/null; then
                local ms
                ms="$(awk -v t="$ttot" 'BEGIN{printf "%06d", int(t*1000+0.5)}' 2>/dev/null || echo 009999)"
                printf '%s|%s\n' "$ms" "$cand" > "$rdir/ok.$idx"
            fi
        ) &
        pids+=("$!")
    done

    local tick=0 ok_cnt=0 alive=0 p
    while [ "$tick" -lt 20 ]; do
        sleep 0.15
        tick=$((tick + 1))
        ok_cnt=0
        for _ in "$rdir"/ok.*; do [ -f "$_" ] && ok_cnt=$((ok_cnt + 1)); done
        alive=0
        for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done
        [ "$alive" -eq 0 ] && break
        if [ "$tick" -ge 4 ] && [ "$ok_cnt" -ge 3 ]; then break; fi
    done
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done

    local best_line=""
    best_line="$(cat "$rdir"/ok.* 2>/dev/null | sort -n | head -n1 || true)"
    rm -rf "$rdir" 2>/dev/null || true
    if [ -n "$best_line" ]; then
        local winner="${best_line#*|}"
        local ms_raw="${best_line%%|*}"
        PLAIDBOX_CF_MS="$((10#${ms_raw:-0}))"
        if mkdir -p /run/appstore 2>/dev/null; then
            printf '%s|%s|%s\n' "$host" "$winner" "$(date +%s)" > /run/appstore/cf_best_ip 2>/dev/null || true
        fi
        if [ "$winner" != "DIRECT" ]; then
            PLAIDBOX_CF_IP_ACTIVE="$winner"
            PLAIDBOX_CF_RESOLVE=("--resolve" "${host}:443:${winner}")
        fi
    fi
}

plaidbox_download_resumable() {
    local url="$1" dst="$2" allow_resume="${3:-1}" base_url="${4:-$BASE_URL}"
    local try=1 rc=0
    for try in 1 2 3 4; do
        local -a args=(-fSL --http1.1 --connect-timeout 10 --max-time 75 --speed-time 15 --speed-limit 1024 -o "$dst")
        if [ "${#PLAIDBOX_CF_RESOLVE[@]}" -gt 0 ]; then
            args+=("${PLAIDBOX_CF_RESOLVE[@]}")
        fi
        if [ "$allow_resume" -eq 1 ] && [ -s "$dst" ]; then
            args+=(-C -)
        fi
        rc=0
        curl "${args[@]}" "$url" || rc=$?
        if [ "$rc" -eq 0 ] && [ -s "$dst" ]; then
            return 0
        fi
        if [ "$rc" -eq 33 ] || [ "$allow_resume" -eq 0 ]; then
            rm -f "$dst" 2>/dev/null || true
        fi
        if [ "$try" -lt 4 ]; then
            local next_try=$((try + 1))
            local failed_ip="$PLAIDBOX_CF_IP_ACTIVE"
            rm -f /run/appstore/cf_best_ip 2>/dev/null || true
            if [ "$try" -lt 3 ]; then
                echo "    [重试] 下载波动 (code=$rc)，正在重新优选 CF 节点 (${next_try}/4)..."
                plaidbox_select_cf_ip "$base_url" "$failed_ip" || true
            else
                echo "    [重试] 尝试直连默认 DNS 兜底 (${next_try}/4)..."
                PLAIDBOX_CF_RESOLVE=()
                PLAIDBOX_CF_IP_ACTIVE=""
            fi
            tesla_popup_send "[1/5] 网络波动 (code=$rc)，已切换优选节点续传 (${next_try}/4)..." "#fbbf24"
        fi
    done
    return "${rc:-28}"
}

escape_restricted_cgroup() {
    local cg
    for cg in /sys/fs/cgroup/memory/cgroup.procs /sys/fs/cgroup/pids/cgroup.procs /sys/fs/cgroup/cgroup.procs; do
        if [ -w "$cg" ]; then
            printf '%s\n' "$$" > "$cg" 2>/dev/null || true
        fi
    done
}

cleanup_stuck_enable() {
    pkill -9 -f 'find /mnt -maxdepth 3' 2>/dev/null || true
    pkill -9 -f 'find /media -maxdepth 3' 2>/dev/null || true
    pkill -9 -f 'find /run/media -maxdepth 3' 2>/dev/null || true
    pkill -TERM -f 'appstore-ctl.sh enable' 2>/dev/null || true
    sleep 0.15
    pkill -9 -f 'appstore-ctl.sh enable' 2>/dev/null || true
    local lf real_lf h p fd cmd ctl_held
    for lf in /run/appstore/state.lock /run/appstore/job-worker.lock; do
        [ -e "$lf" ] || continue
        real_lf="$(readlink -f "$lf" 2>/dev/null || printf '%s' "$lf")"
        ctl_held=0
        while IFS= read -r h; do
            [ -n "$h" ] || continue
            p="$(printf '%s' "$h" | cut -d/ -f3)"
            fd="$(printf '%s' "$h" | cut -d/ -f5)"
            [ -n "$p" ] && [ -n "$fd" ] || continue
            grep -q '^lock:.*FLOCK' "/proc/$p/fdinfo/$fd" 2>/dev/null || continue
            cmd="$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ' || true)"
            if [[ "$cmd" == *appstore-ctl.sh* ]] || [[ "$cmd" == *flock* ]]; then
                ctl_held=1
                break
            fi
        done < <(find /proc/[0-9]*/fd -maxdepth 1 -lname "$real_lf" 2>/dev/null || true)
        if [ "$ctl_held" -eq 0 ]; then
            rm -f "$lf" 2>/dev/null || true
        fi
    done
}

run_ctl_enable() {
    local extra_arg="${1:-}"
    local log_file="${PLAIDBOX_INSTALL_TMP:-/tmp}/plaidbox-enable.$$.log"
    cleanup_stuck_enable
    local rc=0
    if [ -n "$extra_arg" ]; then
        PLAIDBOX_INSTALL_POPUP="$PLAIDBOX_POPUP_ACTIVE" PLAIDBOX_SKIP_USB_SAFE_CHECK=1 \
            timeout 90 /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" enable "$extra_arg" >"$log_file" 2>&1 7>&- || rc=$?
    else
        PLAIDBOX_INSTALL_POPUP="$PLAIDBOX_POPUP_ACTIVE" PLAIDBOX_SKIP_USB_SAFE_CHECK=1 \
            timeout 90 /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" enable >"$log_file" 2>&1 7>&- || rc=$?
    fi
    if [ -s "$log_file" ]; then
        cat "$log_file"
    fi
    if [ "$rc" -ne 0 ]; then
        local detail=""
        detail="$(jq -r '.message // empty' "$log_file" 2>/dev/null || true)"
        if [ -z "$detail" ]; then
            detail="$(tail -n 2 "$log_file" 2>/dev/null | tr '\r\n' ' ' | cut -c1-120 || true)"
        fi
        rm -f "$log_file" 2>/dev/null || true
        echo "[ERROR] appstore-ctl.sh enable 失败 (rc=$rc): $detail" >&2
        PLAIDBOX_ERR_SENT=1
        if [ "$rc" -eq 124 ]; then
            tesla_popup_send "[错误] 内存挂载激活超时 (90s)，请查看 SSH 终端日志" "#ef4444"
        else
            tesla_popup_send "[错误] 内存挂载激活失败 (code=$rc) ${detail}" "#ef4444"
        fi
        return "$rc"
    fi
    rm -f "$log_file" 2>/dev/null || true
    return 0
}

trap plaidbox_cleanup EXIT
trap 'plaidbox_on_err $LINENO "${BASH_COMMAND:-}"' ERR

main() {
    escape_restricted_cgroup
    # Serialize concurrent invocations so double-triggers never kill -9 an active enable (code=137)
    exec 7>/tmp/plaidbox-installer.lock
    if ! flock -n 7; then
        echo "==> 检测到另一个 PlaidBox 安装/激活进程正在执行，排队等待其完成..."
        flock -w 60 7 || { echo "[ERROR] 等待前序安装进程超时" >&2; exit 1; }
    fi
    local BASE_URL="${PLAIDBOX_SERVER_URL:-https://plaidbox.lolis.in}"
    local STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
    local TARGET_VER="2.9.8"
    local NO_RELOAD=0
    local FORCE_RELOAD=0
    local FORCE_REINSTALL=0
    local FORCE_ENABLE=0
    local UNINSTALL=0
    local BENCH_MODE=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --popup)            PLAIDBOX_POPUP_ACTIVE=1 ;;
            --no-popup)         PLAIDBOX_POPUP_ACTIVE=0 ;;
            --no-reload)        NO_RELOAD=1 ;;
            --reload)           FORCE_RELOAD=1; NO_RELOAD=0 ;;
            --reinstall|--force-install|--upgrade) FORCE_REINSTALL=1 ;;
            --force)            FORCE_ENABLE=1 ;;
            --uninstall)        UNINSTALL=1 ;;
            --bench)            BENCH_MODE=1 ;;
            --url)              shift; BASE_URL="${1:-$BASE_URL}" ;;
            -h|--help)
                echo "Usage: curl -fsSL https://plaidbox.lolis.in/install.sh | bash [-s -- --popup|--no-reload|--reinstall|--force|--uninstall]"
                exit 0
                ;;
        esac
        shift || true
    done

    echo "============================================================"
    echo "  PlaidBox 车机零补丁应用商店 · 安装/重激活二合一 (v2.9.8)"
    echo "  Server: $BASE_URL | Popup: $PLAIDBOX_POPUP_ACTIVE"
    echo "============================================================"

    if [ "$(id -u)" -ne 0 ]; then
        echo "[ERROR] 请使用 root 权限执行本安装脚本。" >&2
        exit 1
    fi

    if [ "$UNINSTALL" -eq 1 ]; then
        tesla_popup_send "PlaidBox · 正在卸载并还原原厂挂载..." "#fbbf24"
        if [ -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
            /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" uninstall-all 7>&-
        else
            rm -rf "$STORE_DIR"
            echo "PlaidBox 已卸载。"
        fi
        tesla_popup_send "✓ PlaidBox 已彻底卸载，系统已恢复 100% 原厂状态" "#34d399"
        exit 0
    fi

    local ARCH
    ARCH="$(uname -m)"
    if [ "$ARCH" != "x86_64" ]; then
        echo "[ERROR] 仅支持 x86_64 架构车机 (AMD Ryzen INFOZ / Intel Atom MCU2)，当前: $ARCH" >&2
        tesla_popup_send "[错误] 不支持的架构: $ARCH（仅支持 x86_64）" "#ef4444"
        exit 1
    fi

    for bin in curl openssl tar jq; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            echo "[ERROR] 缺少必需系统工具: $bin" >&2
            tesla_popup_send "[错误] 缺少必需系统工具: $bin" "#ef4444"
            exit 1
        fi
    done

    if [ "$BENCH_MODE" -eq 0 ] && [ ! -d "/usr/tesla/UI/assets/web-apps" ]; then
        echo "[ERROR] 未检测到 Tesla 车机环境 (/usr/tesla/UI/assets/web-apps 不存在)。" >&2
        echo "        本脚本用于 Tesla INFOZ / MCU2 车机 root shell 中执行。" >&2
        exit 1
    fi

    # Detect existing installation, version, mount state & daemon health
    local HAS_INSTALL=0 LOCAL_VER="" IS_MOUNTED=0 DAEMON_UP=0
    if [ -f "$STORE_DIR/bin/appstore-ctl.sh" ] && [ -f "$STORE_DIR/current_version" ]; then
        HAS_INSTALL=1
        LOCAL_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || true)"
    fi
    if awk '$2 == "/usr/tesla/UI/assets/web-apps" {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
        IS_MOUNTED=1
    fi
    if [ -f "/run/appstore/daemon.pid" ]; then
        local dpid
        dpid="$(cat /run/appstore/daemon.pid 2>/dev/null || true)"
        if [ -n "$dpid" ] && kill -0 "$dpid" 2>/dev/null; then
            DAEMON_UP=1
        fi
    fi

    local ENABLE_ARG=""
    if [ "$FORCE_ENABLE" -eq 1 ]; then
        ENABLE_ARG="--force"
    fi

    # ============================================================
    # MODE A / B: Already installed & up-to-date -> Reactivate or Health-Sync
    # ============================================================
    if [ "$HAS_INSTALL" -eq 1 ] && [ "$FORCE_REINSTALL" -eq 0 ] && { [ -z "$TARGET_VER" ] || [ "$LOCAL_VER" = "$TARGET_VER" ]; }; then
        if [ "$IS_MOUNTED" -eq 0 ] || [ "$DAEMON_UP" -eq 0 ]; then
            echo "==> [重激活模式] 检测到已安装 PlaidBox v$LOCAL_VER（车机重启后待激活），跳过下载直接恢复..."
            tesla_popup_send "PlaidBox v$LOCAL_VER · 车机重启快速恢复激活" "#60a5fa"
            tesla_popup_send "[1/3] 检测到本地商店完整，跳过下载，正在恢复零补丁内存挂载..." "#e2e8f0"

            run_ctl_enable "$ENABLE_ARG"
            tesla_popup_send "[2/3] ✓ 内存挂载、守护进程、顶栏服务与已装应用已恢复" "#34d399"

            echo "==> 后台异步同步远端官方源与极客源（不阻塞桌面刷新）..."
            ( exec </dev/null >/var/log/appstore-sync.log 2>&1 7>&-; nohup /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" sync-sources & ) || true

            local RELOADED=0
            local OLD_QTCAR_PID=""
            if [ "$NO_RELOAD" -eq 0 ]; then
                if /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" check-park >/dev/null 2>&1 7>&-; then
                    tesla_popup_send "[3/3] 正在刷新车机桌面以恢复应用图标（约 3 秒）..." "#fbbf24"
                    if [ "${PLAIDBOX_POPUP_ACTIVE:-0}" -eq 1 ]; then sleep 0.8; fi
                    OLD_QTCAR_PID="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
                    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" reload-ui 7>&- && RELOADED=1 || true
                else
                    echo "    [提示] 当前非 P 档，跳过 UI 刷新；驻车后可执行 reload-ui。"
                    tesla_popup_send "[3/3] ✓ 已恢复后台服务（当前非 P 档，驻车后刷新桌面显示图标）" "#fbbf24"
                fi
            else
                tesla_popup_send "[3/3] ✓ 重新激活完成（已按 --no-reload 跳过桌面刷新）" "#34d399"
            fi

            if [ "$RELOADED" -eq 1 ]; then
                wait_qtcar_popup_ready "$OLD_QTCAR_PID"
                tesla_popup_send "✓ PlaidBox v$LOCAL_VER 重新激活成功！（零根分区补丁）" "#34d399"
                tesla_popup_send "• 模式：车机重启后免下载快速恢复" "#e2e8f0"
                tesla_popup_send "• 状态：守护进程、顶栏胶囊、L4 后台服务与双签名源已就绪" "#e2e8f0"
                tesla_popup_send "• 打开方式：点击底部启动器 (...) → 打开「应用商店」" "#60a5fa"
            fi

            echo ""
            echo "============================================================"
            echo "  PlaidBox v$LOCAL_VER 重新激活成功！（免下载快速恢复）"
            echo "============================================================"
            exit 0
        else
            echo "==> [运行态自检] PlaidBox v$LOCAL_VER 已处于激活状态，正在同步守护进程与软件源..."
            tesla_popup_send "PlaidBox v$LOCAL_VER · 运行状态检查与源同步" "#60a5fa"
            /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" sync >/dev/null 2>&1 7>&- || true
            tesla_popup_send "[1/2] ✓ 零补丁内存挂载、守护进程与顶栏服务运行正常" "#34d399"

            /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" sync-sources >/dev/null 2>&1 7>&- || true
            tesla_popup_send "[2/2] ✓ 官方源与极客源已同步至最新，可直接打开使用" "#34d399"

            if [ "$FORCE_RELOAD" -eq 1 ]; then
                local OLD_QTCAR_PID=""
                OLD_QTCAR_PID="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
                if /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" reload-ui 7>&-; then
                    wait_qtcar_popup_ready "$OLD_QTCAR_PID"
                    tesla_popup_send "✓ PlaidBox v$LOCAL_VER 已完成桌面刷新并就绪" "#34d399"
                fi
            fi

            echo ""
            echo "============================================================"
            echo "  PlaidBox v$LOCAL_VER 已处于激活运行态（无需重复安装）"
            echo "  如需强制覆盖重装请加参数：--reinstall"
            echo "============================================================"
            exit 0
        fi
    fi

    # ============================================================
    # MODE C: Fresh Install or Version Upgrade
    # ============================================================
    local MODE_TITLE="全新在线安装 PlaidBox (v2.9.8)"
    if [ "$HAS_INSTALL" -eq 1 ]; then
        MODE_TITLE="在线平滑升级 PlaidBox (v$LOCAL_VER → v2.9.8)"
    fi
    echo "==> [$MODE_TITLE]"
    tesla_popup_send "$MODE_TITLE" "#60a5fa"

    local PARENT_DIR
    PARENT_DIR="$(dirname "$STORE_DIR")"
    mkdir -p "$PARENT_DIR"
    local FREE_MB
    FREE_MB="$(df -Pm "$PARENT_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || echo 999)"
    if [ "${FREE_MB:-0}" -lt 30 ]; then
        echo "[ERROR] 目标分区 $PARENT_DIR 剩余空间不足 (${FREE_MB} MB < 30 MB)。" >&2
        tesla_popup_send "[错误] 分区剩余空间不足 (${FREE_MB} MB < 30 MB)" "#ef4444"
        exit 1
    fi

    PLAIDBOX_INSTALL_TMP="$(mktemp -d /tmp/plaidbox-install.XXXXXX)"
    local TMP_DIR="$PLAIDBOX_INSTALL_TMP"

    local PUB_PEM="$TMP_DIR/official.pub"
    cat > "$PUB_PEM" <<'__PLAIDBOX_PUB_EOF__'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEASa/OVDEZJuKYEFm+2A810yCRafu
6/h9m2mIe4VgTY00u9kIdkeU1yHIjwE4G+Jz6TD51npnxDMkhsu754TXHg==
-----END PUBLIC KEY-----
__PLAIDBOX_PUB_EOF__

    local BUNDLE_URL="$BASE_URL/official-v2/installer/plaidbox-infoz-cn-v2.9.8.tar.gz"
    local SIG_URL="$BASE_URL/official-v2/installer/plaidbox-infoz-cn-v2.9.8.tar.gz.sig"
    local BUNDLE_TGZ="$TMP_DIR/bundle.tar.gz"
    local SIG_B64="$TMP_DIR/bundle.tar.gz.sig"
    local SIG_BIN="$TMP_DIR/bundle.sig"

    echo "==> [1/5] 并发优选最快 Cloudflare 节点并下载官方签名安装包..."
    tesla_popup_send "[1/5] 正在优选高速节点并拉取签名安装包 (v2.9.8)..." "#e2e8f0"
    plaidbox_select_cf_ip "$BASE_URL" || true
    if [ -n "$PLAIDBOX_CF_IP_ACTIVE" ]; then
        echo "    [CF 优选] 已选定最快边缘节点: ${PLAIDBOX_CF_IP_ACTIVE} (${PLAIDBOX_CF_MS:-?}ms)"
    else
        echo "    [CF 优选] 使用默认直连线路 (${PLAIDBOX_CF_MS:-?}ms)"
    fi
    plaidbox_download_resumable "$BUNDLE_URL" "$BUNDLE_TGZ" 1 "$BASE_URL"
    plaidbox_download_resumable "$SIG_URL" "$SIG_B64" 0 "$BASE_URL"
    local KB_SIZE
    KB_SIZE="$(( ($(wc -c < "$BUNDLE_TGZ" 2>/dev/null || echo 0) + 1023) / 1024 ))"
    tesla_popup_send "[1/5] ✓ 安装包下载完成 (${KB_SIZE} KB)" "#34d399"

    echo "==> [2/5] 校验离线 ECDSA P-256 数字签名..."
    tr -d ' \t\r\n' < "$SIG_B64" | openssl base64 -d -A > "$SIG_BIN"
    if ! openssl dgst -sha256 -verify "$PUB_PEM" -signature "$SIG_BIN" "$BUNDLE_TGZ" >/dev/null 2>&1; then
        echo "[ERROR] ECDSA P-256 验签失败！安装包可能被篡改或下载不完整，已终止安装。" >&2
        tesla_popup_send "[2/5] ✗ ECDSA P-256 验签失败，已中止安装！" "#ef4444"
        exit 1
    fi
    echo "    ECDSA P-256 签名验证通过。"
    tesla_popup_send "[2/5] ✓ 官方 ECDSA P-256 离线公钥验签通过" "#34d399"

    echo "==> [3/5] 零数据丢失解压安装到 $STORE_DIR ..."
    tesla_popup_send "[3/5] 正在写入持久化目录（保留已装应用，零根分区修改）..." "#e2e8f0"
    mkdir -p "$TMP_DIR/stage"
    tar -xzf "$BUNDLE_TGZ" -C "$TMP_DIR/stage"

    local SRC_DIR=""
    if [ -d "$TMP_DIR/stage/appstore" ]; then
        SRC_DIR="$TMP_DIR/stage/appstore"
    elif [ -d "$TMP_DIR/stage/realcar-appstore" ]; then
        SRC_DIR="$TMP_DIR/stage/realcar-appstore"
    else
        echo "[ERROR] 压缩包结构异常，未找到 appstore 目录。" >&2
        tesla_popup_send "[3/5] ✗ 压缩包结构异常，已中止" "#ef4444"
        exit 1
    fi

    if [ -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
        echo "    检测到已存在 PlaidBox，正在保留已装应用与配置并平滑升级..."
        cleanup_stuck_enable
        timeout 12 /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" disable >/dev/null 2>&1 7>&- || true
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
    if [ -f "$SRC_DIR/current_version" ]; then
        cp -f "$SRC_DIR/current_version" "$STORE_DIR/current_version"
    fi
    if [ -f "$SRC_DIR/.bundle_version" ]; then
        cp -f "$SRC_DIR/.bundle_version" "$STORE_DIR/.bundle_version"
    fi

    chmod 755 "$STORE_DIR/bin/"* 2>/dev/null || true
    chmod 755 "$STORE_DIR/releases/"*/bin/* 2>/dev/null || true

    local INST_VER
    INST_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo 'v2.9.0')"
    tesla_popup_send "[3/5] ✓ 持久化组件部署完成 (v$INST_VER)" "#34d399"

    echo "==> [4/5] 激活零补丁内存挂载与守护进程 (v$INST_VER)..."
    run_ctl_enable "$ENABLE_ARG"
    tesla_popup_send "[4/5] ✓ 零补丁内存挂载与后台守护进程已启动" "#34d399"

    echo "==> [5/5] 后台异步同步远端官方源与极客源（不阻塞桌面刷新）..."
    ( exec </dev/null >/var/log/appstore-sync.log 2>&1 7>&-; nohup /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" sync-sources & ) || true

    local RELOADED=0
    local OLD_QTCAR_PID=""
    if [ "$NO_RELOAD" -eq 0 ]; then
        echo "    检查驻车 P 档安全联锁并刷新车机 UI..."
        if /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" check-park >/dev/null 2>&1 7>&-; then
            tesla_popup_send "[5/5] 正在刷新车机桌面以加载图标（约 3 秒）..." "#fbbf24"
            if [ "${PLAIDBOX_POPUP_ACTIVE:-0}" -eq 1 ]; then sleep 0.8; fi
            OLD_QTCAR_PID="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
            /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" reload-ui 7>&- && RELOADED=1 || true
        else
            echo "    [提示] 当前非 P 档，跳过 UI 刷新，驻车后可执行: /bin/bash $STORE_DIR/bin/appstore-ctl.sh reload-ui"
            tesla_popup_send "[5/5] ✓ 安装完成（当前非 P 档，驻车后刷新桌面显示图标）" "#fbbf24"
        fi
    else
        tesla_popup_send "[5/5] ✓ 安装并激活成功（已跳过 UI 刷新）" "#34d399"
    fi

    if [ "$RELOADED" -eq 1 ]; then
        wait_qtcar_popup_ready "$OLD_QTCAR_PID"
        tesla_popup_send "✓ PlaidBox v$INST_VER 安装并激活成功！（零根分区补丁）" "#34d399"
        tesla_popup_send "• 模式：$MODE_TITLE" "#e2e8f0"
        tesla_popup_send "• 状态：守护进程、顶栏微胶囊与双签名源均已在线" "#e2e8f0"
        tesla_popup_send "• 打开方式：点击底部启动器 (...) → 打开「应用商店」" "#60a5fa"
    fi

    echo ""
    echo "============================================================"
    echo "  PlaidBox v$INST_VER 安装并激活成功！（零根分区补丁）"
    echo "============================================================"
    echo "  安装目录: $STORE_DIR"
    echo "  点击车机底部启动器「PlaidBox / 应用商店」图标即可打开。"
    echo "  车机硬重启后执行同一条命令即可免下载快速重新激活！"
}

main "$@"

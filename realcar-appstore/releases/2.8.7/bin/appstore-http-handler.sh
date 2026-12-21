#!/bin/bash
# PlaidBox Per-Request HTTP/1.1 API Handler (v2.8.7, Pure dm-verity Stock Binaries)
# Invoked by socat UNIX-LISTEN:/run/appstore/api.sock in the HOST network & mount namespace.
# Full API parity with appstore_daemon.c (/api/v2/* + legacy /api/*).

set -uo pipefail
export LANG=C LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export APPSTORE_DAEMON_VERSION="2.8.7"

STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
CTL_SCRIPT="$STORE_DIR/bin/appstore-ctl.sh"
RUN_DIR="/run/appstore"
PAIR_SESSION_FILE="$RUN_DIR/pair_session.json"
PAIR_PENDING_FILE="$RUN_DIR/pair_pending.json"
MAX_REQ_BYTES=131072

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

REQ_FILE=""
OUT_FILE=""
cleanup() {
    [ -n "$REQ_FILE" ] && rm -f "$REQ_FILE" 2>/dev/null || true
    [ -n "$OUT_FILE" ] && rm -f "$OUT_FILE" 2>/dev/null || true
}
trap cleanup EXIT

send_http_file() {
    local code="$1" text="$2" ctype="$3" bfile="$4"
    local blen=0
    if [ -n "$bfile" ] && [ -f "$bfile" ]; then
        blen="$(wc -c < "$bfile" 2>/dev/null | tr -d ' \r\n')"
        [ -n "$blen" ] || blen=0
    fi
    printf 'HTTP/1.1 %s %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Filename\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n' \
        "$code" "$text" "$ctype" "$blen"
    if [ "$blen" -gt 0 ]; then
        /bin/cat "$bfile"
    fi
}

send_http_json() {
    local code="$1" text="$2" payload="$3"
    local tf="${OUT_FILE:-$(mktemp "$RUN_DIR/resp.XXXXXX")}"
    OUT_FILE="$tf"
    printf '%s' "$payload" > "$tf"
    send_http_file "$code" "$text" "application/json" "$tf"
}

send_ctl_resp() {
    local rc="$1" raw_file="$2"
    local code="200" text="OK"
    if [ "$rc" -eq 43 ]; then code="403"; text="Forbidden"
    elif [ "$rc" -eq 49 ]; then code="409"; text="Conflict"
    elif [ "$rc" -ne 0 ]; then code="400"; text="Bad Request"
    fi
    local first_ch=""
    first_ch="$(sed -n '/[^[:space:]]/{s/^[[:space:]]*\(.\).*/\1/p; q;}' "$raw_file" 2>/dev/null || true)"
    if [ "$first_ch" = "{" ] || [ "$first_ch" = "[" ]; then
        send_http_file "$code" "$text" "application/json" "$raw_file"
    else
        local ok_bool="false"
        if [ "$rc" -eq 0 ]; then ok_bool="true"; fi
        local raw_msg
        raw_msg="$(head -c 3500 "$raw_file" 2>/dev/null || true)"
        local wrapped
        wrapped="$(jq -nc --argjson ok "$ok_bool" --arg m "$raw_msg" '{ok:$ok, message:$m}' 2>/dev/null || echo '{"ok":false,"message":"internal error"}')"
        send_http_json "$code" "$text" "$wrapped"
    fi
}

spawn_detached_ctl() {
    local cmd="$1" arg1="${2:-}" delay_s="${3:-0.3}"
    (
        exec </dev/null >>/var/log/appstore-detached.log 2>&1
        if [ -n "$arg1" ]; then
            setsid /bin/bash -c 'sleep "$1"; /bin/bash "$2" "$3" "$4"' _ "$delay_s" "$CTL_SCRIPT" "$cmd" "$arg1" &
        else
            setsid /bin/bash -c 'sleep "$1"; /bin/bash "$2" "$3"' _ "$delay_s" "$CTL_SCRIPT" "$cmd" &
        fi
    )
}

IFS=$' \t\r\n' read -r method raw_path proto || exit 0
[ -n "${method:-}" ] && [ -n "${raw_path:-}" ] || {
    send_http_json 400 "Bad Request" '{"ok":false,"message":"malformed request"}'
    exit 0
}

clen=0
while IFS= read -r line; do
    line="${line%$'\r'}"
    if [ -z "$line" ]; then break; fi
    case "$line" in
        [Cc][Oo][Nn][Tt][Ee][Nn][Tt]-[Ll][Ee][Nn][Gg][Tt][Hh]:*)
            v="${line#*:}"
            v="$(printf '%s' "$v" | tr -dc '0-9')"
            if [ -n "$v" ]; then clen="$v"; fi
            ;;
    esac
done

if [ "$method" = "OPTIONS" ]; then
    printf 'HTTP/1.1 204 No Content\r\nContent-Type: text/plain\r\nContent-Length: 0\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Filename\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n'
    exit 0
fi

mkdir -p "$RUN_DIR"
OUT_FILE="$(mktemp "$RUN_DIR/resp.XXXXXX")"
REQ_FILE="$(mktemp "$RUN_DIR/req.XXXXXX")"
chmod 600 "$REQ_FILE"

if [ "$clen" -gt "$MAX_REQ_BYTES" ]; then
    clen="$MAX_REQ_BYTES"
fi
if [ "$clen" -gt 0 ]; then
    head -c "$clen" > "$REQ_FILE"
else
    printf '{}\n' > "$REQ_FILE"
fi

route="${raw_path%%\?*}"

# Pairing endpoints
if [ "$method" = "POST" ] && [ "$route" = "/api/v2/pair/start" ]; then
    tok="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    lan_ip="$(/bin/bash "$CTL_SCRIPT" lan-ip 2>/dev/null | tr -dc '0-9.' || true)"
    [ -n "$lan_ip" ] || lan_ip="127.0.0.1"
    exp="$(( $(date +%s) + 120 ))"
    url="http://${lan_ip}:49510/pair?t=${tok}"
    jq -nc --arg tok "$tok" --arg ip "$lan_ip" --arg url "$url" --argjson exp "$exp" \
        '{token:$tok, lan_ip:$ip, url:$url, expiry:$exp, bound_ip:""}' > "${PAIR_SESSION_FILE}.tmp.$$" \
        && mv -f "${PAIR_SESSION_FILE}.tmp.$$" "$PAIR_SESSION_FILE"
    resp="$(jq -nc --arg ip "$lan_ip" --arg tok "$tok" --arg url "$url" \
        '{ok:true, active:true, port:49510, lan_ip:$ip, token:$tok, url:$url, expires_in:120}')"
    send_http_json 200 "OK" "$resp"
    exit 0
fi

if [ "$method" = "POST" ] && [ "$route" = "/api/v2/pair/stop" ]; then
    rm -f "$PAIR_SESSION_FILE"
    send_http_json 200 "OK" '{"ok":true,"active":false}'
    exit 0
fi

if [ "$method" = "GET" ] && [ "$route" = "/api/v2/pair/status" ]; then
    active="false" rem=0 url="" bip=""
    now="$(date +%s)"
    if [ -s "$PAIR_SESSION_FILE" ]; then
        exp="$(jq -r '.expiry // 0' "$PAIR_SESSION_FILE" 2>/dev/null || echo 0)"
        if [ "$now" -lt "${exp:-0}" ]; then
            active="true"
            rem="$((exp - now))"
            url="$(jq -r '.url // ""' "$PAIR_SESSION_FILE" 2>/dev/null || true)"
            bip="$(jq -r '.bound_ip // ""' "$PAIR_SESSION_FILE" 2>/dev/null || true)"
        else
            rm -f "$PAIR_SESSION_FILE"
        fi
    fi
    pend="null"
    if [ -s "$PAIR_PENDING_FILE" ] && jq -e 'type == "object"' "$PAIR_PENDING_FILE" >/dev/null 2>&1; then
        pend="$(/bin/cat "$PAIR_PENDING_FILE")"
    fi
    resp="$(jq -nc --argjson act "$active" --argjson rem "$rem" --arg u "$url" --arg b "$bip" --argjson p "$pend" \
        '{ok:true, active:$act, expires_in:$rem, url:$u, bound_ip:$b, pending:$p}')"
    send_http_json 200 "OK" "$resp"
    exit 0
fi

if [ "$method" = "POST" ] && [ "$route" = "/api/v2/pair/confirm" ]; then
    rc=0
    /bin/bash "$CTL_SCRIPT" pair-confirm "$REQ_FILE" >"$OUT_FILE" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && ! grep -q '"reject"' "$REQ_FILE" 2>/dev/null; then
        rm -f "$PAIR_SESSION_FILE"
    fi
    send_ctl_resp "$rc" "$OUT_FILE"
    exit 0
fi

# GET read-only routes
if [ "$method" = "GET" ]; then
    subcmd=""
    case "$route" in
        /api/v2/status|/api/status)   subcmd="status-json" ;;
        /api/v2/catalog|/api/catalog) subcmd="catalog-json" ;;
        /api/v2/sources)              subcmd="sources-json" ;;
        /api/v2/jobs)                 subcmd="jobs-json" ;;
        /api/v2/autostart)            subcmd="autostart-json" ;;
        /api/v2/statusbar)            subcmd="statusbar-json" ;;
        /api/v2/switches)             subcmd="switches-json" ;;
        /api/v2/storage)              subcmd="storage-json" ;;
    esac
    if [ -n "$subcmd" ]; then
        rc=0
        /bin/bash "$CTL_SCRIPT" "$subcmd" >"$OUT_FILE" 2>&1 || rc=$?
        send_ctl_resp "$rc" "$OUT_FILE"
        exit 0
    fi
fi

# POST controller routes
if [ "$method" = "POST" ]; then
    if [ "$route" = "/api/v2/self-update" ]; then
        rc=0
        /bin/bash "$CTL_SCRIPT" prepare-self-update "$REQ_FILE" >"$OUT_FILE" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            tver="$(jq -r '.target_version // ""' "$OUT_FILE" 2>/dev/null || true)"
            if [[ "$tver" =~ ^[A-Za-z0-9._-]{1,32}$ ]] && [[ "$tver" != *".."* ]]; then
                send_ctl_resp 0 "$OUT_FILE"
                spawn_detached_ctl "commit-self-update" "$tver" "0.3"
            else
                send_http_json 500 "Internal Server Error" '{"ok":false,"message":"missing target_version from prepare-self-update"}'
            fi
        else
            send_ctl_resp "$rc" "$OUT_FILE"
        fi
        exit 0
    fi

    if [ "$route" = "/api/v2/self-rollback" ]; then
        rc=0
        /bin/bash "$CTL_SCRIPT" prepare-self-rollback >"$OUT_FILE" 2>&1 || rc=$?
        send_ctl_resp "$rc" "$OUT_FILE"
        if [ "$rc" -eq 0 ]; then
            spawn_detached_ctl "rollback-self-update" "" "0.3"
        fi
        exit 0
    fi

    if [ "$route" = "/api/v2/reload-ui" ] || [ "$route" = "/api/reload-ui" ]; then
        rc=0
        /bin/bash "$CTL_SCRIPT" check-park >"$OUT_FILE" 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            send_http_json 409 "Conflict" '{"ok":false,"message":"安全保护：请先挂入 P 驻车档再刷新车机界面 (Park gear required)"}'
        else
            send_http_json 200 "OK" '{"ok":true,"message":"正在安全刷新车机界面 (约 3 秒)..."}'
            spawn_detached_ctl "reload-ui" "" "0.4"
        fi
        exit 0
    fi

    case "$route" in
        /api/v2/bridge/*)
            action="${route#/api/v2/bridge/}"
            if [[ ! "$action" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || [[ "$action" == *".."* ]]; then
                send_http_json 400 "Bad Request" '{"ok":false,"message":"invalid bridge action"}'
                exit 0
            fi
            rc=0
            /bin/bash "$CTL_SCRIPT" bridge-dispatch "$action" "$REQ_FILE" >"$OUT_FILE" 2>&1 || rc=$?
            send_ctl_resp "$rc" "$OUT_FILE"
            exit 0
            ;;
    esac

    subcmd=""
    case "$route" in
        /api/v2/sources/add)               subcmd="source-add" ;;
        /api/v2/sources/toggle)            subcmd="source-toggle" ;;
        /api/v2/sources/remove)            subcmd="source-remove" ;;
        /api/v2/sources/sync)              subcmd="sync-sources" ;;
        /api/v2/apps/install|/api/install) subcmd="app-install" ;;
        /api/v2/apps/set-permission)       subcmd="app-set-permission" ;;
        /api/v2/apps/rollback)             subcmd="app-rollback" ;;
        /api/v2/apps/remove|/api/remove)   subcmd="app-remove" ;;
        /api/v2/jobs/install)              subcmd="job-start-install" ;;
        /api/v2/jobs/cancel)               subcmd="job-cancel" ;;
        /api/v2/jobs/update-all)           subcmd="job-update-all" ;;
        /api/v2/autostart/set)             subcmd="autostart-set" ;;
        /api/v2/statusbar/action)          subcmd="statusbar-action" ;;
        /api/v2/statusbar/visibility)      subcmd="capsule-visibility" ;;
        /api/v2/prefs/set)                 subcmd="prefs-set" ;;
        /api/v2/storage/gc)                subcmd="storage-gc" ;;
        /api/v2/switches/toggle)           subcmd="switch-toggle" ;;
        /api/v2/debug/mock-profile)        subcmd="mock-profile-set" ;;
        /api/v2/apps/logs)                 subcmd="app-logs" ;;
        /api/v2/apps/clear-logs)           subcmd="app-clear-logs" ;;
        /api/v2/apps/clear-data)           subcmd="app-clear-data" ;;
        /api/v2/apps/restart-service)      subcmd="app-restart-service" ;;
    esac
    if [ -n "$subcmd" ]; then
        rc=0
        /bin/bash "$CTL_SCRIPT" "$subcmd" "$REQ_FILE" >"$OUT_FILE" 2>&1 || rc=$?
        send_ctl_resp "$rc" "$OUT_FILE"
        exit 0
    fi
fi

send_http_json 404 "Not Found" '{"ok":false,"message":"not found"}'

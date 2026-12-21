#!/bin/bash
# Root Cockpit Pure dm-verity Stock-Binary Daemon (:49520, v2.0.3)
# Runs 100% through stock Tesla dm-verity binaries (/bin/bash, /usr/bin/socat, /sbin/ip)
# so Root Cockpit RW File Manager + Persistent Real /dev/pts/* PTY Terminal work natively
# on unmodified real Tesla cars with XPin enforced.
# Bash 3.2.57 compatible, zero unguarded `[ ] &&`.

set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

COCKPIT_VER="2.0.3"
COCKPIT_PORT=49520
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HTTP_HANDLER="$SCRIPT_DIR/cockpit-http-handler.sh"
SVC_RUN_DIR="/run/appstore/services/root.cockpit"
NETNS_STATE_DIR="$SVC_RUN_DIR/netns"
PTYS_DIR="$SVC_RUN_DIR/ptys"
API_SOCK="$SVC_RUN_DIR/cockpit.sock"
LOCK_FILE="$SVC_RUN_DIR/cockpit.lock"
HEARTBEAT_PATH="$SVC_RUN_DIR/heartbeat.json"
PLUGIN_DATA_DIR="/opt/games/var/Plugin.root.cockpit"

case "${1:-}" in
    --version)
        echo "$COCKPIT_VER"
        exit 0
        ;;
    --self-test)
        for tool in /bin/bash /usr/bin/socat /sbin/ip /usr/bin/jq; do
            if [ ! -x "$tool" ]; then
                echo "COCKPIT_SELF_TEST_FAIL missing $tool" >&2
                exit 1
            fi
        done
        if [ ! -r "$HTTP_HANDLER" ]; then
            echo "COCKPIT_SELF_TEST_FAIL unreadable $HTTP_HANDLER" >&2
            exit 1
        fi
        echo "COCKPIT_SELF_TEST_OK $COCKPIT_VER"
        exit 0
        ;;
esac

mkdir -p "$SVC_RUN_DIR" "$NETNS_STATE_DIR" "$PTYS_DIR" "$PLUGIN_DATA_DIR"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "[cockpit-verity-daemon] already running; exiting" >&2
    exit 0
fi

PID_UNIX=""
PID_HOST=""

kill_pid_safe() {
    local p="${1:-}"
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        kill "$p" 2>/dev/null || true
    fi
}

cleanup() {
    set +e
    kill_pid_safe "$PID_HOST"
    kill_pid_safe "$PID_UNIX"
    if [ -d "$NETNS_STATE_DIR" ]; then
        local pf p
        for pf in "$NETNS_STATE_DIR"/*.pid; do
            [ -f "$pf" ] || continue
            p="$(cat "$pf" 2>/dev/null || true)"
            kill_pid_safe "$p"
            rm -f "$pf" "${pf%.pid}.ino" 2>/dev/null || true
        done
    fi
    if [ -d "$PTYS_DIR" ]; then
        local pd spid shpid
        for pd in "$PTYS_DIR"/*; do
            [ -d "$pd" ] || continue
            shpid="$(cat "$pd/shell.pid" 2>/dev/null || true)"
            spid="$(cat "$pd/socat.pid" 2>/dev/null || true)"
            if [ -n "$shpid" ]; then kill -HUP -- "-$shpid" "$shpid" 2>/dev/null || true; fi
            kill_pid_safe "$spid"
        done
    fi
    rm -f "$API_SOCK" "$HEARTBEAT_PATH" 2>/dev/null || true
}
trap cleanup TERM INT EXIT

ensure_core_netns() {
    local ns
    for ns in chromium chromium-nointernet chromium-card chromium-card-nointernet; do
        if [ ! -e "/var/run/netns/$ns" ]; then
            /sbin/ip netns add "$ns" 2>/dev/null || true
        fi
        if [ -e "/var/run/netns/$ns" ]; then
            /sbin/ip netns exec "$ns" /sbin/ip link set lo up 2>/dev/null || true
        fi
    done
}

start_unix_master() {
    kill_pid_safe "$PID_UNIX"
    rm -f "$API_SOCK"
    /usr/bin/socat "UNIX-LISTEN:${API_SOCK},fork,reuseaddr,backlog=128,mode=0666" \
        "EXEC:/bin/bash ${HTTP_HANDLER}" </dev/null 8>&- &
    PID_UNIX="$!"
    local _i
    for _i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -S "$API_SOCK" ]; then break; fi
        sleep 0.1
    done
}

start_host_relay() {
    kill_pid_safe "$PID_HOST"
    /usr/bin/socat "TCP-LISTEN:${COCKPIT_PORT},bind=127.0.0.1,reuseaddr,fork,backlog=128" \
        "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
    PID_HOST="$!"
}

refresh_one_netns() {
    local ns_name="$1"
    local ns_path="/var/run/netns/${ns_name}"
    local pf="$NETNS_STATE_DIR/${ns_name}.pid"
    local inof="$NETNS_STATE_DIR/${ns_name}.ino"
    local cur_pid="" cur_ino=""
    if [ -f "$pf" ]; then cur_pid="$(cat "$pf" 2>/dev/null || true)"; fi
    if [ -f "$inof" ]; then cur_ino="$(cat "$inof" 2>/dev/null || true)"; fi

    if [ -e "$ns_path" ]; then
        local new_ino
        new_ino="$(stat -c '%d:%i' "$ns_path" 2>/dev/null || true)"
        if [ -z "$cur_pid" ] || ! kill -0 "$cur_pid" 2>/dev/null || [ "$new_ino" != "$cur_ino" ]; then
            kill_pid_safe "$cur_pid"
            /sbin/ip netns exec "$ns_name" /sbin/ip link set lo up 2>/dev/null || true
            /sbin/ip netns exec "$ns_name" /usr/bin/socat \
                "TCP-LISTEN:${COCKPIT_PORT},bind=127.0.0.1,reuseaddr,fork,backlog=128" \
                "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
            local npid="$!"
            echo "$npid" > "$pf"
            echo "$new_ino" > "$inof"
            echo "[cockpit-verity-daemon] attached :${COCKPIT_PORT} in ${ns_path} (pid=${npid})" >&2
        fi
    else
        kill_pid_safe "$cur_pid"
        rm -f "$pf" "$inof" 2>/dev/null || true
    fi
}

refresh_all_netns() {
    local ns_path ns_name
    for ns_path in /var/run/netns/chromium*; do
        [ -e "$ns_path" ] || continue
        ns_name="$(basename "$ns_path")"
        refresh_one_netns "$ns_name"
    done
    local pf
    for pf in "$NETNS_STATE_DIR"/*.pid; do
        [ -f "$pf" ] || continue
        ns_name="$(basename "$pf" .pid)"
        if [ ! -e "/var/run/netns/${ns_name}" ]; then
            local oldp
            oldp="$(cat "$pf" 2>/dev/null || true)"
            kill_pid_safe "$oldp"
            rm -f "$pf" "$NETNS_STATE_DIR/${ns_name}.ino" 2>/dev/null || true
        fi
    done
}

write_heartbeat() {
    local act=0 pd spid
    for pd in "$PTYS_DIR"/*; do
        [ -d "$pd" ] || continue
        spid="$(cat "$pd/socat.pid" 2>/dev/null || true)"
        if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
            act=$((act + 1))
        fi
    done
    local tmp="${HEARTBEAT_PATH}.tmp.$$"
    printf '{"app_id":"root.cockpit","ver":"%s","backend":"verity-socat-bash","pid":%d,"uid":%d,"port":%d,"active_ptys":%d,"ts":%s}\n' \
        "$COCKPIT_VER" "$$" "$(id -u)" "$COCKPIT_PORT" "$act" "$(date +%s)" > "$tmp" && mv -f "$tmp" "$HEARTBEAT_PATH" || true
}

echo "[cockpit-verity-daemon v${COCKPIT_VER}] starting pure dm-verity backend on :${COCKPIT_PORT} (pid=$$)" >&2
ensure_core_netns
start_unix_master
start_host_relay
refresh_all_netns
write_heartbeat
LAST_HB="$(date +%s)"

while true; do
    sleep 1
    if [ -z "$PID_UNIX" ] || ! kill -0 "$PID_UNIX" 2>/dev/null || [ ! -S "$API_SOCK" ]; then
        start_unix_master
    fi
    if [ -z "$PID_HOST" ] || ! kill -0 "$PID_HOST" 2>/dev/null; then
        start_host_relay
    fi
    refresh_all_netns
    NOW="$(date +%s)"
    if [ $((NOW - LAST_HB)) -ge 5 ]; then
        LAST_HB="$NOW"
        write_heartbeat
    fi
done

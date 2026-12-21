#!/bin/bash
# PlaidBox Pure dm-verity Stock-Binary Daemon (v2.8.6)
# Runs 100% through stock Tesla rootfs binaries (/bin/bash, /usr/bin/socat, /sbin/ip)
# so real-car XPin (dm-verity execution pinning) stays 100% enforced and unmodified.
#
# Architecture (Bash 3.2.57 compatible, zero Bash 4+ constructs):
#   - Host netns UNIX socket listener (/run/appstore/api.sock, backlog=128) executes
#     appstore-http-handler.sh in the HOST network & mount namespace.
#   - Pre-creates & attaches lightweight C socat byte-relays (backlog=128) on 127.0.0.1:49509 in:
#       1) Host netns
#       2) /var/run/netns/chromium-nointernet
#       3) /var/run/netns/chromium
#       4) /var/run/netns/chromium-card-nointernet
#       5) /var/run/netns/chromium-card
#       6) Any additional /var/run/netns/chromium* discovered dynamically (1s loop)
#   - Supervises netns inode changes and optional :49510 LAN-Drop pairing.

set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

APPSTORE_VER="2.8.6"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CTL_SCRIPT="$STORE_DIR/bin/appstore-ctl.sh"
HTTP_HANDLER="$SCRIPT_DIR/appstore-http-handler.sh"
PAIR_HANDLER="$SCRIPT_DIR/appstore-pair-handler.sh"
RUN_DIR="/run/appstore"
NETNS_STATE_DIR="$RUN_DIR/netns"
API_SOCK="$RUN_DIR/api.sock"
LOCK_FILE="$RUN_DIR/daemon.lock"
PID_FILE="$RUN_DIR/daemon.pid"
PAIR_SESSION_FILE="$RUN_DIR/pair_session.json"
APPSTORE_PORT=49509
APPSTORE_PAIR_PORT=49510

case "${1:-}" in
    --version)
        echo "$APPSTORE_VER"
        exit 0
        ;;
    --self-test)
        for tool in /bin/bash /usr/bin/socat /sbin/ip /usr/bin/jq /usr/bin/openssl /usr/bin/curl; do
            if [ ! -x "$tool" ]; then
                echo "SELF_TEST_FAIL missing executable: $tool" >&2
                exit 1
            fi
        done
        for sc in "$CTL_SCRIPT" "$HTTP_HANDLER" "$PAIR_HANDLER"; do
            if [ ! -r "$sc" ]; then
                echo "SELF_TEST_FAIL unreadable script: $sc" >&2
                exit 1
            fi
        done
        echo "SELF_TEST_OK $APPSTORE_VER"
        exit 0
        ;;
esac

mkdir -p "$RUN_DIR" "$NETNS_STATE_DIR"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "[appstore-verity-daemon] another instance already holds $LOCK_FILE; exiting" >&2
    exit 0
fi
echo "$$" > "$PID_FILE"

PID_UNIX=""
PID_HOST=""
PID_PAIR=""

kill_pid_safe() {
    local p="${1:-}"
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        kill "$p" 2>/dev/null || true
    fi
}

cleanup() {
    set +e
    kill_pid_safe "$PID_PAIR"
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
    rm -f "$API_SOCK" "$PAIR_SESSION_FILE" 2>/dev/null || true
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
        if [ -S "$API_SOCK" ]; then
            break
        fi
        sleep 0.1
    done
}

start_host_relay() {
    kill_pid_safe "$PID_HOST"
    /usr/bin/socat "TCP-LISTEN:${APPSTORE_PORT},bind=127.0.0.1,reuseaddr,fork,backlog=128" \
        "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
    PID_HOST="$!"
}

refresh_one_netns_relay() {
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
                "TCP-LISTEN:${APPSTORE_PORT},bind=127.0.0.1,reuseaddr,fork,backlog=128" \
                "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
            local npid="$!"
            echo "$npid" > "$pf"
            echo "$new_ino" > "$inof"
            echo "[appstore-verity-daemon] attached :${APPSTORE_PORT} in ${ns_path} (ino=${new_ino} pid=${npid})" >&2
        fi
    else
        if [ -n "$cur_pid" ]; then
            kill_pid_safe "$cur_pid"
        fi
        rm -f "$pf" "$inof" 2>/dev/null || true
    fi
}

refresh_all_chromium_netns() {
    local ns_path ns_name
    for ns_path in /var/run/netns/chromium*; do
        [ -e "$ns_path" ] || continue
        ns_name="$(basename "$ns_path")"
        refresh_one_netns_relay "$ns_name"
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

refresh_pair_listener() {
    if [ -s "$PAIR_SESSION_FILE" ]; then
        local exp now
        exp="$(sed -n 's/.*"expiry"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$PAIR_SESSION_FILE" | head -n 1 || true)"
        now="$(date +%s)"
        if [ -n "$exp" ] && [ "$now" -lt "$exp" ]; then
            if [ -z "$PID_PAIR" ] || ! kill -0 "$PID_PAIR" 2>/dev/null; then
                /usr/bin/socat "TCP-LISTEN:${APPSTORE_PAIR_PORT},bind=0.0.0.0,reuseaddr,fork,backlog=32" \
                    "EXEC:/bin/bash ${PAIR_HANDLER}" </dev/null 8>&- &
                PID_PAIR="$!"
                echo "[appstore-verity-daemon] LAN-Drop pairing listening on :${APPSTORE_PAIR_PORT} (pid=${PID_PAIR})" >&2
            fi
        else
            kill_pid_safe "$PID_PAIR"
            PID_PAIR=""
            rm -f "$PAIR_SESSION_FILE"
        fi
    else
        if [ -n "$PID_PAIR" ]; then
            kill_pid_safe "$PID_PAIR"
            PID_PAIR=""
        fi
    fi
}

echo "[appstore-verity-daemon v${APPSTORE_VER}] starting pure dm-verity socat backend (pid=$$)" >&2
ensure_core_netns
start_unix_master
start_host_relay
refresh_all_chromium_netns

while true; do
    sleep 1
    if [ -z "$PID_UNIX" ] || ! kill -0 "$PID_UNIX" 2>/dev/null || [ ! -S "$API_SOCK" ]; then
        start_unix_master
    fi
    if [ -z "$PID_HOST" ] || ! kill -0 "$PID_HOST" 2>/dev/null; then
        start_host_relay
    fi
    refresh_all_chromium_netns
    refresh_pair_listener
done

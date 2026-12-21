#!/bin/bash
# PlaidBox Pure dm-verity Stock-Binary Daemon (v2.8.5)
# Runs 100% through stock Tesla rootfs binaries (/bin/bash, /usr/bin/socat, /sbin/ip)
# so real-car XPin (dm-verity execution pinning) stays 100% enforced and unmodified.
#
# Architecture:
#   - Host netns UNIX socket listener (/run/appstore/api.sock) executes appstore-http-handler.sh
#     in the HOST network & mount namespace (full curl/internet/D-Bus/host-mount access).
#   - Three lightweight C socat byte-relays bridge 127.0.0.1:49509 in:
#       1) Host netns
#       2) /var/run/netns/chromium-nointernet
#       3) /var/run/netns/chromium
#     directly to /run/appstore/api.sock (pathname AF_UNIX sockets traverse netns cleanly).
#   - Supervises netns inode changes (e.g. after QtCar reload) and optional :49510 LAN-Drop pairing.

set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

APPSTORE_VER="2.8.5"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CTL_SCRIPT="$STORE_DIR/bin/appstore-ctl.sh"
HTTP_HANDLER="$SCRIPT_DIR/appstore-http-handler.sh"
PAIR_HANDLER="$SCRIPT_DIR/appstore-pair-handler.sh"
RUN_DIR="/run/appstore"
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

mkdir -p "$RUN_DIR"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "[appstore-verity-daemon] another instance already holds $LOCK_FILE; exiting" >&2
    exit 0
fi
echo "$$" > "$PID_FILE"

PID_UNIX=""
PID_HOST=""
PID_NOINET=""
INO_NOINET=""
PID_INET=""
INO_INET=""
PID_PAIR=""

kill_pid_safe() {
    local p="${1:-}"
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        kill "$p" 2>/dev/null || true
    fi
}

cleanup() {
    kill_pid_safe "$PID_PAIR"
    kill_pid_safe "$PID_INET"
    kill_pid_safe "$PID_NOINET"
    kill_pid_safe "$PID_HOST"
    kill_pid_safe "$PID_UNIX"
    rm -f "$API_SOCK" "$PAIR_SESSION_FILE" 2>/dev/null || true
}
trap cleanup TERM INT EXIT

start_unix_master() {
    kill_pid_safe "$PID_UNIX"
    rm -f "$API_SOCK"
    /usr/bin/socat "UNIX-LISTEN:${API_SOCK},fork,reuseaddr,mode=0666" \
        "EXEC:/bin/bash ${HTTP_HANDLER}" </dev/null 8>&- &
    PID_UNIX="$!"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -S "$API_SOCK" ] && break
        sleep 0.1
    done
}

start_host_relay() {
    kill_pid_safe "$PID_HOST"
    /usr/bin/socat "TCP-LISTEN:${APPSTORE_PORT},bind=127.0.0.1,reuseaddr,fork" \
        "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
    PID_HOST="$!"
}

refresh_netns_relay() {
    local ns_name="$1" pid_var="$2" ino_var="$3"
    local ns_path="/var/run/netns/${ns_name}"
    local cur_pid="${!pid_var:-}"
    local cur_ino="${!ino_var:-}"

    if [ -e "$ns_path" ]; then
        local new_ino
        new_ino="$(stat -c '%d:%i' "$ns_path" 2>/dev/null || true)"
        if [ -z "$cur_pid" ] || ! kill -0 "$cur_pid" 2>/dev/null || [ "$new_ino" != "$cur_ino" ]; then
            kill_pid_safe "$cur_pid"
            /sbin/ip netns exec "$ns_name" /usr/bin/socat \
                "TCP-LISTEN:${APPSTORE_PORT},bind=127.0.0.1,reuseaddr,fork" \
                "UNIX-CONNECT:${API_SOCK}" </dev/null 8>&- &
            local npid="$!"
            eval "${pid_var}=\"\$npid\""
            eval "${ino_var}=\"\$new_ino\""
            echo "[appstore-verity-daemon] attached :${APPSTORE_PORT} in ${ns_path} (ino=${new_ino} pid=${npid})" >&2
        fi
    else
        if [ -n "$cur_pid" ]; then
            kill_pid_safe "$cur_pid"
            eval "${pid_var}=''"
            eval "${ino_var}=''"
        fi
    fi
}

refresh_pair_listener() {
    if [ -s "$PAIR_SESSION_FILE" ]; then
        local exp now
        exp="$(sed -n 's/.*"expiry"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$PAIR_SESSION_FILE" | head -n 1 || true)"
        now="$(date +%s)"
        if [ -n "$exp" ] && [ "$now" -lt "$exp" ]; then
            if [ -z "$PID_PAIR" ] || ! kill -0 "$PID_PAIR" 2>/dev/null; then
                /usr/bin/socat "TCP-LISTEN:${APPSTORE_PAIR_PORT},bind=0.0.0.0,reuseaddr,fork" \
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
start_unix_master
start_host_relay
refresh_netns_relay "chromium-nointernet" PID_NOINET INO_NOINET
refresh_netns_relay "chromium" PID_INET INO_INET

while true; do
    sleep 2
    if [ -z "$PID_UNIX" ] || ! kill -0 "$PID_UNIX" 2>/dev/null || [ ! -S "$API_SOCK" ]; then
        start_unix_master
    fi
    if [ -z "$PID_HOST" ] || ! kill -0 "$PID_HOST" 2>/dev/null; then
        start_host_relay
    fi
    refresh_netns_relay "chromium-nointernet" PID_NOINET INO_NOINET
    refresh_netns_relay "chromium" PID_INET INO_INET
    refresh_pair_listener
done

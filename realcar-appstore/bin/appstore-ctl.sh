#!/bin/bash
# Thin A/B release dispatcher for Tesla INFOZ Zero-Patch AppStore v2.0+
# Always invokes the currently active release under /opt/games/usr/appstore/releases/<ver>/
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
CUR_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || true)"
[ -n "$CUR_VER" ] || CUR_VER="2.8.3"
TARGET="$STORE_DIR/releases/$CUR_VER/bin/appstore-ctl.sh"
if [ ! -f "$TARGET" ]; then
    # Fallback to newest available release if current_version is missing
    TARGET="$(ls -1 "$STORE_DIR"/releases/*/bin/appstore-ctl.sh 2>/dev/null | sort -V | tail -n 1 || true)"
fi
[ -f "$TARGET" ] || { echo "ERROR: Missing release controller under $STORE_DIR/releases/" >&2; exit 1; }
exec /bin/bash "$TARGET" "$@"

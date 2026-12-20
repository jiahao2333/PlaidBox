#!/usr/bin/env bash
# Build all PlaidBox C11 vehicle daemons inside an x86_64 glibc<=2.34 environment (e.g. Ubuntu 22.04)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="${1:-$SCRIPT_DIR/out}"
mkdir -p "$OUT_DIR"

CFLAGS=(-O2 -Wall -Wextra -Werror -std=gnu11 -march=x86-64 -mtune=generic -fcf-protection=none)

echo "Building appstore-daemon..."
gcc "${CFLAGS[@]}" -o "$OUT_DIR/appstore-daemon" "$SCRIPT_DIR/appstore_daemon.c" -lpthread
strip --strip-unneeded "$OUT_DIR/appstore-daemon"

echo "Building cockpit-d..."
gcc "${CFLAGS[@]}" -o "$OUT_DIR/cockpit-d" "$SCRIPT_DIR/cockpit_daemon.c" -lpthread -lutil
strip --strip-unneeded "$OUT_DIR/cockpit-d"

echo "Building plaidbox-statusbar (requires libX11, libXext, libXrender, libXft, libfontconfig, libfreetype)..."
gcc "${CFLAGS[@]}" -o "$OUT_DIR/plaidbox-statusbar" "$SCRIPT_DIR/plaidbox_statusbar.c" \
    $(pkg-config --cflags --libs x11 xext xrender xft fontconfig freetype2) -lpthread -lm
strip --strip-unneeded "$OUT_DIR/plaidbox-statusbar"

echo "Done! Binaries written to $OUT_DIR"
ls -lh "$OUT_DIR"

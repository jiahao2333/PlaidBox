#!/usr/bin/env bash
# Build PlaidBox Pure-Software Native CarPlay Daemon (`carplay-d`)
# Target: 100% static x86_64-unknown-linux-musl ELF (zero glibc, zero C audio/video/dbus libs)
# Usage: bash scripts/build_carplay_bin.sh [output_path]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CARS_COMMIT="${CARS_COMMIT:-beb904f90407efe534ef7c57cdb913b3c257728a}"

if [ "${1:-}" != "--internal" ]; then
    OUT_BIN="${1:-$REPO_ROOT/sdk-samples/carplay.native/bin/carplay-d}"
    OUT_ABS="$(mkdir -p "$(dirname "$OUT_BIN")" && cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"
    if [ -x "$OUT_ABS" ] && [ "${FORCE_REBUILD:-0}" != "1" ]; then
        echo "carplay-d binary already present: $OUT_ABS ($(ls -lh "$OUT_ABS" | awk '{print $5}'))"
        exit 0
    fi
fi

# Determine whether to compile natively (Linux x86_64) or inside Docker container `tesla-builder` (macOS)
BUILD_IN_DOCKER=0
if [ "${1:-}" != "--internal" ] && ( [ "$(uname -s)" != "Linux" ] || [ "$(uname -m)" != "x86_64" ] ); then
    if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' | grep -qx "tesla-builder"; then
        BUILD_IN_DOCKER=1
    else
        echo "ERROR: Linux x86_64 host or running 'tesla-builder' Docker container required." >&2
        exit 1
    fi
fi

do_build() {
    local WORK_DIR="$1"
    local SRC_DAEMON="$2"
    local DEST_BIN="$3"

    export PATH="/root/.cargo/bin:$HOME/.cargo/bin:$PATH"
    mkdir -p "$WORK_DIR"
    if [ ! -d "$WORK_DIR/cars/.git" ]; then
        echo "[carplay-build] Cloning AdamEXu/cars @ ${CARS_COMMIT}..."
        git clone --depth 1 https://github.com/AdamEXu/cars.git "$WORK_DIR/cars"
        (cd "$WORK_DIR/cars" && git fetch --depth 1 origin "$CARS_COMMIT" || true; git checkout "$CARS_COMMIT" || true)
    fi

    cd "$WORK_DIR/cars"

    # 1. Replace `cars-media` with a pure-Rust zero-C stub (all H.264/HEVC decoding runs in Tesla Chromium WebCodecs)
    cat > crates/cars-media/Cargo.toml <<'EOF'
[package]
name = "cars-media"
version.workspace = true
edition.workspace = true
license.workspace = true

[dependencies]
cars-plist.workspace = true
thiserror.workspace = true

[lints]
workspace = true
EOF

    cat > crates/cars-media/src/lib.rs <<'EOF'
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ScreenKind {
    Main,
    Cluster,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct MediaError(pub String);

pub mod ducking {
    use cars_plist::Dict;
    pub trait AudioDuckSink: Send + Sync {
        fn on_audio_duck(&self, ducked: bool, params: &Dict);
    }
}

pub mod video {
    pub mod screens {
        pub fn supports_hevc() -> bool {
            true
        }
    }
}
EOF

    # 2. Replace `cars-platform` Linux `bluer` (libdbus-sys) with a pure-Rust stub;
    #    carplay-d injects its own 100% pure-Rust `zbus` + `AF_BLUETOOTH` implementation via DesktopParts::with_platform().
    python3 - <<'PY'
from pathlib import Path
p = Path("crates/cars-platform/Cargo.toml")
txt = p.read_text()
txt = txt.replace("bluer.workspace = true\n", "")
txt = txt.replace("futures-core.workspace = true\n", "")
txt = txt.replace("tokio.workspace = true\n", "")
p.write_text(txt)

# Make CarPlayConfig honour config.microphone & disable_audio_output when audio bypass is active
cfg_p = Path("crates/cars-session/src/carplay/config.rs")
ctxt = cfg_p.read_text()
old = """            microphone: true,
            // Without Opus the wireless iPhone opens no audio stream at all and plays on its own speaker.
            microphone_opus: true,"""
new = """            disable_audio_output: !config.microphone && !config.buffered_music,
            microphone: config.microphone,
            microphone_opus: config.microphone,"""
if old in ctxt:
    cfg_p.write_text(ctxt.replace(old, new, 1))
PY

    cat > crates/cars-platform/src/bluetooth/linux.rs <<'EOF'
use std::io;
use std::sync::Arc;
use super::Bluetooth;

pub(crate) fn open() -> io::Result<Arc<dyn Bluetooth>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "use TeslaBluezBluetooth via DesktopParts::with_platform",
    ))
}
EOF

    # 3. Copy carplay-d crate into workspace and wire into root Cargo.toml
    rm -rf carplay-d
    cp -R "$SRC_DAEMON" carplay-d

    python3 - <<'PY'
from pathlib import Path
p = Path("Cargo.toml")
txt = p.read_text()
txt = txt.replace(
    'members = ["crates/*"]',
    'members = [\n    "crates/cars-core",\n    "crates/cars-crypto",\n    "crates/cars-plist",\n    "crates/cars-mfi",\n    "crates/cars-iap2",\n    "crates/cars-usb",\n    "crates/cars-airplay",\n    "crates/cars-platform",\n    "crates/cars-media",\n    "crates/cars-session",\n    "crates/cars-testkit",\n    "carplay-d",\n]'
)
if "[profile.release]" not in txt:
    txt += """
[profile.release]
opt-level = "z"
lto = true
codegen-units = 1
strip = true
panic = "abort"

[profile.release.package.chacha20poly1305]
opt-level = 3

[profile.release.package.p256]
opt-level = 3

[profile.release.package.ed25519-dalek]
opt-level = 3

[profile.release.package.x25519-dalek]
opt-level = 3
"""
p.write_text(txt)
PY

    # 4. Ensure hyper / hyper-util / tower are added to carplay-d Cargo.toml if not already listed
    python3 - <<'PY'
from pathlib import Path
p = Path("carplay-d/Cargo.toml")
txt = p.read_text()
for dep in [
    'hyper = { version = "1", features = ["http1", "server"] }',
    'hyper-util = { version = "0.1", features = ["tokio", "http1", "server-auto"] }',
    'tower = "0.5"',
]:
    key = dep.split()[0]
    if f"\n{key} " not in txt:
        txt += dep + "\n"
p.write_text(txt)
PY

    echo "[carplay-build] Compiling static x86_64-unknown-linux-musl release binary..."
    RUSTFLAGS="-C target-cpu=x86-64 -C target-feature=+crt-static" \
    CC_x86_64_unknown_linux_musl=musl-gcc \
    cargo build --release --target x86_64-unknown-linux-musl -p carplay-d

    cp -f target/x86_64-unknown-linux-musl/release/carplay-d "$DEST_BIN"
    chmod 755 "$DEST_BIN"
    ls -lh "$DEST_BIN"
    "$DEST_BIN" --version
    "$DEST_BIN" --self-test
}

if [ "$BUILD_IN_DOCKER" = "1" ]; then
    echo "[carplay-build] Building inside Docker container 'tesla-builder'..."
    docker exec tesla-builder rm -rf /tmp/pb-carplay-src /tmp/pb-carplay-out
    docker cp "$REPO_ROOT/src/carplay-d" tesla-builder:/tmp/pb-carplay-src
    docker cp "$0" tesla-builder:/tmp/build_carplay_in_docker.sh
    docker exec tesla-builder bash -lc '
        set -euo pipefail
        export CARS_COMMIT="'"$CARS_COMMIT"'"
        export FORCE_REBUILD=1
        mkdir -p /tmp/pb-carplay-out
        bash /tmp/build_carplay_in_docker.sh --internal /tmp/pb-carplay-work /tmp/pb-carplay-src /tmp/pb-carplay-out/carplay-d
    '
    docker cp tesla-builder:/tmp/pb-carplay-out/carplay-d "$OUT_ABS"
    chmod 755 "$OUT_ABS"
    ls -lh "$OUT_ABS"
    echo "BUILT_CARPLAY_OK: $OUT_ABS"
    exit 0
fi

if [ "${1:-}" = "--internal" ]; then
    do_build "$2" "$3" "$4"
    exit 0
fi

TMP_WORK="${CARPLAY_BUILD_WORK:-/tmp/carplay-build-work}"
do_build "$TMP_WORK" "$REPO_ROOT/src/carplay-d" "$OUT_ABS"
echo "BUILT_CARPLAY_OK: $OUT_ABS"

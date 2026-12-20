#!/usr/bin/env python3
"""
PlaidBox Car Release Packager (CI & Local Reproducible Builder)

Builds clean, audited Tesla INFOZ / MCU2 release artifacts:
  1. plaidbox-infoz-cn-v<ver>.tar.gz (+ .sha256)
     Top-level directory `appstore/`, zero .key, zero symlinks, zero AppleDouble (._*).
  2. release-slot-v<ver>.tar.gz
     Contains the `releases/<ver>/` directory for offline ECDSA `pack-core` signing.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import tarfile
import tempfile


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def copy_clean_tree(src: str, dst: str) -> None:
    os.makedirs(dst, exist_ok=True)
    for root, dirs, files in os.walk(src):
        dirs[:] = [d for d in sorted(dirs) if d not in (".git", "__pycache__") and not d.startswith("._")]
        rel_root = os.path.relpath(root, src)
        out_root = dst if rel_root == "." else os.path.join(dst, rel_root)
        os.makedirs(out_root, exist_ok=True)
        for fn in sorted(files):
            if fn.startswith("._") or fn == ".DS_Store" or fn.endswith(".key"):
                continue
            sp = os.path.join(root, fn)
            if os.path.islink(sp):
                continue
            dp = os.path.join(out_root, fn)
            shutil.copy2(sp, dp)


def pack_dir_deterministic(src_dir: str, arc_root: str, out_tgz: str) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(out_tgz)), exist_ok=True)
    with tarfile.open(out_tgz, "w:gz") as tf:
        for root, dirs, files in os.walk(src_dir):
            dirs[:] = sorted(dirs)
            rel_root = os.path.relpath(root, src_dir)
            arc_dir = arc_root if rel_root == "." else f"{arc_root}/{rel_root}"
            di = tarfile.TarInfo(name=arc_dir)
            di.type = tarfile.DIRTYPE
            di.mode = 0o755
            di.uid = di.gid = 0
            di.uname = di.gname = "root"
            tf.addfile(di)
            for fn in sorted(files):
                fp = os.path.join(root, fn)
                if os.path.islink(fp) or fn.startswith("._") or fn == ".DS_Store" or fn.endswith(".key"):
                    raise RuntimeError(f"Forbidden file in staging tree: {fp}")
                ti = tf.gettarinfo(fp, arcname=f"{arc_dir}/{fn}")
                ti.uid = ti.gid = 0
                ti.uname = ti.gname = "root"
                with open(fp, "rb") as f:
                    tf.addfile(ti, f)


def audit_tarball(tgz_path: str, expected_root: str, expected_ver: str) -> None:
    found_ver = ""
    found_ctl = False
    with tarfile.open(tgz_path, "r:gz") as tf:
        for m in tf.getmembers():
            assert not m.name.startswith("/") and ".." not in m.name.split("/"), f"Path traversal: {m.name}"
            assert not m.issym() and not m.islnk(), f"Symlink/hardlink forbidden: {m.name}"
            assert not m.name.endswith(".key"), f"Private key forbidden: {m.name}"
            assert "/._" not in m.name and not os.path.basename(m.name).startswith("._"), f"AppleDouble: {m.name}"
            if m.name == f"{expected_root}/current_version":
                found_ver = tf.extractfile(m).read().decode("utf-8").strip()
            if m.name == f"{expected_root}/bin/appstore-ctl.sh":
                found_ctl = True
    assert found_ctl, f"Missing {expected_root}/bin/appstore-ctl.sh"
    assert found_ver == expected_ver, f"Version mismatch: {found_ver!r} != {expected_ver!r}"


def main() -> None:
    ap = argparse.ArgumentParser(description="Build PlaidBox car release archives")
    ap.add_argument("--version", required=True, help="Release version, e.g. 2.8.0")
    ap.add_argument("--bin-dir", required=True, help="Directory with freshly compiled x86_64 binaries")
    ap.add_argument("--out-dir", default="dist", help="Output directory for release archives")
    ap.add_argument("--repo-root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    args = ap.parse_args()

    ver = args.version.lstrip("v").strip()
    repo_root = os.path.abspath(args.repo_root)
    src_store = os.path.join(repo_root, "realcar-appstore")
    bin_dir = os.path.abspath(args.bin_dir)
    out_dir = os.path.abspath(args.out_dir)
    os.makedirs(out_dir, exist_ok=True)

    daemon_bin = os.path.join(bin_dir, "appstore-daemon")
    sb_bin = os.path.join(bin_dir, "plaidbox-statusbar")
    assert os.path.isfile(daemon_bin), f"Missing compiled binary: {daemon_bin}"
    assert os.path.isfile(sb_bin), f"Missing compiled binary: {sb_bin}"

    with tempfile.TemporaryDirectory(prefix="pb-rel-") as td:
        stage = os.path.join(td, "appstore")
        copy_clean_tree(src_store, stage)

        # Ensure release slot directory matches requested version
        rel_root = os.path.join(stage, "releases")
        target_rel = os.path.join(rel_root, ver)
        if not os.path.isdir(target_rel):
            existing = sorted(os.listdir(rel_root))
            assert existing, "No release template directory under realcar-appstore/releases/"
            shutil.move(os.path.join(rel_root, existing[-1]), target_rel)

        # Inject freshly compiled C11 binaries into both top-level bin/ and releases/<ver>/bin/
        for dest_bin_dir in (os.path.join(stage, "bin"), os.path.join(target_rel, "bin")):
            os.makedirs(dest_bin_dir, exist_ok=True)
            for name, sp in (("appstore-daemon", daemon_bin), ("plaidbox-statusbar", sb_bin)):
                dp = os.path.join(dest_bin_dir, name)
                shutil.copy2(sp, dp)
                os.chmod(dp, 0o755)
            for sh in os.listdir(dest_bin_dir):
                if sh.endswith(".sh"):
                    os.chmod(os.path.join(dest_bin_dir, sh), 0o755)

        with open(os.path.join(stage, "current_version"), "w", encoding="utf-8") as f:
            f.write(ver + "\n")
        with open(os.path.join(stage, ".bundle_version"), "w", encoding="utf-8") as f:
            f.write(ver + "\n")

        full_name = f"plaidbox-infoz-cn-v{ver}.tar.gz"
        full_path = os.path.join(out_dir, full_name)
        pack_dir_deterministic(stage, "appstore", full_path)
        audit_tarball(full_path, "appstore", ver)

        full_sha = sha256_file(full_path)
        with open(full_path + ".sha256", "w", encoding="utf-8") as f:
            f.write(f"{full_sha}  {full_name}\n")

        slot_name = f"release-slot-v{ver}.tar.gz"
        slot_path = os.path.join(out_dir, slot_name)
        pack_dir_deterministic(target_rel, f"release-{ver}", slot_path)

        print(f"BUILT_OK: {full_path} ({os.path.getsize(full_path)} bytes, sha256={full_sha[:16]}...)")
        print(f"BUILT_OK: {slot_path} ({os.path.getsize(slot_path)} bytes)")


if __name__ == "__main__":
    main()

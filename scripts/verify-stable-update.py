#!/usr/bin/env python3
"""Read-only standalone4 core lock and phone-only source guard (stdlib only)."""
from pathlib import Path
import hashlib
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
# Exact bytes from the archived standalone4 SHA256 manifest, not a newer build.
# UI/playback/filename additions may change other sources, never these six files.
STABLE4_SHA256 = {
    "RealtimeHelper/main.mm": "8a9267bba85f02c4eab76a0cb4aa2bf8b39c9a571353833e2de12942541a46d4",
    "RealtimeHelper/AxsCallRecorderPCM.cpp": "5117bf257e4958a6cc632c4c3253e1829c3739b0d97149805138a204f9b9e169",
    "RealtimeHelper/AxsCallRecorderPCM.h": "8048f6d9aeea7edac2753e37c74b723b6e301ffff3c26ef65cd80185ec61a440",
    "RealtimeHelper/AxsCallRecorderValidation.h": "796661eabcd44a9aaea5af2bb9b69d79dfc43d9c047f0c1a0df9dee65ab14e01",
    "RealtimeHelper/entitlements.plist": "8179e6921467000438f487ec7979223f1954518003c88831f3ed208563043ec3",
    "Sources/AxsCallRecorderControl.h": "f28055c79950fc46ab9afd792a9ccbd838f547967b73934f095be1112c364d1e",
}
FORBIDDEN = re.compile(r"wechat|weixin|micromessenger|com\.tencent\.xin|微信", re.I)
SOURCE_SUFFIXES = {".h", ".hh", ".hpp", ".c", ".cc", ".cpp", ".m", ".mm", ".x", ".xm", ".plist", ".mk"}
RUNTIME_DIRS = ("Hooks", "Sources", "RealtimeHelper", "MP3Helper", "AxsCallRecorderPrefs", "layout")


def check(root=ROOT):
    root = Path(root)
    errors = []
    for name, expected in STABLE4_SHA256.items():
        path = root / name
        if not path.is_file() or path.is_symlink():
            errors.append(f"missing or symlinked standalone4 core: {name}")
        elif hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            errors.append(f"standalone4 core SHA256 mismatch: {name}")
    # Discover headers by extension; do not assume names of UI/playback additions.
    paths = {p for p in root.iterdir() if p.is_file() and
             (p.suffix.lower() in SOURCE_SUFFIXES or p.name in ("Makefile", "build.sh"))}
    for name in RUNTIME_DIRS:
        directory = root / name
        if directory.is_dir():
            for path in directory.rglob("*"):
                relative = path.relative_to(root).as_posix()
                if FORBIDDEN.search(relative):
                    errors.append(f"non-phone runtime path: {relative}")
                if path.is_file() and (path.suffix.lower() in SOURCE_SUFFIXES or path.name == "Makefile"):
                    paths.add(path)
    for path in sorted(paths):
        relative = path.relative_to(root).as_posix()
        if FORBIDDEN.search(path.read_text(encoding="utf-8")):
            # Report paths, never source snippets, call metadata, or log contents.
            errors.append(f"non-phone runtime identifier/reference: {relative}")
    if errors:
        raise RuntimeError("\n".join(errors))
    print("PASS exact standalone4 engine/control SHA256 and phone-only runtime sources")


if __name__ == "__main__":
    try:
        check()
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)

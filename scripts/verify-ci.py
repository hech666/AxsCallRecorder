#!/usr/bin/env python3
"""Fail-closed public source and Roothide deb checks; Python stdlib only."""
from pathlib import Path
import argparse, hashlib, os, plistlib, re, runpy, struct, subprocess, sys, tarfile, tempfile

ROOT = Path(__file__).resolve().parents[1]
INJECTION = ["com.apple.springboard", "com.apple.mobilephone"]
SWITCHES = ["callRecordingEnabled", "callRecordingListEnabled",
            "captureReplaceFavoritesTab", "captureReplaceVoicemailTab"]
LAME_SHA256 = "ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"

def need(ok, why):
    if not ok:
        raise RuntimeError(why)

def text(path):
    return (ROOT / path).read_text(encoding="utf-8")

def source_check():
    runpy.run_path(str(ROOT / "scripts/verify-stable-update.py"))["check"](ROOT)
    for name in ("Original", "OriginalArtifacts", "Baseline", "Evidence", "artifacts", "packages", "original-sha256.json"):
        need(not (ROOT / name).exists(), f"private/build-stage path must be absent: {name}")
    for name in ("Makefile", "AxsCallRecorderBuild.mk", "control", "build.sh",
                 "AxsCallRecorder.plist", "RealtimeHelper/stage-relink.py",
                 "MP3Helper/build-lame-macos.sh", "MP3Helper/LAME-COPYING"):
        need((ROOT / name).is_file(), f"required public source missing: {name}")
    build = text("AxsCallRecorderBuild.mk")
    need(re.search(r"(?m)^ARCHS\s*=\s*arm64e\s*$", build) is not None, "build must target arm64e only")
    need("iphone:clang:16.5:15.0" in build, "expected iOS 16.5 SDK / iOS 15 deployment target")
    control = text("control")
    need("Package: com.axs.callrecorder" in control, "unexpected Debian package identity")
    lame = ROOT / "MP3Helper/vendor/lame-3.100.tar.gz"
    need(lame.is_file() and hashlib.sha256(lame.read_bytes()).hexdigest() == LAME_SHA256,
         "pinned unmodified LAME 3.100 source archive hash mismatch")
    inject = plistlib.loads((ROOT / "AxsCallRecorder.plist").read_bytes())
    need(inject.get("Filter") == {"Bundles": INJECTION}, "injection bundle allowlist differs from contract")
    root_plist = plistlib.loads((ROOT / "AxsCallRecorderPrefs/Resources/AxsCallRecorderRoot.plist").read_bytes())
    switches = [x for x in root_plist.get("items", []) if x.get("cell") == "PSSwitchCell"]
    need([x.get("key") for x in switches] == SWITCHES, "preference switch keys/order differ from contract")
    need(all(x.get("defaults") == "com.axs.callrecorder" and x.get("default") is False for x in switches),
         "all preference switches must default off in the package domain")
    pref = text("AxsCallRecorderPrefs/AxsCallRecorderRootListController.m")
    entry = plistlib.loads((ROOT / "layout/Library/PreferenceLoader/Preferences/AxsCallRecorderPrefs.plist").read_bytes())
    info = plistlib.loads((ROOT / "AxsCallRecorderPrefs/Resources/Info.plist").read_bytes())
    need('loadSpecifiersFromPlistName:@"AxsCallRecorderRoot"' in pref, "preference controller does not load the root specifiers")
    need("preferenceSpecifierNamed:" in pref and "axs_callrecorder_addButton" in pref,
         "preference root/navigation construction missing")
    e = entry.get("entry", {})
    need(e.get("bundle") == "AxsCallRecorderPrefs" and e.get("detail") == "AxsCallRecorderRootListController"
         and e.get("cell") == "PSLinkCell" and e.get("isController") is True,
         "PreferenceLoader navigation entry is inconsistent")
    need(info.get("CFBundleExecutable") == "AxsCallRecorderPrefs"
         and info.get("NSPrincipalClass") == "AxsCallRecorderRootListController",
         "preference bundle metadata is inconsistent")
    print("PASS public-stage boundaries, pinned LAME source, arm64e/SDK target, injection and preference contract")

def realtime_check():
    pcm = text("RealtimeHelper/AxsCallRecorderPCM.cpp")
    need("lame_encode_buffer_ieee_float" in pcm and "lame_encode_flush" in pcm, "realtime PCM path lacks expected LAME encode/flush")
    need("lame_init_params" in pcm and "lame_close" in (pcm + text("RealtimeHelper/AxsCallRecorderPCM.h")), "realtime LAME lifecycle checks missing")
    helper_mk = text("RealtimeHelper/Makefile")
    need("AXS_CALLRECORDER_LAME_PREFIX" in helper_mk and "libmp3lame.a" in helper_mk,
         "helper must link the separately built LAME static library")
    stage = text("RealtimeHelper/stage-relink.py")
    need("0x80000002" in stage and "AxsCallRecorderRealtimeMain.o" in stage and "AxsCallRecorderPCM.o" in stage,
         "relink export must preserve exact arm64e helper objects")
    ent = plistlib.loads((ROOT / "RealtimeHelper/entitlements.plist").read_bytes())
    need(ent.get("com.apple.coreaudio.CanTapTelephony") is True
         and ent.get("com.apple.coreaudio.private.SystemWideTap") is True,
         "required real-time capture entitlements missing")
    need((ROOT / "MP3Helper/build-lame-macos.sh").is_file(), "pinned LAME build script missing")
    print("PASS realtime LAME link contract, arm64e relink-object check and helper entitlements")

def macho(path, signature=False):
    data = path.read_bytes()
    need(len(data) >= 32, f"truncated Mach-O: {path}")
    magic, cpu, subtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<IIIIIIII", data)
    need(magic == 0xfeedfacf and cpu == 0x0100000c and subtype == 0x80000002,
         f"not a real arm64e Mach-O subtype 0x80000002: {path}")
    if signature:
        offset, end, found = 32, 32 + sizeofcmds, False
        for _ in range(ncmds):
            need(offset + 8 <= min(end, len(data)), f"invalid Mach-O load-command table: {path}")
            cmd, size = struct.unpack_from("<II", data, offset)
            need(size >= 8 and offset + size <= min(end, len(data)), f"invalid Mach-O load command: {path}")
            if cmd == 0x1d:
                need(size >= 16 and struct.unpack_from("<II", data, offset + 8)[1] > 0,
                     f"empty code signature command: {path}")
                found = True
            offset += size
        need(found, f"missing LC_CODE_SIGNATURE: {path}")

def package_check(deb):
    deb = Path(deb).resolve()
    need(deb.is_file(), f"deb not found: {deb}")
    field = lambda key: subprocess.check_output(["dpkg-deb", "-f", str(deb), key], text=True).strip()
    need(field("Architecture") == "iphoneos-arm64e", "deb Architecture must be iphoneos-arm64e")
    expected_version = "5.2.0-" + os.environ.get("GITHUB_RUN_NUMBER", "")
    need(re.fullmatch(r"5\.2\.0-[1-9][0-9]*", field("Version")) is not None,
         "deb version must follow 5.2.0-${GITHUB_RUN_NUMBER}")
    if os.environ.get("GITHUB_RUN_NUMBER"):
        need(field("Version") == expected_version, "deb version differs from this Actions run number")
    need(field("Package") == "com.axs.callrecorder", "deb package identity mismatch")
    proc = subprocess.Popen(["dpkg-deb", "--fsys-tarfile", str(deb)], stdout=subprocess.PIPE)
    with tarfile.open(fileobj=proc.stdout, mode="r|*") as archive:
        for member in archive:
            need(member.uid == 0 and member.gid == 0, f"non-root numeric ownership: {member.name}")
    need(proc.wait() == 0, "dpkg payload listing failed")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        subprocess.run(["dpkg-deb", "-x", str(deb), str(root)], check=True)
        def find(suffix):
            parts = Path(suffix).parts
            hits = [p for p in root.rglob(parts[-1]) if p.is_file() and p.relative_to(root).parts[-len(parts):] == parts]
            need(len(hits) == 1, f"expected exactly one package path ending {suffix}, found {len(hits)}")
            return hits[0]
        def find_any(suffixes):
            hits = []
            for suffix in suffixes:
                parts = Path(suffix).parts
                hits += [p for p in root.rglob(parts[-1]) if p.is_file() and p.relative_to(root).parts[-len(parts):] == parts]
            need(len(hits) == 1, "expected one preference-root plist in bundle root or Resources")
            return hits[0]
        paths = {
            "dylib": find("Library/MobileSubstrate/DynamicLibraries/AxsCallRecorder.dylib"),
            "filter": find("Library/MobileSubstrate/DynamicLibraries/AxsCallRecorder.plist"),
            "prefs": find("Library/PreferenceBundles/AxsCallRecorderPrefs.bundle/AxsCallRecorderPrefs"),
            "prefs_info": find("Library/PreferenceBundles/AxsCallRecorderPrefs.bundle/Info.plist"),
            "prefs_root": find_any(["Library/PreferenceBundles/AxsCallRecorderPrefs.bundle/Resources/AxsCallRecorderRoot.plist", "Library/PreferenceBundles/AxsCallRecorderPrefs.bundle/AxsCallRecorderRoot.plist"]),
            "loader": find("Library/PreferenceLoader/Preferences/AxsCallRecorderPrefs.plist"),
            "helper": find("usr/local/bin/AxsCallRecorderRealtime"),
            "license": find("usr/share/doc/AxsCallRecorder/LAME-COPYING"),
        }
        prefixes = {p.relative_to(root).parts[:-len(Path(s).parts)] for s, p in [
            ("Library/MobileSubstrate/DynamicLibraries/AxsCallRecorder.dylib", paths["dylib"]),
            ("Library/MobileSubstrate/DynamicLibraries/AxsCallRecorder.plist", paths["filter"]),
            ("Library/PreferenceBundles/AxsCallRecorderPrefs.bundle/AxsCallRecorderPrefs", paths["prefs"]),
            ("usr/local/bin/AxsCallRecorderRealtime", paths["helper"]),
            ("usr/share/doc/AxsCallRecorder/LAME-COPYING", paths["license"]) ]}
        need(len(prefixes) == 1, "package install paths do not share one detected scheme prefix")
        print("Detected package scheme prefix:", "/".join(next(iter(prefixes)) ) or "(package root)")
        need(plistlib.loads(paths["filter"].read_bytes()).get("Filter") == {"Bundles": INJECTION},
             "packaged injection filter mismatch")
        pref = plistlib.loads(paths["prefs_root"].read_bytes())
        switches = [x for x in pref.get("items", []) if x.get("cell") == "PSSwitchCell"]
        need([x.get("key") for x in switches] == SWITCHES
             and all(x.get("defaults") == "com.axs.callrecorder" and x.get("default") is False for x in switches),
             "packaged preference keys/order/domain/defaults mismatch")
        for key in ("dylib", "prefs", "helper"):
            need(paths[key].stat().st_mode & 0o7777 == 0o755, "compiled payload must be mode 0755")
            macho(paths[key], signature=True)
        out = subprocess.check_output(["ldid", "-e", str(paths["helper"])])
        ent = plistlib.loads(out)
        need(ent.get("com.apple.coreaudio.CanTapTelephony") is True
             and ent.get("com.apple.coreaudio.private.SystemWideTap") is True,
             "signed helper is missing required capture entitlements")
        payload = [p for p in root.rglob("*") if p.is_file()]
        bad = [str(p.relative_to(root)) for p in payload if p.suffix.lower() in (".a", ".o", ".sdk", ".tar", ".gz", ".xz")]
        need(not bad, "development/archive payload must not ship in deb: " + ", ".join(bad))
        need(len(list(root.rglob("*.dylib"))) == 1, "deb must contain only the expected tweak dylib")
        bins = [p for p in root.rglob("*") if p.is_file() and "usr/local/bin" in p.as_posix()]
        need(bins == [paths["helper"]], "unexpected executable payload under usr/local/bin")
        need(paths["license"].stat().st_size > 1000, "complete LGPL notice missing from package")
    print("PASS deb metadata, detected install layout, dylib/prefs/helper arm64e signatures, entitlements and runtime-only payload")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("check", choices=("source", "realtime", "package"))
    ap.add_argument("deb", nargs="?")
    a = ap.parse_args()
    if a.check == "source": source_check()
    elif a.check == "realtime": realtime_check()
    else:
        need(a.deb is not None, "package check requires a .deb path")
        package_check(a.deb)

if __name__ == "__main__":
    try: main()
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)

#!/usr/bin/env python3
"""Check exact relink export, and add standalone rebuild instructions."""
from pathlib import Path
import hashlib, struct
root=Path(__file__).resolve().parents[1]
dest=root/'artifacts/RealtimeRelink'
required=['AxsCallRecorderRealtimeMain.o','AxsCallRecorderPCM.o','libmp3lame.a','lame.h','main.mm','AxsCallRecorderPCM.cpp','AxsCallRecorderPCM.h','AxsCallRecorderValidation.h','AxsCallRecorderControl.h','entitlements.plist','relink.sh','LAME-COPYING','lame-3.100.tar.gz','AxsCallRecorderBuild.mk','MP3Helper/build-lame-macos.sh','MP3Helper/vendor/lame-3.100.tar.gz']
for name in required:
    p=dest/name
    if not p.is_file() or not p.stat().st_size: raise SystemExit('Missing relink material: '+name)
for name in ['AxsCallRecorderRealtimeMain.o','AxsCallRecorderPCM.o']:
    if struct.unpack_from('<III',(dest/name).read_bytes())!=(0xfeedfacf,0x100000c,0x80000002):
        raise SystemExit('Not a real arm64e relink object: '+name)
for name in ['lame-3.100.tar.gz','MP3Helper/vendor/lame-3.100.tar.gz']:
    if hashlib.sha256((dest/name).read_bytes()).hexdigest()!='ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e':
        raise SystemExit('LAME source checksum mismatch: '+name)
(dest/'rebuild-helper.sh').write_text('''#!/bin/bash
# Standalone source rebuild; does not install or execute the output.
set -euo pipefail
cd "$(dirname "$0")"
SDK=${SDKROOT:-$(xcrun --sdk iphoneos --show-sdk-path)}
SDKROOT="$SDK" bash MP3Helper/build-lame-macos.sh
PREFIX="$PWD/MP3Helper/.build/arm64e/install"
xcrun --sdk iphoneos clang++ -arch arm64e -isysroot "$SDK" -miphoneos-version-min=15.0 -O2 -std=c++17 -fobjc-arc -fblocks -I"$PREFIX/include" main.mm AxsCallRecorderPCM.cpp "$PREFIX/lib/libmp3lame.a" -framework Foundation -framework CoreFoundation -framework AVFAudio -framework AudioToolbox -o AxsCallRecorderRealtime-rebuilt
ldid -Sentitlements.plist AxsCallRecorderRealtime-rebuilt
''')
(dest/'REBUILD.txt').write_text('''Exact helper objects and complete LAME source are provided for LGPL relinking.
On macOS with Xcode command-line tools and ldid installed:
  SDKROOT=/path/to/iPhoneOS16.5.sdk bash relink.sh /path/to/modified/libmp3lame.a
To rebuild the unmodified helper and library from the included source:
  SDKROOT=/path/to/iPhoneOS16.5.sdk bash rebuild-helper.sh
The included Makefile is the original Theos helper configuration for reference;
its ../ paths describe the original repository layout. The standalone scripts
do not depend on that original layout. Building does not install, execute,
authorize audio capture, or validate device/WeChat functionality.
''')
print('PASS exact arm64e objects, complete LAME source/license/archive and standalone rebuild materials')

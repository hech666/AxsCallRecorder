#!/bin/bash
# Relink user-modified LGPL library with exact helper objects. Nothing installed.
set -euo pipefail
cd "$(dirname "$0")"
SDK=${SDKROOT:-$(xcrun --sdk iphoneos --show-sdk-path)}
xcrun --sdk iphoneos clang++ -arch arm64e -isysroot "$SDK" -miphoneos-version-min=15.0 AxsCallRecorderRealtimeMain.o AxsCallRecorderPCM.o "${1:-libmp3lame.a}" -framework Foundation -framework CoreFoundation -framework AVFAudio -framework AudioToolbox -o AxsCallRecorderRealtime-relinked
ldid -Sentitlements.plist AxsCallRecorderRealtime-relinked

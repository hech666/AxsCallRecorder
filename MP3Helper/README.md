# AxsCallRecorder realtime helper / LAME acknowledgement

The realtime helper uses unmodified **LAME 3.100** under the GNU Library General Public License version 2 or later. See the complete `LAME-COPYING` license. LAME copyright notices and authors are preserved in the complete `vendor/lame-3.100.tar.gz` source archive. No LAME source modifications are applied.

The realtime helper source files in `../RealtimeHelper` retain their LGPL-2.0-or-later notices. This does not change the licensing of unrelated tweak or preference modules. The helper is supplied without warranty. Modification, reverse engineering for debugging such modifications, and relinking are permitted within the applicable license terms.

## Build and distribution

`build-lame-macos.sh` verifies the complete source archive SHA256 (`ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e`) and compiles a static library with Apple's arm64e compiler. `RealtimeHelper/Makefile` links the realtime helper against that archive.

The installed package includes the required `LAME-COPYING` notice under `/usr/share/doc/AxsCallRecorder`. The workflow separately uploads the **RealtimeRelink** materials: exact unstripped helper objects, the static LAME archive, helper source and headers, linker script, entitlements, complete LAME source archive, and license. `RealtimeHelper/stage-relink.py` exports these materials from the actual build. They are not installed on the device.

To relink, extract the matching build's relink material, replace its `libmp3lame.a` with an appropriately built user-modified LAME archive if desired, and run `bash relink.sh /absolute/path/to/libmp3lame.a` with macOS/Xcode and ldid available. The relink command does not install or execute the result. Complete corresponding source, build configuration, and license text are included for rebuilding the LGPL components.

## Recording contract and limitations

`AxsCallRecorderRealtime` processes two live audio streams in memory and encodes a single 44.1 kHz, two-channel MP3. It does not use the old two-CAF post-call mixer. A normal stop flushes, validates, and publishes the final MP3; errors may leave a hidden partial file rather than a valid user-facing recording.

Build and package checks do not prove real device capture, both-party audio, routing, file access, runtime decoding, or WeChat compatibility. Those require device tests. Existing user recordings are not removed or renamed by the build.

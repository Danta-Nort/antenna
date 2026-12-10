#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# On a Mac: builds scaler_check.m with the vendored plugin's AntennaFrameScaler.m (both the iOS and the macOS copy must
# be the same) and runs it on a raw NV12 1920x1080 clip (see run.sh for how to make one).
#
#   WEBRTC_FRAMEWORK_DIR=<folder with the macOS WebRTC.framework> tools/video-bench/scaler_check.sh <clip.nv12>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
plugin="$here/../../apps/antenna_desktop/third_party/flutter_webrtc"
src="$plugin/ios/flutter_webrtc/Sources/flutter_webrtc"
mac="$plugin/macos/flutter_webrtc/Sources/flutter_webrtc"
cmp "$src/AntennaFrameScaler.m" "$mac/AntennaFrameScaler.m"
cmp "$src/include/flutter_webrtc/AntennaFrameScaler.h" "$mac/include/flutter_webrtc/AntennaFrameScaler.h"
fw="${WEBRTC_FRAMEWORK_DIR:?set WEBRTC_FRAMEWORK_DIR}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
clang -fobjc-arc -fmodules -O2 -Wall -I "$src/include/flutter_webrtc" -F "$fw" -framework WebRTC -framework Foundation \
  -framework CoreVideo -framework CoreImage -framework Metal -Wl,-rpath,"$fw" "$here/scaler_check.m" \
  "$src/AntennaFrameScaler.m" -o "$out/scaler_check"
"$out/scaler_check" "$1"

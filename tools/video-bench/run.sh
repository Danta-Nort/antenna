#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# On a Mac: builds the call video bench (bench.m with TunedEncoder.m) and runs each codec with the SDK's encoders as
# they are ("sdk"), with TunedEncoder's settings ("call") or those plus a resolution ladder ("ladder") over the same
# shaped link, then summarizes (summarize.py). No window, camera or sound, but it is a real-time test: under a
# background policy (`taskpolicy -b`) its 30 fps clock coalesces to about 5 fps and the numbers are void, so run it at
# normal priority on an otherwise idle Mac.
#
#   WEBRTC_FRAMEWORK_DIR=<folder with the macOS WebRTC.framework of the pinned WebRTC-SDK> \
#     tools/video-bench/run.sh <clip.nv12> <out dir> [runs]
#
# A run is codec/arm[-variant][:VAR=value,…], e.g. "h264/sdk h264/call h264/call-nocap:BENCH_H264=24,33,0"; the default
# is "h264/sdk h264/call h265/sdk h265/call". The variables (BENCH_H264=low,high,cap, BENCH_HEVC=low,high,cap,
# BENCH_HEVC_PEAK and BENCH_H264_PEAK=factor,seconds) override the call arm's tuning (bench.m); BENCH_TRIALS sets
# libwebrtc field trials (Key/Value/ pairs; ";" stands for "," inside a value, as run specs split on ",BENCH").
# BENCH_MAXQP caps each H.264 frame's QP inside the SDK encoder (only in our own WebRTC build, tools/webrtc-build).
#
# The clip: raw NV12 at 1920x1080, e.g. a talking-head test sequence converted with
#   ffmpeg -i FourPeople_1280x720_60.y4m -vf "fps=30,scale=1920:1080:flags=lanczos,format=nv12" -f rawvideo clip.nv12
# Extra arguments for the bench go in BENCH_ARGS (e.g. "--schedule 0:3000,25:800,55:3000 --loss 2 --seconds 85").
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
fw="${WEBRTC_FRAMEWORK_DIR:?set WEBRTC_FRAMEWORK_DIR}"
clip="$1"
out="$2"
runs="${3:-h264/sdk h264/call h265/sdk h265/call}"
mkdir -p "$out"
plugin="$here/../../apps/antenna_desktop/third_party/flutter_webrtc/ios/flutter_webrtc/Sources/flutter_webrtc"
clang -fobjc-arc -fmodules -O2 -Wall -Wno-unused-variable -F "$fw" -I "$plugin/include/flutter_webrtc" \
  -framework WebRTC -framework Foundation -framework CoreVideo -framework CoreGraphics -framework ImageIO \
  -framework VideoToolbox -Wl,-rpath,"$fw" "$here/bench.m" "$here/TunedEncoder.m" "$plugin/AntennaVideoEncoder.m" \
  -o "$out/bench"

for spec in $runs; do
  codec="${spec%%/*}"
  rest="${spec#*/}"
  name="${rest%%:*}"
  vars=""
  [ "$rest" != "$name" ] && vars="${rest#*:}"
  run="$out/$codec-$name"
  echo "== $codec $name $vars"
  # shellcheck disable=SC2086
  env ${vars//,BENCH/ BENCH} "$out/bench" --clip "$clip" --codec "$codec" --arm "${name%%-*}" --out "$run" \
    ${BENCH_ARGS:-} 2>"$run.err" || { echo "FAIL $spec"; tail -20 "$run.err"; exit 1; }
  grep -a "^tuning\|^codec in use\|^screen\|^shaper" "$run.err" || true
done
python3 "$here/summarize.py" "$out"

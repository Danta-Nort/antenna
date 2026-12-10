#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# On a Mac: our own WebRTC.framework, the WebRTC-SDK the calls use (webrtc-sdk 150.7871.04, libwebrtc commit
# a545de45) with antenna-m150.patch on top. Every change in the patch is off until asked for, so one framework is
# both "before" and "after" on tools/video-bench:
#   Antenna-Bwe-RecoveryProbe/Enabled/      field trial: probe for a link that has come back after a dip
#                                           (ratio, scale, interval, max_interval, window: probe_controller.h)
#   Antenna-Video-SizeForBitrate/Enabled/   field trial: after the target bitrate has fallen under 60 % of its
#                                           peak, drop one frame and step the size down at once when the target is
#                                           below what the size needs (H.264; scale); the quality scaler then forgets
#                                           the old size's QP
#   +[RTCVideoEncoderH264 setMaxAllowedFrameQp:]   a ceiling on each camera frame's QP (VideoToolbox)
#
#   tools/webrtc-build/build.sh sync            depot_tools and the checkout in $W (about 20 GB), patch applied
#   tools/webrtc-build/build.sh gen <slice>     gn gen for macOS-arm64 | iOS-arm64-device | iOS-arm64-simulator
#   tools/webrtc-build/build.sh ninja <slice>   build; resumable, so a heavy turn may stop it (exit 124) and the
#                                               next turn goes on where it stopped
#   tools/webrtc-build/build.sh use <repo> <slice>…   in a build copy of the repo (never the source repo): an
#                                               xcframework of the built slices into the plugin's Swift package (iOS
#                                               or macOS, by the slice), its binary target pointed at it instead of
#                                               the published SDK
#   tools/webrtc-build/build.sh swap <repo> <slice>…  the same in any tree, for one build: then
#   tools/webrtc-build/build.sh restore <repo> ios|macos   puts the published SDK back (archive.sh, ANTENNA_WEBRTC=1)
#
# The gn arguments are webrtc-sdk's own release arguments (webrtc-sdk/webrtc-build, tag m150.7871.04,
# build/apple/xcframework.sh). W defaults to ~/Projects/antenna-webrtc.noindex (Spotlight ignores .noindex).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
W="${W:-$HOME/Projects/antenna-webrtc.noindex}"
COMMIT=a545de45259b47dfac5f3635863e47cb601f1bb2
export PATH="$W/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0 DEPOT_TOOLS_METRICS=0

common='enable_dsyms=true enable_libaom=true enable_stripping=true ios_enable_code_signing=false
  is_component_build=false is_debug=false rtc_build_examples=false rtc_enable_protobuf=false
  rtc_enable_symbol_export=true rtc_include_dav1d_in_internal_decoder_factory=true rtc_include_tests=false
  rtc_libvpx_build_vp9=true rtc_use_h264=false strip_absolute_paths_from_debug_symbols=true
  treat_warnings_as_errors=true use_rtti=true'

# iOS slices link with Apple's linker: the lld libwebrtc brings cannot read Xcode 27's iOS SDK stubs ("arm64e.x1").
slice_args() {
  case "$1" in
    macOS-arm64) echo 'target_os="mac" target_cpu="arm64" mac_deployment_target="10.15"' ;;
    iOS-arm64-device) echo 'target_os="ios" target_environment="device" target_cpu="arm64" ios_deployment_target="13.0" use_lld=false' ;;
    iOS-arm64-simulator) echo 'target_os="ios" target_environment="simulator" target_cpu="arm64" ios_deployment_target="13.0" use_lld=false' ;;
    *) echo "unknown slice $1" >&2; exit 2 ;;
  esac
}

# The plugin's Swift package a slice (or "ios"/"macos") belongs to, in the repository or copy at $1.
plugin_pkg() {
  case "$2" in
    iOS-*|ios) echo "$1/apps/antenna_desktop/third_party/flutter_webrtc/ios/flutter_webrtc" ;;
    macOS-*|macos) echo "$1/apps/antenna_desktop/third_party/flutter_webrtc/macos/flutter_webrtc" ;;
    *) echo "unknown slice or platform $2" >&2; exit 2 ;;
  esac
}

case "${1:-}" in
  sync)
    mkdir -p "$W"; cd "$W"
    [ -d depot_tools ] || git clone -q --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
    cat > .gclient <<EOF
solutions = [{"name": "src", "url": "https://github.com/webrtc-sdk/webrtc.git@$COMMIT",
              "deps_file": "DEPS", "managed": False, "custom_deps": {}}]
target_os = ["ios", "mac"]
EOF
    (cd depot_tools && ./ensure_bootstrap >/dev/null)
    # gclient keeps an existing unmanaged checkout where it is: move it to the commit first.
    if [ -d src/.git ] && [ "$(git -C src rev-parse HEAD)" != "$COMMIT" ]; then
      git -C src fetch -q --depth 1 origin "$COMMIT"
      git -C src checkout -q -f "$COMMIT"
    fi
    gclient sync --no-history --shallow -j 6 --nohooks -D
    gclient runhooks
    git -C src apply --check "$here/antenna-m150.patch" 2>/dev/null && git -C src apply "$here/antenna-m150.patch"
    git -C src apply --reverse --check "$here/antenna-m150.patch" && echo "patch applied on $(git -C src rev-parse --short HEAD)"
    ;;
  gen)
    cd "$W/src"
    gn gen "out/$2" --args="$(echo $common) $(slice_args "$2")"
    ;;
  ninja)
    cd "$W/src"
    bundle=ios_framework_bundle
    [ "${2#macOS}" != "$2" ] && bundle=mac_framework_bundle
    ninja -C "out/$2" -j "${JOBS:-6}" "$bundle"
    ls -d "out/$2/WebRTC.framework"
    ;;
  use|swap)
    # use: a build copy only. swap: any tree, the archive's way (apps/antenna_desktop/ios/archive.sh), always
    # followed by restore. The published manifest is kept beside the package as Package.swift.published.
    cmd="$1"; repo="$2"; shift 2
    [ $# -ge 1 ] || { echo "usage: $0 $cmd <repo> <slice>…" >&2; exit 2; }
    pkg="$(plugin_pkg "$repo" "$1")"
    [ -f "$pkg/Package.swift" ] || { echo "no plugin package in $repo" >&2; exit 2; }
    if [ "$cmd" = use ] && [ -e "$repo/.git" ]; then
      echo "$repo is a git checkout: use a build copy (or swap … then restore)" >&2; exit 2
    fi
    args=()
    for slice in "$@"; do
      [ "$(plugin_pkg "$repo" "$slice")" = "$pkg" ] || { echo "$slice: one platform per call" >&2; exit 2; }
      [ -d "$W/src/out/$slice/WebRTC.framework" ] || { echo "$slice is not built in $W" >&2; exit 2; }
      args+=(-framework "$W/src/out/$slice/WebRTC.framework")
    done
    [ -f "$pkg/Package.swift.published" ] || cp "$pkg/Package.swift" "$pkg/Package.swift.published"
    rm -rf "$pkg/WebRTC.xcframework"
    xcodebuild -create-xcframework "${args[@]}" -output "$pkg/WebRTC.xcframework" >/dev/null
    python3 - "$pkg/Package.swift" <<'PY2'
import re, sys
p = sys.argv[1]; s = open(p).read()
s, n = re.subn(r'\.binaryTarget\(\s*name: "WebRTC",\s*url: "[^"]*",\s*checksum: "[^"]*"\s*\)',
               '.binaryTarget(name: "WebRTC", path: "WebRTC.xcframework")', s)
assert n == 1, "binary target not found"
open(p, "w").write(s)
PY2
    echo "plugin uses $(ls "$pkg/WebRTC.xcframework")"
    ;;
  restore)
    # The published WebRTC-SDK again, after swap: the manifest as it was and no xcframework in the package.
    pkg="$(plugin_pkg "$2" "${3:?ios or macos}")"
    if [ -f "$pkg/Package.swift.published" ]; then mv -f "$pkg/Package.swift.published" "$pkg/Package.swift"; fi
    rm -rf "$pkg/WebRTC.xcframework"
    grep -q 'url: "https://github.com/webrtc-sdk/' "$pkg/Package.swift" && echo "plugin uses the published WebRTC-SDK"
    ;;
  *)
    sed -n '3,26p' "$0"; exit 2 ;;
esac

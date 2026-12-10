#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The embedded core (crates/antenna-mobile, D-152) as the XCFramework the native app links: the static library for the
# iPhone and for arm64 simulators, built by the Flutter app's own script (apps/antenna_desktop/ios/build-core.sh, the
# same flags and deployment target), wrapped with the C header of the ABI (Sources/Core/AntennaCore.h) into
# build/AntennaCore.xcframework. Run on a Mac with Xcode and `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`.
#   apps/antenna_ios_native/build-core.sh [sim|device|both]   (default: both)
# CARGO_TARGET_DIR is honoured (the default is the repository's target folder, as for the Flutter build).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
target_dir="${CARGO_TARGET_DIR:-$repo/target}"
which="${1:-both}"
case "$which" in
  sim) triples=(aarch64-apple-ios-sim) ;;
  device) triples=(aarch64-apple-ios) ;;
  both) triples=(aarch64-apple-ios-sim aarch64-apple-ios) ;;
  *) echo "usage: $0 [sim|device|both]" >&2; exit 2 ;;
esac
# The native app's deployment target (project.yml): the C code inside the core (aws-lc) is compiled for it
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"
"$repo/apps/antenna_desktop/ios/build-core.sh" "${triples[@]}"

out="$here/build/AntennaCore.xcframework"
headers="$here/build/core-headers"
rm -rf "$out" "$headers"
mkdir -p "$headers"
# The app's Swift sees the ABI through its bridging header (the same file); the copy here documents the library
cp "$here/Sources/Core/AntennaCore.h" "$headers/"
args=()
for t in "${triples[@]}"; do
  args+=(-library "$target_dir/$t/release/libantenna_mobile.a" -headers "$headers")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out"
ls -l "$out"

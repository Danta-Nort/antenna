#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# On a Mac: the checks of the OS decoders the app uses for camera photos and videos (D-165).
# 1. ios/Runner/MediaShow.swift with tools/media_show_check.swift, built for macOS and run over the camera fixtures
#    (no window, no sound): display copies, posters, HDR, compatible JPEG and MP4 (H.264, AAC, BT.709), refusals, and a
#    video read range by range through the stream loader of early play (D-166).
# 2. Type checks of the shared file for the iOS simulator, and of each Runner's channel (MediaShowChannel.swift) against
#    the Flutter SDK's engine frameworks (FLUTTER_ROOT, or the `flutter` in PATH).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/apps/antenna_desktop"
fixtures="$root/crates/antenna-files/tests/corpus/media"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Top-level code runs only from a file named main.swift.
cp "$root/tools/media_show_check.swift" "$work/main.swift"
xcrun -sdk macosx swiftc -O -o "$work/check" "$app/ios/Runner/MediaShow.swift" "$work/main.swift"
mkdir -p "$work/out"
"$work/check" "$fixtures" "$work/out"

xcrun -sdk iphonesimulator swiftc -typecheck -target arm64-apple-ios17.0-simulator "$app/ios/Runner/MediaShow.swift"
echo "PASS ios: MediaShow.swift type-checks"

flutter_root="${FLUTTER_ROOT:-$(dirname "$(dirname "$(readlink -f "$(command -v flutter)")")")}"
engine="$flutter_root/bin/cache/artifacts/engine"
ios_fw="$(ls -d "$engine"/ios/Flutter.xcframework/ios-*simulator 2>/dev/null | head -1)"
mac_fw="$(ls -d "$engine"/darwin-x64/FlutterMacOS.xcframework/macos-* 2>/dev/null | head -1)"
if [ -n "$ios_fw" ]; then
  xcrun -sdk iphonesimulator swiftc -typecheck -target arm64-apple-ios17.0-simulator -F "$ios_fw" \
    "$app/ios/Runner/MediaShow.swift" "$app/ios/Runner/MarkupCopy.swift" "$app/ios/Runner/MediaShowUI.swift" \
    "$app/ios/Runner/MediaShowChannel.swift"
  echo "PASS ios: MediaShowChannel.swift type-checks"
else
  echo "SKIP ios: no Flutter.xcframework under $engine (run flutter precache --ios)"
fi
if [ -n "$mac_fw" ]; then
  xcrun -sdk macosx swiftc -typecheck -target arm64-apple-macos12.0 -F "$mac_fw" \
    "$app/ios/Runner/MediaShow.swift" "$app/macos/Runner/MediaShowChannel.swift"
  echo "PASS macos: MediaShowChannel.swift type-checks"
else
  echo "SKIP macos: no FlutterMacOS.xcframework under $engine (run flutter precache --macos)"
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# On a Mac: the checks of a call recording's composed video (docs/proposals/RECORDING.md §4, D-176), with no phone and
# no call. tools/recording_compose_check.m makes two sides with a known flash and click (one landscape at 48 kHz, one
# portrait at 44.1 kHz that started later), composes them with AntennaRecordingComposer.m from the vendored plugin and
# measures the result: alignment to a frame, halves filled to the divider, 1920x1080 HEVC or H.264, 48 kHz stereo
# sound, voice-only recordings, a negative control, a shift of an hour refused. No window, no sound.
# Then: the iOS and macOS copies of the plugin's recording files are the same, and the composer type-checks for iOS;
# what the recorder writes while muted or with the camera off (tools/recording_switch_check.m); and its one picture
# track while the phone turns or the camera changes (tools/recording_fit_check.m).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
plugin="$root/apps/antenna_desktop/third_party/flutter_webrtc"
src="$plugin/macos/flutter_webrtc/Sources/flutter_webrtc"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for f in AntennaLocalRecorder.m AntennaRecordingComposer.h AntennaRecordingComposer.m AntennaRecordingSwitch.h \
  AntennaRecordingSwitch.m AntennaRecordingFit.h AntennaRecordingFit.m include/flutter_webrtc/AntennaLocalRecorder.h; do
  cmp -s "$src/$f" "$plugin/ios/flutter_webrtc/Sources/flutter_webrtc/$f" || {
    echo "FAIL $f differs between the iOS and macOS trees"
    exit 1
  }
done
echo "PASS the iOS and macOS copies are the same"

# The plugin's own deployment targets (its podspecs), so the same APIs are allowed as in the app's build.
xcrun -sdk macosx clang -fobjc-arc -fmodules -Wall -Werror -O1 -mmacosx-version-min=10.15 -I "$src" \
  -framework Foundation -framework AVFoundation -framework CoreMedia -framework CoreVideo \
  -o "$work/check" "$root/tools/recording_compose_check.m" "$src/AntennaRecordingComposer.m"
mkdir -p "$work/out"
"$work/check" "$work/out"

xcrun -sdk iphoneos clang -fobjc-arc -fmodules -Wall -Werror -fsyntax-only -target arm64-apple-ios13.0 \
  "$plugin/ios/flutter_webrtc/Sources/flutter_webrtc/AntennaRecordingComposer.m"
echo "PASS ios: AntennaRecordingComposer.m compiles"

# What the recorder writes while muted or with the camera off (AntennaRecordingSwitch.m)
xcrun -sdk macosx clang -fobjc-arc -fmodules -Wall -Werror -O1 -mmacosx-version-min=10.15 -I "$src" \
  -framework Foundation -framework AVFoundation -framework CoreMedia -framework CoreVideo \
  -o "$work/switch" "$root/tools/recording_switch_check.m" "$src/AntennaRecordingSwitch.m"
"$work/switch"
xcrun -sdk iphoneos clang -fobjc-arc -fmodules -Wall -Werror -fsyntax-only -target arm64-apple-ios13.0 \
  "$plugin/ios/flutter_webrtc/Sources/flutter_webrtc/AntennaRecordingSwitch.m"
echo "PASS ios: AntennaRecordingSwitch.m compiles"

# One picture track while the phone turns or the camera changes (AntennaRecordingFit.m)
xcrun -sdk macosx clang -fobjc-arc -fmodules -Wall -Werror -O1 -mmacosx-version-min=10.15 -I "$src" \
  -framework Foundation -framework CoreImage -framework CoreVideo \
  -o "$work/fit" "$root/tools/recording_fit_check.m" "$src/AntennaRecordingFit.m"
"$work/fit"
xcrun -sdk iphoneos clang -fobjc-arc -fmodules -Wall -Werror -fsyntax-only -target arm64-apple-ios13.0 \
  "$plugin/ios/flutter_webrtc/Sources/flutter_webrtc/AntennaRecordingFit.m"
echo "PASS ios: AntennaRecordingFit.m compiles"

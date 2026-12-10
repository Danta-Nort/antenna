#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The codec probe (codec-probe/): encodes a clip with VideoToolbox the way the WebRTC SDK sets up its H.264 (low-latency
# rate control) and HEVC encoders, decodes it and prints PSNR and blockiness per bitrate phase ("PROBE" lines): the
# encoders without the network and without libwebrtc, same frames, timestamps and bitrates for both. It also checks the
# plugin's AntennaFrameScaler against the renderer's CPU path on that device's GPU ("PROBE scaler" lines).
#
#   tools/video-bench/codec-probe.sh <clip.nv12 1920x1080> mac             # on this Mac
#   tools/video-bench/codec-probe.sh <clip.nv12 1920x1080> <iphone udid>   # on a connected iPhone in developer mode,
#     as a small app (PROVISIONING_PROFILE and SIGN_IDENTITY: a development profile for the device and bundle id;
#     the keychain holding the identity must be unlocked)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/codec-probe"
res="$pkg/Tests/CodecProbeTests/Resources"
mkdir -p "$res"
# The first 150 frames (5 s) as a near-lossless MP4: the clip the test reads from its bundle.
[ -f "$res/clip.mp4" ] || ffmpeg -loglevel error -y -f rawvideo -pix_fmt nv12 -s 1920x1080 -r 30 -i "$1" \
  -frames:v 150 -c:v libx264 -preset slow -crf 8 -pix_fmt yuv420p "$res/clip.mp4"
# The WebRTC SDK the app pins (its xcframework, e.g. from the app's build/ios/SourcePackages/artifacts) and the
# plugin's frame scaler with its check, for the scaler test.
xc="${WEBRTC_XCFRAMEWORK:?set WEBRTC_XCFRAMEWORK to the WebRTC.xcframework of the pinned WebRTC-SDK}"
rm -rf "$pkg/WebRTC.xcframework" && cp -R "$xc" "$pkg/WebRTC.xcframework"
plugin="$here/../../apps/antenna_desktop/third_party/flutter_webrtc/ios/flutter_webrtc/Sources/flutter_webrtc"
cp "$plugin/AntennaFrameScaler.m" "$plugin/include/flutter_webrtc/AntennaFrameScaler.h" "$here/scaler_check.m" \
  "$pkg/Sources/ScalerCheck/"
cd "$pkg"
if [ "$2" = mac ]; then
  swift test -c release 2>&1 | grep -E "PROBE|passed|failed|error:"
  exit 0
fi

# An iPhone: the same code as a small app, signed with a development profile that covers the device and the bundle
# id (PROVISIONING_PROFILE, a .mobileprovision path; SIGN_IDENTITY, its certificate), installed, run with its output on
# this console, and removed again.
udid="$2"
bundle="${PROBE_BUNDLE_ID:-com.stillbyte.videoprobe.dev}"
profile="${PROVISIONING_PROFILE:?set PROVISIONING_PROFILE}"
identity="${SIGN_IDENTITY:?set SIGN_IDENTITY}"
team="$(security cms -D -i "$profile" | plutil -extract TeamIdentifier.0 raw -)"
work="$pkg/.build/app"
app="$work/VideoProbe.app"
rm -rf "$work" && mkdir -p "$app/Frameworks"
target=arm64-apple-ios18.0
fw="$xc/ios-arm64"
cp -R "$fw/WebRTC.framework" "$app/Frameworks/"
for f in AntennaFrameScaler scaler_check; do
  xcrun -sdk iphoneos clang -target "$target" -O2 -fobjc-arc -fmodules -DSCALER_CHECK_LIBRARY -F "$fw" \
    -I Sources/ScalerCheck/include -c "Sources/ScalerCheck/$f.m" -o "$work/$f.o"
done
xcrun -sdk iphoneos swiftc -target "$target" -O -F "$fw" -Xcc -I -Xcc Sources/ScalerCheck/include \
  -import-objc-header App/Bridge.h Sources/Probe/Probe.swift App/main.swift "$work"/*.o -framework WebRTC \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$app/VideoProbe"
cp Tests/CodecProbeTests/Resources/clip.mp4 "$app/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$bundle</string>
  <key>CFBundleExecutable</key><string>VideoProbe</string>
  <key>CFBundleName</key><string>VideoProbe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
  <key>MinimumOSVersion</key><string>18.0</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
cat > "$work/entitlements.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$team.$bundle</string>
  <key>com.apple.developer.team-identifier</key><string>$team</string>
  <key>get-task-allow</key><true/>
</dict></plist>
PLIST
cp "$profile" "$app/embedded.mobileprovision"
codesign -f -s "$identity" "$app/Frameworks/WebRTC.framework"
codesign -f -s "$identity" --entitlements "$work/entitlements.plist" "$app"
xcrun devicectl device install app --device "$udid" "$app" >/dev/null
trap 'xcrun devicectl device uninstall app --device "$udid" "$bundle" >/dev/null 2>&1 || true' EXIT
# The whole console, so a crash at launch shows; the result lines start with "PROBE".
xcrun devicectl device process launch --device "$udid" --console --terminate-existing "$bundle" 2>&1 | tee "$work/console.txt"
grep -q "PROBE done 0" "$work/console.txt"

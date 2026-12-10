#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The WebRTC SDK the native app links, as the core is linked: build/WebRTC.xcframework (git-ignored). It is the very
# binary the Flutter app ships: the pod WebRTC-SDK 150.7871.04 that flutter_webrtc 1.6.3 pins
# (apps/antenna_desktop/third_party/flutter_webrtc/ios/flutter_webrtc.podspec), downloaded from the podspec's own
# `source` URL and checked against its sha256, so calls and the group calls' frame cryptor interoperate byte for byte
# with the Flutter app (D-210). Only the iPhone and simulator slices are kept (no dSYMs, no other platforms).
#   apps/antenna_ios_native/fetch-webrtc.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
version="150.7871.04"
url="https://github.com/webrtc-sdk/Specs/releases/download/$version/WebRTC.xcframework.zip"
sha256="9532fe3ce47507c304f37a4355b907be1e89967971d614a04603005a546249be"
out="$here/build/WebRTC.xcframework"
stamp="$out/.antenna-version"
if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$version $sha256" ]; then
  echo "WebRTC $version already in build/"
  exit 0
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp/webrtc.zip" "$url"
got="$( (command -v sha256sum >/dev/null && sha256sum "$tmp/webrtc.zip" || shasum -a 256 "$tmp/webrtc.zip") | cut -d' ' -f1)"
if [ "$got" != "$sha256" ]; then
  echo "WebRTC $version: sha256 $got, expected $sha256" >&2
  exit 1
fi
mkdir -p "$tmp/x"
unzip -q "$tmp/webrtc.zip" 'WebRTC.xcframework/Info.plist' 'WebRTC.xcframework/ios-arm64/WebRTC.framework/*' \
  'WebRTC.xcframework/ios-arm64_x86_64-simulator/WebRTC.framework/*' -d "$tmp/x"
# The xcframework's Info.plist lists every platform; keep only the two slices it ships here
plist="$tmp/x/WebRTC.xcframework/Info.plist"
if command -v plutil >/dev/null; then
  for i in $(seq 20 -1 0); do
    id="$(plutil -extract "AvailableLibraries.$i.LibraryIdentifier" raw -o - "$plist" 2>/dev/null || true)"
    if [ -n "$id" ] && [ "$id" != "ios-arm64" ] && [ "$id" != "ios-arm64_x86_64-simulator" ]; then
      plutil -remove "AvailableLibraries.$i" "$plist"
    fi
  done
  # The dSYMs are not kept: no library may point at them
  for i in 0 1; do plutil -remove "AvailableLibraries.$i.DebugSymbolsPath" "$plist" 2>/dev/null || true; done
fi
rm -rf "$out"
mkdir -p "$here/build"
mv "$tmp/x/WebRTC.xcframework" "$out"
echo "$version $sha256" >"$stamp"
echo "WebRTC $version in build/WebRTC.xcframework"

#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Screenshots for the native comparison on a Mac with Xcode and XcodeGen, in a simulator made for the run and deleted
# after it (nothing of another project's simulators is touched):
#   shots.sh build             generate the Xcode project and build the prototype and its screenshot tests (no window)
#   shots.sh run <out folder>  the prototype's screens and the system's equivalents (ShotsUITests), then today's
#                              Flutter screens over the fake core (integration_test/native_compare_shots_test.dart)
# Today's screens need the core library the Flutter app links (ios/build-core.sh aarch64-apple-ios-sim) in
# <repo>/target. Apps and tests start muted. SHOTS_DEVICE / SHOTS_RUNTIME pick the simulator (default iPhone 17,
# iOS 27.2).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
dd="$here/build/dd"
flutter_bin="${FLUTTER:-$HOME/flutter/bin/flutter}"

build() {
  cd "$here"
  xcodegen generate --quiet
  xcodebuild build-for-testing -project AntennaNative.xcodeproj -scheme AntennaNative \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd" -quiet
  echo "built: $(ls -d "$dd"/Build/Products/*-iphonesimulator/AntennaNative.app)"
}

run() {
  mkdir -p "$1"
  # udid, watcher and requests are global: the EXIT trap runs after this function has returned
  local out kind runtime bundle
  udid=""
  watcher=""
  out="$(cd "$1" && pwd)"
  kind="${SHOTS_DEVICE:-iPhone-17}"
  runtime="${SHOTS_RUNTIME:-iOS-27-2}"
  bundle="com.stillbyte.antenna.dev"
  requests="$(mktemp -d "${TMPDIR:-/tmp}/antenna-native-shots.XXXXXX")"
  cleanup() {
    if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || true; fi
    if [ -n "$udid" ]; then
      xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
      xcrun simctl delete "$udid" >/dev/null 2>&1 || true
    fi
    rm -rf "$requests"
  }
  trap cleanup EXIT
  udid="$(xcrun simctl create "Antenna native shots" "com.apple.CoreSimulator.SimDeviceType.$kind" \
    "com.apple.CoreSimulator.SimRuntime.$runtime")"
  echo "== $kind $runtime $udid"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
  export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1
  # The keyboard's one-time "slide to type" card would cover the first screenshot with the keyboard up
  xcrun simctl spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true \
    || true
  xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true

  echo "== the prototype and the system apps"
  TEST_RUNNER_SHOTS_DIR="$out" xcodebuild test-without-building -project "$here/AntennaNative.xcodeproj" \
    -scheme AntennaNative -destination "id=$udid" -derivedDataPath "$dd" \
    -resultBundlePath "$out/native.xcresult" -quiet || echo "ShotsUITests: some steps failed (see native.xcresult)"

  echo "== today's Flutter screens"
  watch_shots() {
    local dir req name container
    while :; do
      container="$(xcrun simctl get_app_container "$udid" "$bundle" data 2>/dev/null || true)"
      for dir in "$requests" ${container:+"$container/tmp/shots"}; do
        for req in "$dir"/*.req; do
          [ -e "$req" ] || continue
          name="$(basename "$req" .req)"
          rm -f "$req"
          if xcrun simctl io "$udid" screenshot "$out/$name.png" >/dev/null 2>"$requests/err"; then
            echo ok >"$dir/$name.ok"
          else
            tr '\n' ' ' <"$requests/err" >"$dir/$name.ok"
          fi
        done
      done
      sleep 0.3
    done
  }
  watch_shots &
  watcher=$!
  cd "$repo/apps/antenna_desktop"
  FLUTTER_XCODE_ANTENNA_BUNDLE_ID="$bundle" "$flutter_bin" test integration_test/native_compare_shots_test.dart \
    -d "$udid" --dart-define=SHOTS_DIR="$requests" || echo "today's screens: the test failed"
  ls -l "$out"
}

case "${1:-}" in
  build) build ;;
  run) [ $# -eq 2 ] || { echo "usage: $0 run <out folder>" >&2; exit 2; }; run "$2" ;;
  *) echo "usage: $0 build | run <out folder>" >&2; exit 2 ;;
esac

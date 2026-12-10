#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The Mac's side of live-m1.py: the M1 UI test (UITests/LiveM1UITests.swift) on the real core in a simulator made for
# the run and deleted after it, against the computer's node the driver runs. Build first (no window):
#   live-m1-sim.sh build
# then, through the Mac's job runner if it has one (the driver starts it so; `xcodebuild test` runs the simulator headless):
#   live-m1-sim.sh run <invite link> <nonce> <out folder>
# LIVE_DEVICE / LIVE_RUNTIME pick the simulator (default iPhone 17, iOS 27.2). The app and the test start muted.
# LIVE_TEST picks the UI test class (default LiveM1UITests; live-calls-run.sh runs LiveCallsUITests), LIVE_GRANT the
# privacy services granted to the app before it starts (e.g. "microphone camera" for the calls).
# LIVE_CONFIG=Release builds and runs the Release configuration (the start timings), with the live hook compiled in
# (LIVE_HOOKS), in its own derived data.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
config="${LIVE_CONFIG:-Debug}"
dd="$here/build/dd"
extra=()
if [ "$config" != "Debug" ]; then
  dd="$here/build/dd-$config"
  # Testability for the scheme's unit tests (`@testable import`); the UI test needs none
  extra=(SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) LIVE_HOOKS' ENABLE_TESTABILITY=YES)
fi

build() {
  cd "$here"
  [ -d build/AntennaCore.xcframework ] || { echo "no build/AntennaCore.xcframework: run ./build-core.sh sim" >&2; exit 1; }
  xcodegen generate --quiet
  # Simulator builds sign ad hoc: the app group and the keychain need the entitlements in the binary
  xcodebuild build-for-testing -project AntennaNative.xcodeproj -scheme AntennaNative -configuration "$config" \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd" -quiet ${extra[@]+"${extra[@]}"}
  echo "built: $(ls -d "$dd"/Build/Products/*-iphonesimulator/AntennaNative.app)"
}

run() {
  [ $# -eq 3 ] || { echo "usage: $0 run <invite link> <nonce> <out folder>" >&2; exit 2; }
  # One simulator at a time across every antenna-native job (the shared lock on the build Mac): the whole run, from
  # creating the simulator to deleting it, holds it
  local lock="$HOME/Projects/antenna-native-simlock.sh"
  if [ -z "${LIVE_SIMLOCKED:-}" ] && [ -x "$lock" ]; then
    exec "$lock" env LIVE_SIMLOCKED=1 "$0" run "$@"
  fi
  mkdir -p "$3"
  local out kind runtime
  out="$(cd "$3" && pwd)"
  kind="${LIVE_DEVICE:-iPhone-17}"
  runtime="${LIVE_RUNTIME:-iOS-27-2}"
  udid="$(xcrun simctl create "antenna-native-core" "com.apple.CoreSimulator.SimDeviceType.$kind" \
    "com.apple.CoreSimulator.SimRuntime.$runtime")"
  logger=""
  cleanup() {
    [ -n "$logger" ] && kill "$logger" >/dev/null 2>&1 || true
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  echo "== $kind $runtime $udid"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  for service in ${LIVE_GRANT:-}; do
    xcrun simctl privacy "$udid" grant "$service" com.stillbyte.antenna.native.dev || true
  done
  xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
  export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1
  xcrun simctl spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true \
    || true
  xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true
  # The app's start times (StartTiming.swift) and the live hook's lines, for the report
  xcrun simctl spawn "$udid" log stream --style compact \
    --predicate 'eventMessage CONTAINS "antenna-timing" OR eventMessage CONTAINS "antenna live"' >"$out/timing.log" 2>&1 &
  logger=$!
  rm -rf "$out/result.xcresult"
  TEST_RUNNER_LIVE_LINK="$1" TEST_RUNNER_LIVE_NONCE="$2" TEST_RUNNER_SHOTS_DIR="$out" \
    TEST_RUNNER_LIVE_SERIAL="${LIVE_SERIAL:-}" \
    xcodebuild test-without-building -xctestrun "$(ls "$dd"/Build/Products/*.xctestrun | head -1)" \
    -destination "id=$udid" -parallel-testing-enabled NO -disable-concurrent-destination-testing \
    -only-testing:AntennaNativeShots/${LIVE_TEST:-LiveM1UITests} \
    -resultBundlePath "$out/result.xcresult"
}

case "${1:-}" in
  build) build ;;
  run) shift; run "$@" ;;
  *) echo "usage: $0 build | run <invite link> <nonce> <out folder>" >&2; exit 2 ;;
esac

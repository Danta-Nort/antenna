#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# A smoke run of the phone app (D-152) on a Mac with Xcode: builds it for the simulator (debug, no signing), then on a
# fresh iPhone and a fresh iPhone Duo simulator installs it, launches it, checks it is still running after a while and
# saves a screenshot. Run ios/build-core.sh aarch64-apple-ios-sim first. Each simulator is created for the run and
# deleted after it, so nothing of another project's simulators is touched.
#   apps/antenna_desktop/ios/smoke-sim.sh [output folder]
set -euo pipefail
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$app_dir/build/ios-smoke}"
mkdir -p "$out"
cd "$app_dir"
flutter build ios --simulator --debug --no-codesign
app="$app_dir/build/ios/iphonesimulator/Runner.app"
bundle=com.stillbyte.antenna
status=0
# A simulator this run created is shut down and deleted even when a step fails (set -e would leave it booted).
current=""
cleanup() {
  [ -n "$current" ] || return 0
  xcrun simctl shutdown "$current" >/dev/null 2>&1 || true
  xcrun simctl delete "$current" >/dev/null 2>&1 || true
  current=""
}
trap cleanup EXIT
# iPhone Duo's simulator has two displays (Xcode 27.2), and `simctl io screenshot` then wants one named: take each.
shot() {
  local udid="$1" file="$2" err displays d
  if err="$(xcrun simctl io "$udid" screenshot "$file" 2>&1 >/dev/null)"; then return 0; fi
  displays="$(grep -o -- '--display=[0-9]*' <<<"$err" | cut -d= -f2 || true)"
  [ -n "$displays" ] || { echo "$err"; return 1; }
  for d in $displays; do
    xcrun simctl io "$udid" screenshot --display="$d" "${file%.png}-display$d.png" >/dev/null
  done
}
# Device kind and runtime: Xcode 27.1's iOS 27.1 runtime knows only iPhone Duo, the other iPhones run on iOS 27.0.
for pair in iPhone-18-Pro:iOS-27-0 iPhone-Duo:iOS-27-1; do
  kind="${pair%%:*}"
  udid="$(xcrun simctl create "Antenna smoke $kind" "com.apple.CoreSimulator.SimDeviceType.$kind" \
    "com.apple.CoreSimulator.SimRuntime.${pair#*:}")" || { echo "FAILED to create $kind"; status=1; continue; }
  current="$udid"
  echo "== $kind $udid"
  if xcrun simctl boot "$udid" && xcrun simctl bootstatus "$udid" -b >/dev/null \
    && xcrun simctl install "$udid" "$app" && xcrun simctl launch "$udid" "$bundle"; then
    # The first start derives the keys' storage and opens the core; give it time before looking.
    sleep "${SMOKE_WAIT:-25}"
    shot "$udid" "$out/$kind.png" || { echo "no screenshot: $kind"; status=1; }
    # Read the whole list before matching: `grep -q` would close the pipe early, launchctl would die of SIGPIPE, and
    # with pipefail a running app would read as stopped.
    jobs="$(xcrun simctl spawn "$udid" launchctl list || true)"
    if grep -q "UIKitApplication:$bundle" <<<"$jobs"; then
      echo "running: $kind"
    else
      echo "NOT RUNNING: $kind"
      status=1
    fi
  else
    echo "FAILED to start on $kind"
    status=1
  fi
  cleanup
done
ls -l "$out"
exit "$status"

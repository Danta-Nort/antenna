#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Screenshots of the phone's Settings and My QR code (integration_test/settings_shots_test.dart), light and dark, in an
# iPhone simulator made for the run and deleted after it, even when a step fails (nothing of another project's
# simulators is touched). The test asks for each shot by a file; this script takes it with `simctl io screenshot`, so
# every PNG is the simulator's own screen. Run ios/build-core.sh aarch64-apple-ios-sim first (the app links the core,
# although the test drives a fake one). The app is started muted (STILLBYTE_TEST_MUTED=1 in its environment).
#   apps/antenna_desktop/ios/settings-shots.sh <output folder>
# SHOTS_DEVICE / SHOTS_RUNTIME pick the simulator (default iPhone-18-Pro on iOS-27-0); FLUTTER_XCODE_ANTENNA_BUNDLE_ID
# a development bundle id; SHOTS_TEST another shots test of the same kind (integration_test/plus_shots_test.dart: the
# "+" sheet with the recent photos, D-219); SHOTS_MEDIA photos and videos added to the simulator's library first.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 <output folder>" >&2; exit 2; }
mkdir -p "$1"
out="$(cd "$1" && pwd)"
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$app_dir"
bundle="${FLUTTER_XCODE_ANTENNA_BUNDLE_ID:-com.stillbyte.antenna}"
kind="${SHOTS_DEVICE:-iPhone-18-Pro}"
runtime="${SHOTS_RUNTIME:-iOS-27-0}"
requests="$(mktemp -d "${TMPDIR:-/tmp}/antenna-settings-shots.XXXXXX")"
udid=""
watcher=""
cleanup() {
  if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || true; fi
  if [ -n "$udid" ]; then
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  fi
  rm -rf "$requests"
}
trap cleanup EXIT
udid="$(xcrun simctl create "Antenna settings shots $kind" "com.apple.CoreSimulator.SimDeviceType.$kind" \
  "com.apple.CoreSimulator.SimRuntime.$runtime")"
echo "== $kind $udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1
if [ -n "${SHOTS_MEDIA:-}" ]; then
  # shellcheck disable=SC2086 # a list of paths
  xcrun simctl addmedia "$udid" $SHOTS_MEDIA || true
fi
xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true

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
    sleep 0.1
  done
}
watch_shots &
watcher=$!

flutter test "${SHOTS_TEST:-integration_test/settings_shots_test.dart}" -d "$udid" --dart-define=SHOTS_DIR="$requests"
ls -l "$out"

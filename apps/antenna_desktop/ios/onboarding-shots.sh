#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Screenshots of the phone's first launch with a PIN (D-170, integration_test/onboarding_shots_test.dart) in a fresh
# iPhone simulator on a Mac with Xcode: the first run takes the new install through the PIN (the first screen), Face ID (where
# offered) and the profile to the chat list; the second run starts the same install anew and shows the PIN pad, a wrong
# PIN, the right one, Settings and the profile. The test asks for each shot by a file; this script takes it with
# `simctl io screenshot`, so every PNG is the simulator's own screen.
# Run ios/build-core.sh aarch64-apple-ios-sim first. The simulator is created for the run and deleted after it, even
# when a step fails, so nothing of another project's simulators is touched. The app is started muted
# (STILLBYTE_TEST_MUTED=1 in its environment).
#   apps/antenna_desktop/ios/onboarding-shots.sh <output folder>
# SHOTS_DEVICE / SHOTS_RUNTIME pick the simulator (default iPhone-18-Pro on iOS-27-0); FLUTTER_XCODE_ANTENNA_BUNDLE_ID
# a development bundle id.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 <output folder>" >&2; exit 2; }
mkdir -p "$1"
out="$(cd "$1" && pwd)"
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$app_dir"
bundle="${FLUTTER_XCODE_ANTENNA_BUNDLE_ID:-com.stillbyte.antenna}"
kind="${SHOTS_DEVICE:-iPhone-18-Pro}"
runtime="${SHOTS_RUNTIME:-iOS-27-0}"
requests="$(mktemp -d "${TMPDIR:-/tmp}/antenna-shots.XXXXXX")"
udid=""
watcher=""
cleanup() {
  if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || true; fi
  if [ -n "$udid" ]; then
    xcrun simctl spawn "$udid" log show --last 15m --predicate 'process == "Runner"' >"$out/device.log" 2>&1 || true
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  fi
  rm -rf "$requests"
}
trap cleanup EXIT
udid="$(xcrun simctl create "Antenna shots $kind" "com.apple.CoreSimulator.SimDeviceType.$kind" \
  "com.apple.CoreSimulator.SimRuntime.$runtime")"
echo "== $kind $udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
# Silence for everything the simulator starts, and for the app launched by flutter (simctl passes SIMCTL_CHILD_*).
xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1

# Answers the test's shot requests: `<name>.req` in the requests folder (or the app's own tmp/shots) → `<name>.png`
# in the output folder and `<name>.ok` next to the request.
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

for phase in first again; do
  echo "== phase $phase"
  # --no-uninstall: the second run must start over the first run's install, as a person reopens the app.
  flutter test integration_test/onboarding_shots_test.dart -d "$udid" --no-uninstall \
    --dart-define=SHOTS_PHASE="$phase" --dart-define=SHOTS_DIR="$requests"
done
ls -l "$out"

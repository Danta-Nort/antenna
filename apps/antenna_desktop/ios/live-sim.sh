#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The phone app's live test (integration_test/phone_live_test.dart) in a fresh iPhone simulator on a Mac with Xcode.
# integration_test/live_peer.py --mac starts it on the build Mac and plays the computer on the other side; by hand:
#   apps/antenna_desktop/ios/live-sim.sh <invite link> <nonce> <code file>
# Run ios/build-core.sh aarch64-apple-ios-sim first. The simulator is created for the run and deleted after it, so
# nothing of another project's simulators is touched.
# The call test (integration_test/call_live_test.dart, live_peer.py --mac --call): LIVE_TEST names the test file and
# LIVE_DEFINES_FILE a JSON file of further defines (the relay grant: a file, so the secret is on no command line).
# The release smoke (LIVE_SMOKE=1, set by live_peer.py --mac): the phone writes its step files into the app's own
# container when the run's folder is not writable for it, and this script moves them next to the code file; with
# LIVE_SHOTS=1 the phone asks for a screenshot by a `<name>.req` file and this script takes it with
# `simctl io screenshot` into the run's `shots/` folder (as ios/settings-shots.sh). The simulator is dark (the owner's
# theme), LIVE_LANG=ru shows the app in Russian, and the app is started muted (STILLBYTE_TEST_MUTED=1).
set -euo pipefail
[ $# -eq 3 ] || { echo "usage: $0 <invite link> <nonce> <code file>" >&2; exit 2; }
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$app_dir"
# Xcode 27.1's iOS 27.1 runtime knows only iPhone Duo; the other iPhones run on iOS 27.0 (as in smoke-sim.sh).
kind="${LIVE_DEVICE:-iPhone-18-Pro}"
runtime="${LIVE_RUNTIME:-iOS-27-0}"
bundle="${FLUTTER_XCODE_ANTENNA_BUNDLE_ID:-com.stillbyte.antenna}"
run_dir="$(dirname "$3")"
udid="$(xcrun simctl create "Antenna live $kind" "com.apple.CoreSimulator.SimDeviceType.$kind" \
  "com.apple.CoreSimulator.SimRuntime.$runtime")"
syslog_pid=""
watcher=""
cleanup() {
  [ -n "$syslog_pid" ] && kill "$syslog_pid" >/dev/null 2>&1 || true
  [ -n "$watcher" ] && kill "$watcher" >/dev/null 2>&1 || true
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid" >/dev/null 2>&1 || true
}
trap cleanup EXIT
echo "== $kind $udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl ui "$udid" appearance dark || true
# The keyboard's first-run tip ("slide to type") would cover the chat in the screenshots
xcrun simctl spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true \
  || true
xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1
if [ -n "${LIVE_SMOKE:-}" ]; then
  xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true
  mkdir -p "$run_dir/shots"
  watch_run() {
    local dir req name container step
    while :; do
      container="$(xcrun simctl get_app_container "$udid" "$bundle" data 2>/dev/null || true)"
      for dir in "$run_dir" ${container:+"$container/tmp/live"}; do
        for req in "$dir"/*.req; do
          [ -e "$req" ] || continue
          name="$(basename "$req" .req)"
          rm -f "$req"
          if xcrun simctl io "$udid" screenshot "$run_dir/shots/$name.png" >/dev/null 2>"$run_dir/shot.err"; then
            echo ok >"$dir/$name.ok"
          else
            tr '\n' ' ' <"$run_dir/shot.err" >"$dir/$name.ok"
          fi
        done
        [ "$dir" = "$run_dir" ] && continue
        for step in "$dir"/step-*; do
          [ -e "$step" ] && mv -f "$step" "$run_dir/" || true
        done
      done
      sleep 0.1
    done
  }
  watch_run &
  watcher=$!
fi
# The call test keeps the system's call log (callservicesd, CallKit) next to the code file: when the system ends a
# call, that log says why. Its lines that end, fail or reset a call are printed after the test.
syslog="$(dirname "$3")/callkit.log"
if [ -n "${LIVE_TEST:-}" ]; then
  xcrun simctl spawn "$udid" log stream --style compact --level debug \
    --predicate 'process == "callservicesd" OR subsystem BEGINSWITH "com.apple.calls" OR subsystem CONTAINS[c] "callkit"' \
    >"$syslog" 2>&1 &
  syslog_pid=$!
fi
# The call test speaks: the app may use the microphone in this simulator without asking.
xcrun simctl privacy "$udid" grant microphone com.stillbyte.antenna >/dev/null 2>&1 || true
defines=()
[ -n "${LIVE_DEFINES_FILE:-}" ] && defines=(--dart-define-from-file="$LIVE_DEFINES_FILE")
flutter test "${LIVE_TEST:-integration_test/phone_live_test.dart}" -d "$udid" ${defines[@]+"${defines[@]}"} \
  --dart-define=ANTENNA_LIVE_INVITE="$1" \
  --dart-define=ANTENNA_LIVE_NONCE="$2" \
  --dart-define=ANTENNA_LIVE_CODE_FILE="$3" \
  --dart-define=ANTENNA_LIVE_SMOKE="${LIVE_SMOKE:+true}" \
  --dart-define=ANTENNA_LIVE_SHOTS="${LIVE_SHOTS:+true}" \
  --dart-define=ANTENNA_LIVE_LANG="${LIVE_LANG:-}" \
  --dart-define=ANTENNA_LIVE_MEDIA="$(cd ../.. && pwd)/crates/antenna-files/tests/corpus/media" && rc=0 || rc=$?
if [ -n "$syslog_pid" ]; then
  kill "$syslog_pid" >/dev/null 2>&1 || true
  syslog_pid=""
  echo "== the system's call log ($(wc -l <"$syslog" | tr -d ' ') lines in $syslog): ends, failures, resets"
  grep -i -E 'end(ed|ing)? ?call|CXEndCallAction|fail|reset|deactivat|disconnect' "$syslog" | tail -40 || true
fi
exit "$rc"

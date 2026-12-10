#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# The iPhone simulator's side of the group call rig (rig.py --ios runs it as one job on the Mac): a fresh simulator is
# made for the run and deleted after it, and the app runs integration_test/group_call_live_test.dart in it (`flutter
# test`, so the app is built from the checkout with the core of ios/build-core.sh aarch64-apple-ios-sim), muted and
# with ANTENNA_SIM_CAMERA=1: the simulator has no camera, so a drawn pattern stands in for it
# (third_party/flutter_webrtc, AntennaSimulatorCamera). It makes its node through its own screens, joins Alice's invite,
# accepts the group, sets the SFU and joins the call through the app's own group call path. The simulator shares the
# Mac's loopback, where rig.py's SSH tunnel brings the SFU. Files in RUN, written by rig.py over ssh: link, sas (given
# to the test as `code`), sfu-secret; the test reads them from RUN itself (a simulator app reads the Mac's files),
# never from a command line. This side writes ready (once the node is made), joined, done, iphone.json (the test's
# report), side.log and flutter.txt, and stops when rig.py leaves `cancel` there.
#   ios_side.sh <checkout> <run dir> <sfu port> <seconds>
set -euo pipefail
src="$1"
run="$2"
port="$3"
seconds="$4"
mkdir -p "$run"
umask 077
log() { echo "$(date +%H:%M:%S) $*" >>"$run/side.log"; }
[ -e "$run/cancel" ] && { log "cancelled before the start"; exit 1; }
export PATH="$HOME/flutter/bin:/opt/homebrew/bin:$PATH"
# Xcode 27.1's iOS 27.1 runtime knows only iPhone Duo; the other iPhones run on iOS 27.0 (as in ios/live-sim.sh)
kind="${LIVE_DEVICE:-iPhone-18-Pro}"
runtime="${LIVE_RUNTIME:-iOS-27-0}"
udid="$(xcrun simctl create "Antenna group call rig" "com.apple.CoreSimulator.SimDeviceType.$kind" \
  "com.apple.CoreSimulator.SimRuntime.$runtime")"
tester=""
logger=""
cleanup() {
  for p in $tester $logger; do kill "$p" >/dev/null 2>&1 || true; done
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  touch "$run/done"
}
trap cleanup EXIT
log "simulator $kind $udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl privacy "$udid" grant microphone com.stillbyte.antenna >/dev/null 2>&1 || true
printf '{"dir":"%s","sfu":"ws://127.0.0.1:%s","seconds":%s,"name":"iphone"}\n' "$run" "$port" "$seconds" \
  >"$run/live.json"
# The app's own log too: what flutter test passes on is the app's print, and the report is one long line
xcrun simctl spawn "$udid" log stream --style compact --predicate 'process == "Runner"' >"$run/app.log" 2>&1 &
logger=$!
cd "$src/apps/antenna_desktop"
SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1 SIMCTL_CHILD_ANTENNA_SIM_CAMERA=1 \
  flutter test integration_test/group_call_live_test.dart -d "$udid" \
  --dart-define=ANTENNA_LIVE_CONFIG="$run/live.json" >"$run/flutter.txt" 2>&1 </dev/null &
tester=$!
log "test started"

lines() { cat "$run/flutter.txt" "$run/app.log" 2>/dev/null | grep -a "ANTENNA_LIVE: $1" || true; }
# The report from flutter test's output first: the system log cuts long lines
report() {
  local r f
  for f in "$run/flutter.txt" "$run/app.log"; do
    r="$(grep -a "ANTENNA_LIVE: report " "$f" 2>/dev/null | tail -1 | sed 's/^.*ANTENNA_LIVE: report //' || true)"
    if [ -n "$r" ]; then
      printf '%s\n' "$r" >"$run/iphone.json"
      return 0
    fi
  done
  true
}
shown=0
end=$(($(date +%s) + seconds + 3600))
while [ "$(date +%s)" -lt "$end" ]; do
  [ -e "$run/cancel" ] && { log "cancelled"; exit 1; }
  if [ -s "$run/sas" ] && [ ! -e "$run/code" ]; then
    cp "$run/sas" "$run/code.part" && mv "$run/code.part" "$run/code" && log "gave the app the code"
  fi
  n="$(grep -ac "ANTENNA_LIVE:" "$run/flutter.txt" || true)"
  if [ "${n:-0}" -gt "$shown" ]; then
    grep -a "ANTENNA_LIVE:" "$run/flutter.txt" | tail -n "+$((shown + 1))" | grep -v "ANTENNA_LIVE: report " |
      sed 's/^/  /' >>"$run/side.log" || true
    shown="$n"
  fi
  [ -n "$(lines "node created")" ] && [ ! -e "$run/ready" ] && touch "$run/ready"
  [ -n "$(lines "joined")" ] && touch "$run/joined"
  report
  if [ -n "$(lines "done")" ]; then
    log "test done"
    exit 0
  fi
  if ! kill -0 "$tester" 2>/dev/null; then
    sleep 3
    report
    log "the test ended without its report's end: $(tail -3 "$run/flutter.txt" | tr '\n' ' ')"
    exit 1
  fi
  sleep 2
done
log "timeout"
exit 1

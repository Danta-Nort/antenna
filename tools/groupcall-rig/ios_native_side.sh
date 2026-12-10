#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# The native iPhone app's side of the group call rig (rig.py --ios <mac> --ios-native): the app of
# apps/antenna_ios_native (built with its live-m1-sim.sh build) runs UITests/LiveGroupCallUITests in a fresh simulator
# through live-m1-sim.sh, which holds the simulator lock (it runs nothing and exits 75 while someone uses the Mac).
# The app's live hook (Sources/Features/Calls/LiveGroupCall.swift) reads the rig's files from RUN and writes ready,
# joined, done, iphone.json and side.log there itself, as ios_side.sh's test does for the Flutter app; the drawn
# pattern of `-live-sim-camera` stands in for the simulator's missing camera. The SFU is on the Mac's loopback
# through rig.py's tunnel.
#   ios_native_side.sh <apps/antenna_ios_native folder> <run dir> <sfu port> <seconds>
set -uo pipefail
app="$1"
run="$2"
port="$3"
seconds="$4"
mkdir -p "$run"
log() { echo "$(date +%H:%M:%S) $*" >>"$run/side.log"; }
[ -e "$run/cancel" ] && { log "cancelled before the start"; exit 1; }
# A previous run's side that ended after this run's folder was made can leave its `done` behind: the app's live hook
# would read it as the end of this run
[ -e "$run/done" ] && { log "a previous run's done removed"; rm -f "$run/done"; }
log "the native app's side starts"
TEST_RUNNER_LIVE_GROUP_DIR="$run" TEST_RUNNER_LIVE_GROUP_SFU="ws://127.0.0.1:$port" \
  TEST_RUNNER_LIVE_GROUP_SECONDS="$seconds" LIVE_TEST=LiveGroupCallUITests LIVE_GRANT="microphone camera" \
  "$app/live-m1-sim.sh" run - 0 "$run/sim" >"$run/sim.log" 2>&1
rc=$?
[ $rc -eq 75 ] && log "MAC-BUSY: the simulator lock ran nothing (the Mac is in use); run again at night"
log "the native app's side ends ($rc): $(grep -a -E "Test Suite 'LiveGroupCallUITests' (passed|failed)" \
  "$run/sim.log" | tail -1)"
[ -e "$run/done" ] || touch "$run/done"
exit $rc

#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# The Android phone's side of the group call rig (rig.py --android runs it as one job on the computer the device or
# emulator is attached to): the app built with integration_test/group_call_live_test.dart as its entry point
# (RUN/app.apk) is installed fresh and started muted; it makes its node through its own screens, joins Alice's
# invite, accepts the group, sets the SFU and joins the call through the app's own group call path. The SFU listens on
# this computer's loopback (rig.py's SSH tunnel); `adb reverse` gives the device the same ports on its own loopback, so
# signalling and ICE over TCP reach it. Files in RUN, written by rig.py over ssh: link, sas, sfu-secret (each pushed
# into the app's own folder as it appears, never on a command line); this side writes ready, joined, done,
# android.json (the test's report), side.log and flutter.txt, and stops when rig.py leaves `cancel` there. adb must
# reach the device (ANDROID_SERIAL); ANTENNA_ANDROID_ENV, when set, is sourced first (the SDK, adb's port). The app is
# uninstalled at the end.
#   android_side.sh <run dir> <sfu port> <seconds>
set -euo pipefail
run="$1"
port="$2"
seconds="$3"
if [ -n "${ANTENNA_ANDROID_ENV:-}" ]; then
  # shellcheck disable=SC1090
  source "$ANTENNA_ANDROID_ENV"
fi
pkg=com.stillbyte.antenna
dev="/data/user/0/$pkg/files/live"
tmp=/data/local/tmp/antenna-gcrig
umask 077
log() { echo "$(date +%H:%M:%S) $*" >>"$run/side.log"; }
# rig.py ended before this job got its turn in the host's queue
[ -e "$run/cancel" ] && { log "cancelled before the start"; exit 1; }
cleanup() {
  adb reverse --remove "tcp:$port" >/dev/null 2>&1 || true
  adb reverse --remove "tcp:$((port + 1))" >/dev/null 2>&1 || true
  adb uninstall "$pkg" >/dev/null 2>&1 || true
  adb shell rm -rf "$tmp" >/dev/null 2>&1 || true
  touch "$run/done"
}
trap cleanup EXIT

adb uninstall "$pkg" >/dev/null 2>&1 || true
adb install -r -g "$run/app.apk" | tail -1 >>"$run/side.log"
adb reverse "tcp:$port" "tcp:$port" >/dev/null
adb reverse "tcp:$((port + 1))" "tcp:$((port + 1))" >/dev/null
adb shell mkdir -p "$tmp"
# A device with a screen lock keeps every app's data folder locked after a boot until the lock is entered once
adb shell run-as "$pkg" mkdir -p "$dev" || { log "the app has no data folder; unlock the device once after boot"; exit 1; }
# Into the app's folder through a shell folder (adb writes /data/local/tmp, run-as copies as the app), whole, then
# renamed: the test reads a file as soon as its name appears
put() {
  adb push "$1" "$tmp/$2" >/dev/null &&
    adb shell run-as "$pkg" cp "$tmp/$2" "$dev/$2.part" &&
    adb shell run-as "$pkg" mv "$dev/$2.part" "$dev/$2" &&
    adb shell rm -f "$tmp/$2"
}
printf '{"dir":"%s","sfu":"ws://127.0.0.1:%s","seconds":%s}\n' "$dev" "$port" "$seconds" >"$run/live.json"
put "$run/live.json" live.json
adb logcat -c
adb shell am start -W -n "$pkg/.MainActivity" --ez UITestsMuted true >/dev/null
log "app started"
touch "$run/ready"

pushed=" "
shown=0
end=$(($(date +%s) + seconds + 3600))
while [ "$(date +%s)" -lt "$end" ]; do
  [ -e "$run/cancel" ] && { log "cancelled"; exit 1; }
  for f in link sas sfu-secret; do
    case "$pushed" in *" $f "*) continue ;; esac
    [ -s "$run/$f" ] || continue
    to="$f"
    [ "$f" = sas ] && to=code
    put "$run/$f" "$to" && pushed="$pushed$f " && log "gave the app $to"
  done
  adb logcat -d -v raw -s flutter:I >"$run/flutter.txt" 2>/dev/null || true
  n="$(grep -c "ANTENNA_LIVE:" "$run/flutter.txt" || true)"
  if [ "${n:-0}" -gt "$shown" ]; then
    grep "ANTENNA_LIVE:" "$run/flutter.txt" | tail -n "+$((shown + 1))" | grep -v "ANTENNA_LIVE: report " |
      sed 's/^/  /' >>"$run/side.log" || true
    shown="$n"
  fi
  grep -q "ANTENNA_LIVE: joined" "$run/flutter.txt" && touch "$run/joined"
  if grep -q "ANTENNA_LIVE: report " "$run/flutter.txt"; then
    grep "ANTENNA_LIVE: report " "$run/flutter.txt" | tail -1 | sed 's/^.*ANTENNA_LIVE: report //' >"$run/android.json"
  fi
  if grep -q "ANTENNA_LIVE: done" "$run/flutter.txt"; then
    log "test done"
    exit 0
  fi
  if grep -qE "Test failed|Some tests failed|EXCEPTION CAUGHT" "$run/flutter.txt"; then
    sleep 5
    adb logcat -d -v raw -s flutter:I >"$run/flutter.txt" 2>/dev/null || true
    grep "ANTENNA_LIVE: report " "$run/flutter.txt" | tail -1 | sed 's/^.*ANTENNA_LIVE: report //' >"$run/android.json" || true
    log "test failed"
    exit 1
  fi
  sleep 2
done
log "timeout"
exit 1

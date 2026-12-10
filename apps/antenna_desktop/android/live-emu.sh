#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The phone app's live test (integration_test/phone_live_test.dart) on a running Android emulator or device, driven by
# integration_test/live_peer.py --android, which plays the computer on the other side:
#   android/live-emu.sh <test apk> <invite link> <nonce> <code file> [<media folder>]
# The test APK is the app built with the test as its entry point:
#   flutter build apk --debug --target-platform android-arm64 -t integration_test/phone_live_test.dart \
#     --dart-define=ANTENNA_LIVE_CONFIG=/data/user/0/com.stillbyte.antenna/files/live/live.json
# The invite exists only after the build, so it goes to the device in that file, with the nonce, the device path of the
# code file and the camera's photo and video (crates/antenna-files/tests/corpus/media), copied next to it into the
# app's own folder with `run-as` (the test APK is a debug build; shared storage may not be mounted on a fresh emulator
# without a screen). adb must reach the device (ANDROID_SERIAL); ANTENNA_ANDROID_ENV, when set, is sourced first (the
# SDK, adb's port). The app is installed fresh and uninstalled at the end. Exit 0 only when the test says it is done.
# The call test (integration_test/call_live_test.dart): ANTENNA_LIVE_RELAY_FILE names a file with the relay grant the
# phone calls through; it goes into the same settings file (never on a command line).
set -euo pipefail
[ $# -ge 4 ] || { echo "usage: $0 <test apk> <invite link> <nonce> <code file> [<media folder>]" >&2; exit 2; }
if [ -n "${ANTENNA_ANDROID_ENV:-}" ]; then
  # shellcheck disable=SC1090
  source "$ANTENNA_ANDROID_ENV"
fi
apk="$1" invite="$2" nonce="$3" code="$4"
here="$(cd "$(dirname "$0")" && pwd)"
media="${5:-$here/../../../crates/antenna-files/tests/corpus/media}"
pkg=com.stillbyte.antenna
dev="/data/user/0/$pkg/files/live"
tmp=/data/local/tmp/antenna-live
log="$(mktemp -t antenna-live-emu.XXXXXX)"
trap 'adb uninstall "$pkg" >/dev/null 2>&1 || true; adb shell rm -rf /data/local/tmp/antenna-live >/dev/null 2>&1 || true; rm -f "$log"' EXIT

adb uninstall "$pkg" >/dev/null 2>&1 || true
adb install -r -g "$apk" | tail -1
# Into the app's folder through a shell folder: adb writes /data/local/tmp, `run-as` copies as the app.
put() { adb push "$1" "$tmp/$2" >/dev/null && adb shell run-as "$pkg" cp "$tmp/$2" "$dev/$2"; }
adb shell mkdir -p "$tmp"
# A device with a screen lock keeps its credential-encrypted storage, and so every app's data folder, locked after a
# boot until the lock is entered once.
adb shell run-as "$pkg" mkdir -p "$dev" ||
  { echo "== FAIL: the app has no data folder; unlock the device once after boot" >&2; exit 1; }
put "$media/photo.heic" photo.heic
put "$media/video-hdr.mov" video-hdr.mov
cfg="$(mktemp -t antenna-live-cfg.XXXXXX)"
python3 - "$invite" "$nonce" "$dev" "${ANTENNA_LIVE_RELAY_FILE:-}" > "$cfg" <<'EOF'
import json, sys
invite, nonce, dev, relay_file = sys.argv[1:5]
cfg = {"invite": invite, "nonce": nonce, "code_file": f"{dev}/code", "media": dev}
if relay_file:
    with open(relay_file) as f:
        cfg["relay"] = f.read().strip()
print(json.dumps(cfg))
EOF
put "$cfg" live.json
rm -f "$cfg"
adb logcat -c
# UI tests start the app muted (no test plays sound through the device).
adb shell am start -W -n "$pkg/.MainActivity" --ez UITestsMuted true >/dev/null
echo "== started"

pushed=0
shown=0
gone=0
end=$(( $(date +%s) + ${LIVE_TIMEOUT_S:-1200} ))
while [ "$(date +%s)" -lt "$end" ]; do
  if [ "$pushed" = 0 ] && [ -s "$code" ]; then
    put "$code" code.part && adb shell run-as "$pkg" mv "$dev/code.part" "$dev/code"
    pushed=1
    echo "== code pushed"
  fi
  adb logcat -d -v raw -s flutter:I > "$log" 2>/dev/null || true
  # The test's own lines, each printed once as it appears.
  n="$(grep -c "ANTENNA_LIVE:" "$log" || true)"
  if [ "${n:-0}" -gt "$shown" ]; then
    grep "ANTENNA_LIVE:" "$log" | tail -n "+$((shown + 1))" | sed 's/^/   /'
    shown="$n"
  fi
  if grep -q "ANTENNA_LIVE: done" "$log"; then
    echo "== PASS"
    exit 0
  fi
  if grep -qE "Test failed|EXCEPTION CAUGHT|Some tests failed" "$log"; then
    grep -A30 -E "Test failed|EXCEPTION CAUGHT" "$log" | head -60
    echo "== FAIL"
    exit 1
  fi
  # Gone for three checks in a row, not one: the process may still be starting. No crash lines is not an error here.
  if adb shell pidof "$pkg" >/dev/null 2>&1; then gone=0; else gone=$((gone + 1)); fi
  if [ "$gone" -ge 3 ]; then
    adb logcat -d | grep -E "FATAL|AndroidRuntime" | head -30 || true
    echo "== FAIL: the app is not running"
    exit 1
  fi
  sleep 2
done
echo "== FAIL: timeout"
exit 1

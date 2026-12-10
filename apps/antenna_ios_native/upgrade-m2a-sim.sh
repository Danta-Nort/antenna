#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The Mac's side of upgrade-m2a.py (UPGRADE.md, M2a): in one simulator made for the run, the Flutter iPhone app
# (com.stillbyte.antenna) makes real-shaped data (integration_test/upgrade_seed_test.dart: its own start, a node with a
# PIN, a computer joined, texts and a photo, the notification preview), then the native app with the same identity
# (configuration Shipping of project.yml, without the extensions) is installed over it and opens that data
# (UITests/UpgradeUITests.swift). The two containers are listed before and after; the Flutter test keeps its app
# (`--no-uninstall`), and the native test runs from the build's .xctestrun, so a regenerated project does not matter.
#   upgrade-m2a-sim.sh build                              the native app, configuration Shipping (no simulator)
#   upgrade-m2a-sim.sh run <invite link> <nonce> <out>    through the Mac's job runner, if any (the simulator runs headless)
# The Flutter app needs the core library in <repo>/target (apps/antenna_desktop/ios/build-core.sh
# aarch64-apple-ios-sim) and Flutter in ~/flutter.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
dd="$here/build/dd-Shipping"
bundle="com.stillbyte.antenna"
export PATH="$HOME/flutter/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

build() {
  cd "$here"
  xcodegen generate --quiet
  # The real identity (bundle and app group) signed ad hoc for the simulator; the live hook's log line compiled in
  xcodebuild build-for-testing -project AntennaNative.xcodeproj -scheme AntennaNative -configuration Shipping \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$dd" -quiet CODE_SIGN_IDENTITY=- \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) LIVE_HOOKS' ENABLE_TESTABILITY=YES
  echo "built: $(ls -d "$dd"/Build/Products/Shipping-iphonesimulator/AntennaNative.app)"
}

# The app's data container and its group container: every file with its size (relative paths), sorted.
listing() {
  local data group
  data="$(xcrun simctl get_app_container "$udid" "$bundle" data 2>/dev/null || true)"
  group="$(xcrun simctl get_app_container "$udid" "$bundle" groups 2>/dev/null | awk '/group\.com\.stillbyte\.antenna[[:space:]]/ {print $2}' || true)"
  {
    [ -n "$data" ] && (cd "$data" && find . -type f -not -path './tmp/*' -not -path './Library/Caches/*' \
      -exec stat -f 'data %N %z' {} + | sort)
    [ -n "$group" ] && (cd "$group" && find . -type f -exec stat -f 'group %N %z' {} + | sort)
  } || true
}

run() {
  [ $# -eq 3 ] || { echo "usage: $0 run <invite link> <nonce> <out folder>" >&2; exit 2; }
  local lock="$HOME/Projects/antenna-native-simlock.sh"
  if [ -z "${LIVE_SIMLOCKED:-}" ] && [ -x "$lock" ]; then
    exec "$lock" env LIVE_SIMLOCKED=1 "$0" run "$@"
  fi
  mkdir -p "$3/seed"
  local out
  out="$(cd "$3" && pwd)"
  udid="$(xcrun simctl create "antenna-native-core-m2a" "com.apple.CoreSimulator.SimDeviceType.${LIVE_DEVICE:-iPhone-17}" \
    "com.apple.CoreSimulator.SimRuntime.${LIVE_RUNTIME:-iOS-27-2}")"
  logger=""
  watcher=""
  cleanup() {
    [ -n "$logger" ] && kill "$logger" >/dev/null 2>&1 || true
    [ -n "$watcher" ] && kill "$watcher" >/dev/null 2>&1 || true
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  echo "== $udid"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl spawn "$udid" launchctl setenv STILLBYTE_TEST_MUTED 1 || true
  export SIMCTL_CHILD_STILLBYTE_TEST_MUTED=1
  xcrun simctl spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true \
    || true
  xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100 || true
  xcrun simctl spawn "$udid" log stream --style compact \
    --predicate 'eventMessage CONTAINS "antenna-upgrade" OR eventMessage CONTAINS "antenna-timing" OR eventMessage CONTAINS "ANTENNA_SEED"' \
    >"$out/app.log" 2>&1 &
  logger=$!
  # The seed test asks for its screenshot with a .req file
  (
    while :; do
      for req in "$out/seed"/*.req; do
        [ -e "$req" ] || continue
        name="$(basename "$req" .req)"
        rm -f "$req"
        xcrun simctl io "$udid" screenshot "$out/$name.png" >/dev/null 2>&1 || true
        echo ok >"$out/seed/$name.ok"
      done
      sleep 0.2
    done
  ) &
  watcher=$!

  # A 3 s voice message as the iPhone records one (AAC in MPEG-4), written to a file: nothing is played
  /usr/bin/python3 -c '
import math, struct, sys, wave
w = wave.open(sys.argv[1], "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
w.writeframes(b"".join(struct.pack("<h", int(8000 * math.sin(2 * math.pi * 330 * i / 16000))) for i in range(48000)))
w.close()' "$out/voice.wav"
  afconvert -f m4af -d aac "$out/voice.wav" "$out/voice.m4a"
  echo "== the Flutter app: real-shaped data"
  (cd "$repo/apps/antenna_desktop" && flutter pub get >/dev/null && \
    flutter test integration_test/upgrade_seed_test.dart -d "$udid" --no-uninstall \
      --dart-define=ANTENNA_SEED_INVITE="$1" --dart-define=ANTENNA_SEED_NONCE="$2" \
      --dart-define=ANTENNA_SEED_PHOTO="$repo/apps/antenna_desktop/test/goldens/assets/photo_square.jpg" \
      --dart-define=ANTENNA_SEED_VOICE="$out/voice.m4a" --dart-define=ANTENNA_SEED_SHOTS="$out/seed")
  listing >"$out/listing-before.txt"
  echo "== the native app over it"
  xcrun simctl install "$udid" "$dd/Build/Products/Shipping-iphonesimulator/AntennaNative.app"
  TEST_RUNNER_UPGRADE_NONCE="$2" TEST_RUNNER_SHOTS_DIR="$out" \
    xcodebuild test-without-building -xctestrun "$(ls "$dd"/Build/Products/*.xctestrun | head -1)" \
    -destination "id=$udid" -parallel-testing-enabled NO \
    -disable-concurrent-destination-testing -only-testing:AntennaNativeShots/UpgradeUITests \
    -resultBundlePath "$out/result.xcresult" && rc=0 || rc=$?
  listing >"$out/listing-after.txt"
  diff "$out/listing-before.txt" "$out/listing-after.txt" >"$out/listing.diff" || true
  echo "== listing diff: $(wc -l <"$out/listing.diff" | tr -d ' ') lines"
  exit "$rc"
}

case "${1:-}" in
  build) build ;;
  run) shift; run "$@" ;;
  *) echo "usage: $0 build | run <invite link> <nonce> <out folder>" >&2; exit 2 ;;
esac

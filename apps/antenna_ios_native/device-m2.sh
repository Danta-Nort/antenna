#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The upgrade test on an iPhone (UPGRADE.md, M2): both iPhone apps with the shipping identity (com.stillbyte.antenna,
# its app group, the NSE `….notify`, the Share extension `….share`), signed with the team's profiles for that identity
# (development or ad hoc, listing the iPhone), so the native app installed over the Flutter one opens the same data
# folder and keychain items.
#   device-m2.sh core                       the core's device slice and simulator slice (build-core.sh both)
#   device-m2.sh build <build number>        the native app (shipping.yml, configuration Shipping) for a device, unsigned
#   device-m2.sh flutter <Runner.xcarchive>  re-sign a Flutter archive of the shipping identity, install it
#   device-m2.sh native                      sign the native build of `build` the same way, install it over the Flutter app
#   device-m2.sh install flutter|native      install the copy signed last (the way back, step 6, and again)
#   device-m2.sh profiles                    the installed profiles that fit (bundle, device, expiry)
# Environment: DEVICE (the iPhone's UDID, listed in the profiles), SIGN_ID (an identity of the team: "Apple Development"
# for development profiles, "Apple Distribution" for ad hoc ones), KEYCHAIN_PASS_FILE (optional: a file with the login
# keychain's password, when signing over ssh), NOINSTALL=1 (sign only), APS_ENVIRONMENT (build: default production, as
# shipping.yml), LIVE_HOOKS=0 (build: without the test's log line `antenna-upgrade …`; on by default).
# Re-signing instead of building with a profile keeps one signing path for both apps: the same team, the same
# entitlements, so the keychain items the core reads (the app group's access group and the app's default group,
# <team>.com.stillbyte.antenna) are the same items. The entitlements are the profile's own: get-task-allow and
# aps-environment as the profile says (an ad hoc profile: no debugger, production APNs), the app group, and the
# associated domain and the time-sensitive and communication notifications only when the profile carries them (an
# entitlement the profile lacks stops the install). The app's Info.plist key AntennaApsEnvironment is set to the
# signature's aps-environment.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dd="$here/build/dd-device"
out="$here/build/device-m2"
bundle="com.stillbyte.antenna"
group="group.$bundle"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

need() { [ -n "${!1:-}" ] || { echo "set $1" >&2; exit 2; }; }

# The profile file for a bundle ID: not expired, listing DEVICE, a development one before an ad hoc one.
# Prints "<team> <path>" (the path has spaces).
profile_for() {
  python3 - "$1" "${DEVICE:-}" <<'PY'
import glob, os, plistlib, subprocess, sys, datetime
want, device = sys.argv[1], sys.argv[2]
dirs = ["~/Library/MobileDevice/Provisioning Profiles", "~/Library/Developer/Xcode/UserData/Provisioning Profiles"]
best = None
for d in dirs:
    for f in glob.glob(os.path.join(os.path.expanduser(d), "*.mobileprovision")):
        raw = subprocess.run(["security", "cms", "-D", "-i", f], capture_output=True).stdout
        if not raw:
            continue
        p = plistlib.loads(raw)
        team = p["TeamIdentifier"][0]
        ent = p.get("Entitlements", {})
        if ent.get("application-identifier") != f"{team}.{want}":
            continue
        if device and device not in p.get("ProvisionedDevices", []):
            continue
        exp = p["ExpirationDate"]
        if exp.replace(tzinfo=None) < datetime.datetime.utcnow():
            continue
        rank = (bool(ent.get("get-task-allow")), exp)
        if best is None or rank > best[2]:
            best = (f, team, rank)
if best is None:
    sys.exit(f"no profile for {want}" + (f" with device {device}" if device else ""))
print(best[1], best[0])
PY
}

# Entitlements for one bundle, from its profile's own (see the top). Prints the aps-environment it signs with.
entitlements() {  # <bundle> <kind: app|notify|share> <profile> <file>
  python3 - "$1" "$2" "$3" "$4" "$group" <<'PY'
import plistlib, subprocess, sys
b, kind, prof, out, group = sys.argv[1:]
p = plistlib.loads(subprocess.run(["security", "cms", "-D", "-i", prof], capture_output=True, check=True).stdout)
pe, team = p.get("Entitlements", {}), p["TeamIdentifier"][0]
e = {"application-identifier": f"{team}.{b}", "com.apple.developer.team-identifier": team,
     "get-task-allow": bool(pe.get("get-task-allow"))}
groups = pe.get("com.apple.security.application-groups", [])
if group in groups or "*" in groups:
    e["com.apple.security.application-groups"] = [group]
else:
    print(f"warning: the profile of {b} carries no app group {group}: signed without it", file=sys.stderr)
aps = ""
if kind == "app":
    aps = pe.get("aps-environment", "")
    if aps:
        e["aps-environment"] = aps
    if "com.apple.developer.associated-domains" in pe:
        e["com.apple.developer.associated-domains"] = ["applinks:antenna.contact"]
    for k in ("com.apple.developer.usernotifications.time-sensitive",
              "com.apple.developer.usernotifications.communication"):
        if pe.get(k):
            e[k] = True
with open(out, "wb") as f:
    plistlib.dump(e, f)
print(aps or "none")
PY
}

sign_bundle() {  # <path to .app or .appex> <bundle id> <kind>
  local path="$1" b="$2" kind="$3" prof team aps
  read -r team prof < <(profile_for "$b") || true
  [ -n "${prof:-}" ] || { echo "no profile for $b" >&2; exit 1; }
  cp "$prof" "$path/embedded.mobileprovision"
  aps="$(entitlements "$b" "$kind" "$prof" "$out/$kind.entitlements")"
  if [ "$kind" = app ]; then
    # The app tells the core which APNs environment its token belongs to (D-163): the one it is signed with
    if [ "$aps" = none ]; then
      /usr/libexec/PlistBuddy -c 'Delete :AntennaApsEnvironment' "$path/Info.plist" 2>/dev/null || true
    else
      /usr/libexec/PlistBuddy -c "Set :AntennaApsEnvironment $aps" "$path/Info.plist" 2>/dev/null ||
        /usr/libexec/PlistBuddy -c "Add :AntennaApsEnvironment string $aps" "$path/Info.plist"
    fi
  fi
  if [ -d "$path/Frameworks" ]; then
    for f in "$path"/Frameworks/*; do codesign -f -s "$SIGN_ID" --timestamp=none "$f"; done
  fi
  codesign -f -s "$SIGN_ID" --timestamp=none --entitlements "$out/$kind.entitlements" "$path"
  echo "signed $b ($kind, aps-environment $aps) with \"$(security cms -D -i "$prof" | plutil -extract Name raw -o - -)\""
}

sign_app() {  # <.app>: its extensions first, then the app
  local app="$1" x
  need SIGN_ID
  [ -z "${KEYCHAIN_PASS_FILE:-}" ] || security unlock-keychain -p "$(cat "$KEYCHAIN_PASS_FILE")" ~/Library/Keychains/login.keychain-db
  mkdir -p "$out"
  for x in "$app"/PlugIns/*.appex; do
    [ -d "$x" ] || continue
    case "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$x/Info.plist")" in
      "$bundle.notify") sign_bundle "$x" "$bundle.notify" notify ;;
      "$bundle.share") sign_bundle "$x" "$bundle.share" share ;;
      *) echo "unknown extension $x" >&2; exit 1 ;;
    esac
  done
  sign_bundle "$app" "$bundle" app
  codesign -v --deep --strict "$app"
  echo "build $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")"
}

install_app() {
  [ -z "${NOINSTALL:-}" ] || { echo "not installed (NOINSTALL): $1"; return 0; }
  need DEVICE
  xcrun devicectl device install app --device "$DEVICE" "$1" | tail -2
}

case "${1:-}" in
  core)
    "$here/build-core.sh" both ;;
  build)
    [ -n "${2:-}" ] || { echo "usage: $0 build <build number>" >&2; exit 2; }
    cd "$here"
    hooks=()
    [ "${LIVE_HOOKS:-1}" = 0 ] || hooks=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LIVE_HOOKS')
    xcodegen generate --quiet --spec shipping.yml
    xcodebuild build -project AntennaShipping.xcodeproj -scheme AntennaShipping -configuration Shipping \
      -destination 'generic/platform=iOS' -derivedDataPath "$dd" -quiet CODE_SIGNING_ALLOWED=NO \
      CURRENT_PROJECT_VERSION="$2" APS_ENVIRONMENT="${APS_ENVIRONMENT:-production}" ${hooks[@]+"${hooks[@]}"}
    ls -d "$dd"/Build/Products/Shipping-iphoneos/Antenna.app "$dd"/Build/Products/Shipping-iphoneos/Antenna.app/PlugIns/* ;;
  flutter)
    [ -d "${2:-}" ] || { echo "usage: $0 flutter <Runner.xcarchive>" >&2; exit 2; }
    rm -rf "$out/flutter"; mkdir -p "$out/flutter"
    cp -R "$2/Products/Applications/Runner.app" "$out/flutter/Runner.app"
    sign_app "$out/flutter/Runner.app"
    install_app "$out/flutter/Runner.app" ;;
  native)
    rm -rf "$out/native"; mkdir -p "$out/native"
    cp -R "$dd/Build/Products/Shipping-iphoneos/Antenna.app" "$out/native/Antenna.app"
    sign_app "$out/native/Antenna.app"
    install_app "$out/native/Antenna.app" ;;
  install)
    case "${2:-}" in
      flutter) install_app "$out/flutter/Runner.app" ;;
      native) install_app "$out/native/Antenna.app" ;;
      *) echo "usage: $0 install flutter|native" >&2; exit 2 ;;
    esac ;;
  profiles)
    for b in "$bundle" "$bundle.notify" "$bundle.share"; do echo "$b: $(profile_for "$b" || true)"; done ;;
  *)
    sed -n '3,23p' "$0"; exit 2 ;;
esac

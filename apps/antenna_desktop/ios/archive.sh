#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The phone app's release archive (D-152, D-141), on a Mac with Xcode, after ios/build-core.sh aarch64-apple-ios:
#   apps/antenna_desktop/ios/archive.sh <build number>          unsigned .xcarchive (no certificate needed)
#   apps/antenna_desktop/ios/archive.sh <build number> --export  a signed .xcarchive, then a signed .ipa for App Store Connect
# --export needs the Apple Distribution identity in an unlocked keychain and the "Antenna iOS App Store" and "Antenna iOS
# Notify App Store" profiles in ~/Library/MobileDevice/Provisioning Profiles (ios/ExportOptions.plist). The archive itself
# is signed with them: an export of an unsigned archive keeps only the basic entitlements, without push and the app group
# (docs/TROUBLESHOOTING.md). The version is pubspec.yaml's.
# A private build can carry its own relay for calls (D-157): when
# ~/.config/antenna/call-relay.json exists (or the file ANTENNA_CALL_RELAY_FILE names), it is passed with
# --dart-define-from-file, so the secret stays in that file (0600) and never reaches a command line. Other builds
# carry no relay. The same file may hold ANTENNA_GROUP_CALL_SFU ("<wss url>|<api key>|<api secret>", D-210): the
# build's SFU for group calls, set on the node after unlock; without it the phone shows no group calls.
# ANTENNA_ASSOCIATED_DOMAINS=1 signs the app with Runner/RunnerLinks.entitlements (Associated Domains,
# `applinks:antenna.contact`: https://antenna.contact/#… links open the app, D-171). Off by default: the App Store
# profile must have the capability first (an entitlement the profile lacks breaks the export), and the site must serve
# /.well-known/apple-app-site-association.
# The app carries the entitlement com.apple.developer.usernotifications.time-sensitive (D-174): a family member's wake,
# and messages of Close and Family contacts, break Focus. On by default since 2026-12-01, when the App ID got the "Time
# Sensitive Notifications" capability; the App Store profile must be one made after that (an entitlement the profile
# lacks breaks the export). ANTENNA_TIME_SENSITIVE=0 leaves it out. Only the app carries it: a notification belongs
# to the app, also when its Notification Service Extension sets the level, so the extension's profile stays as it is.
# ANTENNA_COMMUNICATION=1 adds com.apple.developer.usernotifications.communication: a contact's message shows as
# from them, with their picture and name (iOS communication notifications, AntennaNotify/NotificationService.swift).
# Off by default until the App ID has the "Communication Notifications" capability and the App Store profile is one
# made after that; without it the extension's update is refused and the notification stays as before. Only the app
# carries it, as the time-sensitive key.
# With the links switch on too, the app's entitlements are generated under build/ios/entitlements from the file that
# switch picks, plus these keys.
# ANTENNA_SHARE=1 builds the share extension (ios/AntennaShare, T-35: Share → Antenna for photos, videos and files)
# into the app: its own App ID `<bundle>.share` with the app group, signed with the "Antenna iOS Share App Store"
# profile (AntennaShare/Share.xcconfig), and that profile added to the export options. Off by default until the App ID
# and the profile exist; without it nothing of the extension is signed or embedded and the app is as before
# (AntennaShare/embed.sh). The extension carries only the app group, so the app's entitlements do not change.
# ANTENNA_WEBRTC=1 builds the app on our own WebRTC build (tools/webrtc-build: a cap on each camera frame's QP and a
# probe for a link that has come back, docs/research/facetime-video.md) instead of the published WebRTC-SDK: the iOS
# device slice built in ANTENNA_WEBRTC_DIR (default ~/Projects/antenna-webrtc.noindex) goes into the plugin's package
# for this build only (build.sh swap), the published manifest comes back on exit (build.sh restore), and the archive
# is checked for our build's field trial. Off by default: the plugin's code runs on either framework.
# Never the Critical Alerts entitlement: it needs Apple's approval (docs/proposals/CIRCLES.md §5).
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 <build number> [--export]" >&2; exit 2; }
build="$1"
app_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$app_dir"
relay_file="${ANTENNA_CALL_RELAY_FILE:-$HOME/.config/antenna/call-relay.json}"
relay=()
if [ -f "$relay_file" ]; then
  relay=(--dart-define-from-file="$relay_file")
  echo "calls: the build carries the relay in $relay_file"
fi
entitlements=Runner/Runner.entitlements
if [ "${ANTENNA_ASSOCIATED_DOMAINS:-0}" = 1 ]; then
  entitlements=Runner/RunnerLinks.entitlements
  echo "links: the app is signed with Associated Domains (applinks:antenna.contact)"
fi
if [ "${ANTENNA_TIME_SENSITIVE:-1}" = 1 ] || [ "${ANTENNA_COMMUNICATION:-0}" = 1 ]; then
  # A copy of the chosen file with more keys; the build settings in it ($(APS_ENVIRONMENT), $(ANTENNA_APP_GROUP))
  # stay as they are and Xcode expands them when it signs
  generated="$app_dir/build/ios/entitlements/Runner.entitlements"
  mkdir -p "$(dirname "$generated")"
  cp "ios/$entitlements" "$generated"
  # PlistBuddy, not `plutil -insert`: plutil reads the dots of the key as a key path ("Key path not found"). Set when
  # the chosen file already carries the key (a checkout that had it statically): Add would stop on "Key already exists"
  entitle() {
    if /usr/libexec/PlistBuddy -c "Print :$1" "$generated" >/dev/null 2>&1; then
      /usr/libexec/PlistBuddy -c "Set :$1 true" "$generated"
    else
      /usr/libexec/PlistBuddy -c "Add :$1 bool true" "$generated"
    fi
  }
  if [ "${ANTENNA_TIME_SENSITIVE:-1}" = 1 ]; then
    entitle com.apple.developer.usernotifications.time-sensitive
    echo "notifications: the app is signed with Time Sensitive Notifications"
  fi
  if [ "${ANTENNA_COMMUNICATION:-0}" = 1 ]; then
    entitle com.apple.developer.usernotifications.communication
    echo "notifications: the app is signed with Communication Notifications"
  fi
  plutil -lint "$generated" >/dev/null
  entitlements="$generated"
fi
# A build setting for every target, read only by the app's CODE_SIGN_ENTITLEMENTS (Runner/Core.xcconfig)
export FLUTTER_XCODE_ANTENNA_RUNNER_ENTITLEMENTS="$entitlements"
share="${ANTENNA_SHARE:-0}"
if [ "$share" = 1 ]; then
  # Read by Runner's "Embed Share Extension" phase and by the extension's own signing switch (AntennaShare/)
  export FLUTTER_XCODE_ANTENNA_SHARE=1
  echo "share extension: in the app"
else
  echo "share extension: off"
fi
webrtc="${ANTENNA_WEBRTC:-0}"
tmp=""
on_exit() {
  [ -z "$tmp" ] || rm -rf "$tmp"
  if [ "$webrtc" = 1 ]; then W="${ANTENNA_WEBRTC_DIR:-$HOME/Projects/antenna-webrtc.noindex}" \
    "$app_dir/../../tools/webrtc-build/build.sh" restore "$app_dir/../.." ios; fi
}
trap on_exit EXIT
if [ "$webrtc" = 1 ]; then
  W="${ANTENNA_WEBRTC_DIR:-$HOME/Projects/antenna-webrtc.noindex}" \
    "$app_dir/../../tools/webrtc-build/build.sh" swap "$app_dir/../.." iOS-arm64-device
  echo "webrtc: our own build"
else
  echo "webrtc: the published WebRTC-SDK"
fi
# Our WebRTC build is in the app exactly when the switch says so: its field trial's name is in the framework's binary
webrtc_check() {
  local bin="$1/Frameworks/WebRTC.framework/WebRTC" ours=0
  [ -f "$bin" ] || { echo "no WebRTC.framework in $(basename "$1")" >&2; exit 1; }
  if grep -q "Antenna-Bwe-RecoveryProbe" "$bin"; then ours=1; fi
  [ "$ours" = "$webrtc" ] || { echo "WebRTC.framework in $(basename "$1") is not the one ANTENNA_WEBRTC=$webrtc asks for" >&2; exit 1; }
  echo "webrtc: checked in $(basename "$1")"
}
# The share extension is in the app exactly when the switch says so
share_check() {
  if [ "$share" = 1 ]; then
    [ -d "$1/PlugIns/AntennaShare.appex" ] || { echo "the share extension is not in $(basename "$1")" >&2; exit 1; }
    plutil -extract NSExtension.NSExtensionPointIdentifier raw "$1/PlugIns/AntennaShare.appex/Info.plist" |
      grep -qx com.apple.share-services || { echo "AntennaShare.appex is not a share extension" >&2; exit 1; }
  else
    [ ! -e "$1/PlugIns/AntennaShare.appex" ] ||
      { echo "the share extension is in $(basename "$1") without ANTENNA_SHARE=1" >&2; exit 1; }
  fi
}
archive="$app_dir/build/ios/archive/Runner.xcarchive"
# Dart finds the core's C ABI in the app's own binary at run time (DynamicLibrary.process()). A release link that drops
# or hides it builds fine and then shows a white screen before the first frame, so every archive is checked here.
core_abi() {
  local bin="$1/Runner" exports s
  exports="$(dyld_info -exports "$bin")"
  for s in antenna_mobile_start antenna_mobile_open antenna_mobile_write antenna_mobile_close antenna_mobile_free \
    antenna_mobile_stop antenna_mobile_last_error antenna_mobile_device_key antenna_mobile_park antenna_mobile_resume \
    antenna_mobile_group_call_key; do
    grep -qE "[[:space:]]_${s}\$" <<<"$exports" || { echo "the core's $s is not exported by $bin" >&2; exit 1; }
  done
  echo "core ABI: exported by $(basename "$1")"
  # Without the export compliance answer App Store Connect holds the build at MISSING_EXPORT_COMPLIANCE: uploaded,
  # VALID, and still not installable from TestFlight (builds 263400400 to 263440400). Standard algorithms only, so false.
  [ "$(plutil -extract ITSAppUsesNonExemptEncryption raw "$1/Info.plist" 2>/dev/null)" = "false" ] ||
    { echo "ITSAppUsesNonExemptEncryption is not false in $1/Info.plist" >&2; exit 1; }
  echo "export compliance: answered in $(basename "$1")"
  # AlarmKit exists from iOS 26 and the app runs from iOS 17: a strong link stops the app at launch on an older iOS
  if otool -l "$bin" | grep -A2 'cmd LC_LOAD_DYLIB$' | grep -q 'AlarmKit.framework'; then
    echo "AlarmKit is linked strongly in $bin (Runner/Core.xcconfig: -weak_framework AlarmKit)" >&2
    exit 1
  fi
}
if [ "${2:-}" != "--export" ]; then
  flutter build ipa --release --no-codesign --build-number "$build" ${relay[@]+"${relay[@]}"}
  ls -d "$archive"
  core_abi "$archive/Products/Applications/Runner.app"
  share_check "$archive/Products/Applications/Runner.app"
  webrtc_check "$archive/Products/Applications/Runner.app"
  exit 0
fi
# FLUTTER_XCODE_* become xcodebuild build settings for every target. Xcode expands $(ANTENNA_APP_STORE_PROFILE) per
# target: the app's and the extension's profile names are in Runner/Core.xcconfig and AntennaNotify/Notify.xcconfig,
# and the plugins' targets, which have none, need no profile but do need the team (a Swift package's resource bundle).
# Development builds keep automatic signing.
rm -rf "$app_dir/build/ios/ipa"
export_options="$app_dir/ios/ExportOptions.plist"
if [ "$share" = 1 ]; then
  # The export re-signs every bundle with the profile named for its id: the extension's is added to a copy
  bundle="$(sed -n 's/^ANTENNA_BUNDLE_ID = //p' "$app_dir/ios/Runner/Ids.xcconfig")"
  export_options="$app_dir/build/ios/ExportOptions.plist"
  mkdir -p "$(dirname "$export_options")"
  cp "$app_dir/ios/ExportOptions.plist" "$export_options"
  /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$bundle.share string Antenna iOS Share App Store" \
    "$export_options"
  plutil -lint "$export_options" >/dev/null
fi
# shellcheck disable=SC2016 # the profile's name is Xcode's macro, expanded by Xcode, not by the shell
FLUTTER_XCODE_CODE_SIGN_STYLE=Manual FLUTTER_XCODE_CODE_SIGN_IDENTITY="Apple Distribution" \
  FLUTTER_XCODE_DEVELOPMENT_TEAM=P92D6NS7KX FLUTTER_XCODE_PROVISIONING_PROFILE_SPECIFIER='$(ANTENNA_APP_STORE_PROFILE)' \
  flutter build ipa --release --build-number "$build" --export-options-plist "$export_options" \
  ${relay[@]+"${relay[@]}"}
ls -d "$archive"
ipa="$(ls "$app_dir"/build/ios/ipa/*.ipa)"
ls -l "$ipa"
# The signed bundles must carry the entitlements the profiles allow: the app group in both, push in the app.
tmp="$(mktemp -d)"
unzip -q "$ipa" -d "$tmp"
app="$tmp/Payload/Runner.app"
core_abi "$app"
share_check "$app"
webrtc_check "$app"
bundles=("$app" "$app/PlugIns/AntennaNotify.appex")
[ "$share" = 1 ] && bundles+=("$app/PlugIns/AntennaShare.appex")
for b in "${bundles[@]}"; do
  codesign -d --entitlements - --xml "$b" 2>/dev/null | grep -q 'com.apple.security.application-groups' ||
    { echo "no app group entitlement in ${b#"$tmp"/}" >&2; exit 1; }
done
codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q 'aps-environment' ||
  { echo "no aps-environment entitlement in the app" >&2; exit 1; }
if [ "${ANTENNA_ASSOCIATED_DOMAINS:-0}" = 1 ]; then
  codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q 'applinks:antenna.contact' ||
    { echo "no associated domains entitlement in the app" >&2; exit 1; }
  echo "entitlements: associated domains in the app"
fi
if [ "${ANTENNA_TIME_SENSITIVE:-1}" = 1 ]; then
  codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q 'com.apple.developer.usernotifications.time-sensitive' ||
    { echo "no time-sensitive notifications entitlement in the app (a profile made before the capability?)" >&2; exit 1; }
  echo "entitlements: time-sensitive notifications in the app"
fi
if [ "${ANTENNA_COMMUNICATION:-0}" = 1 ]; then
  codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q 'com.apple.developer.usernotifications.communication' ||
    { echo "no communication notifications entitlement in the app (a profile made before the capability?)" >&2; exit 1; }
  echo "entitlements: communication notifications in the app"
fi
echo "entitlements: app group in the app and its extensions, aps-environment in the app"

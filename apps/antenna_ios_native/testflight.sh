#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The native iPhone app's TestFlight build (D-237): a signed .ipa for App Store Connect of the shipping identity (the
# bundle, app group and extensions of the Flutter build it replaces), on a Mac with Xcode and xcodegen, after
# build-core.sh (build/AntennaCore.xcframework with the device slice) and fetch-webrtc.sh. The Flutter app's
# apps/antenna_desktop/ios/archive.sh --export is the model: the same profiles, switches and checks.
#   apps/antenna_ios_native/testflight.sh <build number>          archive, export, check and stage
#   apps/antenna_ios_native/testflight.sh <build number> archive  only the signed archive (the long step)
#   apps/antenna_ios_native/testflight.sh <build number> export   export, check and stage that archive
# The result is $ANTENNA_TF_OUT/antenna-ios-<version>-<build>/ (default build/tf/out): Antenna.ipa,
# Antenna.AppStoreInfo.plist (xcrun swinfo) and SHA256SUMS, written as <folder>.partial and renamed when complete, so
# nothing that watches the folder sees half a build. A build number is used once. The version is the Flutter app's
# (apps/antenna_desktop/pubspec.yaml): the native app continues the same TestFlight line.
# Signing: manual, the team's "Apple Distribution" identity in an unlocked keychain (KEYCHAIN_PASS_FILE, optional: a file
# with the login keychain's password, for a build over ssh), each target with the App Store profile its
# ANTENNA_APP_STORE_PROFILE names (shipping-base.yml, shipping.yml), and the export with the same profiles
# (apps/antenna_desktop/ios/ExportOptions.plist). The archive itself is signed with them: an export of an unsigned
# archive keeps only the basic entitlements.
# Switches, as archive.sh's (an entitlement the profile lacks breaks the export, so each follows the profile):
#   ANTENNA_TIME_SENSITIVE=1 (default)  the app carries Time Sensitive Notifications (D-174); 0 leaves it out
#   ANTENNA_COMMUNICATION=1 (default)   the app carries Communication Notifications; 0 leaves it out
#   ANTENNA_ASSOCIATED_DOMAINS=0        1 adds `applinks:antenna.contact` (D-171), once the App Store profile has it
#   ANTENNA_SHARE=0                     1 builds the Share extension in (shipping.yml instead of shipping-base.yml),
#                                       once its App ID has the app group and the "Antenna iOS Share App Store" profile
#                                       exists
#   ANTENNA_WEBRTC=0                    1 links our own WebRTC build (tools/webrtc-build: the probe for a link that has
#                                       come back, the cap on each camera frame's QP; CallVideoTuning.swift turns them
#                                       on) instead of the published WebRTC-SDK of fetch-webrtc.sh: the iOS device slice
#                                       of the checkout in ANTENNA_WEBRTC_DIR (tools/webrtc-build's W) is wrapped as
#                                       build/WebRTC.xcframework for the archive, and the published one comes back on
#                                       exit. Its headers are the SDK's own plus +[RTCVideoEncoderH264
#                                       setMaxAllowedFrameQp:], so the frame cryptor of group calls is the same.
# Never the Critical Alerts entitlement: it needs Apple's approval (docs/proposals/CIRCLES.md §5).
set -euo pipefail
[ $# -ge 1 ] || { sed -n '6,8p' "$0" >&2; exit 2; }
build="$1"
step="${2:-all}"
case "$build" in *[!0-9]*|'') echo "the build number is digits only: $build" >&2; exit 2 ;; esac
case "$step" in all|archive|export) ;; *) echo "unknown step $step" >&2; exit 2 ;; esac
here="$(cd "$(dirname "$0")" && pwd)"
export PATH="/opt/homebrew/bin:$PATH"
team=P92D6NS7KX
bundle=com.stillbyte.antenna
version="$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' "$here/../antenna_desktop/pubspec.yaml")"
[ -n "$version" ] || { echo "no version in apps/antenna_desktop/pubspec.yaml" >&2; exit 1; }
tf="$here/build/tf"
archive="$tf/Antenna.xcarchive"
settings="$tf/archive.env"
out_root="${ANTENNA_TF_OUT:-$tf/out}"
mkdir -p "$tf"
cd "$here"

[ -z "${KEYCHAIN_PASS_FILE:-}" ] ||
  security unlock-keychain -p "$(cat "$KEYCHAIN_PASS_FILE")" "$HOME/Library/Keychains/login.keychain-db"

# The published WebRTC-SDK goes back in place of ours on exit, also after a run that was stopped
published="$tf/WebRTC.published.xcframework"
webrtc_restore() {
  if [ -d "$published" ]; then
    rm -rf "${here:?}/build/WebRTC.xcframework"
    mv "$published" "$here/build/WebRTC.xcframework"
    echo "webrtc: the published WebRTC-SDK is back in build/"
  fi
}
tmp=""
on_exit() {
  [ -z "$tmp" ] || rm -rf "$tmp"
  webrtc_restore
}
trap on_exit EXIT
trap 'exit 143' TERM INT HUP

do_archive() {
  local ts="${ANTENNA_TIME_SENSITIVE:-1}" comm="${ANTENNA_COMMUNICATION:-1}" links="${ANTENNA_ASSOCIATED_DOMAINS:-0}"
  local share="${ANTENNA_SHARE:-0}" webrtc="${ANTENNA_WEBRTC:-0}" spec=shipping-base.yml
  [ -d build/AntennaCore.xcframework/ios-arm64 ] ||
    { echo "no device slice in build/AntennaCore.xcframework (build-core.sh)" >&2; exit 1; }
  webrtc_restore
  [ -d build/WebRTC.xcframework ] || { echo "no build/WebRTC.xcframework (fetch-webrtc.sh)" >&2; exit 1; }
  if [ "$webrtc" = 1 ]; then
    [ -n "${ANTENNA_WEBRTC_DIR:-}" ] || { echo "ANTENNA_WEBRTC=1 needs ANTENNA_WEBRTC_DIR" >&2; exit 2; }
    local fw="$ANTENNA_WEBRTC_DIR/src/out/iOS-arm64-device/WebRTC.framework"
    [ -f "$fw/WebRTC" ] || { echo "no iOS device slice in $ANTENNA_WEBRTC_DIR (tools/webrtc-build/build.sh)" >&2; exit 1; }
    grep -q "Antenna-Bwe-RecoveryProbe" "$fw/WebRTC" || { echo "$fw is not our WebRTC build" >&2; exit 1; }
    mv build/WebRTC.xcframework "$published"
    xcodebuild -create-xcframework -framework "$fw" -output build/WebRTC.xcframework >/dev/null
    echo "webrtc: our own build ($fw)"
  else
    echo "webrtc: the published WebRTC-SDK"
  fi
  if [ "$share" = 1 ]; then spec=shipping.yml; echo "share extension: in the app"; else echo "share extension: off"; fi
  # The app's entitlements: Config/AntennaShipping.entitlements with the switches applied. Build settings in it
  # ($(APS_ENVIRONMENT), $(ANTENNA_APP_GROUP)) stay as they are and Xcode expands them when it signs.
  local ent="$tf/Antenna.entitlements"
  cp Config/AntennaShipping.entitlements "$ent"
  # PlistBuddy, not `plutil -insert`: plutil reads the dots of a key as a key path
  [ "$ts" = 1 ] || /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.usernotifications.time-sensitive" "$ent"
  [ "$comm" = 1 ] || /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.usernotifications.communication" "$ent"
  if [ "$links" = 1 ]; then
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.associated-domains array" \
      -c "Add :com.apple.developer.associated-domains:0 string applinks:antenna.contact" "$ent"
  fi
  plutil -lint "$ent" >/dev/null
  echo "entitlements: time-sensitive=$ts communication=$comm associated-domains=$links"
  xcodegen generate --quiet --spec "$spec"
  rm -rf "${tf:?}/dd" "${tf:?}/Antenna.xcarchive" "${tf:?}/export"
  # Command-line settings reach every target: each expands $(ANTENNA_APP_STORE_PROFILE) to its own profile, and the
  # Swift package's targets, which have none, need no profile
  # shellcheck disable=SC2016 # the profile's name is Xcode's macro, expanded by Xcode, not by the shell
  xcodebuild archive -project AntennaShipping.xcodeproj -scheme AntennaShipping -configuration Shipping \
    -destination 'generic/platform=iOS' -derivedDataPath "$tf/dd" -archivePath "$archive" -quiet \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
    CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$team" CODE_SIGN_IDENTITY="Apple Distribution" \
    'PROVISIONING_PROFILE_SPECIFIER=$(ANTENNA_APP_STORE_PROFILE)' ANTENNA_SHIPPING_ENTITLEMENTS="$ent"
  ls -d "$archive"
  printf 'build=%s\nversion=%s\nts=%s\ncomm=%s\nlinks=%s\nshare=%s\nwebrtc=%s\n' \
    "$build" "$version" "$ts" "$comm" "$links" "$share" "$webrtc" >"$settings"
  checks "$archive/Products/Applications/Antenna.app" archived
}

# Every check of archive.sh, for the native app; "archived" skips the signatures' (the archive is checked once more,
# exported, with the export's signatures)
checks() {
  local app="$1" what="${2:-}" b bin
  # shellcheck disable=SC1090
  . "$settings"
  [ -f "$app/Antenna" ] || { echo "no Antenna in $app" >&2; exit 1; }
  local bundles=("$app" "$app/PlugIns/AntennaNotify.appex")
  [ "$share" = 1 ] && bundles+=("$app/PlugIns/AntennaShare.appex")
  # Identity, version and the export compliance answer in the app and every extension. Without that answer App Store
  # Connect holds the build at MISSING_EXPORT_COMPLIANCE: uploaded, VALID, and not installable from TestFlight.
  [ "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bundle" ] || { echo "the app is not $bundle" >&2; exit 1; }
  [ "$(plutil -extract CFBundleDisplayName raw "$app/Info.plist")" = "Antenna" ] || { echo "the app is not shown as Antenna" >&2; exit 1; }
  for b in "${bundles[@]}"; do
    [ "$(plutil -extract CFBundleShortVersionString raw "$b/Info.plist")" = "$version" ] &&
      [ "$(plutil -extract CFBundleVersion raw "$b/Info.plist")" = "$build" ] ||
      { echo "$(basename "$b") is not $version ($build)" >&2; exit 1; }
    [ "$(plutil -extract ITSAppUsesNonExemptEncryption raw "$b/Info.plist" 2>/dev/null)" = "false" ] ||
      { echo "ITSAppUsesNonExemptEncryption is not false in $(basename "$b")/Info.plist" >&2; exit 1; }
  done
  [ "$(plutil -extract AntennaApsEnvironment raw "$app/Info.plist")" = production ] ||
    { echo "AntennaApsEnvironment is not production" >&2; exit 1; }
  echo "identity: $bundle $version ($build), export compliance answered in the app and its extensions"
  [ "$(plutil -extract CFBundleIdentifier raw "$app/PlugIns/AntennaNotify.appex/Info.plist")" = "$bundle.notify" ] ||
    { echo "AntennaNotify.appex is not $bundle.notify" >&2; exit 1; }
  # The share extension is in the app exactly when the switch says so
  if [ "$share" = 1 ]; then
    plutil -extract NSExtension.NSExtensionPointIdentifier raw "$app/PlugIns/AntennaShare.appex/Info.plist" |
      grep -qx com.apple.share-services || { echo "AntennaShare.appex is not a share extension" >&2; exit 1; }
  else
    [ ! -e "$app/PlugIns/AntennaShare.appex" ] || { echo "the share extension is in the app without ANTENNA_SHARE=1" >&2; exit 1; }
  fi
  # The core is linked into the app and the Notification Service Extension (statically: Swift calls it directly, so
  # no export table is needed, unlike the Flutter app's look-ups at run time): its code, not a library to load
  for bin in "$app/Antenna" "$app/PlugIns/AntennaNotify.appex/AntennaNotify"; do
    grep -aq "crates/antenna-mobile/src" "$bin" || { echo "the core is not in $(basename "$bin")" >&2; exit 1; }
    ! otool -L "$bin" | grep -qi 'antenna_mobile\|AntennaCore' || { echo "$(basename "$bin") loads the core as a library" >&2; exit 1; }
    # AlarmKit weakly, as the Flutter app (shipping-base.yml)
    if otool -l "$bin" | grep -A2 'cmd LC_LOAD_DYLIB$' | grep -q 'AlarmKit.framework'; then
      echo "AlarmKit is linked strongly in $(basename "$bin")" >&2; exit 1
    fi
  done
  echo "core: in the app and its Notification Service Extension; AlarmKit linked weakly"
  # The fake core's fixtures stay out of the shipped app (shipping-base.yml)
  [ ! -e "$app/Fixtures" ] || { echo "the test fixtures are in the app" >&2; exit 1; }
  # The release build carries no test hooks (LIVE_HOOKS, LiveHooks.swift)
  ! grep -aq "ANTENNA_LIVE" "$app/Antenna" || { echo "the app carries the live test's hooks" >&2; exit 1; }
  # The Flutter app's icon and launch screen
  [ "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$app/Info.plist" 2>/dev/null)" = AppIcon ] &&
    [ -f "$app/Assets.car" ] || { echo "no app icon in the app" >&2; exit 1; }
  [ "$(plutil -extract UILaunchStoryboardName raw "$app/Info.plist" 2>/dev/null)" = LaunchScreen ] &&
    [ -d "$app/Base.lproj/LaunchScreen.storyboardc" ] || { echo "no launch screen in the app" >&2; exit 1; }
  echo "icon and launch screen: the Flutter app's"
  # Our WebRTC build is in the app exactly when the switch says so: its field trial's name is in the framework's binary
  local wbin="$app/Frameworks/WebRTC.framework/WebRTC" ours=0
  [ -f "$wbin" ] || { echo "no WebRTC.framework in the app" >&2; exit 1; }
  if grep -q "Antenna-Bwe-RecoveryProbe" "$wbin"; then ours=1; fi
  [ "$ours" = "$webrtc" ] || { echo "WebRTC.framework is not the one ANTENNA_WEBRTC=$webrtc asks for" >&2; exit 1; }
  echo "webrtc: checked (ours=$ours)"
  [ "$what" != archived ] || return 0
  # The signed bundles carry the entitlements the profiles allow: the app group in each, push for production in the app.
  # PlistBuddy reads them: its key paths split on colons, so the dots of an entitlement's name stay in the name.
  local ent="$tf/check.entitlements"
  ent_of() { codesign -d --entitlements - --xml "$1" >"$ent" 2>/dev/null; }
  val() { /usr/libexec/PlistBuddy -c "Print :$1" "$ent" 2>/dev/null || true; }
  for b in "${bundles[@]}"; do
    ent_of "$b"
    echo "entitlements of $(basename "$b"), profile \"$(security cms -D -i "$b/embedded.mobileprovision" 2>/dev/null |
      plutil -extract Name raw -o - - 2>/dev/null)\":"
    plutil -p "$ent" | sed 's/^/  /'
    [ "$(val com.apple.security.application-groups:0)" = "group.$bundle" ] ||
      { echo "no app group entitlement in $(basename "$b")" >&2; exit 1; }
    [ "$(val get-task-allow)" != true ] || { echo "$(basename "$b") is signed for development" >&2; exit 1; }
    [ "$(val beta-reports-active)" = true ] ||
      { echo "$(basename "$b") is not signed for TestFlight (no beta-reports-active)" >&2; exit 1; }
  done
  ent_of "$app"
  [ "$(val aps-environment)" = production ] || { echo "no aps-environment production entitlement in the app" >&2; exit 1; }
  if [ "$ts" = 1 ]; then [ "$(val com.apple.developer.usernotifications.time-sensitive)" = true ] ||
    { echo "no time-sensitive notifications entitlement in the app" >&2; exit 1; }; fi
  if [ "$comm" = 1 ]; then [ "$(val com.apple.developer.usernotifications.communication)" = true ] ||
    { echo "no communication notifications entitlement in the app" >&2; exit 1; }; fi
  if [ "$links" = 1 ]; then [ "$(val com.apple.developer.associated-domains:0)" = applinks:antenna.contact ] ||
    { echo "no associated domains entitlement in the app" >&2; exit 1; }; fi
  codesign -v --deep --strict "$app"
  echo "entitlements: app group in the app and its extensions, aps-environment production, time-sensitive=$ts" \
    "communication=$comm associated-domains=$links; signatures valid"
}

do_export() {
  [ -d "$archive" ] && [ -f "$settings" ] || { echo "no archive in $tf: run the archive step first" >&2; exit 1; }
  # shellcheck disable=SC1090
  . "$settings"
  [ "$build" = "$1" ] || { echo "the archive is build $build, not $1" >&2; exit 1; }
  local out="$out_root/antenna-ios-$version-$build"
  [ ! -e "$out" ] || { echo "$out exists already: a build number is used once" >&2; exit 1; }
  # The export re-signs every bundle with the profile named for its id: the share extension's is added to a copy
  local options="$tf/ExportOptions.plist"
  cp "$here/../antenna_desktop/ios/ExportOptions.plist" "$options"
  if [ "$share" = 1 ]; then
    /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$bundle.share string Antenna iOS Share App Store" "$options"
  fi
  plutil -lint "$options" >/dev/null
  rm -rf "${tf:?}/export"
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$tf/export" -exportOptionsPlist "$options" -quiet
  local ipa="$tf/export/Antenna.ipa"
  ls -l "$ipa"
  tmp="$(mktemp -d)"
  unzip -q "$ipa" -d "$tmp"
  checks "$tmp/Payload/Antenna.app"
  local part="$out.partial"
  rm -rf "${part:?}"
  mkdir -p "$part"
  cp "$ipa" "$part/Antenna.ipa"
  xcrun swinfo -f "$part/Antenna.ipa" -o "$part/Antenna.AppStoreInfo.plist" --plistFormat binary >"$tf/swinfo.log" 2>&1 ||
    { cat "$tf/swinfo.log" >&2; exit 1; }
  (cd "$part" && shasum -a 256 Antenna.ipa Antenna.AppStoreInfo.plist >SHA256SUMS)
  mv "$part" "$out"
  ls -la "$out"
  cat "$out/SHA256SUMS"
}

case "$step" in
  archive) do_archive ;;
  export) do_export "$build" ;;
  all) do_archive; webrtc_restore; do_export "$build" ;;
esac

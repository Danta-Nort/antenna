<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Upgrading the Flutter iPhone build to the native one

The native app replaces the Flutter iPhone build in place (D-237): the same bundle ID, app group, keychain items,
extensions and folders, so an update from the App Store keeps every chat, key, contact, group and setting. This page
lists what the Flutter build keeps where, how the native build reads each, and the test that proves it (M2).

## The shipping identity

`shipping.yml` (it includes `project.yml`), target `AntennaShipping`, configuration `Shipping`: bundle
`com.stillbyte.antenna`, app group `group.com.stillbyte.antenna`, the Notification Service Extension
`com.stillbyte.antenna.notify` and the Share extension `com.stillbyte.antenna.share` compiled from
`apps/antenna_desktop/ios/AntennaNotify` and `AntennaShare` (their own Info.plist and entitlements), the app's
entitlements as `RunnerLinks.entitlements` (APNs, the app group, `applinks:antenna.contact`). It is generated but not
built or signed for a device until the upgrade test; the development build (`AntennaNative`,
`com.stillbyte.antenna.native.dev`, its own app group) never opens the real app's data.

## What the Flutter build keeps, and how the native build reads it

| What | Where (Flutter) | Written by | Native build |
| --- | --- | --- | --- |
| The core's data: `keystore.cbor`, `keyslots.cbor` (PIN, password and Face ID slots), the encrypted databases, the extension's spool, `recordings/` | `<group>/Antenna/core` (an install from before the app group: `Application Support/Antenna/core`, moved once) | the core; `AntennaPaths.prepare` | the same function (`AntennaPaths.swift`, shared), the same folder |
| Received files | `Application Support/Antenna/links` | the core | `AntennaPaths.prepare` → `links`, passed to `antenna_mobile_start` |
| Face ID's Secure Enclave key blobs and `owner_key.json` (`{key_id, unlock}`) | `Application Support/Antenna/touchid/<FNV-1a 64 of "in-process">/` (`signing.key`, `agreement.key`, `domain.state`, `slot.sealed`) | `TouchID.swift`, `lib/host/touch_id.dart` | `TouchIDCore.swift` (shared) and `FaceIDKeys.swift`: the same folder name, files and record |
| The device key | keychain: generic password, service `antenna.device-key`, account `device`, access group = the app group, `AfterFirstUnlockThisDeviceOnly` | `AntennaKeychain.swift` | the same file (shared) |
| The unlock key | keychain: service `antenna.unlock-key`, account `unlock`, access group = the app group, `WhenUnlockedThisDeviceOnly` | `AntennaKeychain.swift` | the same file (shared) |
| The PIN's device secret | keychain: service `antenna.pin-secret`, account `pin` (the app's default access group), sealed to the Secure Enclave key with tag `antenna.pin-secret-key` | `AntennaPin` | `AntennaPin.swift` (shared, moved out of `AntennaPlatform.swift`) |
| What a notification shows | the group's defaults, key `notificationPreview` | `AntennaShared.setPreview` | `AntennaShared.swift` (shared); Settings (notifications) to read and write it |
| Theme, language, tour seen, "Send original", error reports | `<group>/Antenna/window.json` (`Appearance`) | `lib/state/appearance.dart` | ⬜ the settings area reads the same file (its keys: `appearance.dart`) |
| The chat list's pins, archive, "marked unread" | `<group>/Antenna/chat_rows.json` | `lib/state/chat_rows.dart` | ⬜ the chat list reads it (M3: pins and "marked unread" are local) |
| Which group message was read last | `<group>/Antenna/group_reads.json` | `app_model.dart` | ⬜ groups (M3) |
| The Calls tab's history | `<group>/Antenna/call-history/call_log.json` (an earlier `<group>/Antenna/call_log.json` moves there once) | `lib/state/call_log.dart` | ⬜ calls (M4) |
| Copies of sent files, their previews | `<group>/Antenna/outgoing`, `sent-files`, `sent-previews` | `outgoing_staging.dart`, `sent_files.dart`, `sent_previews.dart` | `SentMedia.swift` reads and writes the same folders, names and formats (a photo's 1,600 px PNG under its file and message IDs, a document's copy); `OutgoingStaging` stages in `outgoing`; `MediaSentFoldersTests` |
| This side's voice and video messages | `Application Support/Antenna/voice` (an earlier `<group>/Antenna/voice` is adopted) | `voice_notes.dart` | `SentMedia.swift`: `sent/<message id>.<m4a\|mp4\|mov\|m4v>` and `meta/<message id>.json` (an earlier build's `sent/<id>.json` read too); `MediaSentFoldersTests` |
| What other apps shared | `<group>/Antenna/share-inbox` | the Share extension (`ShareInbox.swift`) | ⬜ the share inbox (M4); the extension is the same code |
| The APNs token, the push gateway's registration | in the core (`push_*` commands) | `AntennaPush.swift` → the core | ⬜ push (M2/M3): `AntennaPush.swift` still to split into a Flutter-free part |

Nothing of the Flutter build is deleted or rewritten by the native one; every file above is read in place. The
`.dev` build has its own group, so none of this is touched before the switch.

## The upgrade test (M2)

On a test iPhone, never the owner's:

1. Install the current Flutter build (TestFlight or `flutter build ios` with the shipping identity). Create a node
   with a PIN, turn Face ID on, add two contacts (one a computer, one a phone), a group, write and receive messages
   with a photo and a voice message each way, mute one chat, archive one, pin one, change the theme, set "Name only"
   for notifications, leave one message unread.
2. Record the state before: `contacts`, `chats`, `groups`, `history` of each chat (counts and the newest IDs), the
   folder listing of `<group>/Antenna` and `Application Support/Antenna` (names and sizes), `owner_key_list`,
   `pin_status`, the notification setting. (A debug-only dump on the device, or the Mac's Devices window container
   download.)
3. Install the native build with the shipping identity over it (the same bundle ID, a higher build number), without
   deleting the app.
4. Check: the PIN opens it; Face ID opens it (the same `owner_key.json` and key blobs); every chat, unread count,
   contact name and picture is there; history scrolls back to the first message; the photo and the voice message open;
   sending and receiving work both ways; a notification while the app is closed shows the name and message as set
   (the NSE reads the same folder with the same device key); Share → Antenna puts a photo into a chat.
5. Record the state after, the same way, and compare: equal except what the test itself added.
6. Back: install the Flutter build over the native one; it still opens with the PIN (nothing was rewritten).

## M2a: the same upgrade in a simulator

`upgrade-m2a.py` (here, the computer's node) and `upgrade-m2a-sim.sh` (the Mac, one job under the
simulator lock) run the upgrade with the real identity in a simulator, where ad hoc signing gives both apps the app
group and the keychain without a profile: the Flutter app (`com.stillbyte.antenna`) makes its node with a PIN through
its own start (`integration_test/upgrade_seed_test.dart`: the Runner's `paths`, the device and unlock keys, the PIN's
device secret), joins the computer, writes, sends a photo, receives an answer and sets the notification preview; the
native app built with the configuration `Shipping` (the same bundle and app group, no extensions) is installed over it
and `UITests/UpgradeUITests.swift` opens the node with the same PIN and finds the chat and both messages. The app logs
what it found before it made anything (`antenna-upgrade group=… device_key=found unlock_key=found keystore=found
preview=1`), and both containers are listed before and after (`listing.diff`).

```sh
ssh <mac> '…/apps/antenna_ios_native/upgrade-m2a-sim.sh build'       # through the Mac's job runner, if any
python3 apps/antenna_ios_native/upgrade-m2a.py --out <folder>
```

## What the device test (M2) needs from the Apple account

A simulator signs anything ad hoc; an iPhone needs a profile with every entitlement the app uses, and both builds must
come from the same team, or the keychain items are not the same items:

- **The real identity (what M2 is about).** A development provisioning profile for the App ID `com.stillbyte.antenna`
  with App Groups (`group.com.stillbyte.antenna`), Push Notifications and Associated Domains (`antenna.contact`),
  listing the test iPhone's UDID; the same for `com.stillbyte.antenna.notify` (App Groups) and
  `com.stillbyte.antenna.share` (App Groups); an "Apple Development" certificate of the same team on the build Mac.
  The keychain needs no extra entitlement: the device and unlock keys live in the app group's access group (App
  Groups covers it), and the PIN's secret in the app's default group (`<team ID>.com.stillbyte.antenna`), which both
  builds share only when the same team signs them. With these, `xcodegen generate --spec shipping.yml` and an
  `xcodebuild -scheme AntennaShipping -configuration Shipping` build for the device install over the Flutter build
  from the same team.
- **Or the development identity end to end.** The same three profiles for `com.stillbyte.antenna.dev` (and `.notify`,
  `.share`) with `group.com.stillbyte.antenna.dev`: the Flutter app built with `ANTENNA_BUNDLE_ID=com.stillbyte.antenna.dev`
  (ios/Runner/Ids.xcconfig) and the native one with the configuration `Shipping` and `ANTENNA_BUNDLE_ID` set the same
  way. It proves the same reading of the same items without touching the App Store identity.

An **ad hoc** profile set of the real identity works as well, and it is what the test uses (2026-12-09): the three
App IDs listing the test iPhone, signed with the team's "Apple Distribution" identity. Ad hoc means no debugger
(`get-task-allow` false), APNs `production`, and no XCUITest of the app itself; the phone is driven from outside (an
on-phone UI agent) and the app's log is read with `devicectl device process launch --console`, which works for an ad hoc
app. The share extension's ad hoc profile carries no App Groups yet, so it is signed without the group (it installs,
but cannot hand files to the app: row 111 waits for App Groups on `com.stillbyte.antenna.share`). The app's profile
carries no Associated Domains, so the signature has no `applinks` (an invite link opens the app only by URL launch).

## What M2 on the device still needs

- `device-m2.sh`: `core` (the core's device slice), `build <number>` (the native app of `shipping.yml` with both
  extensions for a device, unsigned, with a build number above the Flutter build's; `LIVE_HOOKS` on for the log line
  `antenna-upgrade …`), `flutter <Runner.xcarchive>` (a Flutter archive of the shipping identity re-signed and
  installed: step 1), `native` (the native build signed the same way and installed over it: step 3), `install
  flutter|native` (the copy signed last, for step 6). Both apps are re-signed by the same code with the same team and
  the entitlements their profiles carry (development or ad hoc; Info.plist `AntennaApsEnvironment` = the signature's
  `aps-environment`), so the keychain items are the same items.
- What ran on the device (2026-12-09, iPhone 15 Pro Max, iOS 27.2.1, ad hoc): the Flutter archive 264410000 re-signed
  and installed on a phone without the app, started once (its core started, no PIN made); the native build 264410101
  installed over it without deleting it and started: `antenna-upgrade group=group.com.stillbyte.antenna
  device_key=found unlock_key=found … keystore=none`, the core started in 90 ms, the gate ("Create a PIN", as no node
  existed) in 163 ms, no crash. So the signature, the app group and the device and unlock keys the Flutter app made
  carry over on a real iPhone. Steps 1–6 with a node (PIN, chats, photo, notification setting) did not run: the phone's
  UI agent stopped at iOS's "Enter iPhone Passcode for XCTest — Enable UI Automation", which needs a person at the
  phone once, so nothing could be tapped. Proof: `proof-native/device/m2/` in the shared proof folder.
- The native build's version is `0.0.1` (`MARKETING_VERSION` in project.yml) and the Flutter build's `0.1.3`: an
  install by `devicectl` does not care, the App Store does (the update's version must not be lower).
- Push: `AntennaPush.swift` still has to be split into a Flutter-free part, so the native app registers the same APNs
  token with the core (`push_register`) and handles a tap the same way; until then a notification arrives (the NSE is
  the same code) but the app does not re-register after the upgrade.
- Face ID: the Secure Enclave keys and `owner_key.json` are read in place (`TouchIDCore.swift`, `FaceIDKeys.swift`), but
  the simulator has no Secure Enclave, so unlocking with Face ID after the upgrade is proven only on the device.
- The upgrade test above, steps 1–6, on that device.

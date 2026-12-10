<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Antenna for iPhone, native

The iPhone app in Swift and SwiftUI over the same embedded core as every other Antenna app (D-237): the
`antenna-mobile` static library, its C ABI (D-152) and the control protocol (`docs/CONTROL.md`) line for line. Keys,
the database and every check stay in the core; this app is the iPhone's UI and its platform glue. Android and the
desktop windows stay on the Flutter app in `apps/antenna_desktop`, which is kept whole.

It runs on the real core (M1): the gate (a new node's PIN, the PIN or Face ID to open it), the held owner session, park
and resume, the chat list over `chats` and the subscription, a chat with sending, receiving and read marks; the other
screens are on their way (PARITY.md). It replaces the Flutter iPhone build only when [PARITY.md](PARITY.md) is green and
the upgrade over the Flutter build keeps every chat, key and contact ([UPGRADE.md](UPGRADE.md)).

| Path | What |
| --- | --- |
| `project.yml`, `shipping.yml` | XcodeGen specs: the app `AntennaNative` (bundle `com.stillbyte.antenna.native.dev`, shown as "Antenna Dev", iOS 26+) and its tests; `shipping.yml` adds the shipping identity `AntennaShipping` with its two extensions (configuration `Shipping`, not built yet) |
| `build-core.sh` | the embedded core as `build/AntennaCore.xcframework` (Mac; `sim`, `device` or `both`), through the Flutter app's own `ios/build-core.sh` |
| `Config` | the app's Info.plist keys (the app group, usage texts, the `antenna` scheme) and entitlements |
| `Sources/App` | the app, the tab bar (Chats, Agents, Calls, Settings), launch arguments (`-core fake\|real`, `-screen …`), `LinkRouter` for opened links |
| `Sources/Core` | the seam (`CoreCalling`, `FakeCore`), `EmbeddedCore` over the C ABI (`AntennaCore.h`), `CoreHost` (start, gate, session, park), `FaceIDKeys` |
| `Sources/Model` | `AppState`: the chat list and open chats over the core, kept current by its events |
| `Sources/Features/<Area>` | each area's screens and typed requests (`Chats`, `Security`, …) |
| `Sources/Views` | the prototype's chat, Settings and profile sheet, until their areas take them |
| `UITests` | `ShotsUITests` (screenshots over the fake core), `LiveM1UITests` (the real core against a computer) |
| `shots.sh` | `build` (no window), then `run <folder>`: the screenshots above and today's Flutter screens |
| `live-m1.py`, `live-m1-sim.sh` | M1's live test: a computer's node here, the app in a simulator on the Mac (`live-m1-sim.sh build` first) |
| `PARITY.md` | every iPhone feature of the Flutter app: Flutter · native · test |

```sh
./build-core.sh sim && xcodegen generate && open AntennaNative.xcodeproj   # or: ./shots.sh build && ./shots.sh run <folder>
./live-m1-sim.sh build   # then, on the computer's side: python3 live-m1.py --shots <folder>
```

The drawn pictures come from `apps/antenna_desktop/assets/avatars/set1`.

## Layout of the code

- `Sources/Core`: the one seam to the core. `CoreCalling` (`call(cmd, args)` → the `ok` object, `events()` → the
  subscription) with `EmbeddedCore` over the C ABI and `FakeCore` over `Fixtures/`. The environment value `\.core`
  hands it to every screen.
- `Sources/Features/<Area>/`: one folder per area (Chats, Chat, Contacts, Groups, Settings, Media, Calls, Agents):
  its screens, its `@Observable` models, and `<Area>API.swift` with the typed requests of that area as
  `extension CoreCalling { … }`, in the exact shapes of `crates/antenna-proto`.
- `Fixtures/<cmd>.json` (the `ok` object of a command) and `Fixtures/events-<area>.jsonl` (events): what `FakeCore`
  answers, in the protocol's real shapes. A screen that works on them works on the real core.
- `Sources/Features/Calls`: 1:1 calls, group calls and the family's ring, ported from the Flutter app's state
  (`lib/state/calls.dart`, `group_call*.dart`) so both apps behave the same on the wire. WebRTC is
  `build/WebRTC.xcframework` from `./fetch-webrtc.sh`: the pod `WebRTC-SDK` 150.7871.04 the Flutter app links, from
  the podspec's own URL and checked by its sha256, so the group calls'
  frame cryptor (same key provider options, D-210) reads the Flutter app's frames. CallKit and the ring are the
  Flutter-free `AntennaCallKit.swift` and `AntennaRinger.swift` of `apps/antenna_desktop/ios/Runner`, which the Flutter
  app's channel adapters (`AntennaCalls.swift`, `AntennaRing.swift`) drive too. Over `FakeCore` a stand-in engine
  connects without media; `-calls-demo incoming|outgoing|ring|record` plays one for screenshots and UI tests.
  A recording everyone agreed to (D-176) is `CallRecordings` (the Flutter app's `lib/state/recording.dart`) over
  `LocalCallRecorder`: taps on the camera's capture path and on the audio module's processed microphone, written with
  AVAssetWriter as the Flutter app's recorder writes them; the alignment (`RecordingAlign`) and the composer, picture fit
  and black frames are the Flutter app's own (its Objective-C compiled from `third_party/flutter_webrtc`, see
  `Sources/App/AntennaNative-Bridging.h`). Until a live call on a phone proves the taps, they and the recorder are on
  only with `-call-recording` (`CallRecordingSwitch`); off, a 1:1 call runs as before.
  `live-calls-run.sh` (one job on the Mac) proves a real call both ways: a fresh node with a local TURN
  relay and tools/calls-check's WebRTC peer, and the app on the real core in a simulator (`LiveCallsUITests` through
  `live-m1-sim.sh`, `LIVE_TEST`), muted, with `-live-calls` (no CallKit, the microphone off, statistics logged).
- `Sources/Support`: `tr(key, args)` for strings (keys of the `.arb` files), shared look helpers.

## Ground rules

- **One identity at the switch.** The shipped app is `com.stillbyte.antenna` with the Flutter build's app group, data
  folder, keychain items, Notification Service Extension and Share extension. Until then the app is
  `com.stillbyte.antenna.native.dev` and never opens the real app's data.
- **Shared Swift, not copied.** The extensions and the Flutter-free Swift of `apps/antenna_desktop/ios/Runner` are
  compiled into this app from where they are; Flutter-bound files are split into a shared Flutter-free part and a
  channel adapter that stays in the Flutter app. Both iPhone apps keep building.
- **Security only in the core** (keys, encryption, trust levels, policy, secret scan, history checks), never in Swift;
  **what iOS does better is native**: the chat renders at once from the local history, large media through a background
  `URLSession` (ciphertext), Network.framework for reachability, the system pickers and QuickLook.
- **Generated, not hand-written:** the protocol types (from `antenna-proto`) and the strings (from the `.arb` files of
  `apps/antenna_desktop/lib/l10n`, every language).
- **System controls only** (navigation, tab bar, search, toolbars, sheets, menus, swipe actions, Liquid Glass on
  iOS 26 with the system material below it), Dynamic Type, VoiceOver, Reduce Motion, haptics, both iPhone Duo modes.
- No paid services, no telemetry; the app stays under 200 MB.

## Milestones

| # | What | Done when |
| --- | --- | --- |
| M0 | Groundwork that needs no Apple SDK: the Swift protocol types generator and its conformance vectors; the `.arb` → String Catalog generator; the data-folder and keychain inventory of the Flutter build with a real-shaped fixture folder; the split of the Flutter-bound Swift into shared parts; `antenna-mobile` as an XCFramework | generators and their tests green on Linux; the Flutter iPhone app still builds with the split files |
| M1 | The chat list and a chat on the **real core** on the simulator: start, PIN and Face ID unlock, the held owner session, park and resume, chats, history, send, receive, read marks, the events subscription | a UI test sends and receives between the simulator app and a desktop node |
| M2 | Upgrade in place: the native build with the real identity installed over the current Flutter build on a test iPhone keeps every chat, key, contact, group and setting; notifications and Share still work | an upgrade test on a device with a real-shaped data folder, before and after compared |
| M3 | Messaging parity and feel: groups, requests, contacts, invites, QR and links, trust levels, message actions, the chat header and contact card, glass bars and composer, keyboard, bubbles grouped with tails, inflate on send and receive, dissolve on delete, swipe to reply, haptics, open from a notification with the messages already there | a side-by-side recording with Signal and the Claude app; p95 frame time while a message arrives and while flinging; first frame from a notification shows the new messages |
| M4 | Calls (1:1 and group through the SFU), voice notes, video circles, photos, albums, files with QuickLook and Markup, the agents tab with folders, typing and live text, Settings (incl. Face ID unlock), all languages | the rows of PARITY.md for these areas green |
| M5 | Full parity: every PARITY.md row green, iPhone Duo checklist, accessibility pass, app size | the native app is ready to become the one iPhone build |

## The first frame from a notification

Opened from a notification, the chat must show every notified message in its first frame, without waiting for the
network (PARITY row 42). The app logs each step from the process's start (`antenna-timing <step> <ms>`,
`Sources/Core/StartTiming.swift`: `core_started`, `core_state`, `unlocked`, `first_chats`, `first_history`;
`live-m1-sim.sh` collects them into `timing.log`; `gate_submit`, `keys_open`, `session_held` split the gate).

What the core does before the first `chats` (`crates/antenna-core/src/node.rs`): `unlock` derives the key (Argon2id,
64 MiB, for the PIN; none for the Face ID slot) and opens the database; the links do not hold it up, since
`spawn_link` binds each endpoint in a task of its own ("an unlock … must not wait for the network before the history
and the chat list can be read"). So `chats` and `history` already answer from the store before the transport is up.
What the app still waits for on the PIN path is the owner session: `login {password: <PIN>, hold: true}` checks the
PIN again (a second Argon2id), and nothing but `status`, `pin_status` and the way in answers before a session exists.
The Face ID path costs no Argon2id (the unlock slot's key, then a proof); with "Sign in with Face ID" off the node
opens without a look, but the session still takes one look or the PIN (D-235). The app no longer waits for
`pin_status` or `pictures` before the first list.

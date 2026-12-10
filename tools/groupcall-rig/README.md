<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Group call rig: three or four members, two computers, the real frame cryptor (D-210)

A real group call of three nodes of one group, each taking part with the Antenna core in its own process (D-203):

| Member | Where | Media and frame encryption | Keys |
| --- | --- | --- | --- |
| Alice (starts the call, later removes Bob) | Linux | `sfu-check member` (pion), the cryptor's frame layout | from its core, in process |
| Bob | Linux | the same | the same |
| The third: the Mac | macOS | `mac_member`: libwebrtc's FrameCryptor of the app's WebRTC SDK, VP8 from a drawn pattern | from its core (libantenna_mobile), in process |

The SFU (LiveKit, `packaging/sfu/`) runs on loopback on the Linux computer; the Mac reaches it through an SSH tunnel
(signalling and ICE over TCP), so nothing listens publicly. The nodes reach each other over the internet as usual.

What it checks (rig.py prints each with its numbers; exit 0 only when all hold):
- everyone decrypts everyone: Alice and Bob decrypt each other's and the Mac's frames (the Mac's H.264 decrypts to H.264 slices,
  so libwebrtc's cryptor used the core's key); the Mac decodes Alice's and Bob's frames (a frame decodes only after its
  cryptor decrypted it);
- what the SFU forwarded holds no plaintext: no marker of the senders' frames, no piece of a decrypted frame's body,
  no frame outside the cryptor's layout (the SFU's own black 8×8 priming frames are counted apart);
- after Alice removes Bob, the epoch moves; Alice and the Mac rekey and keep receiving each other (the gap is measured);
  Bob decrypts none of the new epoch's frames.

## Rerun

On the Linux computer, from the checkout (debug builds, the cgo build of sfu-check, a LiveKit binary checked against
its published checksum, `ffmpeg` with libvpx for the clip):

```sh
cargo build -p antennad -p antenna-cli -p antenna-mobile
(cd tools/sfu-check && go build -o ../../target/sfu-check . && \
  CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -o ../../target/sfu-check-darwin .)
# The Mac: the same checkout in ~/antenna-rig (or --mac-dir), its rig/ folder holding WebRTC.framework (the
# macOS framework of the pinned WebRTC SDK) and rig/sfu-check (the darwin build above); mac_build.sh builds the
# core, the daemon, the CLI and mac_member: `tools/groupcall-rig/mac_build.sh ~/antenna-rig` (in the Mac's job queue
# where it has one: no window)
python3 tools/groupcall-rig/rig.py --livekit <livekit-server> --mac <ssh host> --seconds 70 --remove-at 30
```

`--no-mac` runs the third member on the Linux computer too (no libwebrtc, everything else the same);
`--negative-control plaintext` makes Alice send unencrypted frames and `--negative-control no-cryptor` leaves the
Mac's sender cryptor off: each must fail its checks. The Mac's side is one job of under five minutes (`--mac-runner`
wraps it in the Mac's job queue): no window, camera, microphone or sound.

## The third member on an Android phone

`--android <ssh host> --android-apk <apk>` makes the third member the app itself on an Android device or emulator
attached to that host, instead of the Mac's `mac_member`: a fresh node made through the app's own screens joins
Alice's invite, accepts the group, sets the same SFU and joins the call Alice starts through the app's own group call
path (`GroupCallMixin`, `WebRtcGroupCallEngine`, the frame keys from the core in the app's process, the emulator's
camera). Only the address the engine dials is the rig's (the SFU on the rig's loopback, through the SSH tunnel and
`adb reverse`), as `--sfu` does for the others. Its report has the Mac member's shape, and the same checks hold for it
(the H.264 check is the Mac's own).

```sh
# The APK: the test as the app's entry point, the core from this checkout first (android/build-core.sh)
flutter build apk --debug --target-platform android-arm64 -t integration_test/group_call_live_test.dart \
  --dart-define=ANTENNA_LIVE_CONFIG=/data/user/0/com.stillbyte.antenna/files/live/live.json
python3 tools/groupcall-rig/rig.py --livekit <livekit-server> --android <ssh host> --android-apk <apk> \
  [--android-runner '<a command that boots the emulator and runs the rest>'] --seconds 70 --remove-at 30
```

`android_side.sh` runs on that host: it installs the APK, gives the device the tunnel's ports with `adb reverse`, and
passes the invite, its code and the SFU's secret into the app's own folder (never on a command line). For a negative
control, build the APK with the sender's cryptor left off and pass `--negative-control no-cryptor`: the run must fail.

## The third member in an iPhone simulator

`--ios <ssh host> --ios-dir <checkout>` makes the third member the app in a fresh iPhone simulator on that Mac (made
for the run, deleted after it): `ios_side.sh` runs `integration_test/group_call_live_test.dart` with `flutter test`,
so the app is the checkout's, with the core built for the simulator first. The simulator has no camera: started with
`ANTENNA_SIM_CAMERA=1`, the app's WebRTC plugin feeds a drawn moving pattern into the same video source and track a
camera would (`AntennaSimulatorCamera`, built for the simulator only). The simulator shares the Mac's loopback, where
the SSH tunnel brings the SFU, and reads the invite, its code and the SFU's secret from the run folder.

```sh
# On the Mac, in the checkout: the core for the simulator, then (optional, so the job's own build is short) the app
apps/antenna_desktop/ios/build-core.sh aarch64-apple-ios-sim
python3 tools/groupcall-rig/rig.py --livekit <livekit-server> --ios <ssh host> --ios-dir <checkout> \
  [--ios-runner '<the Mac's job queue>'] --seconds 70 --remove-at 30
```

## The third member: the native iPhone app

`--ios <ssh host> --ios-native` makes the third member the native app (`apps/antenna_ios_native`, D-235) in a fresh
simulator: `ios_native_side.sh` runs its `UITests/LiveGroupCallUITests` through the app's `live-m1-sim.sh` (under the
Mac's simulator lock: it runs nothing while someone uses the Mac), and the app's own live hook
(`Sources/Features/Calls/LiveGroupCall.swift`, debug builds) makes the node, pairs with Alice's invite and its code,
accepts the group, sets the SFU and joins the call through the app's group call path (`GroupCallManager`,
`WebRTCGroupCall`, the SDK's frame cryptor keyed by `antenna_mobile_group_call_key` in the app's process). The
simulator's camera is a drawn pattern (`-live-sim-camera`), its microphone stays off. `--ios-dir` names the folder
that holds `apps/antenna_ios_native` (built with `live-m1-sim.sh build`) and `tools/groupcall-rig`; `--target` the
cargo target folder here when it is not the checkout's.

```sh
python3 tools/groupcall-rig/rig.py --livekit <livekit-server> --sfu-check <sfu-check> --ios <ssh host> --ios-native \
  --ios-dir <folder> --ios-runner '<the Mac job runner, if any>' --seconds 70 --remove-at 30
```

## Four members: the Mac and the Android phone together

`--mac` and `--android` together make the call one of four: Alice and Bob here, `mac_member` and the Android app on the
other computer(s). On top of the checks above, each of the two decodes the other (two platforms' libwebrtc, two
encoders, the Mac's H.264 and the phone's own, each frame decrypted with keys the receiver's own core derived), before
and after Bob's removal. When both are on one host, their sides run as one job inside the Android runner (the
emulator is up for both), so neither waits in the host's job queue for the other.

```sh
python3 tools/groupcall-rig/rig.py --livekit <livekit-server> --mac <ssh host> --mac-dir <checkout> \
  --android <ssh host> --android-apk <apk> --android-runner '<a command that boots the emulator and runs the rest>' \
  --seconds 70 --remove-at 30
```

A run that ends early (a timeout here) leaves `cancel` in the other host's run folders, and its job, if still waiting
in that host's queue, is taken off it by its PID: a job that got its turn later would otherwise boot an emulator with
nobody on this side.

The same negative controls hold: an APK with the sender's cryptor left off (the phone's frames must fail every check
on them), or `--negative-control no-cryptor` for the Mac's sender.

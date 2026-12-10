// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's entry point (D-152, D-142). The core runs in this process (crates/antenna-mobile: linked into the
// iOS app, a shared library inside the Android app, reached through dart:ffi), so there is no daemon to find or start:
// the app starts the core, and the window's model, gate (create or unlock with the password) and conversations run on
// top of it unchanged. The phone's own screens are in lib/ui/phone. On Android this runs once per process (the engine
// outlives the screen, AntennaApp.kt), so the core is started once too.

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../host/call_pip.dart';
import '../host/call_recorder.dart';
import '../host/callkit.dart';
import '../host/camera_capture.dart';
import '../host/circle_player.dart';
import '../host/contact_share.dart';
import '../host/embedded_host.dart';
import '../host/group_call_webrtc.dart';
import '../host/links.dart';
import '../host/media_show.dart';
import '../host/notifier.dart';
import '../host/outgoing_staging.dart';
import '../host/paste.dart' show ClipboardFiles;
import '../host/phone_platform.dart';
import '../host/push_host.dart';
import '../host/ring_alerts.dart';
import '../host/sent_files.dart';
import '../host/sent_origins.dart';
import '../host/sent_previews.dart';
import '../host/smaller_media.dart';
import '../host/touch_id.dart';
import '../host/video_notes.dart';
import '../host/voice_notes.dart';
import '../host/webrtc_call.dart';
import '../protocol/x_control.dart';
import '../state/app_model.dart';
import '../state/appearance.dart';
import '../state/call_log.dart';
import '../state/diagnostics.dart';
import '../ui/app.dart';
import '../ui/chat/composer.dart';
import '../ui/files/file_actions.dart';
import '../ui/phone/camera_attach.dart';
import '../ui/phone/media_chooser.dart';
import '../ui/phone/phone_home.dart';
import '../ui/phone/photo_strip.dart';
import '../ui/phone/start_failed.dart';
import 'android_calls.dart';
import 'android_phone.dart';
import 'ios_share.dart';
import 'phone_l10n.dart';

/// What the control client and the model show as the core's "socket": there is none on a phone.
const phoneCoreName = 'in-process';

Future<void> mainPhone() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await _startPhone();
  } catch (e, st) {
    // Anything that stops the start before the first screen (the core's C ABI missing from a release binary did, as a
    // white screen) is shown in words instead
    debugPrint('antenna start: $e\n$st');
    runApp(PhoneStartFailed(error: e));
  }
}

Future<void> _startPhone() async {
  const platform = ChannelPhonePlatform();
  final paths = await platform.paths();
  final android = Platform.isAndroid;
  // iOS: the core is linked into the app's binary, its C ABI is looked up in this process. Android: the APK carries it
  // as libantenna_mobile.so (android/build-core.sh).
  const androidCore = 'libantenna_mobile.so';
  final core = EmbeddedCore.bind(android ? DynamicLibrary.open(androidCore) : DynamicLibrary.process());
  // Android hands the phone's device key to this side (the iPhone's Runner gives it to the core itself): the core keeps
  // a device slot while unlocked, so a background read can open the node while the app is away (D-164, D-168).
  final deviceKey = paths.deviceKey;
  final keyTaken = deviceKey != null && core.setDeviceKey(deviceKey);
  // The attach button picks a photo or video, the original (D-158, D-159); a smaller copy only when the owner asks; the
  // composer's copies wait in the app's own folder (the window's default would be ~/.cache inside the container).
  FileChooser.instance = PhoneMediaChooser.system(platform);
  // Adding people (D-171): the camera's QR scanner and the share sheet for a link.
  QrScanner.instance = const PlatformQrScanner(platform);
  TextSharer.instance = ChannelTextSharer(MethodChannel(android ? 'antenna/android' : 'antenna/ios'));
  SmallerMedia.instance = const ChannelSmallerMedia();
  // Received photos and videos are shown, played, converted and shared by the phone's own decoders and sheets (D-165).
  MediaShow.instance = const ChannelMediaShow(phone: true);
  // On the iPhone a contact's camera photos and videos are first decoded by Quick Look's thumbnail service, out of the
  // app's process (D-226). Android has no such service for the app's own files: not covered there yet.
  if (!android) OsThumbnails.instance = const ChannelMediaShow(phone: true);
  OutgoingStaging.instance = OutgoingStaging('${File(paths.core).parent.path}/outgoing');
  // The documents this phone sent, kept beside the staging folder (one rename moves a copy in) so a tap opens them in
  // Quick Look after the send and after a restart (D-220)
  SentFiles.instance = SentFiles('${File(paths.core).parent.path}/sent-files');
  // A computer remembers where the person's own sent files are; a phone sends its own copies and keeps none of that
  SentOrigins.instance = null;
  // The preview copies of sent photos too (T-27): the window's default, ~/.cache, is the container's root on the
  // iPhone, where the app may not create folders, so no photo sent from the phone ever kept its picture
  SentPreviews.instance = SentPreviews.forPhone(File(paths.core).parent.path);
  // The app's own folder of what this side sent and keeps for its bubbles (beside `links`; the first builds' folder
  // beside the core's data moves there): voice and video messages, and on both phones a video sent from the gallery or
  // the files, so its bubble stays a video once the picked copy is gone (the owner's report of 2026-12-04)
  VoiceFolder.instance = VoiceFolder('${File(paths.links).parent.path}/voice')
    ..adoptFolder('${File(paths.core).parent.path}/voice');
  // Voice messages (D-165 as built): recorded and played by the iPhone's own audio stack (AntennaVoice.swift). Android
  // gets them later: its bar records video messages only (the recorder needs [VoiceNotes] or [VideoNotes]).
  if (android) {
    // Video messages (D-213): recorded by Android's own camera stack (AntennaVideoNote.kt, VideoNoteRecorder.kt) into
    // the same folder. Its player (video_player, in the app) opens only the person's own take before Send
    // ([CirclePlayers.only]); a contact's circle plays full screen on Android until a decoding service of its own
    // exists (D-226)
    final video = ChannelVideoNotes();
    VideoNotes.instance = video;
    PhoneComposerExtras.video = video;
    CirclePlayers.create = VideoPlayerCircle.new;
    CirclePlayers.only = CirclePlayers.inside('${VoiceFolder.instance!.root}/rec');
    CirclePlayers.decodesInApp = true;
    unawaited(video.muted().then((m) => CirclePlayers.muted = m, onError: (Object _) => false));
  } else {
    final voice = ChannelVoiceNotes();
    VoiceNotes.instance = voice;
    PhoneComposerExtras.voice = voice;
    // Video messages (D-213): recorded by the iPhone's own camera stack (AntennaVideoNote.swift) into the same folder,
    // played in the conversation by the OS's player (video_player); silent under UI tests
    final video = ChannelVideoNotes();
    VideoNotes.instance = video;
    PhoneComposerExtras.video = video;
    CirclePlayers.create = VideoPlayerCircle.new;
    // The iPhone's MediaToolbox plays through mediaplaybackd (its player and format reader clients, D-226 item 4; not
    // yet seen on a device): a contact's circle keeps playing by itself, muted, as D-213 asks
    CirclePlayers.decodesInApp = false;
    unawaited(video.muted().then((m) => CirclePlayers.muted = m, onError: (Object _) => false));
    // The camera in the chat's bar and its "+" (#513): a photo or video taken there waits in the composer like a picked
    // one (AntennaCamera.swift, ui/phone/camera_attach.dart); the Chats capsule offers it next to the library.
    const camera = ChannelCameraCapture();
    CameraCapture.instance = camera;
    PhoneComposerExtras.camera = (context) => captureAndAttach(context, camera);
    // "+" → File: any file from the Files picker (D-165 as built, 2026-12-02); the core checks it before it goes
    PhoneComposerExtras.file = (context) => pickAndAttachWith(context, platform.pickFile);
    // The recent photos at the top of "+" (D-219): the system's picker embedded in the sheet (PhotoStrip.swift); the
    // app still never reads the library
    PhoneComposerExtras.photoStrip = const IosPhotoStrip();
  }
  // antenna://pair#… links the system opens (another app, the Camera): the join dialog, as on a computer.
  unawaited(IncomingLinks.instance.attachSystem());
  // Face ID for approvals and unlocking (D-102): the same Secure Enclave channel as the Mac's Touch ID; on Android a
  // Keystore key behind the fingerprint (D-142).
  final touchId = ChannelTouchId(paths.touchId);
  final model = await startPhoneCore(
    EmbeddedHost(core, dataDir: paths.core, linksDir: paths.links),
    touchId: touchId,
  );
  // The app's own settings (theme, language, whether the first-run tour was seen) next to the core's folder, as the
  // window keeps its window.json.
  final look = Appearance.load(AppearanceStore('${File(paths.core).parent.path}/window.json'));
  model.mediaOriginalDefault = look.sendMediaOriginal;
  // Error reports to Support (D-183): the switch, the iPhone's facts and the crashes its earlier runs left
  const diag = MethodChannel('antenna/diag');
  model
    ..errorReportsOn = look.sendErrorReports
    ..diagDir = paths.core
    ..diagFacts = (android ? null : () async => {...?await diag.invokeMapMethod<String, String>('facts')})
    ..diagCrashes = (android
        ? null
        : () async => [
              for (final c in await diag.invokeListMethod<Object?>('crashes') ?? const <Object?>[])
                if (c is Map) {for (final e in c.entries) '${e.key}': e.value}
            ]);
  look.addListener(() => model.errorReportsOn = look.sendErrorReports);
  installErrorReports(model);
  // Which group message was read last stays next to it too (the phone keeps no chat_prefs.json)
  model.groupReadsPath = '${File(paths.core).parent.path}/group_reads.json';
  // The Calls tab's history (the core keeps none): in a folder of its own beside it, which the iPhone closes while it
  // is locked (D-164 as amended 2026-12-07); an earlier build's file next to it moves there once
  model
    ..callLogPath = phoneCallLogPath(File(paths.core).parent.path)
    ..callLogFormerPath = '${File(paths.core).parent.path}/call_log.json';
  // The chat list's pins, archive and "marked unread" (the phone's own, chat_rows.dart)
  model.chatRowsPath = '${File(paths.core).parent.path}/chat_rows.json';
  AndroidPhone? phone;
  if (android) {
    // Android: notifications tied to their chat, sharing, staying connected in the background (D-142).
    phone = AndroidPhone(
      model,
      () => phoneLocalizations(resolveLanguage(look.lang, WidgetsBinding.instance.platformDispatcher.locales),
          android: true),
      locked: keyTaken
          ? (preview) => runBackgroundRead(
              library: androidCore, dataDir: paths.core, deviceKey: deviceKey, preview: preview)
          : null,
    );
    AndroidPhone.instance = phone;
    // Calls: the app's screens, with the ringtone, the call notifications and the service that keeps a call going with
    // the screen off (android_calls.dart)
    if (model.callEngine != null) {
      final calls = AndroidCallSystem(phone.strings);
      model
        ..attachCallSystem(calls)
        ..attachGroupCallSystem(calls);
    }
    // Wakes without Google (D-168): UnifiedPush through the person's distributor, or reading every 15 minutes; and a
    // read whenever the app comes to the front.
    model.attachPush(ChannelPushHost(), readOnResume: true);
    unawaited(phone.attach());
  } else {
    // Wakes (D-163): iOS's token and pushes go to the core. In the background the core parks and leaves its folder to
    // the Notification Service Extension (D-164); back in the front it opens again, processes what the extension left,
    // and the app reads its mailboxes at once (a long poll may have died while the phone slept).
    model
      ..attachPush(ChannelPushHost())
      ..attachPark(platform);
    // Share → Antenna (T-35): the share extension's files, taken over from the app group; and the pasteboard's
    // pictures, videos and files for the chat fields' Paste
    final inbox = IosShareInbox();
    IosShareInbox.instance = inbox;
    unawaited(inbox.attach());
    final clipboard = ClipboardFiles();
    ClipboardFiles.instance = clipboard;
    unawaited(clipboard.attach());
  }
  // The iPhone SE models have Touch ID: the screens say so. Asked once: the sensor does not change while the app runs.
  final touchIdBiometry = !android && await touchId.biometry() == 'touchID';
  runApp(phoneApp(model, appearance: look, touchIdBiometry: touchIdBiometry, android: android, notifier: phone));
  unawaited(model.connect());
}

/// Starts the embedded core and the model over it: the app's own start, shared with the live test in
/// `integration_test/`, which only gives it other folders (and on Linux the core as a shared library).
Future<AppModel> startPhoneCore(EmbeddedHost host, {TouchIdHost? touchId}) async {
  final model = AppModel(
    connector: (path) => XControlClient(path, embedded: host.core),
    socketPath: phoneCoreName,
    host: host,
    touchId: touchId,
  )
    ..phone = true
    // A phone sleeps: offline delivery is on by default here, with the default server (D-162).
    ..mailboxOnByDefault = true
    // Calls (D-157): WebRTC on the iPhone and on Android.
    ..callEngine = platformCallEngine()
    // A consented recording of a call records this device's own camera and microphone (D-176); on Android only with
    // its calls (the recorder sits on the call engine's capture path).
    ..callRecorder = platformCallRecorder(calls: platformCallEngine() != null)
    // A family member's wake (CONTROL §42): the loop in front, time-sensitive and AlarmKit behind (AntennaRing.swift).
    ..ringAlerts = platformRingAlerts(Platform.environment)
    // Group calls (D-210): WebRTC through the SFU on the phones, each frame key from the core in this process (D-203)
    ..groupCallEngine = platformGroupCallEngine()
    ..groupCallKeySource = host.core.groupCallKey;
  // The iPhone's own call screen: CallKit rings, answers and ends (C3). Android's is attached with its glue below.
  final system = platformCallSystem();
  if (system != null) model.attachCallSystem(system);
  // Picture in Picture for a video call and the camera in the background (CALLS.md §2.12).
  final pip = platformCallPip();
  if (pip != null) model.attachCallPip(pip);
  // The other side learns when this phone's screen is being captured during a call (RECORDING §1.4).
  model.watchScreenCapture();
  try {
    await host.start();
  } on Exception catch (e) {
    debugPrint('antenna core: $e');
  }
  return model;
}

/// The phone app's widget tree over a started model. Without [appearance] (the live test) nothing is kept between
/// runs and the first-run tour does not start by itself.
/// [android]: Android's wording (a fingerprint, D-142) and its [notifier].
Widget phoneApp(AppModel model,
        {Appearance? appearance, bool touchIdBiometry = false, bool android = false, SystemNotifier? notifier}) =>
    XApp(
      model: model,
      appearance: appearance ?? Appearance(),
      home: const PhoneHome(),
      notifier: notifier,
      localizationsDelegates: phoneLocalizationsDelegatesFor(touchId: touchIdBiometry, android: android),
    );

// SPDX-License-Identifier: AGPL-3.0-only
// The Flutter iPhone app's own data for the native app's upgrade test (apps/antenna_ios_native/UPGRADE.md, M2a): the
// shipped app's start (the Runner's `paths`: the app group's core folder, the device and unlock keys, the PIN's device
// secret), a node made with a PIN, a computer's invite joined, a text, a photo and a voice message sent the way the
// owner sends them (the composer's staging and `sendStaged`, the recorder's take and `sendVoice`, with the app's own
// folders of what it sent: outgoing, sent-previews, voice/sent), an answer received, the notification preview set to
// "name only", then the chat list on screen for a screenshot. Nothing is cleaned up: the native app is installed
// over this one next and must open the same data (apps/antenna_ios_native/upgrade-m2a.py drives both).
//   flutter test integration_test/upgrade_seed_test.dart -d <simulator> --dart-define=ANTENNA_SEED_INVITE=<link> \
//     --dart-define=ANTENNA_SEED_NONCE=<nonce> --dart-define=ANTENNA_SEED_PHOTO=<path> \
//     --dart-define=ANTENNA_SEED_SHOTS=<folder the driver watches for .req files>
@Tags(['live'])
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:antenna_desktop/host/embedded_host.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/host/sent_files.dart';
import 'package:antenna_desktop/host/sent_origins.dart';
import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/host/touch_id.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/phone/main_phone.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _invite = String.fromEnvironment('ANTENNA_SEED_INVITE');
const _nonce = String.fromEnvironment('ANTENNA_SEED_NONCE');
const _photo = String.fromEnvironment('ANTENNA_SEED_PHOTO');
const _voice = String.fromEnvironment('ANTENNA_SEED_VOICE');
const _shots = String.fromEnvironment('ANTENNA_SEED_SHOTS');
const _pin = String.fromEnvironment('ANTENNA_SEED_PIN', defaultValue: '246810');
const _peer = 'computer';

void _say(String what) => debugPrint('ANTENNA_SEED: $what');

Future<void> _until(Future<bool> Function() ok, String what, {Duration within = const Duration(minutes: 5)}) async {
  final sw = Stopwatch()..start();
  while (!await ok()) {
    if (sw.elapsed > within) fail('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

/// Asks the driver for a screenshot (`<name>.req` in [_shots]) and waits for its `.ok`.
Future<void> _shot(WidgetTester t, String name) async {
  if (_shots.isEmpty) return;
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  final req = File('$_shots/$name.req')..writeAsStringSync(name);
  final ok = File('$_shots/$name.ok');
  final sw = Stopwatch()..start();
  while (!ok.existsSync() && sw.elapsed < const Duration(seconds: 30)) {
    await t.pump(const Duration(milliseconds: 200));
  }
  if (req.existsSync()) req.deleteSync();
}

/// Files under [dir], 0 when it is missing.
int _filesIn(String dir) {
  final d = Directory(dir);
  if (!d.existsSync()) return 0;
  return d.listSync(recursive: true).whereType<File>().length;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the Flutter app makes real-shaped data for the upgrade', (t) async {
    if (_invite.isEmpty || _nonce.isEmpty) {
      markTestSkipped('no ANTENNA_SEED_INVITE: run apps/antenna_ios_native/upgrade-m2a.py');
      return;
    }
    // The shipped app's own start (main_phone.dart): its folders and keys, the core in this process
    const platform = ChannelPhonePlatform();
    final paths = await platform.paths();
    _say('paths core=${paths.core} links=${paths.links} touchid=${paths.touchId}');
    // The app's folders of what it sends and keeps, exactly as main_phone.dart sets them on an iPhone
    final appDir = File(paths.core).parent.path;
    OutgoingStaging.instance = OutgoingStaging('$appDir/outgoing');
    SentFiles.instance = SentFiles('$appDir/sent-files');
    SentOrigins.instance = null;
    SentPreviews.instance = SentPreviews.forPhone(appDir);
    VoiceFolder.instance = VoiceFolder('${File(paths.links).parent.path}/voice')..adoptFolder('$appDir/voice');
    MediaShow.instance = const ChannelMediaShow(phone: true);
    final core = EmbeddedCore.bind(DynamicLibrary.process());
    final model = await startPhoneCore(
      EmbeddedHost(core, dataDir: paths.core, linksDir: paths.links),
      touchId: ChannelTouchId(paths.touchId),
    );
    await model.connect();
    expect(model.pinAvailable, isTrue, reason: 'the PIN needs the device secret from the keychain');
    expect(await model.initPin(_pin), isNull);
    _say('node made with a PIN');

    final join = model.daemon.open(
        JoinRequest(link: _invite, trust: 3, password: _pin, label: _peer, connectTimeoutMs: 120000));
    await join.result;
    _say('joined');

    final d = model.daemon;
    // The new link starts a moment after the join answers ("link is not running" until then)
    await _until(() async {
      try {
        await d.send(_peer, 'Before the upgrade, from the Flutter app $_nonce');
        return true;
      } on XControlException catch (e) {
        _say('send: ${e.code}');
        return false;
      }
    }, 'the first send', within: const Duration(minutes: 2));
    final link = (await d.contacts()).firstWhere((c) => c.label == _peer).linkId;
    // A photo as the composer sends one: staged (the app's copy in outgoing/), then Send; its preview is kept in
    // sent-previews/ for this side's bubble
    expect(File(_photo).existsSync(), isTrue, reason: 'the photo $_photo');
    final staged = await OutgoingStaging.instance!.stageFile(_photo);
    model.stageAttachment(link, staged);
    expect(await model.sendStaged(link), isTrue, reason: 'the photo sent');
    _say('photo sent');
    // A voice message as the recorder leaves one: the take in voice/rec/, then sendVoice moves it to voice/sent/
    expect(File(_voice).existsSync(), isTrue, reason: 'the voice message $_voice');
    final take = '${VoiceFolder.instance!.root}/rec/seed-$_nonce.m4a';
    Directory('${VoiceFolder.instance!.root}/rec').createSync(recursive: true);
    File(_voice).copySync(take);
    await model.sendVoice(link, take, durationMs: 3000, waveform: List.generate(40, (i) => (i * 7) % 32));
    _say('voice sent');
    // What a real phone keeps of what it sent, there before the upgrade
    await _until(() async => _filesIn('$appDir/sent-previews') > 0, 'the photo\'s preview in sent-previews');
    await _until(() async => _filesIn('${VoiceFolder.instance!.root}/sent') > 0, 'the voice message in voice/sent');
    _say('kept: sent-previews ${_filesIn('$appDir/sent-previews')}, voice/sent '
        '${_filesIn('${VoiceFolder.instance!.root}/sent')}, outgoing ${_filesIn('$appDir/outgoing')}');
    // The computer's answer (the driver sends it once it sees the phone's text)
    await _until(() async {
      final h = await d.history(_peer, limit: 50);
      return h.messages.any((m) => m.text.contains('Answer from the computer $_nonce'));
    }, 'the computer\'s answer');
    _say('answer received');

    // A setting the extension reads from the app group's defaults
    await ChannelPushHost().setPreview(NotifyPreview.values[1]);
    _say('notification preview: name only');

    // The chat list as the owner sees it, for the "before" screenshot
    runApp(phoneApp(model));
    await t.pump(const Duration(seconds: 2));
    await _shot(t, 'm2a-before-chats');
    // Time for the last deliveries and the history's checks before the app goes
    await Future<void>.delayed(const Duration(seconds: 5));
    _say('done');
  }, timeout: const Timeout(Duration(minutes: 15)));
}

// SPDX-License-Identifier: AGPL-3.0-only
// A phone in a real group call (D-210 on the phones, GROUP-CALLS-READY §9): the third member of
// `tools/groupcall-rig/rig.py --android` (an Android device or emulator) or `--ios` (an iPhone simulator, its camera
// a drawn pattern: ios_side.sh starts it with ANTENNA_SIM_CAMERA=1). The app as it ships takes part: a fresh node made
// through its screens joins Alice's invite, accepts the group, sets the same SFU as the others, and joins the call
// Alice starts through the app's own group call path (`GroupCallMixin`, `WebRtcGroupCallEngine`, the frame keys from
// the core in the app's process, the camera sending). Only the address the engine dials is the rig's: the SFU listens
// on the rig computer's loopback, reached through an SSH tunnel (and `adb reverse` from an Android device), as the
// other members reach it with `--sfu`.
// Every second the test reads how many frames of each participant's video it decoded (a frame decodes only after its
// cryptor decrypted it) and the group's epoch; at the end it prints its report in the Mac member's shape (rig.py
// checks it with the others' reports): `ANTENNA_LIVE: report {…}`, then `ANTENNA_LIVE: done`.
//
// The driver (tools/groupcall-rig/android_side.sh or ios_side.sh) writes the settings file before the start and puts
// the invite (`link`), the code the invite shows (`code`) and the SFU's secret (`sfu-secret`) next to it as the rig
// gives them.
//   flutter build apk --debug --target-platform android-arm64 -t integration_test/group_call_live_test.dart \
//     --dart-define=ANTENNA_LIVE_CONFIG=/data/user/0/com.stillbyte.antenna/files/live/live.json
// Without the define (or that file) the test is skipped.
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:antenna_desktop/host/embedded_host.dart';
import 'package:antenna_desktop/host/group_call_webrtc.dart';
import 'package:antenna_desktop/phone/main_phone.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/group_call.dart';
import 'package:antenna_desktop/ui/pairing/pairing_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// The settings file: `{"dir": <folder of the rig's files>, "sfu": "ws://127.0.0.1:<port>", "seconds": N, "name": …}`
/// (`name`, the member's name in the rig's report: `android` when absent).
const _configFile = String.fromEnvironment('ANTENNA_LIVE_CONFIG');

Map<String, Object?> _readConfig() {
  if (_configFile.isEmpty) return const {};
  try {
    final j = jsonDecode(File(_configFile).readAsStringSync());
    return j is Map<String, Object?> ? j : const {};
  } on Object {
    return const {};
  }
}

const _password = 'password-of-the-phone-123';

/// The SFU's settings every member of the rig's group sets (rig.py: `group call-server`).
const _sfuUrl = 'wss://sfu.example.com';
const _sfuKey = 'APIrig';

void _say(String what) => debugPrint('ANTENNA_LIVE: $what');

Future<void> _until(WidgetTester t, bool Function() cond, String what,
    {Duration timeout = const Duration(seconds: 120)}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) fail('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pump();
  await _until(t, () => f.hitTestable().evaluate().isNotEmpty, 'a tappable ${f.describeMatch(Plurality.one)}',
      timeout: const Duration(seconds: 20));
  await t.tap(f);
  await t.pump();
}

Future<void> _type(WidgetTester t, Finder f, String text) async {
  await t.ensureVisible(f);
  await t.enterText(f, text);
  await t.pump();
}

/// A file the driver puts in [dir] (written whole, then renamed), as text.
Future<String> _file(WidgetTester t, String dir, String name, {Duration timeout = const Duration(minutes: 10)}) async {
  final f = File('$dir/$name');
  final sw = Stopwatch()..start();
  while (true) {
    if (f.existsSync()) {
      final s = f.readAsStringSync().trim();
      if (s.isNotEmpty) return s;
    }
    if (sw.elapsed > timeout) fail('no $name');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

/// The app's own engine, dialling the rig's SFU instead of the address the call names (as `--sfu` does for the
/// other members). Everything else, the cryptor and its keys included, is the engine's.
final class _RigSfu implements GroupCallEngine {
  _RigSfu(this.url);
  final String url;
  final inner = WebRtcGroupCallEngine();
  @override
  Future<GroupCallMedia> connect(GroupCallConnect c) => inner.connect(GroupCallConnect(
      sfu: url, token: c.token, identity: c.identity, iceServers: c.iceServers, video: c.video));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final config = _readConfig();
  final dir = config['dir'] as String? ?? '';
  final sfu = config['sfu'] as String? ?? '';
  final seconds = (config['seconds'] as num?)?.toInt() ?? 60;
  final skip = dir.isEmpty || sfu.isEmpty
      ? 'run through tools/groupcall-rig/rig.py --android or --ios (needs the settings file, ANTENNA_LIVE_CONFIG)'
      : !Platform.isAndroid && !Platform.isIOS
          ? 'the group call member runs on a phone'
          : null;

  testWidgets('a phone in a group call: it decodes the others and they decrypt it, across a removal',
      (t) async {
    final root = Directory.systemTemp.createTempSync('antenna-group-call-');
    final host = EmbeddedHost(
      EmbeddedCore.bind(Platform.isAndroid ? DynamicLibrary.open('libantenna_mobile.so') : DynamicLibrary.process()),
      dataDir: '${root.path}/core',
      linksDir: '${root.path}/links',
      relay: 'n0',
    );
    final model = await startPhoneCore(host);
    model.groupCallEngine = _RigSfu(sfu);
    final started = Stopwatch()..start();
    int ms() => started.elapsedMilliseconds;
    final report = <String, Object?>{
      'name': config['name'] as String? ?? 'android',
      'cryptor': 'libwebrtc FrameCryptor (WebRTC SDK, ${Platform.isIOS ? 'iOS' : 'Android'})',
      'epochs': <int>[],
      'epoch_at_ms': <int>[],
      'senders': <String, Map<String, Object?>>{},
      'errors': <String>[],
    };
    try {
      await t.pumpWidget(phoneApp(model));
      unawaited(model.connect());

      // A first launch with a password (as call_live_test.dart)
      await _until(
          t,
          () =>
              find.byKey(const Key('setup-use-password')).evaluate().isNotEmpty ||
              find.byKey(const Key('password2')).evaluate().isNotEmpty,
          'the gate offers a new node');
      if (find.byKey(const Key('password2')).evaluate().isEmpty) {
        await _tap(t, find.byKey(const Key('setup-use-password')));
        await _until(t, () => find.byKey(const Key('password2')).evaluate().isNotEmpty, 'the password form');
      }
      await _type(t, find.byKey(const Key('password')), _password);
      await _type(t, find.byKey(const Key('password2')), _password);
      await _tap(t, find.byKey(const Key('submit')));
      await _until(
          t,
          () =>
              find.byKey(const Key('phone-add-contact')).evaluate().isNotEmpty ||
              find.byKey(const Key('setup-faceid-later')).evaluate().isNotEmpty ||
              find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty,
          'past the password',
          timeout: const Duration(minutes: 3));
      if (find.byKey(const Key('setup-faceid-later')).evaluate().isNotEmpty) {
        await _tap(t, find.byKey(const Key('setup-faceid-later')));
        await _until(t, () => find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty, 'the profile step');
      }
      if (find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty) {
        await _type(t, find.byKey(const Key('profile-name')), 'Phone');
        await _tap(t, find.byKey(const Key('profile-setup-done')));
      }
      await _until(t, () => find.byKey(const Key('phone-add-contact')).evaluate().isNotEmpty, 'the chats tab',
          timeout: const Duration(minutes: 3));
      _say('node created');

      // Alice's invite, as a person pastes it
      final invite = await _file(t, dir, 'link');
      await _tap(t, find.byKey(const Key('phone-add-contact')));
      await _until(
          t,
          () =>
              find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty ||
              find.byKey(const Key('phone-paste-link')).evaluate().isNotEmpty,
          'the add page');
      final page = find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty;
      await _tap(t, find.byKey(Key(page ? 'add-paste-link' : 'phone-paste-link')));
      await _until(t, () => find.byKey(const Key('join-link')).evaluate().isNotEmpty, 'the join form');
      await _type(t, find.byKey(const Key('join-link')), invite);
      await _type(t, find.byKey(const Key('join-label')), 'alice');
      if (find.byKey(const Key('trust-3')).evaluate().isNotEmpty) await _tap(t, find.byKey(const Key('trust-3')));
      if (find.byKey(const Key('owner-password')).evaluate().isNotEmpty) {
        await _type(t, find.byKey(const Key('owner-password')), _password);
      }
      await _tap(t, find.byKey(const Key('join-start')));
      await _until(
          t,
          () =>
              find.byKey(const Key('sas-input')).evaluate().isNotEmpty ||
              find.byType(LinkedSummary).evaluate().isNotEmpty,
          'the code entry or linked',
          timeout: const Duration(minutes: 3));
      if (find.byKey(const Key('sas-input')).evaluate().isNotEmpty) {
        _say('code asked');
        await _type(t, find.byKey(const Key('sas-input')), await _file(t, dir, 'code'));
        await _tap(t, find.byKey(const Key('sas-submit')));
      }
      await _until(t, () => find.byType(LinkedSummary).evaluate().isNotEmpty, 'linked',
          timeout: const Duration(minutes: 3));
      _say('paired');

      // The group: Alice's invitation, accepted; then the SFU every member sets
      String? invited;
      final waited = Stopwatch()..start();
      while (invited == null) {
        if (waited.elapsed > const Duration(minutes: 5)) fail('no group invitation');
        for (final g in await model.daemon.groupList()) {
          if (g.name == 'Rig' && g.status == GroupStatus.invited) invited = g.groupId;
        }
        if (invited == null) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await t.pump();
        }
      }
      final gid = invited;
      await model.daemon.groupAccept(gid);
      _say('in the group');
      final secret = await _file(t, dir, 'sfu-secret');
      await model.daemon.groupCallSfu(url: _sfuUrl, key: _sfuKey, secret: secret);
      await model.refreshGroupCallSfu();
      expect(model.groupCallsAvailable, isTrue, reason: 'WebRTC, the core in this process and the SFU');
      _say('joined');

      // Alice starts the call once every node is set up: this phone joins it through the app's own path
      await _until(t, () => model.runningGroupCalls[gid] != null, 'the call', timeout: const Duration(minutes: 10));
      final callId = model.runningGroupCalls[gid]!.callId;
      final joinAt = ms();
      await model.joinGroupCall(gid, callId, video: true);
      await _until(t, () => model.groupCall?.stage == GroupCallStage.live || model.groupCall?.stage == GroupCallStage.ended,
          'live in the call', timeout: const Duration(minutes: 2));
      final s = model.groupCall!;
      if (s.stage != GroupCallStage.live) fail('the call ended: ${s.end}');
      report['identity'] = s.identity;
      report['join_ms'] = ms() - joinAt;
      _say('live in the call as ${s.identity}');

      // Every second: the epoch, and each participant's decoded frames
      final senders = report['senders']! as Map<String, Map<String, Object?>>;
      var epoch = s.epoch;
      (report['epochs']! as List<int>).add(epoch ?? -1);
      var epochAt = 0;
      final end = ms() + seconds * 1000;
      while (ms() < end && s.stage == GroupCallStage.live) {
        await Future<void>.delayed(const Duration(seconds: 1));
        await t.pump();
        if (s.epoch != epoch) {
          epoch = s.epoch;
          epochAt = ms();
          (report['epochs']! as List<int>).add(epoch ?? -1);
          (report['epoch_at_ms']! as List<int>).add(epochAt);
          _say('epoch $epoch');
        }
        final media = s.media;
        if (media is! WebRtcGroupCall) continue;
        for (final MapEntry(key: who, value: decoded) in (await media.decodedFrames()).entries) {
          final st = senders[who] ??=
              {'decoded': 0, 'first_decoded_ms': 0, 'decoded_at_epoch_event': -1, 'first_decoded_after_epoch_ms': 0};
          final before = st['decoded']! as int;
          if (decoded > 0 && st['first_decoded_ms'] == 0) st['first_decoded_ms'] = ms() - joinAt;
          if (epochAt > 0 && (st['decoded_at_epoch_event']! as int) < 0) st['decoded_at_epoch_event'] = before;
          if (epochAt > 0 && ms() - epochAt >= 3000 && !st.containsKey('decoded_3s_after_epoch')) {
            st['decoded_3s_after_epoch'] = decoded;
          }
          if (epochAt > 0 && st['first_decoded_after_epoch_ms'] == 0 && decoded > (st['decoded_at_epoch_event']! as int)) {
            st['first_decoded_after_epoch_ms'] = ms() - epochAt;
          }
          if (decoded > before) st['decoded'] = decoded;
        }
      }
      if (s.stage != GroupCallStage.live) (report['errors']! as List<String>).add('ended early: ${s.end}');
      await model.leaveGroupCall();
    } on Object catch (e) {
      (report['errors']! as List<String>).add('$e');
      rethrow;
    } finally {
      _say('report ${jsonEncode(report)}');
    }
    _say('done');
  }, skip: skip != null, timeout: const Timeout(Duration(minutes: 40)));
}

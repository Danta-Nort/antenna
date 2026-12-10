// SPDX-License-Identifier: AGPL-3.0-only
// A call from the phone app, live (D-157, CALLS.md §8 C2/C3): a fresh node joins a computer's invite at level 3, then
// the phone calls it with the chat's call button. The computer is a real `antennad` driven by
// `integration_test/live_peer.py --call`, answered by `calls-check peer` (a headless WebRTC peer on the computer's
// node). The phone takes relay candidates only (ANTENNA_LIVE_RELAY, a relay grant as a private build carries it), so
// the call must cross the relay: the test passes only when the path is up, the chosen candidate is `relay`, audio
// packets arrive for the whole hold and the call ends cleanly.
//
// On an iPhone simulator on a Mac against a node on a server:
//   python3 integration_test/live_peer.py --mac --call
// On an Android emulator (calls on Android): the test APK is built before the invite exists, so the invite, the code
// file and the relay come in a file the driver pushes to the device (`android/live-emu.sh`, ANTENNA_LIVE_CONFIG):
//   python3 integration_test/live_peer.py --android --call --apk <test APK> --calls-check <calls-check binary>
// Without the defines (or that file) the test is skipped.
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:antenna_desktop/host/embedded_host.dart';
import 'package:antenna_desktop/host/webrtc_call.dart';
import 'package:antenna_desktop/phone/main_phone.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/ui/pairing/join_dialog.dart';
import 'package:antenna_desktop/ui/pairing/pairing_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// A JSON file on the device with `invite`, `code_file` and `relay` (Android: written by the driver after the build);
/// its values take the place of the defines below.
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

final _config = _readConfig();

String _setting(String key, String define) => _config[key] is String ? _config[key]! as String : define;

final _invite = _setting('invite', const String.fromEnvironment('ANTENNA_LIVE_INVITE'));
final _codeFile = _setting('code_file', const String.fromEnvironment('ANTENNA_LIVE_CODE_FILE'));

/// The relay grant, `id|url,url|secret`, as a private build carries it.
final _relay = _setting('relay', const String.fromEnvironment('ANTENNA_CALL_RELAY'));

/// How long the call is held once connected.
const _holdSeconds = int.fromEnvironment('ANTENNA_LIVE_CALL_SECONDS', defaultValue: 20);

const _peerLabel = 'server';
const _password = 'password-of-the-phone-123';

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

void _say(String what) => debugPrint('ANTENNA_LIVE: $what');

Future<String> _readCode(WidgetTester t) async {
  final f = File(_codeFile);
  final sw = Stopwatch()..start();
  while (true) {
    if (f.existsSync()) {
      final s = f.readAsStringSync().trim();
      if (s.isNotEmpty) return s;
    }
    if (sw.elapsed > const Duration(minutes: 3)) fail('no code in $_codeFile');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = _invite.isEmpty || _codeFile.isEmpty || _relay.isEmpty
      ? 'run through integration_test/live_peer.py --call (needs ANTENNA_LIVE_INVITE, _CODE_FILE, ANTENNA_CALL_RELAY)'
      : !Platform.isIOS && !Platform.isAndroid
          ? 'the call test runs on an iPhone simulator or an Android emulator'
          : null;

  testWidgets('the phone calls a computer through the relay; audio flows both ways', (t) async {
    final root = Directory.systemTemp.createTempSync('antenna-call-');
    final host = EmbeddedHost(
      // iOS links the core into the app; the Android APK carries it as a library (android/build-core.sh)
      EmbeddedCore.bind(Platform.isAndroid ? DynamicLibrary.open('libantenna_mobile.so') : DynamicLibrary.process()),
      dataDir: '${root.path}/core',
      linksDir: '${root.path}/links',
      relay: 'n0',
    );
    final model = await startPhoneCore(host);
    final engine = WebRtcEngine(forceRelay: true);
    model
      ..callEngine = engine
      ..builtInCallRelay = _relay;
    try {
      await t.pumpWidget(phoneApp(model));
      unawaited(model.connect());

      // A phone's first launch (D-170): the welcome offers a PIN; the test keeps a password (no PIN pad to drive),
      // then passes the Face ID offer and the profile step when they come.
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

      await _tap(t, find.byKey(const Key('phone-add-contact')));
      // "Add contact" is a page when the core adds by @name, QR or link (D-171), the old sheet otherwise; pasting with
      // nothing on the clipboard opens the join form empty.
      await _until(
          t,
          () =>
              find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty ||
              find.byKey(const Key('phone-paste-link')).evaluate().isNotEmpty,
          'the add page');
      final page = find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty;
      await _tap(t, find.byKey(Key(page ? 'add-paste-link' : 'phone-paste-link')));
      await _until(t, () => find.byKey(const Key('join-link')).evaluate().isNotEmpty, 'the join form');
      await _type(t, find.byKey(const Key('join-link')), _invite);
      await _type(t, find.byKey(const Key('join-label')), _peerLabel);
      // The trust picker and the password show only on some forms of the join page, as in phone_live_test.dart
      if (find.byKey(const Key('trust-3')).evaluate().isNotEmpty) await _tap(t, find.byKey(const Key('trust-3')));
      if (find.byKey(const Key('owner-password')).evaluate().isNotEmpty) {
        await _type(t, find.byKey(const Key('owner-password')), _password);
      }
      await _tap(t, find.byKey(const Key('join-start')));
      // A link adds the computer at once, its code compared later in the chat; an app that still asks for the code
      // the computer shows gets it from the driver (as in phone_live_test.dart)
      await _until(
          t,
          () =>
              find.byKey(const Key('sas-input')).evaluate().isNotEmpty ||
              find.byType(LinkedSummary).evaluate().isNotEmpty,
          'the code entry or linked',
          timeout: const Duration(minutes: 3));
      if (find.byKey(const Key('sas-input')).evaluate().isNotEmpty) {
        _say('code asked');
        await _type(t, find.byKey(const Key('sas-input')), await _readCode(t));
        await _tap(t, find.byKey(const Key('sas-submit')));
      }
      await _until(t, () => find.byType(LinkedSummary).evaluate().isNotEmpty, 'linked',
          timeout: const Duration(minutes: 3));
      _say('linked');
      await _tap(t, find.descendant(of: find.byType(JoinDialog), matching: find.byType(FilledButton)));
      await _until(t, () => find.byType(JoinDialog).evaluate().isEmpty, 'the join dialog closed');

      // The relay the build carries is an own relay of this node now.
      await model.refreshCalls();
      final grants = await model.daemon.relayGrants();
      _say('relays: ${grants.own.map((g) => g.id).join(', ')}');
      expect(grants.own, isNotEmpty, reason: 'the build\'s relay was added');

      // The phone opens the new contact's chat by itself after adding it; otherwise the chat list's row opens it
      await _until(
          t,
          () =>
              find.byKey(const Key('composer')).evaluate().isNotEmpty || find.text(_peerLabel).evaluate().isNotEmpty,
          'the computer in the chat list or its chat');
      await Future<void>.delayed(const Duration(seconds: 1));
      await t.pump();
      if (find.byKey(const Key('composer')).evaluate().isEmpty) await _tap(t, find.text(_peerLabel).first);
      await _until(t, () => find.byKey(const Key('chat-call-voice')).evaluate().isNotEmpty, 'the call button');
      final placed = Stopwatch()..start();
      await _tap(t, find.byKey(const Key('chat-call-voice')));
      _say('calling');
      // The simulator's microphone is the Mac's: muted before the path is up, so no sound of the room leaves it (the
      // test checks what arrives here; a muted track still sends its silence).
      await _until(t, () => model.activeCall?.peer != null || model.activeCall?.over == true, 'the call opened');
      // Straight on the WebRTC peer, not through the system's call screen: no CallKit transaction while the call is
      // still being set up.
      await model.activeCall!.peer!.setMuted(true);
      await _until(t, () => model.activeCall?.stage == CallStage.connected || model.activeCall?.over == true,
          'connected', timeout: const Duration(seconds: 60));
      expect(model.activeCall!.stage, CallStage.connected, reason: 'ended: ${model.activeCall!.endReason}');
      _say('connected in ${placed.elapsedMilliseconds} ms');
      final peer = model.activeCall!.peer! as WebRtcPeer;
      expect(await peer.pathType(), 'relay', reason: 'relay candidates only: the call must cross the relay');

      final before = (await peer.receivedPackets())['audio'] ?? 0;
      for (var i = 0; i < _holdSeconds; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        await t.pump();
        expect(model.activeCall?.stage, CallStage.connected, reason: 'the call held');
      }
      final after = (await peer.receivedPackets())['audio'] ?? 0;
      _say('audio packets received: ${after - before} in $_holdSeconds s');
      _say('audio packets sent (muted): ${(await peer.sentPackets())['audio'] ?? 0}');
      // Opus at 20 ms frames is 50 packets a second; allow for loss and a slow start.
      expect(after - before, greaterThan(_holdSeconds * 40));

      await _tap(t, find.byKey(const Key('call-hangup')));
      await _until(t, () => model.activeCall == null, 'the call screen closed');
      _say('ended');
      // android/live-emu.sh passes on this line
      _say('done');
    } finally {
      await model.clearCalls();
      model.dispose();
      await host.stop();
      root.deleteSync(recursive: true);
    }
  }, skip: skip != null, timeout: const Timeout(Duration(minutes: 10)));
}

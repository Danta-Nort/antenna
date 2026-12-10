// SPDX-License-Identifier: AGPL-3.0-only
// The phone's conversation, as Signal's (the owner, 2026-12-01): one bar with back, the picture and the FULL name in
// a capsule ("online" under it, nothing about verification or the queue), and one capsule with video and voice; the
// name opens the contact's page, where the media, the wake and the chat's options moved. The input bar: + on the
// left, and on the right Send only when there is something to send, the camera and the microphone otherwise.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

/// Calls are available; nothing here starts one.
final class _Engine implements CallEngine {
  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) =>
      throw UnimplementedError();
}

/// A person with a long name, two messages waiting in the queue, online.
final _amira = contact('Amira Haddad', 61, trust: 3, outbox: 2, presence: 'online');

Future<AppModel> _open(WidgetTester t) async {
  final d = FakeDaemon(contacts: [_amira, ...demoContacts()], history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..callEngine = _Engine();
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(Key('contact-${_amira.label}')));
  await t.pumpAndSettle();
  return m;
}

Finder _key(String k) => find.byKey(Key(k));

void main() {
  testWidgets('one bar: back, the full name in its capsule, and only video and voice', (t) async {
    await _open(t);
    final title = _key('chat-header-title');
    expect(title, findsOneWidget);
    expect(t.widget<Text>(title).data, 'Amira Haddad');
    expect(t.renderObject<RenderParagraph>(title).didExceedMaxLines, isFalse, reason: 'the whole name, not "Ami…"');
    expect(find.text('online'), findsOneWidget);
    // On the right: one capsule with exactly two actions
    final capsule = _key('chat-call-capsule');
    expect(find.descendant(of: capsule, matching: find.byType(IconButton)), findsNWidgets(2));
    expect(_key('chat-call-video'), findsOneWidget);
    expect(_key('chat-call-voice'), findsOneWidget);
    final bar = find.byType(AppBar);
    // Back, and the two calls: no other button in the bar
    expect(find.descendant(of: bar, matching: find.byType(IconButton)), findsNWidgets(3));
    expect(find.byType(BackButton), findsOneWidget);
    for (final gone in ['chat-media', 'chat-wake', 'card-toggle']) {
      expect(_key(gone), findsNothing, reason: '$gone moved to the contact\'s page');
    }
    expect(find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('chat-menu-')), findsNothing);
    expect(find.textContaining('queued'), findsNothing, reason: 'a waiting message shows its own clock');
    // One bar only: the conversation draws no header of its own under it
    expect(find.descendant(of: bar, matching: _key('chat-header-name')), findsOneWidget);
    expect(_key('chat-header-name'), findsOneWidget);
  });

  testWidgets('the name opens the contact\'s page, with the media and the chat\'s options', (t) async {
    await _open(t);
    await t.tap(_key('chat-header-name'));
    await t.pumpAndSettle();
    expect(_key('contact-card-page'), findsOneWidget);
    expect(_key('card-media'), findsOneWidget);
    expect(_key('card-notifications'), findsOneWidget);
    await t.tap(_key('card-close'));
    await t.pumpAndSettle();
    expect(_key('chat-header-title'), findsOneWidget);
  });

  testWidgets('the input bar: camera and microphone when empty, Send when there is text', (t) async {
    final cameraBefore = PhoneComposerExtras.camera;
    final voiceBefore = PhoneComposerExtras.voice;
    final folderBefore = VoiceFolder.instance;
    final dir = Directory.systemTemp.createTempSync('voice-bar-');
    PhoneComposerExtras.camera = (_) async {};
    PhoneComposerExtras.voice = FakeVoiceNotes();
    VoiceFolder.instance = VoiceFolder(dir.path);
    addTearDown(() {
      PhoneComposerExtras.camera = cameraBefore;
      PhoneComposerExtras.voice = voiceBefore;
      VoiceFolder.instance = folderBefore;
      dir.deleteSync(recursive: true);
    });
    await _open(t);
    expect(_key('attach'), findsOneWidget);
    expect(find.descendant(of: _key('attach'), matching: find.byIcon(Icons.add_rounded)), findsOneWidget);
    expect(_key('composer-camera'), findsOneWidget);
    expect(_key('composer-mic'), findsOneWidget);
    expect(_key('send'), findsNothing);
    await t.enterText(_key('composer'), 'hi');
    await t.pump();
    expect(_key('send'), findsOneWidget);
    expect(_key('composer-camera'), findsNothing);
    expect(_key('composer-mic'), findsNothing);
    await t.enterText(_key('composer'), '');
    await t.pump();
    expect(_key('send'), findsNothing);
    expect(_key('composer-mic'), findsOneWidget);
  });

  testWidgets('a build without camera and voice messages offers neither, and Send still comes with text', (t) async {
    await _open(t);
    expect(_key('composer-camera'), findsNothing);
    expect(_key('composer-mic'), findsNothing);
    await t.enterText(_key('composer'), 'hi');
    await t.pump();
    expect(_key('send'), findsOneWidget);
  });

  testWidgets('+ offers File beside Photos; a picked file opens the send review (T-29)', (t) async {
    final fileBefore = PhoneComposerExtras.file;
    final stagingBefore = OutgoingStaging.instance;
    // The picked copy is sent as it is (the phone's picker already made the app's own copy)
    OutgoingStaging.instance = null;
    final dir = Directory.systemTemp.createTempSync('plus-file-');
    final pdf = File('${dir.path}/contract.pdf')..writeAsStringSync('%PDF-1.7');
    var asked = 0;
    // As main_phone wires it: the Files picker's copy goes into the open chat's composer
    PhoneComposerExtras.file = (context) => pickAndAttachWith(context, () async {
          asked++;
          return pdf.path;
        });
    addTearDown(() {
      PhoneComposerExtras.file = fileBefore;
      OutgoingStaging.instance = stagingBefore;
      dir.deleteSync(recursive: true);
    });
    final m = await _open(t);
    await t.tap(_key('attach'));
    await t.pumpAndSettle();
    expect(_key('composer-plus-photos'), findsOneWidget);
    expect(_key('composer-plus-file'), findsOneWidget);
    await t.tap(_key('composer-plus-file'));
    await t.pumpAndSettle();
    expect(asked, 1, reason: 'the Files picker opened');
    expect(m.staged.values.expand((l) => l), isEmpty, reason: 'nothing waits in the composer');
    final review = t.widget<SendReviewPage>(find.byType(SendReviewPage)).review;
    expect(review.items.map((i) => i.name), ['contract.pdf'], reason: 'ready to send from the review');
  });
}

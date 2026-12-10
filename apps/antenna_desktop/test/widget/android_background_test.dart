// SPDX-License-Identifier: AGPL-3.0-only
// Android without Google (D-168): reading the mailboxes while the app is away, and what the notifications then say.
// - A background read (MailboxWorker → `backgroundRead`) reads at once with an unlocked core; with a locked one it runs
//   the core's extension path when the phone's device key is known, and its notices become notifications grouped by
//   the core's thread, with no chat to open or answer; without the key a locked node waits for the person.
// - The phone's notifications say who wrote and what as the iPhone's do (D-164): the name and the message for contacts
//   at level 3 and above as far as Settings → Notifications show allows; the name only below level 3; nothing at all
//   when the owner chose so. The window keeps "New message in …" with no text.
// - UnifiedPush endpoints reach the model with their Web Push keys.

import 'dart:async';

import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/l10n/app_localizations.dart';
import 'package:antenna_desktop/phone/android_calls.dart';
import 'package:antenna_desktop/phone/android_phone.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/mailbox.dart' show defaultMailboxServer;
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/home/chat_menu.dart';
import 'package:flutter/material.dart' show Locale;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

const _channel = MethodChannel('antenna/android');

final class _Push implements PushHost, NotifyPreviewHost {
  NotifyPreview value = NotifyPreview.content;
  final _events = StreamController<PushEvent>.broadcast();
  int registers = 0;

  @override
  Future<void> register() async => registers++;

  @override
  Stream<PushEvent> get events => _events.stream;

  @override
  Future<NotifyPreview?> preview() async => value;

  @override
  Future<void> setPreview(NotifyPreview p) async => value = p;
}

AppLocalizations _en() => phoneLocalizations(const Locale('en'), android: true);

final class _Calls {
  final calls = <MethodCall>[];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (c) async {
      calls.add(c);
      return c.method == 'stayConnected' ? true : null;
    });
    addTearDown(() =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null));
  }

  List<Map<Object?, Object?>> notified() =>
      [for (final c in calls) if (c.method == 'notify') (c.arguments as Map).cast<Object?, Object?>()];
}

Future<(AppModel, FakeDaemon, _Push)> _model({NotifyPreview preview = NotifyPreview.content}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..mailboxEnabled = true
    ..mailboxServers = [defaultMailboxServer];
  final push = _Push()..value = preview;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..mailboxOnByDefault = true
    ..attachPush(push);
  await m.connect();
  await pumpEventQueue();
  return (m, d, push);
}

const _report = BackgroundReport(outcome: 'done', fetched: 3, notices: [
  BackgroundNotice(title: 'Emily', kind: 'text', text: 'Dinner at seven?', thread: '0011223344556677'),
  BackgroundNotice(title: 'Emily', kind: 'video', thread: '0011223344556677'),
  BackgroundNotice(),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an unlocked core reads its mailboxes at once; no extension run', () async {
    final (m, d, _) = await _model();
    // The phone's own way in: a password unlock opens the owner session the read needs.
    await m.lock();
    expect(await m.unlock(d.password), isNull);
    await pumpEventQueue();
    final c = _Calls()..install();
    var runs = 0;
    final p = AndroidPhone(m, _en, locked: (_) async {
      runs++;
      return _report;
    });
    await p.attach();
    expect(await p.backgroundRead(), isTrue);
    expect(d.calls.where((x) => x == 'mailbox_fetch'), hasLength(1));
    expect(runs, 0);
    expect(c.notified(), isEmpty, reason: 'the read messages notify as any other, through the model');
  });

  test('a locked core runs the extension path, and its notices become notifications by thread', () async {
    final (m, d, _) = await _model(preview: NotifyPreview.name);
    await m.lock();
    final c = _Calls()..install();
    final asked = <int>[];
    final p = AndroidPhone(m, _en, locked: (preview) async {
      asked.add(preview);
      return _report;
    });
    await p.attach();
    expect(await p.backgroundRead(), isTrue);
    expect(asked, [NotifyPreview.name.index], reason: "the owner's choice goes to the core, which applies it");
    expect(d.calls.where((x) => x == 'mailbox_fetch'), isEmpty, reason: 'a locked core cannot fetch');
    final n = c.notified();
    expect(n, hasLength(3));
    expect([n[0]['title'], n[0]['body'], n[0]['thread'], n[0]['link']], ['Emily', 'Dinner at seven?', '0011223344556677', null]);
    expect(n[1]['body'], 'Video');
    expect([n[2]['title'], n[2]['body']], ['Antenna', 'New message'], reason: 'nothing more may be shown');
    // Ready is said once the Dart side listens, so reads asked for while the engine started are answered.
    expect(c.calls.map((x) => x.method), containsAllInOrder(['strings', 'ready']));
  });

  test('without the device key a locked node waits for the person: nothing runs, nothing is shown', () async {
    final (m, _, _) = await _model();
    await m.lock();
    final c = _Calls()..install();
    final p = AndroidPhone(m, _en);
    await p.attach();
    expect(await p.backgroundRead(), isFalse);
    expect(c.notified(), isEmpty);
  });

  test('a run the core could not do, or that found the folder busy, is not a success', () async {
    final (m, _, _) = await _model();
    await m.lock();
    _Calls().install();
    expect(await AndroidPhone(m, _en, locked: (_) async => null).backgroundRead(), isFalse);
    expect(await AndroidPhone(m, _en, locked: (_) async => const BackgroundReport(outcome: 'busy')).backgroundRead(),
        isFalse);
  });

  group('what a phone notification says (D-164)', () {
    late AppModel m;
    setUp(() async => (m, _, _) = await _model());
    final l = _en();
    ChatNotice text(String link) => ChatNotice(link, ThreadKey.person, kind: 'text', text: 'Dinner at seven?');

    test('level 2 and above (every accepted contact, D-184): the name and the message', () {
      final c = demoContacts().firstWhere((c) => c.trust == 2);
      final (title, body) = phoneMessageNotification(l, m, c, text(c.linkId), NotifyPreview.content);
      expect(title, contains(c.label.split(' ').first));
      expect(body, 'Dinner at seven?');
    });

    test('below level 2: the name only, never the text', () {
      final c = demoContacts().firstWhere((c) => c.trust < 2);
      final (_, body) = phoneMessageNotification(l, m, c, text(c.linkId), NotifyPreview.content);
      expect(body, 'New message');
    });

    test("the owner's choice: the name only, or nothing", () {
      final c = demoContacts().firstWhere((c) => c.trust >= 3);
      expect(phoneMessageNotification(l, m, c, text(c.linkId), NotifyPreview.name).$2, 'New message');
      expect(phoneMessageNotification(l, m, c, text(c.linkId), NotifyPreview.nothing), ('Antenna', 'New message'));
    });

    test("a file says its kind as the chat list's row does: a photo, a video, a voice message, else its name", () {
      expect(noticeGlance(l, 'file', 'IMG_0001.HEIC'), 'Photo');
      expect(noticeGlance(l, 'file', 'IMG_0002.mov'), 'Video');
      expect(noticeGlance(l, 'file', 'voice-20261203-124446.m4a'), 'Voice message');
      // A file by its title, never its format (D-220)
      expect(noticeGlance(l, 'file', 'contract.pdf'), 'File contract');
      expect(noticeGlance(l, 'request', 'contract.pdf'), 'Asks for a file');
      expect(noticeGlance(l, 'text', '   '), 'New message');
    });
  });

  test("the window's notifications keep the chat's name only", () async {
    final (m, _, _) = await _model();
    final c = demoContacts().firstWhere((c) => c.trust >= 3);
    final (title, body) = messageNotification(_en(), m, c, ThreadKey.person);
    expect(title, 'Antenna');
    expect(body, isNot(contains('Dinner')));
  });

  test('a UnifiedPush endpoint comes with its Web Push keys; an APNs token without', () {
    final up = parsePushEvent({
      'kind': 'token',
      'token': 'https://push.example.com/upAbC',
      'platform': 'up',
      'app': 'com.stillbyte.antenna',
      'p256dh': 'BPub',
      'auth': 'QXV0aA',
    })! as PushToken;
    expect([up.platform, up.token, up.p256dh, up.auth], ['up', 'https://push.example.com/upAbC', 'BPub', 'QXV0aA']);
    final apns =
        parsePushEvent({'kind': 'token', 'token': 'ab01', 'platform': 'apns', 'app': 'com.example'})! as PushToken;
    expect([apns.p256dh, apns.auth], [null, null]);
  });

  test('an unlock registers the UnifiedPush endpoint with its keys, and its code follows', () async {
    final (m, d, push) = await _model();
    await m.lock();
    expect(await m.unlock(d.password), isNull);
    await pumpEventQueue();
    expect(push.registers, 1);
    push._events.add(const PushToken(
        token: 'https://push.example.com/upAbC', platform: 'up', app: 'com.stillbyte.antenna', p256dh: 'BPub', auth: 'QXV0aA'));
    await pumpEventQueue();
    expect(d.pushRegisters.single, ('up', 'https://push.example.com/upAbC', 'com.stillbyte.antenna'));
    expect([d.pushKeys.single?.p256dh, d.pushKeys.single?.auth], ['BPub', 'QXV0aA']);
    push._events.add(const PushCode('AAAAAAAAAAAAAAAAAAAAAA'));
    await pumpEventQueue();
    expect(d.pushCodes, ['AAAAAAAAAAAAAAAAAAAAAA']);
  });

  test('a call that still rings when a locked core reads it rings as a call, for a minute at most; a missed one is a '
      'notification; Accept answers once the app is unlocked and has the call', () async {
    final (m, _, _) = await _model();
    await m.lock();
    final c = _Calls()..install();
    const callsChannel = MethodChannel('antenna/calls');
    final ring = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(callsChannel, (x) async {
      ring.add(x);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(callsChannel, null));
    final system = AndroidCallSystem(_en);
    addTearDown(() => AndroidCallSystem.instance = null);
    final answered = <String>[];
    system.listen(onAnswer: answered.add, onEnd: (_) {}, onMute: (_, _) {}, onReset: () {});
    final id = 'c0' * 16;
    final p = AndroidPhone(m, _en, locked: (_) async => BackgroundReport(outcome: 'done', notices: [
          BackgroundNotice(title: 'Emily', kind: 'call', id: id, video: true, thread: '0011'),
          BackgroundNotice(title: 'Emily', kind: 'missed_call', id: 'd0' * 16, thread: '0011'),
        ]));
    await p.attach();
    expect(await p.backgroundRead(), isTrue);
    final r = ring.singleWhere((x) => x.method == 'incoming').arguments as Map;
    expect([r['id'], r['name'], r['video'], r['title'], r['timeoutMs']],
        [id, 'Emily', true, _en().callIncomingVideo, AndroidCallSystem.backgroundRingMs]);
    final n = c.notified();
    expect(n, hasLength(1), reason: 'only the missed call is a message notification');
    expect(n.single['body'], _en().callMissed);

    // Accept on the call notification, before the app is unlocked: the app answers when the call rings in it
    await messenger.handlePlatformMessage(
        'antenna/calls', const StandardMethodCodec().encodeMethodCall(MethodCall('answer', {'id': id})), (_) {});
    ring.clear();
    expect(await system.incoming(id, 'Emily', video: true), isFalse);
    await pumpEventQueue();
    expect(answered, [id, id], reason: 'once from the notification (unknown yet), once when the app had the call');
    expect(ring.map((x) => x.method), ['stopRinging'], reason: 'no second ring for a call already answered');
  });

  test("the core's report is read strictly; anything else is no report", () {
    final r = BackgroundReport.parse(
        '{"outcome":"done","fetched":2,"left":0,"notices":[{"title":"Emily","kind":"text","text":"hi","thread":"ab"},'
        '{"title":null,"kind":null,"text":null,"thread":null}]}')!;
    expect([r.outcome, r.fetched, r.notices.length, r.notices.first.text, r.notices.last.title], ['done', 2, 2, 'hi', null]);
    final call = BackgroundReport.parse('{"outcome":"done","notices":[{"title":"Emily","kind":"call",'
        '"id":"${'c0' * 16}","video":true,"thread":"ab"}]}')!;
    expect([call.notices.single.id, call.notices.single.video], ['c0' * 16, true]);
    expect(BackgroundReport.parse('not json'), isNull);
    expect(BackgroundReport.parse('{"fetched":1}'), isNull);
    expect(BackgroundReport.parse('[1,2]'), isNull);
  });

  test('the notification of a new message on Android carries the text through the model', () async {
    final (m, _, _) = await _model();
    final got = Completer<ChatNotice>();
    final sub = m.newMessages.listen(got.complete);
    addTearDown(sub.cancel);
    final c = demoContacts().firstWhere((c) => c.trust >= 3);
    m.handleEvent(MessageEvent(
      contact: c.label,
      linkId: c.linkId,
      message: HistoryItem.fromJson({
        'seq': 999, 'id': 'm-new-1', 'direction': 'in', 'kind': 'text', 'text': 'Dinner at seven?', 'ts': 1,
        'local_ms': 1, 'lamport': 99, 'status': 'delivered',
      }),
    ));
    final n = await got.future.timeout(const Duration(seconds: 2));
    expect([n.linkId, n.kind, n.text], [c.linkId, 'text', 'Dinner at seven?']);
  });
}

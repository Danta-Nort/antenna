// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake signal in the app (x-control/9, CONTROL §42, docs/proposals/CIRCLES.md, D-174): the picker
// is first on the phone's card and the trust levels wait under "Agents and files"; the computer's card has it next to
// the trust level; a request has none; one tap changes the level at once and a refusal puts it back. The Wake button
// shows only while the contact lets this side wake it; a short tap sends nothing, a full hold sends the chosen kind;
// the cooldown and the refusals are said in words; wakes in the history are lines, never bubbles. A wake that rings
// covers the app until one of its four buttons, each sending its own command; the wakes still ringing come back after
// an unlock. A blocked contact leaves the chat list (folded at its end), and a limited contact's message is counted
// without a notification.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/ring_alerts.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/closeness.dart';
import 'package:antenna_desktop/state/format.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/message_bubble.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

const _iphone = Size(390, 844);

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

/// Records what the app asked of the ring's sound and alerts.
final class _Alerts implements RingAlerts {
  final started = <String>[];
  final titles = <String>[];
  final stopped = <String>[];
  int prepared = 0;

  @override
  Future<void> start(
      {required String id, required String title, required String body, required String stop, bool sos = false}) async {
    started.add(id);
    titles.add(title);
  }

  @override
  Future<void> stop(String id) async => stopped.add(id);

  @override
  Future<RingPermission> prepare() async {
    prepared++;
    return RingPermission.allowed;
  }
}

/// A contact of a daemon with closeness: [level] and whether it lets this side wake it.
ContactInfo _person(FakeDaemon d, String label, int seq, {String? level = Closeness.normal, bool mayRing = false}) =>
    ContactInfo.fromJson({
      ...d.v9Contact(label, seq).raw,
      'closeness': ?level,
      if (mayRing) 'may_ring': true,
    });

const _anna = 'Anna Kowalski';
const _sam = 'Sam Okafor';
const _wakeId = 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';

Future<(AppModel, FakeDaemon, ContactInfo, ContactInfo, _Alerts)> _model(
    {bool phone = true,
    String annaLevel = Closeness.family,
    bool annaMayRing = true,
    DateTime Function()? clock,
    List<HistoryItem> annaHistory = const []}) async {
  final d = FakeDaemon(history: {})..protoVersion = contactsVersion;
  final anna = _person(d, _anna, 70, level: annaLevel, mayRing: annaMayRing);
  final sam = _person(d, _sam, 71);
  d.contactList = [anna, sam];
  d.historyMap[anna.linkId] = annaHistory;
  final alerts = _Alerts();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: clock ?? () => fixedNow)
    ..phone = phone
    ..ringAlerts = alerts;
  await m.connect();
  return (m, d, anna, sam, alerts);
}

Future<void> _phoneApp(WidgetTester t, AppModel m) async {
  t.view.physicalSize = _iphone;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _window(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(1440, 1000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 300));
}

/// The wake sheet from the contact's page.
Future<void> _openWake(WidgetTester t) async {
  await _tap(t, 'chat-header-name');
  await _tap(t, 'card-wake');
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await _scrollTo(t, f);
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

/// The phone card is a lazy list, and at the phone's text sizes (D-170) its lower rows are not built until scrolled to.
Future<void> _scrollTo(WidgetTester t, Finder f) async {
  final card = find.byKey(const Key('phone-card'));
  if (f.evaluate().isNotEmpty || card.evaluate().isEmpty) return;
  await t.scrollUntilVisible(f, 200, scrollable: find.descendant(of: card, matching: find.byType(Scrollable)));
}

RingInfo _ring({String kind = RingKind.wake, String id = _wakeId, required ContactInfo from}) => RingInfo(
    id: id,
    contact: from.label,
    linkId: from.linkId,
    kind: kind,
    ts: fixedNow.millisecondsSinceEpoch,
    receivedMs: fixedNow.millisecondsSinceEpoch);

HistoryItem _wakeItem(int seq, {required bool out, required String kind, bool? rang, String? answer}) =>
    HistoryItem.fromJson({
      'seq': seq,
      'id': hex(seq * 11),
      'direction': out ? 'out' : 'in',
      'kind': 'wake',
      'text': '',
      'ts': fixedNow.millisecondsSinceEpoch + seq,
      'local_ms': fixedNow.millisecondsSinceEpoch + seq,
      'lamport': seq,
      'status': out ? 'delivered' : 'received',
      'wake': {'kind': kind, 'rang': ?rang, 'answer': ?answer},
    });

void main() {
  group('the picker', () {
    testWidgets('the phone card: closeness first, the trust levels under "Agents and files"', (t) async {
      final (m, d, anna, _, alerts) = await _model(annaLevel: Closeness.normal, annaMayRing: false);
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _tap(t, 'chat-header-name');
      expect(find.byKey(const Key('phone-card')), findsOneWidget);
      for (final level in Closeness.all) {
        expect(find.byKey(Key('closeness-$level')), findsOneWidget, reason: level);
      }
      expect(find.text(en.closenessFamilyLine), findsOneWidget);
      expect(find.text(en.closenessBlockedLine), findsOneWidget);
      // The trust levels are not on the card itself any more, and the row says what is under it.
      expect(find.byKey(const Key('phone-level-2')), findsNothing);
      await _scrollTo(t, find.text(en.cardAgentsFiles));
      expect(find.text(en.cardAgentsFiles), findsOneWidget);
      // Closeness comes before Delete contact.
      final pickerY = t.getTopLeft(find.byKey(const Key('closeness'))).dy;
      expect(pickerY, lessThan(t.getTopLeft(find.byKey(const Key('card-delete'))).dy));
      await _tap(t, 'card-more');
      expect(find.byKey(const Key('phone-level-2')), findsOneWidget);
      // "Agents and files" is a page of its own now: back to the contact's page
      await t.tap(find.byType(BackButton).last);
      await t.pumpAndSettle();

      // One tap, no password, at once.
      await _tap(t, 'closeness-family');
      expect(find.byKey(const Key('owner-password')), findsNothing);
      expect(d.closenessRequests.whereType<ClosenessSetRequest>().single.level, Closeness.family);
      expect(d.calls, isNot(contains('trust')), reason: 'closeness never moves the trust level');
      expect(m.contactById(anna.linkId)!.closeness, Closeness.family);
      expect(m.contactById(anna.linkId)!.trust, anna.trust);
      expect(alerts.prepared, 1, reason: 'making someone Family asks once for alarms');
      expect(t.takeException(), isNull);
    });

    testWidgets('a refusal puts the level back and says why', (t) async {
      final (m, d, anna, _, _) = await _model(annaLevel: Closeness.normal, annaMayRing: false);
      d.closenessRefusal = const XControlException(XErrorCode.notFound, 'no such contact');
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _tap(t, 'chat-header-name');
      await _tap(t, 'closeness-blocked');
      expect(m.contactById(anna.linkId)!.closeness, Closeness.normal);
      expect(find.text(en.errNotFound), findsOneWidget);
    });

    testWidgets('the computer card: closeness next to the trust level', (t) async {
      final (m, _, anna, _, _) = await _model(phone: false, annaLevel: Closeness.close);
      await m.select(anna.linkId);
      await _window(t, m);
      await _tap(t, 'card-toggle');
      expect(find.byKey(const Key('closeness')), findsOneWidget);
      expect(find.byKey(ValueKey('trust-${anna.linkId}')), findsOneWidget);
      final picker = t.getTopLeft(find.byKey(const Key('closeness'))).dy;
      final trust = t.getTopLeft(find.byKey(ValueKey('trust-${anna.linkId}'))).dy;
      expect(picker, lessThan(trust), reason: 'right above the trust level');
      expect(t.takeException(), isNull);
    });

    testWidgets('no level from the daemon (a request, an older daemon): no picker', (t) async {
      final (m, d, _, _, _) = await _model();
      final old = _person(d, 'Lena Fischer', 72, level: null);
      d.contactList = [...d.contactList, old];
      await m.refreshContacts();
      await _phoneApp(t, m);
      await _tap(t, 'contact-Lena Fischer');
      await _tap(t, 'chat-header-name');
      expect(find.byKey(const Key('closeness')), findsNothing);
      expect(find.byKey(const Key('card-wake')), findsNothing);
    });
  });

  group('wake', () {
    // On the phone the wake is on the contact's page (and a long press on the voice call when calls are there)
    testWidgets('the button shows only while the contact lets this side wake it', (t) async {
      final (m, _, _, _, _) = await _model();
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _tap(t, 'chat-header-name');
      expect(find.byKey(const Key('card-wake')), findsOneWidget);
      await t.tap(find.byKey(const Key('card-close')));
      await t.pumpAndSettle();
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      await _tap(t, 'contact-$_sam');
      await _tap(t, 'chat-header-name');
      expect(find.byKey(const Key('card-wake')), findsNothing, reason: 'may_ring false');
    });

    testWidgets('a short tap sends nothing; a full hold sends the chosen kind', (t) async {
      final (m, d, anna, _, _) = await _model();
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _openWake(t);
      expect(find.byKey(const Key('wake-sheet')), findsOneWidget);
      expect(d.calls, contains('ring_state'));
      await t.tap(find.byKey(const Key('wake-hold')));
      await t.pump(const Duration(milliseconds: 100));
      expect(d.calls, isNot(contains('ring_send')));
      expect(find.text(en.wakeHoldHint), findsOneWidget);

      await _tap(t, 'wake-kind-sos');
      expect(find.text(en.wakeHoldSos), findsOneWidget);
      final g = await t.startGesture(t.getCenter(find.byKey(const Key('wake-hold'))));
      await t.pump(); // the hold's first frame
      await t.pump(const Duration(milliseconds: 500));
      expect(d.calls, isNot(contains('ring_send')), reason: 'half a second is not enough');
      await t.pump(const Duration(milliseconds: 600));
      await g.up();
      await t.pumpAndSettle();
      final sent = d.closenessRequests.whereType<RingSendRequest>().single;
      expect(sent.kind, RingKind.sos);
      expect(sent.contact, anna.linkId);
      expect(find.byKey(const Key('wake-sheet')), findsNothing, reason: 'sent: the sheet closes');
    });

    testWidgets('the cooldown in minutes; the hold does nothing meanwhile', (t) async {
      final (m, d, anna, _, _) = await _model();
      d.ringStateOf[anna.linkId] = RingStateReply(
          contact: _anna,
          linkId: anna.linkId,
          closeness: Closeness.normal,
          mayRing: true,
          nextWakeMs: fixedNow.add(const Duration(minutes: 7, seconds: 30)).millisecondsSinceEpoch);
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _openWake(t);
      expect(find.text(en.wakeCooldown(_anna, 8)), findsOneWidget);
      final g = await t.startGesture(t.getCenter(find.byKey(const Key('wake-hold'))));
      await t.pump(const Duration(seconds: 2));
      await g.up();
      await t.pumpAndSettle();
      expect(d.calls, isNot(contains('ring_send')));
      // SOS has its own count: free now.
      await _tap(t, 'wake-kind-sos');
      expect(find.byKey(const Key('wake-cooldown')), findsNothing);
    });

    testWidgets('a refusal in words: forbidden', (t) async {
      final (m, d, _, _, _) = await _model();
      d.ringRefusal = const XControlException(XErrorCode.forbidden, 'the contact does not let you wake it');
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      await _openWake(t);
      final g = await t.startGesture(t.getCenter(find.byKey(const Key('wake-hold'))));
      await t.pump();
      await t.pump(const Duration(milliseconds: 1100));
      await g.up();
      await t.pumpAndSettle();
      expect(find.text(en.wakeForbidden(_anna)), findsOneWidget);
      expect(find.byKey(const Key('wake-sheet')), findsOneWidget);
    });

    testWidgets('wakes in the history are lines with the time, never empty bubbles', (t) async {
      final (m, _, _, _, _) = await _model(annaHistory: [
        _wakeItem(1, out: false, kind: RingKind.wake, rang: true, answer: RingAnswer.ok),
        _wakeItem(2, out: true, kind: RingKind.ok),
        _wakeItem(3, out: true, kind: RingKind.sos),
        _wakeItem(4, out: false, kind: RingKind.ok),
        _wakeItem(5, out: false, kind: RingKind.wake, rang: false),
      ]);
      await _phoneApp(t, m);
      await _tap(t, 'contact-$_anna');
      expect(find.text(en.wakeLineIn(_anna)), findsOneWidget);
      expect(find.text(en.wakeLineOkOut), findsOneWidget);
      expect(find.text(en.wakeLineSosOut), findsOneWidget);
      expect(find.text(en.wakeLineOkIn(_anna)), findsOneWidget);
      expect(find.text('${en.wakeLineIn(_anna)} · ${en.wakeLineQuiet}'), findsOneWidget);
      expect(find.text(hhmm(fixedNow)), findsWidgets);
      expect(find.byType(MessageBubble), findsNothing);
    });
  });

  group('the ring', () {
    testWidgets('covers the app with the name and the reason; I\'m OK answers ok', (t) async {
      final (m, d, anna, _, alerts) = await _model();
      await _phoneApp(t, m);
      m.handleEvent(RingEvent(_ring(from: anna)));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('ring-screen')), findsOneWidget);
      expect(find.text(en.ringTitleWake(_anna)), findsOneWidget);
      expect(alerts.started, [_wakeId]);
      expect(alerts.titles, [en.ringTitleWake(_anna)], reason: 'the alerts carry the words of the app');
      await _tap(t, 'ring-ok');
      final a = d.closenessRequests.whereType<RingAnswerRequest>().single;
      expect((a.contact, a.id, a.answer), (anna.linkId, _wakeId, RingAnswer.ok));
      expect(find.byKey(const Key('ring-screen')), findsNothing);
      expect(alerts.stopped, [_wakeId]);
    });

    testWidgets('an SOS; Answer answers and starts a voice call', (t) async {
      final (m, d, anna, _, _) = await _model();
      await _phoneApp(t, m);
      m.handleEvent(RingEvent(_ring(from: anna, kind: RingKind.sos)));
      await t.pumpAndSettle();
      expect(find.text(en.ringTitleSos(_anna)), findsOneWidget);
      await _tap(t, 'ring-answer');
      expect(d.closenessRequests.whereType<RingAnswerRequest>().single.answer, RingAnswer.answer);
      expect(find.byKey(const Key('ring-screen')), findsNothing);
    });

    testWidgets('Dismiss answers dismiss', (t) async {
      final (m, d, anna, _, _) = await _model();
      await _phoneApp(t, m);
      m.handleEvent(RingEvent(_ring(from: anna)));
      await t.pumpAndSettle();
      await _tap(t, 'ring-dismiss');
      expect(d.closenessRequests.whereType<RingAnswerRequest>().single.answer, RingAnswer.dismiss);
      expect(find.byKey(const Key('ring-screen')), findsNothing);
    });

    testWidgets('Lower their level: Close at once, then dismiss', (t) async {
      final (m, d, anna, _, _) = await _model();
      await _phoneApp(t, m);
      m.handleEvent(RingEvent(_ring(from: anna)));
      await t.pumpAndSettle();
      await _tap(t, 'ring-lower');
      final sent = [for (final r in d.closenessRequests) if (r is! RingStateRequest) r];
      expect(sent.first, isA<ClosenessSetRequest>().having((r) => r.level, 'level', Closeness.close));
      expect(sent.last, isA<RingAnswerRequest>().having((r) => r.answer, 'answer', RingAnswer.dismiss));
      expect(m.contactById(anna.linkId)!.closeness, Closeness.close);
      expect(find.byKey(const Key('ring-screen')), findsNothing);
    });

    testWidgets('a wake still ringing shows after the app opens (ring_state)', (t) async {
      final d = FakeDaemon(history: {})..protoVersion = contactsVersion;
      final anna = _person(d, _anna, 70, level: Closeness.family);
      d.contactList = [anna];
      d.ringStateOf[anna.linkId] = RingStateReply(
          contact: _anna, linkId: anna.linkId, closeness: Closeness.family, ringing: [_ring(from: anna)]);
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
        ..phone = true
        ..ringAlerts = _Alerts();
      await m.connect();
      await _phoneApp(t, m);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('ring-screen')), findsOneWidget);
      expect(m.ringing.single.id, _wakeId);
      m.clearCloseness();
    });

    testWidgets('it stops by itself after 5 minutes, a missed wake', (t) async {
      var now = fixedNow;
      final (m, _, anna, _, alerts) = await _model(clock: () => now);
      await _phoneApp(t, m);
      m.handleEvent(RingEvent(_ring(from: anna)));
      await t.pump();
      expect(find.byKey(const Key('ring-screen')), findsOneWidget);
      await t.pump(const Duration(minutes: 4));
      expect(find.byKey(const Key('ring-screen')), findsOneWidget, reason: 'still ringing after 4 minutes');
      now = fixedNow.add(ringLifetime);
      await t.pump(const Duration(minutes: 1));
      await t.pump();
      expect(find.byKey(const Key('ring-screen')), findsNothing);
      expect(alerts.stopped, [_wakeId]);
    });
  });

  group('blocked and limited', () {
    testWidgets('a blocked contact leaves the chat list, folded at its end', (t) async {
      final (m, _, _, _, _) = await _model(annaLevel: Closeness.blocked, annaMayRing: false);
      await _phoneApp(t, m);
      expect(find.byKey(const Key('contact-$_anna')), findsNothing);
      expect(find.byKey(const Key('contact-$_sam')), findsOneWidget);
      expect(find.text(en.listBlocked(1).toUpperCase()), findsOneWidget);
      await _tap(t, 'list-blocked');
      expect(find.byKey(const Key('contact-$_anna')), findsOneWidget, reason: 'its level can be changed back');
    });

    testWidgets("a limited contact's message is counted, without a notification", (t) async {
      final (m, _, _, sam, _) = await _model();
      final notices = <ChatNotice>[];
      final sub = m.newMessages.listen(notices.add);
      addTearDown(sub.cancel);
      HistoryItem item(int seq, {bool silent = false}) => HistoryItem.fromJson({
            'seq': seq,
            'id': hex(900 + seq),
            'direction': 'in',
            'kind': 'text',
            'text': 'hello $seq',
            'ts': fixedNow.millisecondsSinceEpoch,
            'local_ms': fixedNow.millisecondsSinceEpoch,
            'lamport': seq,
            'status': 'received',
            'silent': silent,
          });
      m.handleEvent(MessageEvent(contact: _sam, linkId: sam.linkId, message: item(1, silent: true)));
      await t.pump();
      expect(notices, isEmpty);
      expect(m.unreadOf(m.contactById(sam.linkId)!), 1);
      m.handleEvent(MessageEvent(contact: _sam, linkId: sam.linkId, message: item(2)));
      await t.pump();
      expect(notices, hasLength(1), reason: 'an ordinary message still notifies');
    });
  });

  test('ring_state, the ring event and the wake fields parse', () {
    final s = Reply.fromJson({
      'type': 'ring_state',
      'contact': _anna,
      'link_id': hex(70),
      'closeness': 'family',
      'may_ring': true,
      'next_wake_ms': 5,
      'next_sos_ms': 0,
      'ringing': [
        {'id': _wakeId, 'kind': 'sos', 'ts': 1, 'received_ms': 2},
      ],
    }) as RingStateReply;
    expect((s.mayRing, s.nextWakeMs, s.ringing.single.linkId, s.ringing.single.isSos), (true, 5, hex(70), true));
    final nested = XEvent.fromJson({
      'kind': 'ring',
      'ring': {'id': _wakeId, 'contact': _anna, 'link_id': hex(70), 'kind': 'wake', 'ts': 1, 'received_ms': 2},
    }) as RingEvent;
    expect(nested.ring.kind, RingKind.wake);
    final c = ContactInfo.fromJson(_raw());
    expect((c.closeness, c.mayRing), (null, false), reason: 'an older daemon: no level, no wake');
    // On the wire as CONTROL §42 shows them (owner commands, no password)
    expect(const ClosenessSetRequest(contact: 'c', level: 'family').toJson(),
        {'cmd': 'closeness_set', 'contact': 'c', 'level': 'family'});
    expect(const RingSendRequest(contact: 'c', kind: 'sos').toJson(), {'cmd': 'ring_send', 'contact': 'c', 'kind': 'sos'});
    expect(const RingAnswerRequest(contact: 'c', id: 'i', answer: 'ok').toJson(),
        {'cmd': 'ring_answer', 'contact': 'c', 'id': 'i', 'answer': 'ok'});
    expect(const RingStateRequest('c').toJson(), {'cmd': 'ring_state', 'contact': 'c'});
    final h = _wakeItem(3, out: false, kind: 'ok');
    expect(h.wake!.isOk, isTrue);
    expect(h.text, isEmpty);
  });
}

Map<String, Object?> _raw() => {
      'label': _anna,
      'link_id': hex(70),
      'trust': 2,
      'net_mode': 'relay_only',
      'role': 'joiner',
      'created_ms': 1,
    };

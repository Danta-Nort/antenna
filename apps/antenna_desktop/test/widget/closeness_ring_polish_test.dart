// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake as a person meets them (maintainer decisions after the closeness walk-through): a blocked
// contact's chat has one quiet line and Unblock in place of the input; an SOS ring answers "Got it", not "I'm OK", and
// both sides' chats say the signal was seen; "Do not wake me again" sits apart below Dismiss and a snackbar offers to
// put the level back; the wake sheet says nothing about holding while it cools down, and shows SOS when SOS is chosen.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/ring_alerts.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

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

final class _Alerts implements RingAlerts {
  @override
  Future<void> start(
      {required String id, required String title, required String body, required String stop, bool sos = false}) async {}
  @override
  Future<void> stop(String id) async {}
  @override
  Future<RingPermission> prepare() async => RingPermission.allowed;
}

const _anna = 'Anna Kowalski';
const _sosId = 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';
const _wakeId = 'b1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';

HistoryItem _wake(String id, int seq, {required bool out, required String kind, String? ref}) => HistoryItem.fromJson({
      'seq': seq,
      'id': id,
      'direction': out ? 'out' : 'in',
      'kind': 'wake',
      'text': '',
      'ts': fixedNow.millisecondsSinceEpoch + seq,
      'local_ms': fixedNow.millisecondsSinceEpoch + seq,
      'lamport': seq,
      'status': out ? 'delivered' : 'received',
      'wake': {'kind': kind, 'ref': ?ref},
    });

Future<(AppModel, FakeDaemon, ContactInfo)> _model(
    {String level = Closeness.family, bool mayRing = true, bool phone = true, List<HistoryItem> history = const []}) async {
  final d = FakeDaemon(history: {})..protoVersion = contactsVersion;
  final anna = ContactInfo.fromJson({
    ...d.v9Contact(_anna, 70).raw,
    'closeness': level,
    if (mayRing) 'may_ring': true,
  });
  d
    ..contactList = [anna]
    ..historyMap[anna.linkId] = history;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = phone
    ..ringAlerts = _Alerts();
  await m.connect();
  return (m, d, anna);
}

Future<void> _app(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

RingInfo _ring(ContactInfo from, {required String kind, required String id}) => RingInfo(
    id: id,
    contact: from.label,
    linkId: from.linkId,
    kind: kind,
    ts: fixedNow.millisecondsSinceEpoch,
    receivedMs: fixedNow.millisecondsSinceEpoch);

void main() {
  testWidgets("a blocked contact's chat: one line and Unblock in place of the input; Unblock is one tap", (t) async {
    final (m, d, anna) = await _model(level: Closeness.blocked, mayRing: false);
    await _app(t, m);
    await _tap(t, 'list-blocked');
    await _tap(t, 'contact-$_anna');
    expect(find.byKey(const Key('chat-blocked')), findsOneWidget);
    expect(find.text(en.chatBlockedLine), findsOneWidget);
    expect(find.byKey(const Key('composer')), findsNothing, reason: 'nothing to type to a blocked contact');
    await _tap(t, 'chat-unblock');
    expect(find.byKey(const Key('owner-password')), findsNothing);
    expect(d.closenessRequests.whereType<ClosenessSetRequest>().single.level, Closeness.normal);
    expect(m.contactById(anna.linkId)!.closeness, Closeness.normal);
    expect(find.byKey(const Key('chat-blocked')), findsNothing);
    expect(find.byKey(const Key('composer')), findsOneWidget);
  });

  testWidgets('an SOS ring answers "Got it" (the reply ok), never "I\'m OK"; a wake keeps "I\'m OK"', (t) async {
    final (m, d, anna) = await _model();
    await _app(t, m);
    m.handleEvent(RingEvent(_ring(anna, kind: RingKind.sos, id: _sosId)));
    await t.pumpAndSettle();
    expect(find.text(en.ringOk), findsNothing);
    expect(find.byKey(const Key('ring-ok')), findsNothing);
    expect(find.text(en.ringSeen), findsOneWidget);
    await _tap(t, 'ring-seen');
    final a = d.closenessRequests.whereType<RingAnswerRequest>().single;
    expect((a.id, a.answer), (_sosId, RingAnswer.ok));

    m.handleEvent(RingEvent(_ring(anna, kind: RingKind.wake, id: _wakeId)));
    await t.pumpAndSettle();
    expect(find.text(en.ringOk), findsOneWidget);
    expect(find.byKey(const Key('ring-seen')), findsNothing);
    m.clearCloseness(); // the wake still rings: its 5-minute timer goes with it
  });

  testWidgets('the answer to an SOS reads "<name> sees your signal" for its sender, "Got it" for its answerer',
      (t) async {
    final (m, _, _) = await _model(history: [
      // This side sent an SOS and Anna answered it; Anna sent an SOS and this side answered; then a wake and its OK.
      _wake(_sosId, 1, out: true, kind: RingKind.sos),
      _wake(hex(2), 2, out: false, kind: RingKind.ok, ref: _sosId),
      _wake(hex(3), 3, out: false, kind: RingKind.sos),
      _wake(hex(4), 4, out: true, kind: RingKind.ok, ref: hex(3)),
      _wake(_wakeId, 5, out: false, kind: RingKind.wake),
      _wake(hex(6), 6, out: true, kind: RingKind.ok, ref: _wakeId),
    ]);
    await _app(t, m);
    await _tap(t, 'contact-$_anna');
    expect(find.text(en.wakeLineSeenIn(_anna)), findsOneWidget);
    expect(find.text(en.wakeLineSeenOut), findsOneWidget);
    expect(find.text(en.wakeLineOkOut), findsOneWidget, reason: 'the OK to a wake stays "I\'m OK"');
    expect(find.text(en.wakeLineOkIn(_anna)), findsNothing);
  });

  testWidgets('"Do not wake me again" sits apart below Dismiss; its snackbar puts the level back', (t) async {
    final (m, d, anna) = await _model();
    await _app(t, m);
    m.handleEvent(RingEvent(_ring(anna, kind: RingKind.wake, id: _wakeId)));
    await t.pumpAndSettle();
    final dismiss = t.getRect(find.byKey(const Key('ring-dismiss')));
    final lower = t.getRect(find.byKey(const Key('ring-lower')));
    expect(lower.top - dismiss.bottom, greaterThanOrEqualTo(32), reason: 'not a twin next to Dismiss');
    // Smaller, in the app's font (a bare text style would fall back to a font without the Russian letters).
    final style = t
        .widget<DefaultTextStyle>(
            find.ancestor(of: find.text(en.ringLower), matching: find.byType(DefaultTextStyle)).first)
        .style;
    expect(style.fontFamily, XFonts.sans);
    await _tap(t, 'ring-lower');
    expect(m.contactById(anna.linkId)!.closeness, Closeness.close);
    expect(find.text(en.ringLowered(_anna)), findsOneWidget);
    await t.tap(find.text(en.ringLoweredUndo));
    await t.pumpAndSettle();
    expect(d.closenessRequests.whereType<ClosenessSetRequest>().last.level, Closeness.family);
    expect(m.contactById(anna.linkId)!.closeness, Closeness.family);
  });

  testWidgets('the wake sheet: no hold label while it cools down; the SOS icon when SOS is chosen', (t) async {
    final (m, d, anna) = await _model();
    d.ringStateOf[anna.linkId] = RingStateReply(
        contact: _anna,
        linkId: anna.linkId,
        closeness: Closeness.family,
        mayRing: true,
        nextWakeMs: fixedNow.add(const Duration(minutes: 5)).millisecondsSinceEpoch);
    await _app(t, m);
    await _tap(t, 'contact-$_anna');
    // The wake is on the contact's page on the phone
    await _tap(t, 'chat-header-name');
    await _tap(t, 'card-wake');
    expect(find.byKey(const Key('wake-cooldown')), findsOneWidget);
    expect(find.text(en.wakeHold), findsNothing, reason: 'only the cooldown line says something');
    await _tap(t, 'wake-kind-sos');
    final hold = find.byKey(const Key('wake-hold'));
    expect(find.descendant(of: hold, matching: find.byIcon(Icons.sos_rounded)), findsOneWidget);
    expect(find.descendant(of: hold, matching: find.byIcon(Icons.alarm_rounded)), findsNothing);
    expect(find.text(en.wakeHoldSos), findsOneWidget, reason: 'SOS has its own count: free now');
  });
}

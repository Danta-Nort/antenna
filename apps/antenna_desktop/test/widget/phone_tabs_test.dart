// SPDX-License-Identifier: AGPL-3.0-only
// The phone's tabs and Calls, as Signal's on iOS (the owner, 2026-12-01): a floating glass tab bar with exactly four
// tabs (Chats, Agents since D-205, Calls, Settings) with labels, the active one in a pill, the unread count on Chats;
// the Calls tab lists the app's call history (missed in red) and a tap calls back with the same kind; my picture on
// Chats opens Settings.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/call_log.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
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

/// Records the calls the app opens; the call itself goes nowhere.
final class _Engine implements CallEngine {
  final opened = <bool>[];
  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) {
    opened.add(video);
    throw const CallMediaDenied(false);
  }
}

Future<(AppModel, FakeDaemon, _Engine)> _app(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final e = _Engine();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..callEngine = e
    ..callEndLinger = Duration.zero;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  return (m, d, e);
}

Finder _key(String k) => find.byKey(Key(k));

Future<void> _tap(WidgetTester t, String k) async {
  await t.tap(_key(k));
  await t.pumpAndSettle();
}

void main() {
  final en = l10nFor('en');

  testWidgets('four tabs with labels, the active one in a pill, the unread count on Chats', (t) async {
    final (m, _, _) = await _app(t);
    final bar = _key('phone-tab-bar');
    expect(bar, findsOneWidget);
    expect(find.descendant(of: bar, matching: find.byType(InkWell)), findsNWidgets(4));
    for (final (k, label) in [('chats', en.navChats), ('agents', en.navAgents), ('calls', en.navCalls), ('settings', en.navSettings)]) {
      expect(find.descendant(of: _key('phone-tab-$k'), matching: find.text(label)), findsOneWidget, reason: k);
    }
    // The active pill: on Chats, in the brand accent's soft fill
    expect(find.descendant(of: _key('phone-tab-chats'), matching: _key('phone-tab-active')), findsOneWidget);
    final pill = t.widget<AnimatedContainer>(_key('phone-tab-active'));
    expect((pill.decoration! as BoxDecoration).color, XColors.accentSoft);
    // The unread count of the demo's chats
    final unread = m.contacts.fold<int>(0, (a, c) => a + c.unread);
    expect(unread, greaterThan(0));
    expect(find.descendant(of: _key('phone-tab-chats-badge'), matching: find.text('$unread')), findsOneWidget);
    // The bar floats: inset from the screen's edges
    final r = t.getRect(bar);
    expect(r.left, greaterThanOrEqualTo(16));
    expect(r.right, lessThanOrEqualTo(390 - 16));
    await _tap(t, 'phone-tab-calls');
    expect(find.descendant(of: _key('phone-tab-calls'), matching: _key('phone-tab-active')), findsOneWidget);
    expect(find.text(en.callsEmpty), findsOneWidget, reason: 'no calls yet, in plain words');
  });

  testWidgets('Calls: a missed and an outgoing call; a tap calls back with the same kind', (t) async {
    final (m, _, _) = await _app(t);
    final now = fixedNow.millisecondsSinceEpoch;
    m
      ..recordCall(CallLogEntry(
          id: 'a' * 32, linkId: emily.linkId, outgoing: false, video: true, atMs: now - 60000, answered: false))
      ..recordCall(CallLogEntry(
          id: 'b' * 32, linkId: jordan.linkId, outgoing: true, video: false, atMs: now - 3600000, answered: true));
    await _tap(t, 'phone-tab-calls');
    final missed = _key('call-row-${'a' * 32}');
    final outgoing = _key('call-row-${'b' * 32}');
    expect(missed, findsOneWidget);
    expect(outgoing, findsOneWidget);
    expect(t.getTopLeft(missed).dy, lessThan(t.getTopLeft(outgoing).dy), reason: 'the newest first');
    expect(find.descendant(of: missed, matching: find.text(en.callMissed, findRichText: true)), findsNothing);
    expect(find.descendant(of: missed, matching: find.textContaining(en.callMissed)), findsOneWidget);
    expect(find.descendant(of: outgoing, matching: find.textContaining(en.callOutgoing)), findsOneWidget);
    // The missed one's name in red
    final name = t.widget<Text>(find.descendant(of: missed, matching: find.text(emily.label)));
    expect(name.style!.color, XColors.danger);
    expect(find.descendant(of: missed, matching: _key('call-kind-video')), findsOneWidget);
    expect(find.descendant(of: outgoing, matching: _key('call-kind-voice')), findsOneWidget);
    // Tap: a call of the same kind, to the same contact (it lands in the history as outgoing: the fake has no relay)
    await t.tap(missed);
    await t.pumpAndSettle();
    var last = m.callLog.first;
    expect((last.outgoing, last.video, last.linkId), (true, true, emily.linkId), reason: 'a video call back');
    // A failed call's screen stays until it is closed (the fake has no relay); closed, the list is back
    if (m.activeCall != null) m.dismissCall();
    await t.pumpAndSettle();
    await t.tap(outgoing);
    await t.pumpAndSettle();
    last = m.callLog.first;
    expect((last.outgoing, last.video, last.linkId), (true, false, jordan.linkId), reason: 'a voice call back');
  });

  testWidgets('an ended call event the app saw lands in the history once', (t) async {
    final (m, _, _) = await _app(t);
    final info = CallInfo(
      call: 'c' * 32,
      contact: emily.label,
      linkId: emily.linkId,
      outgoing: false,
      video: false,
      phase: CallPhase.ended,
      relayOnly: false,
      startedMs: fixedNow.millisecondsSinceEpoch,
      reason: 'no_answer',
    );
    m
      ..onCallEvent(info)
      ..onCallEvent(info);
    expect(m.callLog, hasLength(1));
    expect(m.callLog.single.missed, isTrue);
  });

  testWidgets('Chats: my picture top left opens Settings; the camera and a new conversation top right', (t) async {
    await _app(t);
    expect(find.descendant(of: _key('phone-chats-actions'), matching: _key('phone-camera')), findsOneWidget);
    expect(find.descendant(of: _key('phone-chats-actions'), matching: _key('phone-add-contact')), findsOneWidget);
    expect(t.getCenter(_key('phone-my-avatar')).dx, lessThan(60));
    await _tap(t, 'phone-my-avatar');
    expect(find.descendant(of: _key('phone-tab-settings'), matching: _key('phone-tab-active')), findsOneWidget);
    expect(_key('phone-profile'), findsOneWidget, reason: 'Settings, with my profile on top');
  });
}

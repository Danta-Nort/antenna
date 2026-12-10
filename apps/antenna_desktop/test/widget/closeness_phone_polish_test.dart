// SPDX-License-Identifier: AGPL-3.0-only
// The phone after closeness came in, as a first-time person sees it: under "Agents and files" the level is said once
// (its rows, then what it allows, with no second level header); a chat list row has no level badge and, before the
// first message, says when the contact was added rather than who invited whom over which network. The computer keeps
// its rows.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/format.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart';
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

const _anna = 'Anna Kowalski';

Future<(AppModel, ContactInfo)> _model({bool phone = true}) async {
  final d = FakeDaemon(history: {})..protoVersion = contactsVersion;
  final anna = ContactInfo.fromJson({...d.v9Contact(_anna, 70).raw, 'closeness': Closeness.normal});
  d
    ..contactList = [anna]
    ..historyMap[anna.linkId] = [];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  return (m, anna);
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

void main() {
  testWidgets('"Agents and files" says the level once: its rows, then what it allows', (t) async {
    final (m, _) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-$_anna');
    await _tap(t, 'chat-header-name');
    await _tap(t, 'card-more');
    expect(find.byKey(const Key('phone-level-2')), findsOneWidget);
    expect(find.text(en.trust2Files), findsOneWidget, reason: 'what level 2 allows is still there');
    expect(find.text(en.cardTrust.toUpperCase()), findsOneWidget, reason: 'one level header, not two');
    expect(find.text(en.cardYourLevel), findsNothing);
  });

  testWidgets('a phone list row: no level badge; before any message, when the contact was added', (t) async {
    final (m, anna) = await _model();
    await _app(t, m);
    final row = find.byKey(const Key('contact-$_anna'));
    expect(find.descendant(of: row, matching: find.byType(TrustBadge)), findsNothing);
    final added = dayInWords(en, DateTime.fromMillisecondsSinceEpoch(anna.createdMs), fixedNow);
    expect(find.descendant(of: row, matching: find.text(en.chatHistoryStartPhone(added))), findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining(en.netRelayOnly.toLowerCase())), findsNothing);
  });

  testWidgets('a computer keeps the badge and who invited whom', (t) async {
    final (m, _) = await _model(phone: false);
    await _app(t, m);
    final row = find.byKey(const Key('contact-$_anna'));
    expect(find.descendant(of: row, matching: find.byType(TrustBadge)), findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining(en.netRelayOnly.toLowerCase())), findsOneWidget);
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// The built-in "Antenna Support" chat (D-180): once the core is up, the app adds it with `contact_add antenna_support`
// (no password: the core pins the address and the level), so a new person and one who installed an earlier build both
// have it without doing anything; it stays first in Chats with the Antenna mark and its own line until the first
// message; its card has no Delete; the name the Support team sees says the platform, the version and the language, cut
// to the request's 64 bytes; a build without Support shows nothing and asks nothing.

import 'dart:convert';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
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

/// A phone with [contacts] on a core whose build has Support ([built]).
Future<(AppModel, FakeDaemon)> _phone({List<ContactInfo> contacts = const [], bool built = true}) async {
  final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..supportBuilt = built;
  d.contactList = contacts;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

Future<void> _app(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  testWidgets('a new person has Support first in Chats, with its line and the Antenna mark', (t) async {
    final (m, d) = await _phone();
    await _app(t, m);
    expect(d.contactRequests.whereType<ContactAddRequest>(), hasLength(1));
    expect(d.passwords.containsKey('contact_add'), isFalse, reason: 'Support takes no password');
    expect(m.supportContact, isNotNull);
    expect(find.byKey(const Key('contact-Antenna Support')), findsOneWidget);
    expect(find.text(en.supportDescription), findsOneWidget);
  });

  testWidgets('someone who installed an earlier build gets Support with the update, above their chats', (t) async {
    final (m, _) = await _phone(contacts: [emily, jordan]);
    await _app(t, m);
    final rows = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        ((w.key! as ValueKey<String>).value.startsWith('contact-')));
    final first = t.widget(rows.first).key! as ValueKey<String>;
    expect(first.value, 'contact-Antenna Support');
    expect(find.byKey(Key('contact-${emily.label}')), findsOneWidget);
  });

  testWidgets('Support is added once: an unlock again finds it there', (t) async {
    final (m, d) = await _phone();
    await _app(t, m);
    await m.ensureSupport();
    await t.pump();
    expect(d.contactList.where(isSupportContact), hasLength(1));
    expect(d.contactRequests.whereType<ContactAddRequest>(), hasLength(1),
        reason: 'the model asks only while it is missing');
  });

  testWidgets('the Support card has no Delete; a person\'s card keeps it', (t) async {
    final (m, _) = await _phone(contacts: [emily]);
    await _app(t, m);
    await t.tap(find.byKey(const Key('contact-Antenna Support')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('chat-header-name')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('phone-card')), findsOneWidget);
    expect(find.byKey(const Key('card-delete')), findsNothing);
  });

  testWidgets('a build without Support shows nothing and asks for nothing', (t) async {
    final (m, d) = await _phone(contacts: [emily], built: false);
    await _app(t, m);
    expect(m.supportContact, isNull);
    expect(find.byKey(const Key('contact-Antenna Support')), findsNothing);
    expect(d.passwords.containsKey('contact_add'), isFalse);
  });

  test('the name the Support team sees: who, the platform, the version and the language, at most 64 bytes', () {
    final n = supportRequestName('Μαρία', platform: 'ios', language: 'el');
    expect(n, startsWith('Μαρία · ios '));
    expect(n, endsWith(' · el'));
    // Two bytes a letter in UTF-8: the long name is cut to fit
    final long = supportRequestName('Αλεξάνδρα Κωνσταντίνου Παπαδοπούλου', platform: 'ios', language: 'ru');
    expect(utf8.encode(long).length, lessThanOrEqualTo(64));
    expect(long, endsWith(' · ru'));
    expect(supportRequestName(null, platform: 'macos', language: 'en'), startsWith('? · macos '));
    expect(supportRequestName('a · b', platform: 'ios', language: 'en'), startsWith('a   b · ios'));
  });
}

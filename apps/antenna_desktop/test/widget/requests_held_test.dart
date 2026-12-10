// SPDX-License-Identifier: AGPL-3.0-only
// Message requests when the list is full and when a sender takes a contact's name (CONTACTS §4.1 and §6.4 as amended
// 2026-12-05). The daemon decides both: it holds requests back past its cap and says how many (`requests.held`), and
// it marks a request whose name is one of the owner's contacts' (`name_like_contact`). The window shows one plain line
// for each, on the phone and on the computer, and nothing when the daemon says nothing (an older daemon).

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_contacts.dart';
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

RequestInfo _req(String id, String name, {bool like = false}) => RequestInfo(
    id: id,
    name: name,
    via: ContactVia.username,
    createdMs: fixedNow.millisecondsSinceEpoch,
    messages: 1,
    nameLikeContact: like);

Future<AppModel> _model({int held = 0, bool like = false}) async {
  final d = FakeDaemon(contacts: [emily], history: demoHistory())
    ..protoVersion = contactsVersion
    ..heldRequests = held
    ..pendingRequests.addAll([
      FakeRequest(_req('r1', 'Leo Park'), const []),
      FakeRequest(_req('r2', 'Mom', like: like), const []),
    ]);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  await m.refreshRequests();
  return m;
}

Future<void> _show(WidgetTester t, AppModel m, {required bool phone}) async {
  t.view.physicalSize = phone ? const Size(390, 844) : const Size(1440, 1000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(phone ? XApp(model: m, home: PhoneHome(platform: _Platform())) : XApp(model: m));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  test('held and name_like_contact are optional: an older daemon sends neither', () {
    final old = Reply.fromJson({
      'type': 'requests',
      'requests': [
        {'id': 'r1', 'name': 'Mom', 'via': 'username', 'created_ms': 1, 'messages': 0},
      ],
    }) as RequestsReply;
    expect(old.held, 0);
    expect(old.requests.single.nameLikeContact, isFalse);
    final now = Reply.fromJson({
      'type': 'requests',
      'requests': [
        {'id': 'r1', 'name': 'Mom', 'via': 'username', 'created_ms': 1, 'messages': 0, 'name_like_contact': true},
      ],
      'held': 4,
    }) as RequestsReply;
    expect(now.held, 4);
    expect(now.requests.single.nameLikeContact, isTrue);
  });

  for (final phone in [true, false]) {
    final where = phone ? 'phone' : 'computer';

    testWidgets('$where: held requests are one line under the list; a contact\'s name is "Not your contact"', (t) async {
      final m = await _model(held: 3, like: true);
      await _show(t, m, phone: phone);
      await _tap(t, 'requests-entry');
      expect(find.byKey(const Key('requests-page')), findsOneWidget);
      expect(find.text(en.requestsHeld(3)), findsOneWidget);
      expect(find.byKey(const Key('request-not-contact-r2')), findsOneWidget);
      expect(find.text(en.requestNotYourContact('Mom')), findsOneWidget);
      expect(find.byKey(const Key('request-not-contact-r1')), findsNothing, reason: 'only the one the daemon marked');
      expect(t.takeException(), isNull);

      await _tap(t, 'request-r2');
      expect(find.byKey(const Key('request-not-contact')), findsOneWidget, reason: 'on the request page too');
      expect(t.takeException(), isNull);
    });

    testWidgets('$where: nothing held and no look-alike name: neither line', (t) async {
      final m = await _model();
      await _show(t, m, phone: phone);
      await _tap(t, 'requests-entry');
      expect(find.byKey(const Key('requests-held')), findsNothing);
      expect(find.byKey(const Key('request-not-contact-r2')), findsNothing);
      await _tap(t, 'request-r2');
      expect(find.byKey(const Key('request-not-contact')), findsNothing);
    });
  }
}

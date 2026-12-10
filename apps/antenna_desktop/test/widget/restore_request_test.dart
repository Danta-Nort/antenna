// SPDX-License-Identifier: AGPL-3.0-only
// A contact's device asks to restore the history it lost (D-164 amended 2026-12-07): the daemon resends nothing until
// the owner answers. The contact's chat shows one card in plain words (who, how many messages, from when to when,
// when to allow), with Allow and Decline and no password; the answer reaches the daemon and the card goes; a `restore`
// event brings the card and takes it away; a refused answer keeps the card and says why.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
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

const _anna = 'Anna Kowalski';
final _from = DateTime(2026, 3, 3, 12).millisecondsSinceEpoch;
final _to = DateTime(2026, 12, 6, 12).millisecondsSinceEpoch;

Map<String, Object?> _request(int count) => {
      'count': count,
      'from_ms': _from,
      'to_ms': _to,
      'at_ms': fixedNow.millisecondsSinceEpoch,
      'expires_ms': fixedNow.millisecondsSinceEpoch + 7 * 86400000,
    };

Future<(AppModel, FakeDaemon, ContactInfo)> _model({int? count = 1240, bool phone = true}) async {
  final d = FakeDaemon(history: {})..protoVersion = contactsVersion;
  final anna = ContactInfo.fromJson({
    ...d.v9Contact(_anna, 70).raw,
    'restore': ?(count == null ? null : _request(count)),
  });
  d
    ..contactList = [anna]
    ..historyMap[anna.linkId] = [];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  return (m, d, anna);
}

Future<void> _phone(WidgetTester t, AppModel m, {LangChoice lang = LangChoice.system}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(lang: lang), home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await _tap(t, 'contact-$_anna');
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('the request reads in plain words; Allow answers without a password and the card goes', (t) async {
    final (m, d, anna) = await _model();
    await _phone(t, m);
    expect(find.byKey(const Key('restore-card')), findsOneWidget);
    expect(find.text("$_anna's device asks to restore 1,240 messages"), findsOneWidget);
    expect(find.text('From Mar 3, 2026 to Dec 6, 2026.'), findsOneWidget);
    expect(find.text(en.restoreAdvice(_anna)), findsOneWidget);
    expect(en.restoreAdvice(_anna), contains('lost or reset'));
    expect(t.takeException(), isNull, reason: 'no overflow at phone width');
    await _tap(t, 'restore-allow');
    expect(find.byKey(const Key('owner-password')), findsNothing);
    final a = d.restoreAnswers.single;
    expect((a.contact, a.allow), (anna.linkId, true));
    expect(m.contactById(anna.linkId)!.restore, isNull);
    expect(find.byKey(const Key('restore-card')), findsNothing);
  });

  testWidgets('Decline sends the refusal and the card goes', (t) async {
    final (m, d, anna) = await _model(count: 1);
    await _phone(t, m);
    expect(find.text("$_anna's device asks to restore 1 message"), findsOneWidget);
    await _tap(t, 'restore-decline');
    expect(d.restoreAnswers.single.allow, isFalse);
    expect(m.contactById(anna.linkId)!.restore, isNull);
    expect(find.byKey(const Key('restore-card')), findsNothing);
  });

  testWidgets('a restore event brings the card into the open chat and takes it away', (t) async {
    final (m, _, anna) = await _model(count: null, phone: false);
    t.view.physicalSize = const Size(1280, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m));
    await m.select(anna.linkId);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('restore-card')), findsNothing);
    m.handleEvent(RestoreEvent(contact: _anna, linkId: anna.linkId, request: RestoreRequest.maybe(_request(37))));
    await t.pumpAndSettle();
    expect(find.text("$_anna's device asks to restore 37 messages"), findsOneWidget);
    m.handleEvent(RestoreEvent(contact: _anna, linkId: anna.linkId));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('restore-card')), findsNothing);
  });

  testWidgets('a refused answer keeps the card and says why', (t) async {
    final (m, d, anna) = await _model();
    d.restoreRefusal = const XControlException(XErrorCode.badRequest, 'there is no restore request from this contact');
    await _phone(t, m);
    await _tap(t, 'restore-allow');
    expect(find.byType(SnackBar), findsOneWidget);
    expect(m.contactById(anna.linkId)!.restore, isNotNull);
    expect(find.byKey(const Key('restore-card')), findsOneWidget);
  });

  testWidgets('the Russian card fits a phone and counts in Russian', (t) async {
    final (m, _, _) = await _model(count: 1241);
    await _phone(t, m, lang: LangChoice.ru);
    final ru = l10nFor('ru');
    expect(find.text(ru.restoreAsks(_anna, 1241)), findsOneWidget);
    expect(ru.restoreAsks(_anna, 1241), isNot(en.restoreAsks(_anna, 1241)));
    expect(ru.restoreAsks(_anna, 1241).split(' ').last, isNot(ru.restoreAsks(_anna, 5).split(' ').last),
        reason: 'one and many take different forms');
    expect(t.takeException(), isNull);
  });
}

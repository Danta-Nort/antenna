// SPDX-License-Identifier: AGPL-3.0-only
// The phone's contact card and chat for a person (maintainer decision after the contacts walk-through): the card keeps
// the picture, the name, the @name, the security code and Delete contact, with the trust level as one line per people
// level (a tap and the PIN change it) and everything else under one collapsed "Agents and files" (D-174); a chat with a person says "Message"
// without the topic button, a contact with agents keeps both; the history's first line says when the contact was
// added in plain words; an agent's receipt line wraps on a phone. The computer keeps its card, its input line and its
// history line.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/format.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

const _iphone = Size(390, 844);
const _pin = '482913';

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

/// Leo Park, a person found by @name; Jordan Lee, whose side has agents.
Future<(AppModel, FakeDaemon, ContactInfo)> _model({bool phone = true}) async {
  final d = FakeDaemon(contacts: [emily], history: demoHistory())
    ..protoVersion = contactsVersion
    ..pinAvailable = true
    ..pinOn = true
    ..password = _pin;
  final leo = ContactInfo.fromJson({...d.v9Contact('Leo Park', 60).raw, 'username': 'leo_park'});
  d.contactList = [leo, jordan];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  return (m, d, leo);
}

Future<void> _app(WidgetTester t, AppModel m) async {
  t.view.physicalSize = _iphone;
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

void main() {
  testWidgets('the card keeps what a person needs; the rest waits under More', (t) async {
    final (m, d, leo) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'chat-header-name');
    expect(find.byKey(const Key('phone-card')), findsOneWidget);
    for (final key in ['card-name', 'card-nickname', 'card-media', 'card-verify', 'card-delete', 'card-more']) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }
    // The @name on the name's details (as Signal's)
    await _tap(t, 'card-name-details');
    expect(find.text('@leo_park'), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    // Collapsed under "Agents and files" (closeness levels, D-174): the trust levels, network, rights, agents and link
    // details.
    for (final text in [en.netRelayOnly, en.trust2Files, en.cardRightsNote, en.phoneTrust2]) {
      expect(find.text(text), findsNothing, reason: text);
    }
    expect(find.text(en.cardAgentsFiles), findsOneWidget);
    await _tap(t, 'card-more');
    for (final level in [1, 2, 3, 4]) {
      expect(find.byKey(Key('phone-level-$level')), findsOneWidget, reason: 'level $level, one line');
    }
    expect(find.text(en.phoneTrust2), findsOneWidget);
    expect(find.text(en.netRelayOnly), findsWidgets);
    expect(find.text(en.trust2Files), findsWidgets, reason: 'the quarantine line, under More');
    expect(t.takeException(), isNull);

    // A level is one tap and the PIN.
    await _tap(t, 'phone-level-3');
    await t.enterText(find.byKey(const Key('owner-password')), _pin);
    await t.tap(find.byKey(const Key('password-ok')));
    await t.pumpAndSettle();
    expect(d.calls, contains('trust'));
    expect(m.contactById(leo.linkId)!.trust, 3);
  });

  testWidgets('Delete contact on the card: its confirmation, the PIN, back to the chats', (t) async {
    final (m, d, leo) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'chat-header-name');
    await _tap(t, 'card-delete');
    // A person's words: no "link", no "invite and code check".
    expect(find.text(en.phoneRevokeTitle('Leo Park')), findsOneWidget);
    expect(find.text(en.phoneRevokeBody), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('revoke-ok')), matching: find.text(en.phoneRevokeOk)),
        findsOneWidget);
    expect(find.text(en.cardRevokeBody), findsNothing);
    await t.enterText(find.byKey(const Key('owner-password')), _pin);
    await _tap(t, 'revoke-ok');
    expect(d.calls, contains('revoke'));
    expect(m.contactById(leo.linkId), isNull);
    expect(find.byKey(const Key('phone-card')), findsNothing);
    expect(find.byKey(const Key('phone-add-contact')), findsOneWidget);
  });

  testWidgets('a person: "Message" and no topic button; a contact with agents keeps both', (t) async {
    final (m, _, _) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    final hint = t.widget<TextField>(find.byKey(const Key('composer'))).decoration!.hintText;
    expect(hint, en.pendingComposerHint);
    expect(find.byKey(const Key('composer-topic')), findsNothing);
    expect(find.byKey(const Key('attach')), findsOneWidget, reason: 'files stay');
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();

    await _tap(t, 'contact-${jordan.label}');
    expect(t.widget<TextField>(find.byKey(const Key('composer'))).decoration!.hintText, en.composerHint);
    expect(find.byKey(const Key('composer-topic')), findsOneWidget);
  });

  testWidgets("an agent's receipt line wraps on a phone instead of running off it", (t) async {
    final (m, _, _) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-${jordan.label}');
    expect(find.textContaining(en.receiptReadMessages), findsWidgets);
    expect(t.takeException(), isNull);
  });

  testWidgets('the first line of the history says when the contact was added, in plain words', (t) async {
    final (m, _, leo) = await _model();
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    final added = DateTime.fromMillisecondsSinceEpoch(leo.createdMs);
    final line = t.widget<Text>(find.byKey(const Key('chat-history-start'))).data!;
    expect(line, en.chatHistoryStartPhone(dayInWords(en, added, fixedNow)));
    expect(line, isNot(contains(en.commonYouInvited)));
    expect(dayInWords(en, DateTime(2026, 9, 28), fixedNow), 'September 28');
    expect(dayInWords(en, DateTime(2025, 9, 28), fixedNow), 'September 28, 2025', reason: 'the year when not this one');
    expect(dayInWords(l10nFor('ru'), DateTime(2026, 10, 2), fixedNow), contains('2 '));
  });

  testWidgets("a computer's delete confirmation keeps its wording, now without the invite and code check",
      (t) async {
    final (m, d, leo) = await _model(phone: false);
    d.verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051');
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'verified-mark-no');
    await _tap(t, 'verify-differ');
    await _tap(t, 'verify-differ-remove');
    expect(find.text(en.cardRevokeTitle('Leo Park')), findsOneWidget);
    expect(find.text(en.cardRevokeBody), findsOneWidget);
    expect(en.cardRevokeBody, isNot(contains('invite')));
    expect(find.text(en.phoneRevokeBody), findsNothing);
  });

  testWidgets('a computer keeps its card, input line and history line', (t) async {
    final (m, _, _) = await _model(phone: false);
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    expect(t.widget<TextField>(find.byKey(const Key('composer'))).decoration!.hintText, en.composerHint);
    expect(find.byKey(const Key('composer-topic')), findsOneWidget);
    expect(t.widget<Text>(find.byKey(const Key('chat-history-start'))).data, contains(en.commonYouInvited));
  });
}

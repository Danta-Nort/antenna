// SPDX-License-Identifier: AGPL-3.0-only
// The Chats search finds people by @name (D-204), as Telegram's global search: a valid @name (with or without the `@`)
// that is no chat here is looked up a moment after typing stops, and the person shows under the chats with their
// picture and name; a tap opens their profile, and Message adds them and opens the chat (or their pending chat when
// they cannot be reached yet). No one with the name, the owner's own name, a failed lookup and an older daemon add
// nothing; a name that is a chat here is not looked up; an answer for a name typed before is never shown.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/contacts/add_contact.dart' show lookupDelay;
import 'package:antenna_desktop/ui/contacts/pending_chat.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/search/search_page.dart';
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

/// Every `username_lookup` waits until the test answers it: answers can then arrive in any order.
final class _SlowDaemon extends FakeDaemon {
  _SlowDaemon() : super(contacts: [emily], history: demoHistory());
  final gates = <Completer<void>>[];

  @override
  Future<Reply> contactsCall(ContactFlowRequest r) async {
    if (r is UsernameLookupRequest) {
      final gate = Completer<void>();
      gates.add(gate);
      await gate.future;
    }
    return super.contactsCall(r);
  }
}

FakeDaemon _daemon({List<ContactInfo>? contacts}) =>
    FakeDaemon(contacts: contacts ?? [emily], history: demoHistory())..protoVersion = contactsVersion;

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return m;
}

/// The phone's Chats, then its search field.
Future<void> _openSearch(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(const Key('list-search')));
  await t.pumpAndSettle();
}

/// [q] typed and typing stopped: the search and the lookup have answered.
Future<void> _type(WidgetTester t, String q) async {
  await t.enterText(find.byKey(const Key('search-field')), q);
  await t.pump(lookupDelay);
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, String key) async {
  await t.tap(find.byKey(Key(key)));
  await t.pumpAndSettle();
}

Future<void> _password(WidgetTester t, FakeDaemon d) async {
  await t.enterText(find.byKey(const Key('owner-password')), d.password);
  await t.tap(find.byKey(const Key('password-ok')));
  await t.pumpAndSettle();
}

/// A contact here by its proven @name.
ContactInfo _byName(String label, int seed, String username) {
  final c = contact(label, seed, trust: 2);
  return ContactInfo.fromJson({
    'label': c.label,
    'link_id': c.linkId,
    'trust': c.trust,
    'created_ms': c.createdMs,
    'state': ContactState.active,
    'via': ContactVia.username,
    'username': username,
  });
}

Iterable<ContactAddRequest> _adds(FakeDaemon d) =>
    d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support');

int _lookupsAsked(FakeDaemon d) => d.contactRequests.whereType<UsernameLookupRequest>().length;

final _photo = base64Encode(File('test/goldens/assets/photo_square.jpg').readAsBytesSync());

void main() {
  testWidgets('a typed @name shows the person under the chats with their picture and name, with or without the @',
      (t) async {
    final d = _daemon()
      ..directory['leo_park'] = 'Leo Park'
      ..directoryProfiles['leo_park'] = (display: 'Leo Park', kind: 'person', drawn: null, pictureBase64: _photo);
    final m = await _model(d);
    await _openSearch(t, m);
    await _type(t, '@Leo_Park');
    final card = find.byKey(const Key('search-found'));
    expect(card, findsOneWidget);
    expect(find.text(en.searchSectionGlobal), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('Leo Park')), findsOneWidget, reason: 'their own name');
    expect(find.descendant(of: card, matching: find.text('@leo_park')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byKey(const Key('picture-photo-found-leo_park'))), findsOneWidget);
    expect(find.byKey(const Key('search-nothing')), findsNothing, reason: 'someone was found');
    expect(d.lookups, ['leo_park'], reason: 'one lookup for a name typed in one go');
    expect(_adds(d), isEmpty, reason: 'looking up adds no one');

    await _type(t, 'leo_par');
    expect(find.byKey(const Key('search-found')), findsNothing, reason: 'another name drops the card');
    await _type(t, 'leo_park');
    expect(find.byKey(const Key('search-found')), findsOneWidget, reason: 'without the @ too');
    expect(t.takeException(), isNull);
  });

  testWidgets('no one with the name, the own name, a failed lookup and an older daemon add nothing', (t) async {
    final d = _daemon()..username = const UsernameInfo(name: 'Mia_Chen', state: 'shown');
    final m = await _model(d);
    await _openSearch(t, m);
    await _type(t, '@nobody_here');
    expect(d.lookups, ['nobody_here']);
    expect(find.byKey(const Key('search-found')), findsNothing);
    expect(find.text(en.searchSectionGlobal), findsNothing);
    expect(find.text(en.addContactNoSuchName('@nobody_here')), findsNothing, reason: 'no error lines in search');
    expect(find.byKey(const Key('search-nothing')), findsOneWidget, reason: 'the local search stays as it is');

    await _type(t, 'mia_chen');
    expect(find.byKey(const Key('search-found')), findsNothing, reason: 'the owner\'s own name');

    d
      ..directory['leo_park'] = 'Leo Park'
      ..directoryDown = true;
    await _type(t, 'leo_park');
    expect(find.byKey(const Key('search-found')), findsNothing);
    expect(find.text(en.contactsDirectoryUnreachable), findsNothing);
    expect(find.byKey(const Key('search-nothing')), findsOneWidget);

    d
      ..directoryDown = false
      ..lookupUnknown = true;
    await _type(t, 'leo_parks');
    expect(find.byKey(const Key('search-found')), findsNothing);
    final asked = _lookupsAsked(d);
    d.lookupUnknown = false;
    await _type(t, 'leo_park');
    expect(_lookupsAsked(d), asked, reason: 'a daemon without username_lookup is not asked again');
    expect(find.byKey(const Key('search-found')), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('a name that is a chat here lists that chat and is not looked up', (t) async {
    final pixel = _byName('Pixel', 77, 'pixel_bugs');
    final d = _daemon(contacts: [emily, pixel])..directory['pixel_bugs'] = 'Pixel';
    final m = await _model(d);
    await _openSearch(t, m);
    await _type(t, '@pixel_bugs');
    expect(find.byKey(Key('search-chat-${pixel.linkId.substring(0, 8)}')), findsOneWidget,
        reason: 'the @ is not part of the username');
    expect(find.byKey(const Key('search-found')), findsNothing);
    expect(d.lookups, isEmpty);
  });

  testWidgets('Message on someone new adds them and opens their chat', (t) async {
    final d = _daemon()..directory['pixel_bugs'] = 'Pixel';
    final m = await _model(d);
    await _openSearch(t, m);
    await _type(t, '@pixel_bugs');
    await _tap(t, 'add-found-card');
    expect(find.byKey(const Key('found-profile')), findsOneWidget);
    await _tap(t, 'found-message');
    await _password(t, d);
    final add = _adds(d).single;
    expect((add.username, add.trust), ('pixel_bugs', 2));
    final pixel = m.contacts.firstWhere((c) => c.label == 'Pixel');
    expect(m.selectedLinkId, pixel.linkId);
    expect(find.byType(SearchPage), findsNothing);
    expect(find.byType(ChatView), findsOneWidget, reason: 'the chat opens at once');
    expect(t.takeException(), isNull);
  });

  testWidgets('Message on someone who cannot be reached yet opens their pending chat', (t) async {
    final d = _daemon()
      ..directory['pixel_bugs'] = 'Pixel'
      ..addUnreachable = true;
    final m = await _model(d);
    await _openSearch(t, m);
    await _type(t, 'pixel_bugs');
    await _tap(t, 'add-found-card');
    await _tap(t, 'found-message');
    await _password(t, d);
    expect(_adds(d).single.username, 'pixel_bugs');
    expect(find.byType(SearchPage), findsNothing);
    expect(find.byType(PendingChatPage), findsOneWidget);
  });

  testWidgets('an answer for a name typed before is not shown', (t) async {
    final d = _SlowDaemon()
      ..protoVersion = contactsVersion
      ..directory['pixel_bugs'] = 'Pixel'
      ..directory['leo_park'] = 'Leo Park';
    final m = await _model(d);
    await _openSearch(t, m);
    await t.enterText(find.byKey(const Key('search-field')), 'pixel_bugs');
    await t.pump(lookupDelay);
    expect(d.gates, hasLength(1), reason: 'the first lookup is on its way');
    await t.enterText(find.byKey(const Key('search-field')), 'leo_park');
    await t.pump(lookupDelay);
    expect(d.gates, hasLength(2));
    d.gates[0].complete();
    await t.pumpAndSettle();
    expect(find.byKey(const Key('search-found')), findsNothing, reason: 'Pixel is not who is typed now');
    d.gates[1].complete();
    await t.pumpAndSettle();
    final card = find.byKey(const Key('search-found'));
    expect(find.descendant(of: card, matching: find.text('@leo_park')), findsOneWidget);

    // A name typed away before its answer comes: nothing
    await t.enterText(find.byKey(const Key('search-field')), 'pixel_bugs');
    await t.pump(lookupDelay);
    await t.enterText(find.byKey(const Key('search-field')), 'kal');
    await t.pump(lookupDelay);
    d.gates.last.complete();
    await t.pumpAndSettle();
    expect(find.byKey(const Key('search-found')), findsNothing);
    expect(t.takeException(), isNull);
  });
}

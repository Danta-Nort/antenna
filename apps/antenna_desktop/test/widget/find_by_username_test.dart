// SPDX-License-Identifier: AGPL-3.0-only
// "Find by username" on the phone (D-204), as Telegram's and Signal's search by username: a moment after a valid
// @name is typed (or on Add) it is looked up once and the person shows under the field; a tap opens their profile
// (picture, the @name that copies on a tap, one big Message); Message adds them and opens the chat, or opens the chat
// that exists when they are here already (D-193), with their name, picture and the Agent mark; no one with the name,
// network trouble and the owner's own name are one plain line each, never a dialog or a raw code; an older daemon
// without `username_lookup` shows nothing and Add adds as before.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/contacts/add_contact.dart' show lookupDelay;
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

FakeDaemon _daemon({List<ContactInfo>? contacts}) =>
    FakeDaemon(contacts: contacts ?? [emily], history: demoHistory())..protoVersion = contactsVersion;

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

/// The phone at an iPhone's width, on "Add contact".
Future<void> _addContact(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await _tap(t, 'phone-add-contact');
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _type(WidgetTester t, String text) async {
  await t.enterText(find.byKey(const Key('add-username-field')), text);
  await t.pump();
}

/// Typing stops: the lookup goes and its answer shows.
Future<void> _settle(WidgetTester t) async {
  await t.pump(lookupDelay);
  await t.pumpAndSettle();
}

Future<void> _password(WidgetTester t, FakeDaemon d) async {
  await t.enterText(find.byKey(const Key('owner-password')), d.password);
  await t.tap(find.byKey(const Key('password-ok')));
  await t.pumpAndSettle();
}

/// A contact here by its proven @name (`username`), the way the core reports one added by name.
ContactInfo _byName(String label, int seed, String username, {String peerKind = 'human', String? peerName}) {
  final c = contact(label, seed, trust: 2);
  return ContactInfo.fromJson({
    'label': c.label,
    'link_id': c.linkId,
    'trust': c.trust,
    'net_mode': c.netMode,
    'role': c.role,
    'created_ms': c.createdMs,
    'peer_endpoint': c.peerEndpoint,
    'local_endpoint': c.localEndpoint,
    'state': ContactState.active,
    'via': ContactVia.username,
    'verified': false,
    'username': username,
    'peer_kind': peerKind,
    'peer_name': ?peerName,
  });
}

Iterable<ContactAddRequest> _adds(FakeDaemon d) =>
    d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support');

void main() {
  testWidgets('typing a valid name shows the person after a pause: one lookup, the hint gives way to the card',
      (t) async {
    final d = _daemon()..directory['pixel_bugs'] = 'Pixel';
    final m = await _model(d);
    await _addContact(t, m);
    // Short names are never looked up (the rules come first)
    await _type(t, 'kal');
    await _settle(t);
    expect(d.lookups, isEmpty);
    await _type(t, '@pixel_bu');
    await t.pump(lookupDelay ~/ 2);
    await _type(t, '@Pixel_bugs');
    await t.pump(lookupDelay ~/ 2);
    expect(d.lookups, isEmpty, reason: 'still typing');
    expect(find.byKey(const Key('add-found-card')), findsNothing);
    await _settle(t);
    expect(d.lookups, ['pixel_bugs'], reason: 'one lookup for a name typed in one go, the last one');
    expect(find.byKey(const Key('add-found-card')), findsOneWidget);
    expect(find.text('@pixel_bugs'), findsOneWidget);
    expect(find.text(en.addContactByNameHint), findsNothing, reason: 'the card says who it is');
    expect(find.byKey(const Key('add-username-go')), findsNothing, reason: 'the card takes the button\'s place');
    expect(_adds(d), isEmpty, reason: 'looking up adds no one');
    // Changing the name clears the card until the new one is looked up
    await _type(t, 'pixel_bug');
    expect(find.byKey(const Key('add-found-card')), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('no one with the name: one plain line under the field, no dialog, nothing added', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'nobody_here');
    await _settle(t);
    expect(find.byKey(const Key('add-found-missing')), findsOneWidget);
    expect(find.text(en.addContactNoSuchName('@nobody_here')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byKey(const Key('add-found-card')), findsNothing);
    expect(_adds(d), isEmpty);
  });

  testWidgets('network trouble is one line in words, never a raw code; Add tries again', (t) async {
    final d = _daemon()
      ..directory['pixel_bugs'] = 'Pixel'
      ..directoryDown = true;
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'pixel_bugs');
    await _settle(t);
    expect(find.text(en.contactsDirectoryUnreachable), findsOneWidget);
    expect(find.textContaining('directory_unreachable'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    d.directoryDown = false;
    await _tap(t, 'add-username-go');
    expect(find.text(en.contactsDirectoryUnreachable), findsNothing);
    expect(find.byKey(const Key('found-profile')), findsOneWidget, reason: 'Add looks up again and opens the person');
  });

  testWidgets('a tap opens the profile: initials, the @name copies with a toast; Message adds and opens the chat',
      (t) async {
    final d = _daemon()..directory['pixel_bugs'] = 'Pixel';
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'pixel_bugs');
    await _settle(t);
    await _tap(t, 'add-found-card');
    final sheet = find.byKey(const Key('found-profile'));
    expect(sheet, findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.byType(XAvatar)), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('KB')), findsOneWidget, reason: 'the initials of the @name');
    expect(find.text(en.foundNameLater), findsOneWidget);
    final copied = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.tap(find.descendant(of: sheet, matching: find.byKey(const Key('username-line'))));
    await t.pump();
    expect(copied, ['@pixel_bugs']);
    expect(find.text(en.bubbleCopied), findsOneWidget);
    await t.pumpAndSettle(const Duration(seconds: 3));

    await _tap(t, 'found-message');
    await _password(t, d);
    final add = _adds(d).single;
    expect((add.username, add.trust), ('pixel_bugs', 2), reason: 'the request goes with the first message (D-190)');
    expect(find.byKey(const Key('add-contact-page')), findsNothing);
    final pixel = m.contacts.firstWhere((c) => c.label == 'Pixel');
    expect(m.selectedLinkId, pixel.linkId);
    expect(find.byType(ChatView), findsOneWidget, reason: 'the chat opens at once');
  });

  testWidgets('someone here already shows as their contact with the Agent mark; Message opens that chat, adds nothing',
      (t) async {
    final pixel = _byName('Pixel bugs', 77, 'pixel_bugs', peerKind: 'agent', peerName: 'Pixel');
    final d = _daemon(contacts: [emily, pixel]);
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'Pixel_Bugs');
    await _settle(t);
    final card = find.byKey(const Key('add-found-card'));
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('Pixel bugs')), findsOneWidget, reason: 'their name here');
    expect(find.descendant(of: card, matching: find.text('@pixel_bugs')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byKey(const Key('peer-kind-Pixel bugs'))), findsOneWidget,
        reason: 'an agent is marked');
    await _tap(t, 'add-found-card');
    expect(find.byKey(const Key('found-profile-name')), findsOneWidget);
    expect(find.text(en.foundNameLater), findsNothing, reason: 'their name and picture are known');
    await _tap(t, 'found-message');
    expect(find.byKey(const Key('owner-password')), findsNothing, reason: 'nothing to add: no password');
    expect(_adds(d), isEmpty, reason: 'one link per person (D-193)');
    expect(m.selectedLinkId, pixel.linkId);
    expect(find.byType(ChatView), findsOneWidget);
  });

  testWidgets('a contact that only calls itself by the name is not taken for its owner', (t) async {
    // Its own word (`peer_username`), not a name proven through the directory: the directory decides
    final c = contact('Mallory', 66, trust: 2);
    final claims = ContactInfo.fromJson({
      'label': c.label,
      'link_id': c.linkId,
      'trust': c.trust,
      'created_ms': c.createdMs,
      'state': ContactState.active,
      'peer_username': 'pixel_bugs',
    });
    final d = _daemon(contacts: [emily, claims])..directory['pixel_bugs'] = 'Pixel';
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'pixel_bugs');
    await _settle(t);
    final card = find.byKey(const Key('add-found-card'));
    expect(find.descendant(of: card, matching: find.text('Mallory')), findsNothing);
    await _tap(t, 'add-found-card');
    await _tap(t, 'found-message');
    await _password(t, d);
    expect(_adds(d).single.username, 'pixel_bugs', reason: 'added as a new person, not the claimant\'s chat');
  });

  testWidgets('the owner\'s own name is said in a line; an older daemon shows nothing and Add adds as before',
      (t) async {
    final d = _daemon()
      ..username = const UsernameInfo(name: 'Mia_Chen', state: 'shown')
      ..directory['leo_park'] = 'Leo Park';
    final m = await _model(d);
    await _addContact(t, m);
    await _type(t, 'mia_chen');
    await _settle(t);
    expect(find.text(en.foundOwn), findsOneWidget);
    expect(find.byKey(const Key('add-found-card')), findsNothing);

    d.lookupUnknown = true;
    await _type(t, 'leo_park');
    await _settle(t);
    expect(find.byKey(const Key('add-found-card')), findsNothing);
    expect(find.text(en.addContactByNameHint), findsOneWidget);
    await _tap(t, 'add-username-go');
    await _password(t, d);
    expect(_adds(d).single.username, 'leo_park');
    expect(find.byType(ChatView), findsOneWidget);
  });
}

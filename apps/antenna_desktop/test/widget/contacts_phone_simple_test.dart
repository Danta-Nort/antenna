// SPDX-License-Identifier: AGPL-3.0-only
// The phone adds people the way the best messengers do (the maintainer's call after the contacts walk-through): a
// scanned, opened or pasted link asks one short question (a name, the PIN or Face ID, a quiet "This is my computer")
// at level 2; Accept on a request is one tap and the PIN; the chat header has one safety mark and opens the contact
// card, where the level, the network and presence live; Face ID stands in for the PIN; "My QR code" asks once per
// opening and sits on Settings' @name row; the Username page does not repeat the profile's name; "Codes differ" offers
// to delete the contact; "Add with a code" is the computer's. The computer keeps its forms.

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/trust_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_contacts.dart';
import '../support/fake_daemon.dart';
import '../support/fake_touch_id.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');

const _iphone = Size(390, 844);
const _pin = '482913';
const _scannedLink = 'https://antenna.contact/#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay';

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

final class _Scanner implements QrScanner {
  String? next;
  @override
  Future<bool> available() async => true;
  @override
  Future<String?> scan({String prompt = ''}) async => next;
}

/// A phone ([phone] `false`: the same screens in a narrow computer window) with a PIN; [faceId]: Face ID turned on.
Future<(AppModel, FakeDaemon, FakeTouchId)> _model(
    {bool phone = true, bool faceId = false, void Function(FakeDaemon d)? setup}) async {
  final d = FakeDaemon(contacts: [emily], history: demoHistory())
    ..protoVersion = contactsVersion
    ..pinAvailable = true
    ..pinOn = true
    ..password = _pin;
  setup?.call(d);
  final h = FakeTouchId();
  if (faceId) h.preset(h.dirFor(d.socketPath), d.ownerKeys);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: h)
    ..phone = phone;
  await m.connect();
  m.touchIdAtStart = false;
  await m.refreshRequests();
  return (m, d, h);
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

Future<void> _pinPrompt(WidgetTester t) async {
  expect(find.byKey(const Key('owner-password')), findsOneWidget);
  await t.enterText(find.byKey(const Key('owner-password')), _pin);
  await t.tap(find.byKey(const Key('password-ok')));
  await t.pumpAndSettle();
}

RequestInfo _req(String id, String name) => RequestInfo(
    id: id, name: name, username: 'leo_park', via: ContactVia.username, createdMs: fixedNow.millisecondsSinceEpoch,
    messages: 1);

void main() {
  late _Scanner scanner;
  setUp(() {
    QrScanner.instance = scanner = _Scanner();
    TextSharer.instance = null;
  });
  tearDown(() => QrScanner.instance = null);

  testWidgets('a scanned link asks one short question at level 2; "This is my computer" is there, quietly', (t) async {
    final (m, d, _) = await _model();
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    scanner.next = _scannedLink;
    await _tap(t, 'add-scan');
    expect(find.byKey(const Key('join-phone')), findsOneWidget);
    expect(find.text(en.phoneJoinTitle), findsOneWidget);
    expect(find.text(en.pairScannedNote), findsOneWidget);
    for (final gone in ['join-link', 'own-computer', 'trust-picker']) {
      expect(find.byKey(Key(gone)), findsNothing, reason: gone);
    }
    expect(find.byType(TrustPicker), findsNothing, reason: 'no level grid');
    expect(find.textContaining('x://'), findsNothing, reason: 'no raw link');
    expect(find.byKey(const Key('join-own-computer')), findsOneWidget);
    expect(t.takeException(), isNull);

    await t.enterText(find.byKey(const Key('join-label')), 'Leo');
    await t.enterText(find.byKey(const Key('owner-password')), _pin);
    await t.tap(find.byKey(const Key('join-start')));
    await t.pump(const Duration(milliseconds: 300));
    final join = d.dialogs.last.request as JoinRequest;
    expect((join.trust, join.label, join.scanned, join.password), (2, 'Leo', true, _pin));
  });

  testWidgets('"This is my computer" goes through its warning and joins at level 5', (t) async {
    final (m, d, _) = await _model();
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    scanner.next = _scannedLink;
    await _tap(t, 'add-scan');
    await _tap(t, 'join-own-computer');
    expect(find.byKey(const Key('self-warning')), findsOneWidget);
    await _tap(t, 'self-accept');
    await t.enterText(find.byKey(const Key('owner-password')), _pin);
    await t.tap(find.byKey(const Key('join-start')));
    await t.pump(const Duration(milliseconds: 300));
    expect((d.dialogs.last.request as JoinRequest).trust, 5);
  });

  testWidgets('with nothing to paste, the question has the link field and nothing more', (t) async {
    // An empty clipboard.
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final (m, _, _) = await _model();
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-paste-link');
    expect(find.byKey(const Key('join-phone')), findsOneWidget);
    expect(find.byKey(const Key('join-link')), findsOneWidget);
    expect(find.byType(TrustPicker), findsNothing);
    expect(find.text(en.phoneJoinNote), findsOneWidget, reason: 'says what happens next');
  });

  testWidgets('a computer keeps its join form with the level grid and no "Add with a code" goes missing', (t) async {
    final (m, _, _) = await _model(phone: false);
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    expect(find.text(en.addContactWithCode), findsOneWidget);
    scanner.next = _scannedLink;
    await _tap(t, 'add-scan');
    expect(find.byKey(const Key('join-phone')), findsNothing);
    expect(find.byType(TrustPicker), findsOneWidget);
  });

  testWidgets('the phone has no "Add with a code"', (t) async {
    final (m, _, _) = await _model();
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    expect(find.byKey(const Key('add-share-link')), findsOneWidget);
    expect(find.text(en.addContactWithCode), findsNothing);
  });

  testWidgets('Accept on a request is one tap and the PIN, at level 2', (t) async {
    final (m, d, _) = await _model(
        setup: (d) => d.pendingRequests
            .add(FakeRequest(_req('r1', 'Leo Park'), const [RequestMessage(id: 'm1', text: 'Hi', atMs: 0)])));
    await _app(t, m);
    await _tap(t, 'requests-entry');
    await _tap(t, 'request-r1');
    await _tap(t, 'request-accept');
    expect(find.byKey(const Key('request-accept-dialog')), findsNothing, reason: 'no level question');
    expect(find.byType(TrustPicker), findsNothing);
    await _pinPrompt(t);
    final acc = d.lastContact<RequestAcceptRequest>();
    expect((acc.id, acc.trust), ('r1', 2));
    expect(find.byKey(const Key('request-page')), findsNothing);
  });

  // The owner, 2026-12-01: the bar carries the picture, the name and the calls only; verification is on the contact's
  // page (phone_chat_header.dart)
  testWidgets('the chat bar has no safety words; the avatar or the name opens the card with the rest', (t) async {
    late ContactInfo leo;
    final (m, _, _) = await _model(setup: (d) => d.contactList = [leo = d.v9Contact('Leo Park', 60)]);
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    for (final gone in ['verified-mark-no', 'chat-header-trust', 'secure-indicator']) {
      expect(find.byKey(Key(gone)), findsNothing, reason: gone);
    }
    expect(find.text(en.chatPresenceHidden), findsNothing);
    expect(find.text(en.netRelayOnly), findsNothing);

    await _tap(t, 'chat-header-name');
    expect(find.byKey(const Key('contact-card-page')), findsOneWidget);
    expect(find.byKey(const Key('card-verify')), findsOneWidget, reason: 'verification is here');
    await _tap(t, 'card-more');
    expect(find.byKey(Key('phone-level-${leo.trust}')), findsOneWidget,
        reason: 'the level, changeable, is here, under Agents and files');
    expect(find.text(en.netRelayOnly), findsWidgets, reason: 'the network, under Agents and files');
  });

  testWidgets('a computer keeps the full header', (t) async {
    final (m, _, _) = await _model(phone: false, setup: (d) => d.contactList = [d.v9Contact('Leo Park', 60)]);
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    expect(find.byKey(const Key('chat-header-trust')), findsOneWidget);
    expect(find.byKey(const Key('secure-indicator')), findsOneWidget);
    expect(find.byKey(const Key('verified-mark-no')), findsOneWidget);
  });

  testWidgets('with Face ID on, adding by name asks for Face ID, not the PIN', (t) async {
    final (m, d, h) = await _model(faceId: true, setup: (d) => d.directory['leo_park'] = 'Leo Park');
    await _app(t, m);
    await _tap(t, 'phone-add-contact');
    await t.enterText(find.byKey(const Key('add-username-field')), 'leo_park');
    await t.pump();
    await _tap(t, 'add-username-go');
    await _tap(t, 'found-message');
    expect(find.byKey(const Key('owner-password')), findsNothing);
    expect(h.prompts.where((p) => p.shown), hasLength(1));
    expect(d.lastContact<ContactAddRequest>().username, 'leo_park');
  });

  testWidgets('My QR code asks for the PIN once per opening: a renewal 10 minutes later asks nothing', (t) async {
    final (m, d, _) = await _model(setup: (d) => d.username = const UsernameInfo(name: 'Mia_Chen', state: 'shown'));
    await _app(t, m);
    await _tap(t, 'phone-tab-settings');
    await _tap(t, 'settings-my-qr');
    await _pinPrompt(t);
    expect(find.byKey(const Key('my-qr-code')), findsOneWidget);
    final first = d.contactRequests.whereType<InviteRequest>().length;

    await t.pump(const Duration(minutes: 10));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('owner-password')), findsNothing);
    expect(find.byKey(const Key('my-qr-refresh')), findsNothing, reason: 'it renewed by itself');
    expect(d.contactRequests.whereType<InviteRequest>().length, first + 1);
    expect(d.lastContact<InviteRequest>().password, _pin);

    // Closed and opened again: asked again.
    await t.tap(find.byKey(const Key('sheet-close')));
    await t.pumpAndSettle();
    await _tap(t, 'settings-my-qr');
    expect(find.byKey(const Key('owner-password')), findsOneWidget);
  });

  testWidgets('the phone Username page does not repeat the name Settings → Profile edits', (t) async {
    final (m, _, _) = await _model();
    await _app(t, m);
    await _tap(t, 'phone-tab-settings');
    expect(find.byKey(const Key('phone-profile')), findsOneWidget);
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    expect(find.byKey(const Key('username-field')), findsOneWidget);
    expect(find.byKey(const Key('profile-name-field')), findsNothing);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull, reason: 'closing the page reads nothing from a gone context');
  });

  testWidgets('"Codes differ" offers Delete contact: its confirmation, the PIN, then back to the chats', (t) async {
    late ContactInfo leo;
    final (m, d, _) = await _model(setup: (d) {
      leo = d.v9Contact('Leo Park', 60);
      d
        ..contactList = [emily, leo]
        ..verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051');
    });
    await _app(t, m);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'chat-header-name');
    await _tap(t, 'card-verify');
    await _tap(t, 'verify-differ');
    await _tap(t, 'verify-differ-remove');
    await t.enterText(find.byKey(const Key('owner-password')), _pin);
    await _tap(t, 'revoke-ok');
    expect(d.calls, contains('revoke'));
    expect(m.contacts.map((c) => c.label), isNot(contains('Leo Park')));
    expect(find.byKey(const Key('verify-page')), findsNothing);
    expect(find.byKey(const Key('phone-add-contact')), findsOneWidget, reason: 'back at the chats');
  });
}

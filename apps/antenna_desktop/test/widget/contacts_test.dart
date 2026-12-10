// SPDX-License-Identifier: AGPL-3.0-only
// Adding people (x-control/9, D-171, docs/proposals/CONTACTS.md) on the phone and in the window, against the fake
// daemon's contacts: "Add contact" checks a username's rules while typing and adds by the exact `@name` with the
// password; the new chat says its messages wait until the other side accepts; a scanned invite joins as an in-person
// scan and a scanned security code is not taken for an invite; "Share a link" makes a 7-day link for the share sheet
// (a computer copies it); "My QR code" shows a `qr` invite with the person's `@name` and renews it; message requests
// wait in their own entry, show their messages only after a tap, and are accepted at level 2 by default, declined or
// blocked after a confirmation; a request never shows among the chats; "Verify security code" marks a contact verified
// by the owner's comparison or by a scan the daemon checks, and says what to do when the codes differ; a link made
// with the code needs nothing; the username is set, refused in words, hidden, shown, removed, and offered once on a
// fresh node; and an x-control/8 daemon gets the old screens with none of this. Phone screens run at an iPhone's width
// and at both of iPhone Duo's (its outer screen and unfolded).

import 'dart:io';

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/state/username.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/live_qr.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_contacts.dart';
import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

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

final class _Scanner implements QrScanner {
  String? next;
  int scans = 0;
  @override
  Future<bool> available() async => true;
  @override
  Future<String?> scan({String prompt = ''}) async {
    scans++;
    return next;
  }
}

final class _Sharer implements TextSharer {
  final shared = <String>[];
  @override
  Future<bool> share(String text) async {
    shared.add(text);
    return true;
  }
}

const _iphone = Size(390, 844);
const _duoOuter = Size(466, 678);
const _duoUnfolded = Size(951, 669);
const _phones = {'iPhone': _iphone, 'iPhone Duo outer screen': _duoOuter, 'iPhone Duo unfolded': _duoUnfolded};

FakeDaemon _daemon({List<ContactInfo>? contacts, int proto = contactsVersion}) =>
    FakeDaemon(contacts: contacts ?? [emily], history: demoHistory())..protoVersion = proto;

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

Future<void> _phone(WidgetTester t, AppModel m, Size size, {Appearance? look}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _window(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(1440, 1000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

/// The password prompt of an owner command: the fake's password, then OK.
Future<void> _password(WidgetTester t, FakeDaemon d) async {
  await t.enterText(find.byKey(const Key('owner-password')), d.password);
  await t.tap(find.byKey(const Key('password-ok')));
  await t.pumpAndSettle();
}

RequestInfo _req(String id, String name, {String? username, String via = ContactVia.username, int messages = 2}) =>
    RequestInfo(id: id, name: name, username: username, via: via, createdMs: fixedNow.millisecondsSinceEpoch,
        messages: messages);

void main() {
  late _Scanner scanner;
  late _Sharer sharer;
  setUp(() {
    QrScanner.instance = scanner = _Scanner();
    TextSharer.instance = sharer = _Sharer();
  });
  tearDown(() {
    QrScanner.instance = null;
    TextSharer.instance = null;
  });

  for (final MapEntry(key: name, value: size) in _phones.entries) {
    testWidgets('$name: Add contact checks the rules while typing, adds the exact @name, the chat says messages wait',
        (t) async {
      final d = _daemon()..directory['leo_park'] = 'Leo Park';
      final m = await _model(d);
      await _phone(t, m, size);
      await _tap(t, 'phone-add-contact');
      expect(find.byKey(const Key('add-contact-page')), findsOneWidget);
      expect(t.takeException(), isNull, reason: 'Add contact fits $name');
      for (final key in ['add-scan', 'add-my-qr', 'add-share-link', 'add-paste-link', 'add-with-code']) {
        await t.ensureVisible(find.byKey(Key(key)));
        expect(find.byKey(Key(key)).hitTestable(), findsOneWidget, reason: key);
      }

      Future<void> type(String text) async {
        await t.enterText(find.byKey(const Key('add-username-field')), text);
        await t.pump();
      }

      final go = find.byKey(const Key('add-username-go'));
      await type('leo');
      expect(find.text(en.usernameTooShort(5)), findsOneWidget);
      expect(t.widget<FilledButton>(go).onPressed, isNull);
      await type('leo__park');
      expect(find.text(en.usernameDoubleUnderscore), findsOneWidget);
      await type('1leopark');
      expect(find.text(en.usernameBadStart), findsOneWidget);
      await type('antenna_help');
      expect(find.text(en.usernameReserved), findsOneWidget);
      await type('@leo_park');
      expect(find.text(en.addContactByNameHint), findsOneWidget);
      expect(t.widget<FilledButton>(go).onPressed, isNotNull);

      // Add opens the person found (D-204); Message adds them
      await _tap(t, 'add-username-go');
      expect(find.byKey(const Key('found-profile')), findsOneWidget);
      await _tap(t, 'found-message');
      await _password(t, d);
      final add = d.lastContact<ContactAddRequest>();
      expect((add.username, add.trust, add.password), ('leo_park', 2, d.password));
      expect(find.byKey(const Key('add-contact-page')), findsNothing, reason: 'the screen closes on success');
      final leo = m.contacts.firstWhere((c) => c.label == 'Leo Park');
      expect(m.selectedLinkId, leo.linkId, reason: 'the new contact is selected');
      expect(find.byType(ChatView), findsOneWidget, reason: 'its chat opens');
      expect(find.text(en.chatAwaitingAcceptance('Leo Park')), findsOneWidget);
      expect(find.byKey(const Key('verified-mark-no')), findsOneWidget, reason: 'a name from the directory is not verified');
      expect(find.text(en.verifyNotVerified), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('an unknown @name and a pending contact are said in words', (t) async {
    final d = _daemon()..directory['sam_lee'] = 'Sam Lee';
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-add-contact');
    await t.enterText(find.byKey(const Key('add-username-field')), 'nobody_here');
    await t.pump();
    await _tap(t, 'add-username-go');
    // Looked up, not added: one plain line, no password asked, no dialog
    expect(find.text(en.addContactNoSuchName('@nobody_here')), findsOneWidget);
    expect(find.byKey(const Key('owner-password')), findsNothing);
    expect(d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support'), isEmpty);
    expect(find.byKey(const Key('add-contact-page')), findsOneWidget, reason: 'the screen stays for another try');

    d.addUnreachable = true;
    await t.enterText(find.byKey(const Key('add-username-field')), 'sam_lee');
    await t.pump();
    await _tap(t, 'add-username-go');
    await _tap(t, 'found-message');
    await _password(t, d);
    expect(find.text(en.addContactPending('@sam_lee')), findsOneWidget);
    expect(find.byKey(const Key('add-contact-page')), findsNothing);
    // Not a link yet (`contacts.pending`): its own chat at once, where the first messages can be written (D-190)
    expect(find.byKey(const Key('pending-composer')), findsOneWidget);
    expect(m.contacts.where((c) => c.label == 'Sam Lee'), isEmpty);
    expect(m.selectedLinkId, isNot('p1'));
    // Back: the list keeps it in a quiet row that keeps trying
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('pending-p1')), findsOneWidget);
    expect(find.text(en.chatAwaitingReach), findsOneWidget);
  });

  PendingInfo pendingSam() => PendingInfo(
      id: 'p1',
      contact: 'Sam Lee',
      trust: 2,
      createdMs: fixedNow.millisecondsSinceEpoch,
      nextMs: fixedNow.millisecondsSinceEpoch + 30000,
      expiresMs: fixedNow.add(const Duration(days: 7)).millisecondsSinceEpoch);

  HistoryItem sent(String id, int seq, String text) => HistoryItem.fromJson({
        'seq': seq,
        'id': id,
        'direction': 'out',
        'kind': 'text',
        'text': text,
        'ts': 1,
        'local_ms': fixedNow.millisecondsSinceEpoch + seq,
        'lamport': seq,
        'status': 'delivered',
      });

  // D-190: a contact added by @name through its card carries the first texts to the server at once; the chat shows
  // the server's tick and "message request sent", not the hourglass of "waits until they accept" (2026-12-01).
  testWidgets('a pending contact added through a card shows its texts on the server', (t) async {
    final d = _daemon()
      ..pendingContacts.add(pendingSam())
      ..cardPending.add('p1');
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'pending-p1');
    await t.enterText(find.byKey(const Key('pending-composer')), 'hi');
    await _tap(t, 'pending-send');
    expect(find.byKey(const Key('pending-msg-request-1')), findsOneWidget);
    expect(find.byTooltip(en.deliveryInMailbox), findsOneWidget);
    expect(find.byTooltip(en.deliveryWaiting), findsNothing);
    expect(find.text(en.pendingRequestSent('Sam Lee')), findsOneWidget);
    expect(find.text(en.pendingChatLine('Sam Lee')), findsNothing);
  });

  for (final MapEntry(key: name, value: size) in {'iPhone': _iphone, 'iPhone Duo unfolded': _duoUnfolded}.entries) {
    testWidgets('$name: a pending contact has a chat at once; it waits; once paired the person is in the link\'s chat',
        (t) async {
      final d = _daemon()..pendingContacts.add(pendingSam());
      final m = await _model(d);
      await _phone(t, m, size);
      await _tap(t, 'pending-p1');
      expect(find.byKey(const Key('pending-chat')), findsOneWidget);
      expect(find.text(en.pendingChatLine('Sam Lee')), findsOneWidget);
      for (final key in ['chat-call-voice', 'chat-call-video', 'chat-media', 'card-toggle']) {
        expect(find.byKey(Key(key)), findsNothing, reason: 'no $key in a pending chat');
      }
      for (final text in ['first', 'second']) {
        await t.enterText(find.byKey(const Key('pending-composer')), text);
        await _tap(t, 'pending-send');
      }
      expect(d.heldTexts['p1'], ['first', 'second'], reason: 'sent to the pending ID');
      expect(find.byKey(const Key('pending-msg-waiting-1')), findsOneWidget);
      expect(find.byKey(const Key('pending-msg-waiting-2')), findsOneWidget);
      expect(find.byTooltip(en.deliveryWaiting), findsNWidgets(2));
      expect(t.takeException(), isNull, reason: 'the pending chat fits $name');

      // The inviter answers: a requested link with the label; the same chat goes on as the link's.
      final link = d.pairPending('p1');
      await m.refreshContacts();
      await t.pumpAndSettle();
      expect(find.byKey(const Key('pending-chat')), findsNothing);
      expect(m.selectedLinkId, link.linkId);
      expect(find.byType(ChatView), findsOneWidget);
      expect(find.text('first'), findsOneWidget);
      expect(find.text('second'), findsOneWidget);
      expect(find.byKey(const Key('awaiting-acceptance')), findsOneWidget);

      // Accepted and sent: the daemon's ordinary messages take the waiting ones' places, once each.
      d
        ..heldTexts.remove(link.linkId)
        ..historyMap[link.linkId] = [sent('aa' * 32, 1, 'first'), sent('bb' * 32, 2, 'second')];
      m.handleEvent(MessageEvent(contact: link.label, linkId: link.linkId, message: sent('aa' * 32, 1, 'first')));
      await m.loadChatPage(link.linkId, ThreadKey.person, reset: true);
      await t.pumpAndSettle();
      expect(find.text('first'), findsOneWidget);
      expect(find.text('second'), findsOneWidget);
      final mine = m.chats[link.linkId]!.entries.where((e) => e.outgoing).map((e) => (e.id, e.delivery)).toList();
      expect(mine, [('aa' * 32, Delivery.delivered), ('bb' * 32, Delivery.delivered)]);
    });
  }

  testWidgets('Stop trying: confirmed, pending_cancel, back to the list without the row', (t) async {
    final d = _daemon()..pendingContacts.add(pendingSam());
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'pending-p1');
    await _tap(t, 'pending-menu');
    await _tap(t, 'pending-stop');
    expect(find.text(en.pendingStopBody), findsOneWidget);
    await _tap(t, 'pending-stop-ok');
    expect(d.lastContact<PendingCancelRequest>().id, 'p1');
    expect(find.byKey(const Key('pending-chat')), findsNothing);
    expect(find.byKey(const Key('pending-p1')), findsNothing);
    expect(m.pendingContacts, isEmpty);
  });

  testWidgets('a message to a contact that has not accepted waits with an hourglass, then goes as itself', (t) async {
    final d = _daemon();
    final leo = d.v9Contact('Leo Park', 60, state: ContactState.requested);
    d
      ..contactList = [leo]
      ..holdSends.add(leo.linkId);
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'contact-Leo Park');
    await m.send('See you at the wall at six');
    await t.pumpAndSettle();
    expect(d.heldTexts[leo.linkId], ['See you at the wall at six']);
    expect(d.sentAddresses.last?.to, 'person', reason: 'addressed to the person as always: it waits like plain text');
    final e = m.chats[leo.linkId]!.entries.last;
    expect(e.delivery, Delivery.waiting);
    expect(find.byTooltip(en.deliveryWaiting), findsOneWidget);

    // Accepted: the daemon sends it now, as a new message; the waiting bubble becomes that message, not a second one.
    m.handleEvent(ContactAcceptedEvent(contact: leo.label, linkId: leo.linkId));
    m.handleEvent(MessageEvent(
      contact: leo.label,
      linkId: leo.linkId,
      message: HistoryItem.fromJson({
        'seq': 7,
        'id': 'ab' * 32,
        'direction': 'out',
        'kind': 'text',
        'text': 'See you at the wall at six',
        'ts': 1,
        'local_ms': 1,
        'lamport': 3,
        'status': 'delivered',
      }),
    ));
    await t.pumpAndSettle();
    final mine = m.chats[leo.linkId]!.entries.where((x) => x.text == 'See you at the wall at six').toList();
    expect(mine, hasLength(1));
    expect((mine.single.id, mine.single.delivery), ('ab' * 32, Delivery.delivered));
  });

  testWidgets('Share a link: a 7-day link goes to the share sheet; without one (a computer) it is copied', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-share-link');
    await _password(t, d);
    final r = d.lastContact<InviteRequest>();
    expect((r.kind, r.follow, r.ttlSecs, r.password), (InviteKind.link, false, 7 * 24 * 3600, d.password));
    expect(sharer.shared.single, startsWith(en.addContactShareText('')));
    expect(sharer.shared.single, contains('https://antenna.contact/#'));

    TextSharer.instance = null;
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _tap(t, 'add-share-link');
    await _password(t, d);
    expect(copied, startsWith('https://antenna.contact/#'));
    expect(find.byKey(const Key('add-link-copied')), findsOneWidget);
  });

  testWidgets('a scanned invite joins as an in-person scan; a scanned security code is not taken for one', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-add-contact');
    scanner.next = 'antenna://verify#${'Q' * 43}';
    await _tap(t, 'add-scan');
    expect(find.text(en.addContactScannedVerify), findsOneWidget);
    expect(d.dialogs, isEmpty);

    scanner.next = 'https://antenna.contact/#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay';
    await _tap(t, 'add-scan');
    expect(find.byKey(const Key('join-scanned-note')), findsOneWidget);
    await t.enterText(find.byKey(const Key('owner-password')), d.password);
    await t.tap(find.byKey(const Key('join-start')));
    await t.pump(const Duration(milliseconds: 300));
    final join = d.dialogs.last.request as JoinRequest;
    expect((join.scanned, join.link), (true, 'x://pair#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay'));
    expect((join.keepTrying, join.name), (true, null), reason: 'no own name and no username: nothing to show');
    expect(join.toJson()['scanned'], isTrue);
  });

  testWidgets('My QR code: the qr invite with the @name; renewed with the password typed once; a refusal fades it',
      (t) async {
    final d = _daemon()..username = const UsernameInfo(name: 'Mia_Chen', state: 'shown');
    final m = await _model(d);
    await _phone(t, m, _duoOuter);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-my-qr');
    await _password(t, d);
    final first = d.lastContact<InviteRequest>();
    expect((first.kind, first.ttlSecs, first.follow, first.short), (InviteKind.qr, 600, false, true));
    expect(find.byKey(const Key('my-qr-code')), findsOneWidget);
    // The short code (PROTOCOL §29.9) is what is drawn, not the whole link
    expect(t.widget<LiveQrCard>(find.byType(LiveQrCard)).data, startsWith('HTTPS://ANTENNA.CONTACT/#'));
    expect(find.text('@Mia_Chen'), findsOneWidget);
    expect(find.text(en.myQrRenews), findsOneWidget);
    expect(t.takeException(), isNull, reason: 'the code fits the Duo outer screen');

    // Without Face ID the password typed when the screen opened renews the code: asked once per opening.
    var before = d.contactRequests.whereType<InviteRequest>().length;
    await t.pump(const Duration(minutes: 10));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('owner-password')), findsNothing, reason: 'no prompt out of nowhere');
    expect(find.byKey(const Key('my-qr-refresh')), findsNothing);
    expect(d.contactRequests.whereType<InviteRequest>().length, before + 1);

    // The password changed meanwhile: the renewal is refused, the code fades, and a tap asks for it.
    final old = d.password;
    d.password = 'a new password';
    await t.pump(const Duration(minutes: 10));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('my-qr-refresh')), findsOneWidget);
    expect(find.byKey(const Key('owner-password')), findsNothing, reason: 'still no prompt out of nowhere');
    before = d.contactRequests.whereType<InviteRequest>().length;
    await _tap(t, 'my-qr-refresh');
    await _password(t, d);
    expect(d.password, isNot(old));
    expect(d.contactRequests.whereType<InviteRequest>().length, before + 1);
    expect(find.byKey(const Key('my-qr-refresh')), findsNothing);
  });

  testWidgets('My QR code: the whole link when the directory did not take the short code or the daemon predates it',
      (t) async {
    final d = _daemon()..shortNotPublished = true;
    final m = await _model(d);
    await _phone(t, m, _duoOuter);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-my-qr');
    await _password(t, d);
    expect(t.widget<LiveQrCard>(find.byType(LiveQrCard)).data, startsWith('https://antenna.contact/#k'));
  });

  testWidgets('My QR code: an older daemon refuses the short code; asked again without it, no error', (t) async {
    final old = _daemon()..shortUnknown = true;
    final m2 = await _model(old);
    await _phone(t, m2, _duoOuter);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-my-qr');
    await _password(t, old);
    final asked = old.contactRequests.whereType<InviteRequest>().toList();
    expect(asked.map((r) => r.short), [true, false]);
    expect(t.widget<LiveQrCard>(find.byType(LiveQrCard)).data, startsWith('https://antenna.contact/#k'));
    expect(find.byKey(const Key('my-qr-error')), findsNothing);
  });

  for (final MapEntry(key: name, value: size) in _phones.entries) {
    testWidgets('$name: a message request waits in its own entry; messages after a tap; Accept at level 2', (t) async {
      final d = _daemon()
        ..pendingRequests.addAll([
          FakeRequest(_req('r1', 'Leo Park', username: 'leo_park'), [
            const RequestMessage(id: 'm1', text: 'Hi, it is Leo from the climbing club', atMs: 0),
          ]),
          FakeRequest(_req('r2', '', via: ContactVia.link, messages: 0), const []),
        ]);
      final m = await _model(d);
      await m.refreshRequests();
      await _phone(t, m, size);
      expect(find.text(en.requestsEntry(2)), findsOneWidget);
      await _tap(t, 'requests-entry');
      expect(find.byKey(const Key('requests-page')), findsOneWidget);
      expect(find.text(en.requestNoName), findsOneWidget, reason: 'a request without a name');

      await _tap(t, 'request-r1');
      expect(find.byKey(const Key('request-page')), findsOneWidget);
      expect(find.text('Leo Park'), findsWidgets);
      expect(find.text('@leo_park'), findsOneWidget, reason: 'the proven @name');
      expect(find.byKey(const Key('verified-mark-no')), findsOneWidget);
      expect(find.text(en.requestWhoUsernameProven), findsOneWidget);
      expect(find.text('Hi, it is Leo from the climbing club'), findsNothing, reason: 'not shown unasked');
      expect(d.contactRequests.whereType<RequestOpenRequest>(), isEmpty);
      expect(t.takeException(), isNull, reason: 'the request page fits $name');

      await _tap(t, 'request-show-messages');
      expect(find.text('Hi, it is Leo from the climbing club'), findsOneWidget);
      await _tap(t, 'request-accept');
      expect(find.byKey(const Key('request-accept-dialog')), findsOneWidget);
      await _tap(t, 'request-accept-ok');
      await _password(t, d);
      final acc = d.lastContact<RequestAcceptRequest>();
      expect((acc.id, acc.trust, acc.password), ('r1', 2, d.password), reason: 'level 2 unless the owner picks another');
      expect(find.byKey(const Key('request-page')), findsNothing);
      final leo = m.contacts.firstWhere((c) => c.label == 'Leo Park');
      expect(m.selectedLinkId, leo.linkId);
      expect(find.byType(ChatView), findsOneWidget, reason: 'the accepted chat opens');
      expect(m.requests.map((r) => r.id), ['r2']);
      if (size.width >= phoneTwoPaneFrom) expect(find.text(en.requestsEntry(1)), findsOneWidget, reason: 'one left');
    });
  }

  testWidgets('Decline and Block: each after a confirmation, then gone; a request is never a chat', (t) async {
    final d = _daemon();
    d
      ..pendingRequests.addAll([
        FakeRequest(_req('r1', 'Leo Park'), const []),
        FakeRequest(_req('r2', 'Kai Ito', via: ContactVia.link), const []),
      ])
      // A daemon that lists a request among the contacts: it still stays out of the chats.
      ..contactList = [emily, d.v9Contact('Zed Quinn', 70, state: ContactState.request)];
    final m = await _model(d);
    await m.refreshRequests();
    await _phone(t, m, _iphone);
    expect(find.byKey(const Key('contact-Zed Quinn')), findsNothing);
    expect(m.contacts.map((c) => c.label), [emily.label]);

    await _tap(t, 'requests-entry');
    await _tap(t, 'request-r2');
    await _tap(t, 'request-decline');
    expect(find.text(en.requestDeclineBody), findsOneWidget);
    await _tap(t, 'request-decline-ok');
    expect(d.lastContact<RequestDeclineRequest>().id, 'r2');
    expect(find.byKey(const Key('request-page')), findsNothing);

    await _tap(t, 'request-r1');
    await _tap(t, 'request-block');
    expect(find.text(en.requestBlockBody), findsOneWidget);
    await _tap(t, 'request-block-ok');
    expect(d.lastContact<RequestBlockRequest>().id, 'r1');
    expect(find.byKey(const Key('requests-empty')), findsOneWidget);
    expect(d.contactRequests.whereType<RequestAcceptRequest>(), isEmpty);
    expect(d.passwords.containsKey('request_accept'), isFalse, reason: 'decline and block need no password');
  });

  for (final MapEntry(key: name, value: size) in {'iPhone': _iphone, 'iPhone Duo unfolded': _duoUnfolded}.entries) {
    testWidgets('$name: Verify security code: the code, Codes match marks verified, the mark turns into a check',
        (t) async {
      final d = _daemon();
      final leo = d.v9Contact('Leo Park', 60);
      d
        ..contactList = [leo]
        ..verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051', qr: 'antenna://verify#QQQQ');
      final m = await _model(d);
      await _phone(t, m, size);
      await m.select(leo.linkId);
      if (size.width < phoneTwoPaneFrom) await _tap(t, 'contact-Leo Park');
      await t.pumpAndSettle();
      expect(find.byKey(const Key('awaiting-acceptance')), findsNothing, reason: 'an active contact');
      await _tap(t, 'verified-mark-no');
      expect(find.byKey(const Key('verify-page')), findsOneWidget);
      expect(find.text('492 051'), findsOneWidget);
      expect(find.byKey(const Key('verify-qr')), findsOneWidget);
      expect(find.text(en.verifyNotVerifiedWith('Leo Park')), findsOneWidget);
      expect(t.takeException(), isNull, reason: 'the verify screen fits $name');

      await _tap(t, 'verify-match');
      final mark = d.lastContact<VerifyMarkRequest>();
      expect((mark.contact, mark.how, mark.value), (leo.linkId, VerifyHow.code, null));
      expect(find.text(en.verifyVerifiedWith('Leo Park')), findsOneWidget);
      expect(find.byKey(const Key('verify-match')), findsNothing);
      await t.tap(find.byType(BackButton).last);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('verified-mark-yes')), findsOneWidget);
    });
  }

  testWidgets('Verify by scanning their code: the daemon checks the value; a wrong one says the codes differ',
      (t) async {
    final d = _daemon();
    final leo = d.v9Contact('Leo Park', 60);
    d
      ..contactList = [leo]
      ..verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051', qr: 'antenna://verify#QQQQ');
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await m.select(leo.linkId);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'verified-mark-no');

    scanner.next = 'antenna://verify#WRONG';
    await _tap(t, 'verify-scan');
    expect(d.lastContact<VerifyMarkRequest>().value, 'antenna://verify#WRONG');
    expect(find.byKey(const Key('verify-differ-help')), findsOneWidget);
    expect(find.text(en.verifyDifferBody('Leo Park')), findsOneWidget);
    expect(m.contactById(leo.linkId)!.isVerified, isFalse, reason: 'a wrong code never marks verified');

    scanner.next = 'https://example.com/not-a-code';
    await _tap(t, 'verify-scan');
    expect(find.text(en.verifyScanNotCode), findsOneWidget);

    scanner.next = 'antenna://verify#QQQQ';
    await _tap(t, 'verify-scan');
    expect(find.byKey(const Key('verify-scanned-ok')), findsOneWidget);
    expect(m.contactById(leo.linkId)!.isVerified, isTrue);
  });

  testWidgets('"Codes differ" says what to do; a link made with the code has nothing to compare', (t) async {
    final d = _daemon();
    final leo = d.v9Contact('Leo Park', 60);
    final old = d.v9Contact('Ana Silva', 61, via: ContactVia.code, verified: true);
    d
      ..contactList = [leo, old]
      ..verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051');
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await m.select(leo.linkId);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'verified-mark-no');
    await _tap(t, 'verify-differ');
    expect(find.byKey(const Key('verify-differ-help')), findsOneWidget);
    expect(d.contactRequests.whereType<VerifyMarkRequest>(), isEmpty, reason: 'nothing is marked');
    await t.tap(find.byType(BackButton).last);
    await t.pumpAndSettle();
    await t.tap(find.byType(BackButton).last);
    await t.pumpAndSettle();

    await m.select(old.linkId);
    await _tap(t, 'contact-Ana Silva');
    await _tap(t, 'verified-mark-yes');
    expect(find.byKey(const Key('verify-v1')), findsOneWidget);
    expect(find.text(en.verifyV1), findsOneWidget);
  });

  // 2026-12-01: the production server ran no directory and the phone said "check the internet connection".
  testWidgets('a server without a directory is said plainly, for a username and for adding by name', (t) async {
    final d = _daemon()..directoryNotServed = true;
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-tab-settings');
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    await t.enterText(find.byKey(const Key('username-field')), 'amigo');
    await t.pump();
    await _tap(t, 'username-save');
    expect(find.text(en.contactsDirectoryNotServed), findsOneWidget);
    expect(find.text(en.contactsDirectoryUnreachable), findsNothing, reason: 'not a network problem');
    expect(d.username.name, isNull);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await closeSettingsCategory(t);

    await _tap(t, 'phone-tab-chats');
    await _tap(t, 'phone-add-contact');
    await t.enterText(find.byKey(const Key('add-username-field')), 'sam_lee');
    await t.pump();
    await _tap(t, 'add-username-go');
    expect(find.text(en.contactsDirectoryNotServed), findsOneWidget);
    expect(find.text(en.addContactNoSuchName('@sam_lee')), findsNothing, reason: 'nobody was looked up');
    expect(find.byKey(const Key('owner-password')), findsNothing, reason: 'nothing to add');
  });

  testWidgets('Username: rules, "taken" in words, saved, hidden and shown again, removed and held', (t) async {
    final d = _daemon()..takenNames.add('mia');
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-tab-settings');
    await openSettingsCategory(t, 'profile');
    expect(find.text(en.usernameNotSet), findsOneWidget);
    await _tap(t, 'settings-username');
    expect(find.byKey(const Key('username-page')), findsOneWidget);
    expect(find.text(en.usernameRules), findsOneWidget);
    d.takenNames.add('mia_chen');
    await t.enterText(find.byKey(const Key('username-field')), 'Mia_Chen');
    await t.pump();
    await _tap(t, 'username-save');
    expect(find.text(en.usernameTaken('@Mia_Chen')), findsOneWidget);
    d.takenNames.clear();
    await _tap(t, 'username-save');
    expect(d.username.name, 'Mia_Chen');
    expect(find.byKey(const Key('username-hide')), findsOneWidget);

    await _tap(t, 'username-hide');
    expect(d.username.hidden, isTrue);
    expect(find.byKey(const Key('username-hidden-note')), findsOneWidget);
    expect(find.text(en.usernameShow), findsOneWidget);
    await _tap(t, 'username-save');
    expect(d.username.shown, isTrue, reason: 'Show in search puts it back');

    await _tap(t, 'username-remove');
    await _tap(t, 'username-remove-ok');
    expect(d.username.name, isNull);
    expect(find.textContaining(en.usernameHeldUntil('').split(' ').first), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.text(en.usernameNotSet), findsOneWidget);
  });

  testWidgets('a fresh node is offered a username once; "Not now" is final; a node in use is never asked', (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-username-offer-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Appearance look() => Appearance.load(AppearanceStore('${dir.path}/window.json'))..markTourSeen();

    final d = _daemon(contacts: []);
    final m = await _model(d);
    final first = look();
    await _phone(t, m, _iphone, look: first);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('username-sheet')), findsOneWidget);
    await _tap(t, 'username-sheet-skip');
    expect(find.byKey(const Key('username-sheet')), findsNothing);
    expect(first.usernameOfferDue, isFalse);

    await t.pumpWidget(const SizedBox());
    await _phone(t, m, _iphone, look: look());
    await t.pumpAndSettle();
    expect(find.byKey(const Key('username-sheet')), findsNothing, reason: 'never again after a skip');

    final dir2 = Directory.systemTemp.createTempSync('antenna-username-used-');
    addTearDown(() => dir2.deleteSync(recursive: true));
    final used = Appearance.load(AppearanceStore('${dir2.path}/window.json'))..markTourSeen();
    final m2 = await _model(_daemon());
    await t.pumpWidget(const SizedBox());
    await _phone(t, m2, _iphone, look: used);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('username-sheet')), findsNothing, reason: 'a node with contacts');
    expect(used.usernameOfferDue, isFalse);
  });

  testWidgets('unfolded, the offer is a dialog; its Not now is final too', (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-username-wide-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Appearance.load(AppearanceStore('${dir.path}/window.json'))..markTourSeen();
    final m = await _model(_daemon(contacts: []));
    await _phone(t, m, _duoUnfolded, look: look);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('username-sheet')), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing, reason: 'a dialog on a wide screen');
    await _tap(t, 'username-sheet-skip');
    expect(find.byKey(const Key('username-sheet')), findsNothing);
    expect(look.usernameOfferDue, isFalse);
    expect(t.takeException(), isNull);
  });

  testWidgets('the sheet takes a name; Save closes it', (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-username-sheet-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Appearance.load(AppearanceStore('${dir.path}/window.json'))..markTourSeen();
    final d = _daemon(contacts: []);
    final m = await _model(d);
    await _phone(t, m, _duoOuter, look: look);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('username-field')), 'mia_chen');
    await t.pump();
    await _tap(t, 'username-sheet-save');
    expect(d.username.name, 'mia_chen');
    expect(find.byKey(const Key('username-sheet')), findsNothing);
  });

  testWidgets('the window: Add contact in a dialog, the requests entry, the card\'s verification section', (t) async {
    final d = _daemon();
    final leo = d.v9Contact('Leo Park', 60, state: ContactState.requested);
    d
      ..contactList = [emily, leo]
      ..pendingRequests.add(FakeRequest(_req('r1', 'Kai Ito'), const []));
    final m = await _model(d);
    await m.refreshRequests();
    await _window(t, m);
    await _tap(t, 'new-link');
    expect(find.byKey(const Key('add-contact-dialog')), findsOneWidget);
    expect(find.byKey(const Key('add-scan')), findsOneWidget, reason: 'a scanner is set in this test');
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(find.text(en.requestsEntry(1)), findsOneWidget);

    await m.select(leo.linkId);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('awaiting-acceptance')), findsOneWidget);
    await _tap(t, 'card-toggle');
    expect(find.byKey(const Key('card-verification')), findsOneWidget);
    expect(find.text(en.verifyCardNotVerified), findsOneWidget);
    await m.select(emily.linkId);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('card-verification')), findsNothing, reason: 'nothing said of a link the daemon did not');
  });

  testWidgets('an x-control/8 daemon: the old add sheet, no requests, no username, no verification mark', (t) async {
    final d = _daemon(proto: 8);
    final m = await _model(d);
    await _phone(t, m, _iphone);
    expect(m.contactsSupported, isFalse);
    await _tap(t, 'phone-add-contact');
    expect(find.byKey(const Key('add-contact-page')), findsNothing);
    expect(find.byKey(const Key('phone-paste-link')), findsOneWidget, reason: 'the old sheet');
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('requests-entry')), findsNothing);
    await _tap(t, 'contact-${emily.label}');
    expect(find.byKey(const Key('verified-mark-no')), findsNothing);
    expect(find.byKey(const Key('verified-mark-yes')), findsNothing);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await _tap(t, 'phone-tab-settings');
    expect(find.byKey(const Key('settings-username')), findsNothing);
    expect(find.byKey(const Key('settings-profile')), findsNothing, reason: 'no Profile page with nothing on it');
    expect(d.contactRequests, isEmpty);
    expect(d.calls.where((c) => c == 'requests' || c == 'username_get'), isEmpty, reason: 'nothing new was asked');
  });

  testWidgets('only a link scanned just now is an in-person scan: a pasted or edited one is not', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _phone(t, m, _iphone);
    await _tap(t, 'phone-add-contact');
    const scanned = 'https://antenna.contact/#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay';
    scanner.next = scanned;
    await _tap(t, 'add-scan');
    // The person changes the scanned link before joining: it is no longer what the camera read.
    await t.enterText(find.byKey(const Key('join-link')), '$scanned.x');
    await t.enterText(find.byKey(const Key('owner-password')), d.password);
    await t.tap(find.byKey(const Key('join-start')));
    await t.pump(const Duration(milliseconds: 300));
    expect((d.dialogs.last.request as JoinRequest).scanned, isFalse);
    expect(d.dialogs.last.request.toJson().containsKey('scanned'), isFalse);
  });

  test("username rules: the directory's, checked while typing (only ASCII is lower-cased)", () {
    expect(usernameProblem(''), UsernameProblem.empty);
    expect(usernameProblem('@mia'), UsernameProblem.tooShort);
    expect(usernameProblem('a' * 33), UsernameProblem.tooLong);
    expect(usernameProblem('mia-chen'), UsernameProblem.badCharacter);
    expect(usernameProblem('mi\u212Aa_chen'), UsernameProblem.badCharacter, reason: 'the Kelvin sign is not a k');
    expect(usernameProblem('mía_chen'), UsernameProblem.badCharacter);
    expect(usernameProblem('_mia_chen'), UsernameProblem.badStart);
    expect(usernameProblem('9mia_chen'), UsernameProblem.badStart);
    expect(usernameProblem('mia_chen_'), UsernameProblem.badEnd);
    expect(usernameProblem('mia__chen'), UsernameProblem.doubleUnderscore);
    expect(usernameProblem('Support'), UsernameProblem.reserved);
    expect(usernameProblem('my_antenna_page'), UsernameProblem.reserved);
    expect(usernameProblem(' @Mia_Chen2 '), isNull);
    expect(normalizeUsername('@Mia_Chen2'), 'mia_chen2');
    expect(usernameAsTyped(' @Mia_Chen2 '), 'Mia_Chen2', reason: 'shown as typed');
  });

  test('a message waiting for acceptance only moves forward, and an older invite kind is never sent', () {
    expect(Delivery.parse('waiting'), Delivery.waiting);
    expect(Delivery.later(Delivery.waiting, Delivery.delivered), Delivery.delivered);
    expect(Delivery.later(Delivery.delivered, Delivery.waiting), Delivery.delivered);
    expect(Delivery.later(Delivery.sending, Delivery.waiting), Delivery.waiting);
  });
}

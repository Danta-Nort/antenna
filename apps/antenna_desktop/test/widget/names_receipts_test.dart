// SPDX-License-Identifier: AGPL-3.0-only
// Who a contact is and whether they read (D-185, CONTROL §44). A contact nobody named shows the name it gives itself,
// else its @name, else "New contact" with a prompt to name it, everywhere a person looks: the list row, the chat
// header, the card, the avatar's initials. The daemon's placeholder label `contact-<8 hex>` never reaches the screen.
// An outgoing message shows one check on the server, two delivered and two coloured once its person read it; the
// status only moves forward, from the history's `read_ms` or a `message_status` event with `read`.

import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/contact_names.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart' show DeliveryMark, readOnFill;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

/// The label the daemon gives a contact made without one.
String placeholderOf(int seed) => 'contact-${hex(seed).substring(0, 8)}';

ContactInfo maria({String? name = 'Maria Silva', String? username, String? label}) =>
    contact(label ?? placeholderOf(41), 41).copyWith(peerNames: (name: name, username: username));

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

FakeDaemon _daemon(ContactInfo c, {List<HistoryItem> history = const []}) {
  final d = FakeDaemon(contacts: [c, emily], history: {c.linkId: history, emily.linkId: []});
  d.protoVersion = 9;
  return d;
}

Future<void> _show(WidgetTester t, AppModel m, String linkId) async {
  t.view.physicalSize = const Size(1440, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await m.select(linkId);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 400));
}

void main() {
  test('which name is shown, and that the placeholder label is recognised', () {
    final link = hex(41);
    expect(placeholderLabel(placeholderOf(41), link), isTrue);
    expect(placeholderLabel('${placeholderOf(41)}-2', link), isTrue);
    expect(placeholderLabel('${placeholderOf(41)}-x', link), isFalse);
    expect(placeholderLabel('contact-00000000', link), isFalse, reason: 'another link\'s placeholder is a real name');
    expect(placeholderLabel('Maria', link), isFalse);

    expect(shownContactName(maria()), 'Maria Silva');
    expect(shownContactName(maria(name: null, username: 'maria_s')), '@maria_s');
    expect(shownContactName(maria(name: null)), isNull, reason: 'the UI says "New contact"');
    // The owner's own name for the contact wins over the contact's word
    expect(shownContactName(maria(label: 'Mom')), 'Mom');
    expect(ownerNamed(maria()), isFalse);
  });

  testWidgets('a contact with no label shows its own name: list, header, card, initials', (t) async {
    final m = await _model(_daemon(maria()));
    await _show(t, m, maria().linkId);
    expect(find.text('Maria Silva'), findsWidgets);
    expect(find.text('MS'), findsWidgets, reason: 'initials from the shown name');
    expect(find.textContaining('contact-'), findsNothing);
    expect(find.text('CB'), findsNothing);
  });

  testWidgets('no name at all: "New contact" and a prompt to name them, never contact-…', (t) async {
    final c = maria(name: null);
    final m = await _model(_daemon(c));
    await _show(t, m, c.linkId);
    expect(find.text(en.contactNewName), findsWidgets);
    expect(find.textContaining('contact-'), findsNothing);
    // The card says it and offers to name them; Rename starts empty, not from the placeholder
    await t.tap(find.byKey(const Key('chat-header-name')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('contact-name-prompt')), findsOneWidget);
    await t.tap(find.byKey(const Key('contact-name-prompt')));
    await t.pump(const Duration(milliseconds: 400));
    final field = t.widget<TextField>(find.byKey(const Key('rename-field')));
    expect(field.controller!.text, isEmpty);
    expect(find.textContaining('contact-'), findsNothing);
    expect(ru.contactNewName, isNot(en.contactNewName), reason: 'translated');
  });

  testWidgets('the other side changes its name: the row follows at once', (t) async {
    final c = maria(name: null);
    final m = await _model(_daemon(c));
    await _show(t, m, c.linkId);
    expect(find.text(en.contactNewName), findsWidgets);
    m.handleEvent(ContactEvent(ContactSummary.fromJson({
      'contact': c.label,
      'link_id': c.linkId,
      'trust': c.trust,
      'net_mode': c.netMode,
      'presence': c.presence,
      'closeness': 'normal',
      'peer_name': 'Maria S.',
    })));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('Maria S.'), findsWidgets);
    expect(find.text(en.contactNewName), findsNothing);
    // An owner's label wins over whatever the contact calls itself
    final named = maria(label: 'Mom');
    final m2 = await _model(_daemon(named));
    await _show(t, m2, named.linkId);
    expect(find.text('Mom'), findsWidgets);
    expect(find.text('Maria Silva'), findsNothing);
  });

  testWidgets('a daemon gone while the name is on its way: no error escapes, the name goes at the next try', (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-names-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Appearance.load(AppearanceStore('${dir.path}/window.json'))
      ..setProfile(name: 'Maria Silva', username: '');
    final d = _daemon(maria());
    final m = await _model(d);
    // The window closed and its daemon stopped while the start's handover was still running (field case: the first
    // run's init, then the window's exit)
    d.reachable = false;
    m.profileStore = look;
    await t.pump(const Duration(seconds: 1));
    await m.sendProfileName();
    expect(d.profileName, isNot('Maria Silva'));
    d.reachable = true;
    await m.sendProfileName();
    expect(d.profileName, 'Maria Silva', reason: 'not taken before: tried again');
    m.dispose();
  });

  testWidgets('the person\'s name goes to the daemon at start and once after it settles, not on other changes',
      (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-names-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Appearance.load(AppearanceStore('${dir.path}/window.json'))
      ..setProfile(name: 'Maria Silva', username: '');
    final d = _daemon(maria());
    final m = await _model(d);
    m.profileStore = look;
    await t.pump(const Duration(seconds: 1));
    expect(d.profileName, 'Maria Silva', reason: 'sent at start');
    int sent() => d.contactRequests.whereType<ProfileNameSetRequest>().length;
    final before = sent();
    // Typed letter by letter: one request once it settles
    for (final n in ['M', 'Ma', 'Mar', 'Mari', 'Maria']) {
      look.profileName = n;
      await t.pump(const Duration(milliseconds: 200));
    }
    expect(sent(), before);
    await t.pump(const Duration(seconds: 2));
    expect(d.profileName, 'Maria');
    expect(sent(), before + 1);
    // Another setting of the same store sends nothing
    look.choice = look.choice == ThemeChoice.dark ? ThemeChoice.light : ThemeChoice.dark;
    await t.pump(const Duration(seconds: 2));
    expect(sent(), before + 1);
    m.dispose();
  });

  testWidgets('only the opened chat on screen says a message was seen; reading history or marking it read does not',
      (t) async {
    final c = maria();
    final d = _daemon(c, history: [msg(1, false, 'hello', ago(minutes: 2), unread: true)]);
    final m = await _model(d);
    // The state alone: history loaded and marked read (as a peek, the list or a notification would) tells nothing
    await m.select(c.linkId);
    await m.markLinkRead(c.linkId);
    expect(d.calls, contains('mark_read'));
    expect(d.seenMarks, isEmpty, reason: 'no read receipt without the opened chat');
    // The opened chat on screen: one report of what it shows
    await _show(t, m, c.linkId);
    expect(d.seenMarks, [(c.linkId, 1)]);
    // Drawn again with nothing new: nothing more
    await t.pump(const Duration(milliseconds: 400));
    expect(d.seenMarks, [(c.linkId, 1)]);
  });

  test('read is the last status and only moves forward', () async {
    expect(Delivery.parse('read'), Delivery.read);
    expect(Delivery.later(Delivery.delivered, Delivery.read), Delivery.read);
    expect(Delivery.later(Delivery.read, Delivery.delivered), Delivery.read);
    expect(Delivery.later(Delivery.read, Delivery.inMailbox), Delivery.read);

    final c = maria();
    final h = [
      msg(1, true, 'read before', ago(minutes: 5)).withRead(ms(ago(minutes: 4))),
      msg(2, true, 'only delivered', ago(minutes: 3)),
    ];
    final m = await _model(_daemon(c, history: h));
    final chat = m.chatOf(c.linkId);
    expect(chat.map((e) => e.delivery), [Delivery.read, Delivery.delivered], reason: 'from the history\'s read_ms');
    m.handleEvent(MessageStatusEvent(contact: c.label, linkId: c.linkId, id: hex(2 * 7 + 3), status: 'read'));
    expect(m.chatOf(c.linkId).last.delivery, Delivery.read);
    m.handleEvent(MessageStatusEvent(contact: c.label, linkId: c.linkId, id: hex(2 * 7 + 3), status: 'delivered'));
    expect(m.chatOf(c.linkId).last.delivery, Delivery.read, reason: 'a late delivered never takes read back');
  });

  testWidgets('one check on the server, two delivered, two coloured read', (t) async {
    final c = maria();
    final h = [
      msg(1, true, 'on the server', ago(minutes: 6), status: 'in_mailbox'),
      msg(2, true, 'delivered', ago(minutes: 5)),
      msg(3, true, 'read', ago(minutes: 4)).withRead(ms(ago(minutes: 3))),
    ];
    final m = await _model(_daemon(c, history: h));
    await _show(t, m, c.linkId);
    Finder mark(Delivery d) => find.byWidgetPredicate((w) => w is DeliveryMark && w.delivery == d);
    expect(find.descendant(of: mark(Delivery.inMailbox), matching: find.byIcon(Icons.done)), findsOneWidget);
    expect(find.descendant(of: mark(Delivery.delivered), matching: find.byIcon(Icons.done_all)), findsOneWidget);
    // The read message is the latest: its bubble and its row in the list
    expect(find.descendant(of: mark(Delivery.read), matching: find.byIcon(Icons.done_all)), findsNWidgets(2));
    expect(find.byTooltip(en.deliveryRead), findsNWidgets(2));
    // On the bubble's blue fill "read" has its own colour, apart from the white of "delivered"
    Color colorOf(Delivery d) => t
        .widget<Icon>(find.descendant(
            of: find.byWidgetPredicate((w) => w is DeliveryMark && w.delivery == d && w.onFill),
            matching: find.byType(Icon)))
        .color!;
    expect(colorOf(Delivery.read), readOnFill);
    expect(colorOf(Delivery.read), isNot(colorOf(Delivery.delivered)));
    expect(ru.deliveryRead, isNot(en.deliveryRead), reason: 'translated');
  });
}

extension on HistoryItem {
  HistoryItem withRead(int at) => HistoryItem(
        seq: seq,
        id: id,
        direction: direction,
        kind: kind,
        text: text,
        ts: ts,
        localMs: localMs,
        lamport: lamport,
        status: status,
        readMs: at,
      );
}

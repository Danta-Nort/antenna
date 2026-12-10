// SPDX-License-Identifier: AGPL-3.0-only
// "Typing" in the window (CONTROL §52, D-231), as in every messenger: a contact's `typing` event shows "typing…" under
// the name in the chat's header (the phone's bar and the computer's header) and in place of the last message in the
// chats list, until an event says off, the contact's message arrives or 15 s pass; the composer tells the daemon
// `typing on` while the person writes, at most once per 5 s, and `off` when the field is cleared, nothing is typed for
// 6 s or the chat is left, only for a contact the presence rule allows.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/phone_chat_header.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

Future<(AppModel, FakeDaemon)> _model({bool phone = true}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  return (m, d);
}

void _typing(AppModel m, ContactInfo c, bool on) =>
    m.handleEvent(TypingEvent(TypingInfo(contact: c.label, linkId: c.linkId, on: on)));

Finder _key(String k) => find.byKey(Key(k));

void main() {
  testWidgets('the phone bar says "typing…" under the name in place of "online", and it goes off after 15 s',
      (t) async {
    final (m, _) = await _model();
    await m.select(emily.linkId);
    final c = m.contactById(emily.linkId)!;
    await t.pumpWidget(XApp(model: m, home: Scaffold(body: Center(child: PhoneChatTitle(c)))));
    await t.pump();
    expect(_key('chat-header-typing'), findsNothing);
    _typing(m, emily, true);
    await t.pump();
    expect(_key('chat-header-typing'), findsOneWidget);
    expect(find.text(en.chatTyping), findsOneWidget);
    expect(_key('chat-header-online'), findsNothing, reason: 'typing takes the line under the name');
    await t.pump(const Duration(seconds: 14));
    expect(_key('chat-header-typing'), findsOneWidget, reason: 'still within its 15 s');
    // A newer event starts the 15 s again
    _typing(m, emily, true);
    await t.pump(const Duration(seconds: 14));
    expect(_key('chat-header-typing'), findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    expect(_key('chat-header-typing'), findsNothing, reason: 'off by itself 15 s after the last event');
  });

  testWidgets("the computer's header shows it too, and an off event clears it", (t) async {
    final (m, _) = await _model(phone: false);
    await m.select(emily.linkId);
    await t.pumpWidget(XApp(model: m, home: Scaffold(body: ChatHeader(m.contactById(emily.linkId)!))));
    await t.pump();
    _typing(m, emily, true);
    await t.pump();
    expect(_key('chat-header-typing'), findsOneWidget);
    _typing(m, emily, false);
    await t.pump();
    expect(_key('chat-header-typing'), findsNothing);
  });

  testWidgets("the chats list shows it in place of the last message, until the contact's message", (t) async {
    final (m, _) = await _model();
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: ContactList())));
    await t.pump(const Duration(milliseconds: 300));
    final row = find.byKey(Key('contact-${emily.label}'));
    expect(find.descendant(of: row, matching: find.text(en.chatTyping)), findsNothing);
    _typing(m, emily, true);
    await t.pump();
    expect(find.descendant(of: row, matching: find.text(en.chatTyping)), findsOneWidget);
    // Only her row
    expect(find.text(en.chatTyping), findsOneWidget);
    // Her message arrives: the row shows it, and typing is over
    m.handleEvent(MessageEvent(
      contact: emily.label,
      linkId: emily.linkId,
      message: msg(200, false, 'On my way', fixedNow),
    ));
    await t.pump();
    expect(find.descendant(of: row, matching: find.text(en.chatTyping)), findsNothing);
    expect(find.descendant(of: row, matching: find.text('On my way')), findsOneWidget);
    expect(m.typingOf(emily.linkId), isFalse);
  });

  testWidgets('the composer says on while the person types, once per 5 s, and off when the field is cleared',
      (t) async {
    final (m, d) = await _model(phone: false);
    await m.select(emily.linkId);
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));
    final field = find.byKey(const Key('composer'));
    List<bool> sent() => [for (final r in d.typingRequests) r.on];

    await t.enterText(field, 'O');
    await t.pump();
    expect(sent(), [true]);
    expect(d.typingRequests.single.contact, emily.label);
    await t.enterText(field, 'On');
    await t.pump(const Duration(seconds: 2));
    await t.enterText(field, 'On m');
    await t.pump();
    expect(sent(), [true], reason: 'within 5 s of the last: nothing more');
    await t.pump(const Duration(seconds: 3));
    await t.enterText(field, 'On my');
    await t.pump();
    expect(sent(), [true, true], reason: 'past 5 s, typing still going: the contact hears it again');
    await t.enterText(field, '');
    await t.pump();
    expect(sent(), [true, true, false], reason: 'cleared: off');
    // Nothing typed for 6 s: off by itself
    await t.enterText(field, 'Hi');
    await t.pump(const Duration(seconds: 7));
    expect(sent(), [true, true, false, true, false]);
  });

  testWidgets('leaving the chat turns it off; a contact the presence rule excludes hears nothing', (t) async {
    final (m, d) = await _model(phone: false);
    await m.select(emily.linkId);
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));
    await t.enterText(find.byKey(const Key('composer')), 'Almost');
    await t.pump();
    expect([for (final r in d.typingRequests) r.on], [true]);
    // Ryan is at level 2 and Normal: this side shows him no presence (D-174)
    await m.select(ryan.linkId);
    await t.pump(const Duration(milliseconds: 400));
    expect([for (final r in d.typingRequests) (r.contact, r.on)], [(emily.label, true), (emily.label, false)],
        reason: 'leaving Emily turned it off');
    await t.enterText(find.byKey(const Key('composer')), 'Hello Ryan');
    await t.pump(const Duration(seconds: 7));
    expect(d.typingRequests.where((r) => r.contact == ryan.label), isEmpty);
  });

  testWidgets('a contact the daemon will not tell is asked once per visit', (t) async {
    final (m, d) = await _model(phone: false);
    d.typingOutcome = 'update';
    await m.select(emily.linkId);
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));
    final field = find.byKey(const Key('composer'));
    await t.enterText(field, 'a');
    await t.pump();
    await t.pump(const Duration(seconds: 6));
    await t.enterText(field, 'ab');
    await t.pump(const Duration(seconds: 7));
    expect(d.typingRequests.length, 1, reason: 'her Antenna does not take it: nothing more this visit');
  });
}

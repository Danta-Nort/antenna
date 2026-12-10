// SPDX-License-Identifier: AGPL-3.0-only
// The "New messages" line (ui/chat/chat_view.dart, state/conversation.dart `newMessagesFrom`; fake daemon): a chat
// opens with the line above its first message that was unread at the opening, as in Telegram and WhatsApp; the opening
// marks them read, and the line stays where it is while the chat is open; when there are more than a screen of them,
// the view starts at the line; after leaving and coming back they are read, and the line is gone.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

/// Emily's chat with 40 numbered messages, the last [unread] of them hers and not read yet.
FakeDaemon _daemon(int unread) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  d.historyMap[emily.linkId] = [
    for (var i = 1; i <= 40; i++)
      msg(200 + i, i <= 40 - unread && i.isEven, 'Message number $i', fixedNow.subtract(Duration(minutes: 60 - i)),
          unread: i > 40 - unread),
  ];
  return d;
}

Future<AppModel> _app(WidgetTester t, FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  t.view.physicalSize = const Size(1440, 700);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 300));
  return m;
}

Future<void> _open(WidgetTester t, AppModel m, ContactInfo c) async {
  await m.select(c.linkId, chat: ThreadKey.person);
  await t.pump();
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

final _messages = find.byKey(const Key('chat-messages'));
Finder _text(String s) => find.descendant(of: _messages, matching: find.text(s));
final _line = find.descendant(of: _messages, matching: find.text(en.chatNewMessagesLine));

void main() {
  testWidgets('the line stands above the first unread message, stays while open, and is gone after leaving',
      (t) async {
    final d = _daemon(3);
    final m = await _app(t, d);
    // The app's start opens the first chat by itself: start from another one, so Emily's opens here for the first time
    await _open(t, m, jordan);
    await _open(t, m, emily);
    expect(_line, findsOneWidget);
    final line = t.getTopLeft(_line).dy;
    expect(line, lessThan(t.getTopLeft(_text('Message number 38')).dy), reason: 'above the first unread one');
    expect(line, greaterThan(t.getTopLeft(_text('Message number 37')).dy), reason: 'below the last read one');
    // The opening marked them read; the line does not move or go while the chat is open
    expect(d.historyMap[emily.linkId]!.where((x) => x.unread), isEmpty);
    await t.pump(const Duration(seconds: 1));
    expect(_line, findsOneWidget);
    // Away and back: they were read, nothing is new
    await _open(t, m, jordan);
    await _open(t, m, emily);
    expect(_line, findsNothing);
    m.dispose();
  });

  testWidgets('more than a screen of new messages: the view starts at the line', (t) async {
    final m = await _app(t, _daemon(30));
    await _open(t, m, jordan);
    await _open(t, m, emily);
    expect(_line, findsOneWidget);
    final list = t.getRect(_messages);
    final y = t.getTopLeft(_line).dy;
    expect(y, greaterThanOrEqualTo(list.top), reason: 'the line is in view');
    expect(y, lessThan(list.top + 80), reason: 'at the top of the view, the first new message under it');
    m.dispose();
  });
}

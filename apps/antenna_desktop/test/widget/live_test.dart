// SPDX-License-Identifier: AGPL-3.0-only
// A contact's live reply through the mailbox (`live/1`, CONTROL §53, D-232) in the window: the bubble grows with a
// cursor; an abort by the sender's check erases its text and says "Message held by the check"; an abort by the writer
// removes it; the daemon's 30 s without frames stops the cursor and frames that come again restart it; the final
// message takes the bubble's place without moving its words.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
const _id = 'a5f0c0de00000000000000000000beef';
final _bubble = find.byKey(const ValueKey('chat-row-stream-$_id'));

Future<AppModel> _open(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  await m.select(emily.linkId);
  t.view.physicalSize = const Size(1440, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 300));
  return m;
}

HistoryItem _final(String id, String text) => HistoryItem(
      seq: 900,
      id: id,
      direction: 'in',
      kind: 'text',
      text: text,
      ts: ms(fixedNow),
      localMs: ms(fixedNow),
      lamport: 90,
      status: 'received',
    );

void main() {
  testWidgets('the live bubble grows with a cursor, and the final message takes its place without a jump', (t) async {
    final m = await _open(t);
    final f = StreamFeed(emily, id: _id);
    m
      ..handleEvent(f.open())
      ..handleEvent(f.chunk('On my way, '));
    await t.pump();
    expect(_bubble, findsOneWidget);
    expect(find.descendant(of: _bubble, matching: find.text(en.streamWriting)), findsOneWidget);
    m.handleEvent(f.chunk('be there at seven.'));
    await t.pump();
    final words = find.descendant(
        of: _bubble, matching: find.textContaining('On my way, be there at seven.', findRichText: true));
    expect(words, findsOneWidget);
    final before = t.getTopLeft(words);
    // The message, then the final event (the order the daemon sends them in)
    m
      ..handleEvent(MessageEvent(
          contact: emily.label, linkId: emily.linkId, message: _final('f-1', 'On my way, be there at seven.')))
      ..handleEvent(f.finalOf('f-1'));
    await t.pump();
    expect(_bubble, findsNothing);
    final row = find.byKey(const ValueKey('chat-row-f-1'));
    final after = find.descendant(
        of: row, matching: find.textContaining('On my way, be there at seven.', findRichText: true));
    expect(after, findsOneWidget, reason: 'the message, and the live bubble no more');
    // The words stay where they were: the live bubble's border is the only difference (one pixel)
    final moved = t.getTopLeft(after) - before;
    expect(moved.dx.abs(), lessThanOrEqualTo(1.0), reason: '$moved');
    expect(moved.dy.abs(), lessThanOrEqualTo(1.0), reason: '$moved');
    expect(m.streamsOf(emily.linkId), isEmpty);
  });

  testWidgets('an abort by the sender\'s check erases the text and says so (en, ru)', (t) async {
    for (final lang in ['en', 'ru']) {
      t.platformDispatcher.localesTestValue = [Locale(lang)];
      addTearDown(t.platformDispatcher.clearLocalesTestValue);
      final m = await _open(t);
      final f = StreamFeed(emily, id: _id);
      m
        ..handleEvent(f.open())
        ..handleEvent(f.chunk('The code is '));
      await t.pump();
      expect(find.descendant(of: _bubble, matching: find.textContaining('The code is', findRichText: true)),
          findsOneWidget);
      m.handleEvent(f.interrupted('blocked', ''));
      await t.pump();
      expect(_bubble, findsOneWidget);
      expect(find.textContaining('The code is', findRichText: true), findsNothing, reason: lang);
      expect(find.byKey(const Key('stream-held')), findsOneWidget);
      expect(find.text(l10nFor(lang).liveHeldByCheck), findsOneWidget, reason: lang);
    }
  });

  testWidgets('an abort by the writer removes the bubble', (t) async {
    final m = await _open(t);
    final f = StreamFeed(emily, id: _id);
    m
      ..handleEvent(f.open())
      ..handleEvent(f.chunk('Let me think'));
    await t.pump();
    expect(_bubble, findsOneWidget);
    m.handleEvent(f.interrupted('cancelled', 'Let me think'));
    await t.pump();
    expect(_bubble, findsNothing);
    expect(m.streamsOf(emily.linkId), isEmpty);
  });

  testWidgets('30 s without frames stop the cursor; frames that come again restart it', (t) async {
    final m = await _open(t);
    final f = StreamFeed(emily, id: _id);
    m
      ..handleEvent(f.open())
      ..handleEvent(f.chunk('Checking'));
    await t.pump();
    expect(find.descendant(of: _bubble, matching: find.text(en.streamWriting)), findsOneWidget);
    m.handleEvent(f.interrupted('timeout', 'Checking'));
    await t.pump();
    expect(find.descendant(of: _bubble, matching: find.text(en.streamWriting)), findsNothing);
    expect(find.descendant(of: _bubble, matching: find.text('Checking')), findsOneWidget);
    m.handleEvent(f.chunk(' again'));
    await t.pump();
    expect(find.descendant(of: _bubble, matching: find.text(en.streamWriting)), findsOneWidget);
    expect(m.streamsOf(emily.linkId).single.text, 'Checking again');
  });
}

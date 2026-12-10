// SPDX-License-Identifier: AGPL-3.0-only
// The class test of T-30: every message kind (text, photo, album, voice, video, file) offers the same actions in every
// chat type (a person, a group, Support, an agent), for the owner's own and for the contact's, and the differences are
// only the table's own (Copy and Select text need words, Edit an own text within 24 hours, Delete for everyone an own
// message within 24 hours, Info an own message). One table drives the phone's menu, the swipe, selection mode and the
// computer's right-click menu (message_menu.dart, message_row.dart), so a kind or a chat can never quietly miss one.

import 'package:antenna_desktop/state/message_actions.dart';
import 'package:flutter_test/flutter_test.dart';

final now = DateTime.utc(2026, 12, 4, 12);

MessageFacts _f(MsgKind kind, ChatKind chat,
        {bool mine = false, Duration age = const Duration(minutes: 5), bool byMyAgent = false, bool onDaemon = true}) =>
    MessageFacts(
      kind: kind,
      chat: chat,
      mine: mine,
      sentAt: now.subtract(age),
      now: now,
      byMyAgent: byMyAgent,
      onDaemon: onDaemon,
      canReact: chat != ChatKind.group && chat != ChatKind.notes,
    );

const _sent = [MsgKind.text, MsgKind.photo, MsgKind.album, MsgKind.voice, MsgKind.video, MsgKind.file];

/// The chats with a second side: a person, a group, Support, an agent. Note to Self has its own row below.
final _withOthers = [for (final c in ChatKind.values) if (c != ChatKind.notes) c];

void main() {
  test('the table: actions × kinds × chat types × mine and theirs', () {
    const a = MsgAction.values;
    for (final chat in _withOthers) {
      for (final kind in _sent) {
        final text = kind == MsgKind.text;
        final theirs = messageActions(_f(kind, chat));
        final mine = messageActions(_f(kind, chat, mine: true));
        expect(theirs, [
          MsgAction.reply,
          if (text) MsgAction.copy,
          MsgAction.forward,
          MsgAction.select,
          if (text) MsgAction.selectText,
          MsgAction.deleteForMe,
        ], reason: 'theirs: $kind in $chat');
        expect(mine, [
          MsgAction.reply,
          if (text) MsgAction.copy,
          MsgAction.forward,
          MsgAction.select,
          if (text) MsgAction.selectText,
          if (text) MsgAction.edit,
          MsgAction.deleteForMe,
          MsgAction.deleteForEveryone,
          MsgAction.info,
        ], reason: 'mine: $kind in $chat');
        // Every action is somewhere in the table
        expect({...theirs, ...mine}.containsAll(text ? a : a.where((x) => x != MsgAction.copy && x != MsgAction.selectText && x != MsgAction.edit)),
            isTrue);
        expect(swipeReplies(_f(kind, chat)), isTrue, reason: 'a swipe answers $kind in $chat');
      }
    }
  });

  test("Note to Self: every kind has the chat's actions, less what needs a second side", () {
    for (final kind in _sent) {
      final text = kind == MsgKind.text;
      for (final age in [const Duration(minutes: 5), const Duration(days: 3)]) {
        final note = messageActions(_f(kind, ChatKind.notes, mine: true, age: age));
        expect(note, [
          MsgAction.reply,
          if (text) MsgAction.copy,
          MsgAction.forward,
          MsgAction.select,
          if (text) MsgAction.selectText,
          // An edit stays on this device: no time limit
          if (text) MsgAction.edit,
          MsgAction.deleteForMe,
        ], reason: '$kind, ${age.inMinutes} min old');
        // The same as in a chat, less Delete for everyone and Info (nobody else has it)
        final direct = messageActions(_f(kind, ChatKind.direct, mine: true));
        expect(direct.where((a) => a != MsgAction.deleteForEveryone && a != MsgAction.info).toList(),
            messageActions(_f(kind, ChatKind.notes, mine: true)),
            reason: '$kind');
        expect(swipeReplies(_f(kind, ChatKind.notes, mine: true, age: age)), isTrue);
        expect(reactable(_f(kind, ChatKind.notes, mine: true)), isFalse);
      }
    }
    expect(messageActions(_f(MsgKind.text, ChatKind.notes, mine: true, onDaemon: false)), [MsgAction.copy]);
  });

  test('the chat type never changes what a kind offers', () {
    for (final kind in _sent) {
      for (final mine in [false, true]) {
        final direct = messageActions(_f(kind, ChatKind.direct, mine: mine));
        for (final chat in _withOthers) {
          expect(messageActions(_f(kind, chat, mine: mine)), direct, reason: '$kind in $chat, mine: $mine');
        }
      }
    }
  });

  test('24 hours: then no Edit and no Delete for everyone, Delete for me stays', () {
    final late = messageActions(_f(MsgKind.text, ChatKind.direct, mine: true, age: const Duration(hours: 24, minutes: 1)));
    expect(late, isNot(contains(MsgAction.edit)));
    expect(late, isNot(contains(MsgAction.deleteForEveryone)));
    expect(late, contains(MsgAction.deleteForMe));
    final edge = messageActions(_f(MsgKind.photo, ChatKind.group, mine: true, age: editWindow));
    expect(edge, contains(MsgAction.deleteForEveryone));
  });

  test("an agent's own message: deleted by the owner, never edited in its name", () {
    final x = messageActions(_f(MsgKind.text, ChatKind.agent, mine: true, byMyAgent: true));
    expect(x, isNot(contains(MsgAction.edit)));
    expect(x, contains(MsgAction.deleteForEveryone));
  });

  test('a deleted message: Select and Delete for me only; one still being sent: Copy only', () {
    for (final chat in _withOthers) {
      expect(messageActions(_f(MsgKind.deleted, chat)), [MsgAction.select, MsgAction.deleteForMe]);
      expect(messageActions(_f(MsgKind.deleted, chat, mine: true)), [MsgAction.select, MsgAction.deleteForMe]);
      expect(reactable(_f(MsgKind.deleted, chat)), isFalse);
    }
    expect(messageActions(_f(MsgKind.text, ChatKind.direct, mine: true, onDaemon: false)), [MsgAction.copy]);
    expect(messageActions(_f(MsgKind.photo, ChatKind.direct, mine: true, onDaemon: false)), isEmpty);
  });

  test('reactions: chats with a contact, not groups (the daemon has none there yet)', () {
    for (final kind in _sent) {
      expect(reactable(_f(kind, ChatKind.direct)), isTrue);
      expect(reactable(_f(kind, ChatKind.support)), isTrue);
      expect(reactable(_f(kind, ChatKind.agent)), isTrue);
      expect(reactable(_f(kind, ChatKind.group)), isFalse);
    }
  });

  test('selection: Forward and Copy only when every message allows them', () {
    final text = _f(MsgKind.text, ChatKind.direct, mine: true);
    final photo = _f(MsgKind.photo, ChatKind.direct);
    final both = selectionActions([text, photo]);
    expect(both.forward, isTrue);
    expect(both.copy, isFalse);
    expect(both.delete, isTrue);
    expect(both.deleteForEveryone, isFalse, reason: 'the photo is theirs');
    expect(selectionActions([text]).deleteForEveryone, isTrue);
    expect(selectionActions(const []).delete, isFalse);
  });

  test('a quote is one line, cut with an ellipsis', () {
    expect(quoteSnippet('  Hello\n\nthere  '), 'Hello there');
    final long = 'x' * 300;
    expect(quoteSnippet(long).runes.length, quoteMaxChars + 1);
    expect(quoteSnippet(long).endsWith('…'), isTrue);
  });
}

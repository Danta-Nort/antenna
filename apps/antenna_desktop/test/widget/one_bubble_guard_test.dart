// SPDX-License-Identifier: AGPL-3.0-only
// One bubble for a message's words (class B of docs/CHECKLIST.md: T-7, T-12, T-20, T-21, T-22). Every chat screen
// draws the words of a message through the one `TextBubble` (lib/ui/chat/text_bubble.dart), so what a text does (an
// @name that opens the person, "Read more", selection, the message's menu on a right click, the quote and
// "Forwarded" over it) is the same in every chat: a group's words in a text of their own made an @name a dead word
// there (T-12). The guard lists the chat screens, opens each with one message, and checks that the words on screen
// are inside a `TextBubble`; and in the source, no screen makes a `BubbleText` of its own. A new chat screen is a row
// of [_Screen].

import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/local_chat_view.dart';
import 'package:antenna_desktop/ui/contacts/pending_chat.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_local.dart';
import '../support/fake_notes.dart';
import '../support/fixtures.dart';

/// Every screen that shows a conversation's messages.
enum _Screen { person, support, agent, group, notes, localAgent, pending }

const _words = 'Guard words for @leo_park';

final _mia = contact('Mia Chen', 71, trust: 4);
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);
final _agent = contact('Build helper', 79, trust: 3, peerKind: 'agent');

/// The type name of the one bubble; by name, so the guard reads the same on code from before it.
const _bubble = 'TextBubble';

Future<void> _open(WidgetTester t, _Screen s, {required bool phone}) async {
  final d = FakeDaemon(contacts: [_mia, _support, _agent], history: {})
    ..protoVersion = 9
    ..supportBuilt = true
    ..notesEnabled = true
    ..localModelsEnabled = true;
  late final Widget view;
  late final Future<void> Function(AppModel m) open;
  switch (s) {
    case _Screen.person || _Screen.support || _Screen.agent:
      final c = switch (s) { _Screen.person => _mia, _Screen.support => _support, _ => _agent };
      d.historyMap[c.linkId] = [msg(901, false, _words, ago(minutes: 3)), msg(902, true, 'Mine: $_words', ago(minutes: 2))];
      view = const ChatView(header: false);
      open = (m) => m.select(c.linkId);
    case _Screen.group:
      d.groupList.add(demoFamily());
      d.groupLinesMap[demoGroupId(1)] = [
        demoText(1, _words, contact: 'alice', linkId: 'a1' * 16, minutesAgo: 3),
        demoText(2, 'Mine: $_words', own: true, minutesAgo: 2),
      ];
      view = GroupChatView(demoGroupId(1));
      open = (m) async {
        await m.refreshGroups();
        await m.loadGroupMessages(demoGroupId(1));
      };
    case _Screen.notes:
      d.noteList.add(demoNote(1, _words, minutesAgo: 1));
      view = const NotesChatView();
      open = (m) => m.refreshNotes();
    case _Screen.localAgent:
      d.localModelList = demoCatalog(smallState: LocalModelState.ready, smallAgents: const ['helper']);
      d.setLocalAgent(demoLocalAgent('helper'));
      d.agentList = [AgentInfo(name: 'helper', createdMs: 0, links: const [], localModel: 'qwen3.5-2b')];
      d.localReply('helper', 'Mine: $_words', _words);
      view = const LocalChatView('helper');
      open = (m) => m.selectLocalAgent('helper');
    case _Screen.pending:
      const p = PendingInfo(id: 'p1', contact: 'Pixel', trust: 3, createdMs: 0, nextMs: 0, expiresMs: 0, waiting: 1);
      d.pendingContacts.add(p);
      d.heldTexts['p1'] = ['Mine: $_words'];
      view = const PendingChatPage('p1');
      open = (m) async {};
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  await open(m);
  t.view.physicalSize = phone ? const Size(390, 844) : const Size(1100, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: view),
    ),
  ));
  await t.pumpAndSettle();
}

void main() {
  for (final phone in [true, false]) {
    for (final s in _Screen.values) {
      if (phone && s == _Screen.localAgent) continue; // a local agent runs on a computer only
      testWidgets('${s.name} on a ${phone ? 'phone' : 'computer'}: every message\'s words are in the one bubble',
          (t) async {
        await _open(t, s, phone: phone);
        final words = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(_words));
        expect(words, findsWidgets, reason: '${s.name}: the message on screen');
        final outside = [
          for (final e in words.evaluate())
            if (find.ancestor(of: find.byWidget(e.widget), matching: find.byWidgetPredicate((w) => '${w.runtimeType}' == _bubble))
                .evaluate()
                .isEmpty)
              (e.widget as RichText).text.toPlainText(),
        ];
        expect(outside, isEmpty, reason: '${s.name}: words drawn outside the one bubble');
      });
    }
  }

  test('no screen makes a BubbleText of its own: the words go through TextBubble', () {
    final own = <String>[];
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final path = f.path.replaceAll(r'\', '/');
      if (path.endsWith('ui/chat/text_bubble.dart') || path.endsWith('ui/chat/bubble_text.dart')) continue;
      final lines = f.readAsLinesSync();
      for (final (i, l) in lines.indexed) {
        if (RegExp(r'\bBubbleText\(').hasMatch(l)) own.add('$path:${i + 1}');
      }
    }
    expect(own, isEmpty, reason: 'a message\'s words are drawn by TextBubble (lib/ui/chat/text_bubble.dart)');
  });
}

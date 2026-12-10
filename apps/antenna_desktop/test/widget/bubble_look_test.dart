// SPDX-License-Identifier: AGPL-3.0-only
// The two fills of every message bubble (T-36, D-UI-49; theme/tokens.dart `XBubble`): a tester's dark chat showed the
// other side's bubbles on almost the chat's own color, told apart only by a hairline, so the chat did not read as a
// conversation. As in Signal and Telegram: the other side's bubble is a surface clearly lighter than the chat's
// background (≥ 1.3:1 in the dark theme, a visible grey on white in the light one), mine the brand blue; the words on
// each are easy to read (the other side's ≥ 7:1, mine white on the brand blue as the brand allows, ≥ 4.5:1; the time
// ≥ 4.5:1). The ratios are computed from the palettes, so a change of a color cannot bring the flat chat back. And
// every bubble kind takes one of the two fills: a text, a voice message, a file, a quote, in a person's chat, a group,
// Note to Self and an agent's chat, on a phone, in both themes.

import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/local_chat_view.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_local.dart';
import '../support/fake_notes.dart';
import '../support/fake_voice.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import 'contrast_test.dart' show contrast;

/// The fill of the nearest decorated box around [f] (the bubble the words sit on).
Color? _fillAround(WidgetTester t, Finder f) {
  for (final e in find.ancestor(of: f, matching: find.byType(Container)).evaluate()) {
    final c = e.widget as Container;
    final d = c.decoration;
    if (d is BoxDecoration && d.color != null) return d.color;
    if (c.color != null) return c.color;
  }
  return null;
}

Future<void> _host(WidgetTester t, AppModel m, Widget view) async {
  t.view.physicalSize = const Size(390, 2400);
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

AppModel _model(FakeDaemon d) =>
    AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;

FileInfo _voice(int seed, {required bool out, required DateTime at}) {
  final f = demoFile(seed,
      from: emily,
      direction: out ? 'out' : 'in',
      name: 'voice-20261201-10150$seed.m4a',
      size: 9000,
      mime: voiceMime,
      state: out ? 'sent' : 'accepted',
      verdict: 'clean',
      dest: out ? null : 'shared',
      at: at);
  return FileInfo(
    id: f.id,
    contact: f.contact,
    linkId: f.linkId,
    direction: f.direction,
    name: f.name,
    size: f.size,
    blake3: f.blake3,
    senderMime: f.senderMime,
    state: f.state,
    verdict: f.verdict,
    mime: f.mime,
    dest: f.dest,
    messageId: f.messageId,
    createdMs: f.createdMs,
    media: FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: [for (var i = 0; i < 64; i++) (i * 4) % 256]),
  );
}

void main() {
  for (final (name, p) in [('light', XPalette.light), ('dark', XPalette.dark)]) {
    group('$name theme: the numbers', () {
      // The chat's background is bg1 in every chat (a person's, a group, Note to Self, an agent's)
      test('the other side\'s bubble stands apart from the chat\'s background', () {
        final apart = contrast(p.inFill, p.bg1);
        expect(apart, greaterThanOrEqualTo(p.isDark ? 1.3 : 1.15),
            reason: 'inFill on bg1 is ${apart.toStringAsFixed(2)}:1');
        // Not the field's color either: the old incoming fill (bg2) was 1.07:1 on the dark background
        expect(p.inFill, isNot(p.bg2));
      });
      test('mine is the brand blue and stands apart from the background and from theirs', () {
        expect(p.outFill, XPalette.brand);
        expect(contrast(p.outFill, p.bg1), greaterThanOrEqualTo(3));
        expect(contrast(p.outFill, p.inFill), greaterThanOrEqualTo(2));
      });
      test('the words on each fill', () {
        expect(contrast(p.text, p.inFill), greaterThanOrEqualTo(7), reason: 'their words, AAA');
        expect(contrast(p.inMeta, p.inFill), greaterThanOrEqualTo(4.5), reason: 'their time');
        expect(contrast(p.accent, p.inFill), greaterThanOrEqualTo(4.5), reason: 'an @name, Read more');
        for (final (what, c) in [('ok', p.ok), ('warn', p.warn), ('danger', p.danger), ('textDim', p.textDim)]) {
          expect(contrast(c, p.inFill), greaterThanOrEqualTo(4.5), reason: '$what on a received file\'s bubble');
        }
        // White on the brand blue is 5.2:1: AA, as the brand fixes it (DESIGN "Brand"; Signal's blue is 4.9:1)
        expect(contrast(p.outText, p.outFill), greaterThanOrEqualTo(4.5), reason: 'my words');
        expect(contrast(p.outMeta, p.outFill), greaterThanOrEqualTo(4.5), reason: 'my time');
        expect(contrast(p.text, p.agentFill), greaterThanOrEqualTo(4.5), reason: 'my agent\'s words');
      });
    });
  }

  group('every bubble kind takes one of the two fills', () {
    setUp(() => VoiceNotes.instance = FakeVoiceNotes());
    tearDown(() {
      VoiceNotes.instance = null;
      XColors.palette = XPalette.light;
    });

    for (final (name, p) in [('light', XPalette.light), ('dark', XPalette.dark)]) {
      testWidgets('$name: a person\'s chat (text, quote, voice, file), a group, Note to Self, an agent\'s chat',
          (t) async {
        XColors.palette = p;
        // A person's chat
        final d = FakeDaemon(contacts: demoContacts(), history: {})..protoVersion = 9;
        final theirs = msg(101, false, 'Their words', ago(minutes: 50));
        final mine = msg(102, true, 'My words', ago(minutes: 45));
        final quote = HistoryItem(
            seq: 103, id: hex(103 * 7 + 3), direction: 'out', kind: 'text', text: 'My answer', //
            ts: ms(ago(minutes: 44)), localMs: ms(ago(minutes: 44)), lamport: 103, status: 'delivered',
            reply: ReplyView(id: theirs.id, snippet: 'Quoted words', found: true));
        final vIn = _voice(1, out: false, at: ago(minutes: 40));
        final vOut = _voice(2, out: true, at: ago(minutes: 35));
        final fIn = demoFile(3, from: emily, name: 'agenda.pdf', size: 9000, mime: 'application/pdf',
            state: 'accepted', verdict: 'clean', dest: 'shared', at: ago(minutes: 30));
        final fOut = demoFile(4, from: emily, direction: 'out', name: 'plan.pdf', size: 9000,
            mime: 'application/pdf', state: 'sent', verdict: 'clean', at: ago(minutes: 25));
        for (final f in [vIn, vOut, fIn, fOut]) {
          d.fileMap[f.id] = f;
        }
        d.historyMap[emily.linkId] = [
          theirs, mine, quote, //
          fileMsg(104, vIn, ago(minutes: 40)), fileMsg(105, vOut, ago(minutes: 35)),
          fileMsg(106, fIn, ago(minutes: 30)), fileMsg(107, fOut, ago(minutes: 25)),
        ];
        final m = _model(d);
        await m.connect();
        await m.select(emily.linkId);
        await _host(t, m, const ChatView(header: false));
        expect(_fillAround(t, find.text('Their words')), p.inFill, reason: 'their text');
        expect(_fillAround(t, find.text('My words')), p.outFill, reason: 'my text');
        expect(_fillAround(t, find.text('My answer')), p.outFill, reason: 'my reply');
        for (final (f, fill) in [(vIn, p.inFill), (vOut, p.outFill)]) {
          final bubble = t.widget<Container>(find.byKey(Key('chat-voice-${f.id.substring(0, 8)}')));
          expect((bubble.decoration! as BoxDecoration).color, fill, reason: 'a voice message, ${f.direction}');
          expect((bubble.decoration! as BoxDecoration).border, isNull, reason: 'no hairline');
        }
        for (final (f, fill) in [(fIn, p.inFill), (fOut, p.outFill)]) {
          final bubble = t.widget<Container>(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
          expect((bubble.decoration! as BoxDecoration).color, fill, reason: 'a file, ${f.direction}');
        }
        await t.pumpWidget(const SizedBox());

        // A group
        final g = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
        g.groupList.add(demoFamily());
        g.groupLinesMap[demoGroupId(1)] = [
          demoText(1, 'A member speaks', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
          demoText(2, 'I answer', own: true, minutesAgo: 10),
        ];
        final gm = _model(g);
        await gm.connect();
        await gm.refreshGroups();
        await gm.loadGroupMessages(demoGroupId(1));
        await _host(t, gm, GroupChatView(demoGroupId(1)));
        expect(_fillAround(t, find.text('A member speaks')), p.inFill, reason: 'a member\'s text in a group');
        expect(_fillAround(t, find.text('I answer')), p.outFill, reason: 'my text in a group');
        await t.pumpWidget(const SizedBox());

        // Note to Self: all mine
        final n = FakeDaemon(contacts: demoContacts(), history: demoHistory())
          ..protoVersion = 9
          ..notesEnabled = true;
        n.noteList.add(demoNote(1, 'Buy milk', minutesAgo: 1));
        final nm = _model(n);
        await nm.connect();
        await nm.refreshNotes();
        await _host(t, nm, const NotesChatView());
        expect(_fillAround(t, find.text('Buy milk')), p.outFill, reason: 'a note');
        await t.pumpWidget(const SizedBox());

        // An agent's chat on this computer
        final l = FakeDaemon(contacts: demoContacts(), history: demoHistory())
          ..protoVersion = 9
          ..localModelsEnabled = true;
        l.localModelList = demoCatalog(smallState: LocalModelState.ready, smallAgents: const ['helper']);
        l.setLocalAgent(demoLocalAgent('helper'));
        l.agentList = [AgentInfo(name: 'helper', createdMs: 0, links: const [], localModel: 'qwen3.5-2b')];
        l.localReply('helper', 'Show me the log', 'Here it is');
        final lm = _model(l);
        await lm.connect();
        await lm.selectLocalAgent('helper');
        await _host(t, lm, const LocalChatView('helper'));
        expect(_fillAround(t, find.text('Show me the log')), p.outFill, reason: 'my words to an agent');
        expect(_fillAround(t, find.text('Here it is')), p.inFill, reason: 'an agent\'s answer');
      });
    }
  });
}

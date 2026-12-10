// SPDX-License-Identifier: AGPL-3.0-only
// The time and the delivery mark of every message (T-36; ui/chat/message_marks.dart `MessageMeta`): a tester saw two
// checks under his texts, a check on a photo and nothing at all on his voice messages. The class: in a person's chat,
// every kind of my own message (a text, a voice message, a photo, an album, a file, a video, a forwarded one, a reply)
// shows its time and the same delivery mark in the same place, with the state the core gave it (one check sent, two
// delivered, two coloured read); the other side's messages of every kind show their time and no mark. In a group, the
// own message of every kind says who has it under it (D-191). On a phone and on a computer.

import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/format.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart' show DeliveryMark;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_voice.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

HistoryItem _text(int seq, bool out, String text, DateTime at,
        {String status = 'delivered', bool forwarded = false, ReplyView? reply}) =>
    HistoryItem(
      seq: seq,
      id: hex(seq * 7 + 3),
      direction: out ? 'out' : 'in',
      kind: 'text',
      text: text,
      ts: ms(at),
      localMs: ms(at),
      lamport: seq,
      status: out ? status : 'received',
      forwarded: forwarded,
      reply: reply,
    );

FileInfo _file(int seed, {required bool out, required String name, required String mime, required DateTime at}) {
  final f = demoFile(seed,
      from: emily,
      direction: out ? 'out' : 'in',
      name: name,
      size: 48000,
      mime: mime,
      state: out ? 'sent' : 'accepted',
      verdict: 'clean',
      dest: out ? null : 'shared',
      at: at);
  if (mime != voiceMime) return f;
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

/// One case: the message (its row's ID), what it is, and the mark it must show (`null`: the other side's, no mark).
typedef _Case = (String id, String kind, Delivery? mark);

/// Emily's chat with one message of every kind each way; the cases to check.
(FakeDaemon, List<_Case>) _daemon() {
  final d = FakeDaemon(contacts: demoContacts(), history: {})..protoVersion = 9;
  final h = <HistoryItem>[];
  final cases = <_Case>[];
  var seq = 100;
  var minutes = 200;
  DateTime next() => ago(minutes: minutes -= 10);
  void text(bool out, String words, {String status = 'delivered', bool forwarded = false, ReplyView? reply,
      String? kind}) {
    final x = _text(++seq, out, words, next(), status: status, forwarded: forwarded, reply: reply);
    h.add(x);
    cases.add((x.id, kind ?? (out ? 'my text' : 'their text'), out ? Delivery.parse(status) : null));
  }

  void file(bool out, String name, String mime, {String status = 'delivered', String? kind, bool forwarded = false}) {
    final at = next();
    final f = _file(++seq, out: out, name: name, mime: mime, at: at);
    d.fileMap[f.id] = f;
    final x = fileMsg(seq, f, at, status: out ? status : null);
    h.add(forwarded
        ? HistoryItem(
            seq: x.seq, id: x.id, direction: x.direction, kind: x.kind, text: x.text, ts: x.ts, localMs: x.localMs, //
            lamport: x.lamport, status: x.status, forwarded: true)
        : x);
    cases.add((x.id, kind ?? '${out ? 'my' : 'their'} $name', out ? Delivery.parse(status) : null));
  }

  text(true, 'Ok', status: 'read');
  file(true, 'voice-20261201-101500.m4a', voiceMime, status: 'read', kind: 'my voice message');
  text(false, 'Nice');
  file(true, 'IMG_0001.png', 'image/png', status: 'delivered', kind: 'my photo');
  text(false, 'Wow');
  // Two photos within the album's gap: one album, its row the first photo's, its mark the last one's
  final at = next();
  final a1 = _file(++seq, out: true, name: 'IMG_0002.png', mime: 'image/png', at: at);
  final a2 = _file(++seq, out: true, name: 'IMG_0003.png', mime: 'image/png', at: at.add(const Duration(seconds: 5)));
  d.fileMap[a1.id] = a1;
  d.fileMap[a2.id] = a2;
  h
    ..add(fileMsg(seq - 1, a1, at, status: 'read'))
    ..add(fileMsg(seq, a2, at.add(const Duration(seconds: 5)), status: 'read'));
  cases.add((a1.messageId!, 'my album', Delivery.read));
  text(false, 'Lovely');
  // Two photos with a voice message right after: the voice message is their caption and carries the time and mark
  final at2 = next();
  final b1 = _file(++seq, out: true, name: 'IMG_0005.png', mime: 'image/png', at: at2);
  final b2 = _file(++seq, out: true, name: 'IMG_0006.png', mime: 'image/png', at: at2.add(const Duration(seconds: 5)));
  final bv = _file(++seq,
      out: true, name: 'voice-20261201-101700.m4a', mime: voiceMime, at: at2.add(const Duration(seconds: 10)));
  for (final f in [b1, b2, bv]) {
    d.fileMap[f.id] = f;
  }
  h
    ..add(fileMsg(seq - 2, b1, at2, status: 'delivered'))
    ..add(fileMsg(seq - 1, b2, at2.add(const Duration(seconds: 5)), status: 'delivered'))
    ..add(fileMsg(seq, bv, at2.add(const Duration(seconds: 10)), status: 'read'));
  cases.add((b1.messageId!, 'my album with a voice message under it', Delivery.read));
  text(false, 'Heard it');
  file(true, 'boarding_pass.pdf', 'application/pdf', status: 'in_mailbox', kind: 'my file');
  file(true, 'IMG_0004.MOV', 'video/quicktime', status: 'delivered', kind: 'my video');
  text(true, 'Look at this', status: 'delivered', forwarded: true, kind: 'my forwarded text');
  file(true, 'menu.pdf', 'application/pdf', status: 'read', kind: 'my forwarded file', forwarded: true);
  final theirs = h.firstWhere((x) => x.direction == 'in');
  text(true, 'Yes', status: 'read', reply: ReplyView(id: theirs.id, snippet: theirs.text, found: true),
      kind: 'my reply');
  file(false, 'voice-20261201-111500.m4a', voiceMime, kind: 'their voice message');
  file(false, 'IMG_0100.png', 'image/png', kind: 'their photo');
  text(false, 'See you');
  file(false, 'agenda.pdf', 'application/pdf', kind: 'their file');
  d.historyMap[emily.linkId] = h;
  return (d, cases);
}

Future<AppModel> _open(WidgetTester t, FakeDaemon d, {required bool phone, Widget? view}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  if (view == null) await m.select(emily.linkId);
  // Tall enough that every row is built at once
  t.view.physicalSize = Size(phone ? 390 : 1200, 6000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: view ?? const ChatView(header: false)),
    ),
  ));
  await t.pumpAndSettle();
  return m;
}

void main() {
  setUp(() => VoiceNotes.instance = FakeVoiceNotes());
  tearDown(() => VoiceNotes.instance = null);

  for (final phone in [true, false]) {
    final where = phone ? 'phone' : 'computer';
    testWidgets('$where: every kind of my message shows its time and its delivery mark; theirs their time', (t) async {
      final (d, cases) = _daemon();
      final m = await _open(t, d, phone: phone);
      // Every kind is checked, and every one that is wrong is named
      final wrong = <String>[];
      for (final (id, kind, mark) in cases) {
        final row = find.byKey(ValueKey('chat-row-$id'));
        if (row.evaluate().length != 1) {
          wrong.add('$kind: no row');
          continue;
        }
        final marks = find.descendant(of: row, matching: find.byType(DeliveryMark)).evaluate().toList();
        final at = m.chats[emily.linkId]!.entries.firstWhere((e) => e.id == id).at;
        final times = find.descendant(of: row, matching: find.text(hhmm(at))).evaluate().length;
        if (times != 1) wrong.add('$kind: its time shown $times times');
        if (mark == null) {
          if (marks.isNotEmpty) wrong.add('$kind: a delivery mark on the other side\'s message');
        } else if (marks.length != 1) {
          wrong.add('$kind: ${marks.length} delivery marks');
        } else if ((marks.single.widget as DeliveryMark).delivery != mark) {
          wrong.add('$kind: ${(marks.single.widget as DeliveryMark).delivery.name}, the core said ${mark.name}');
        }
      }
      expect(wrong, isEmpty);
    });
  }

  testWidgets('a group: my own message of every kind says who has it under it', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
    d.groupList.add(demoFamily());
    final photo = demoFile(301,
        from: emily, direction: 'out', name: 'IMG_0300.png', size: 9000, mime: 'image/png', state: 'sent',
        verdict: 'clean', at: ago(minutes: 20));
    final pdf = demoFile(302,
        from: emily, direction: 'out', name: 'plan.pdf', size: 9000, mime: 'application/pdf', state: 'sent',
        verdict: 'clean', at: ago(minutes: 10));
    d.fileMap[photo.id] = photo;
    d.fileMap[pdf.id] = pdf;
    GroupMessage ownFile(int n, FileInfo f, int minutesAgo) {
      final x = demoFileMessage(n, f.id, name: f.name, mime: f.senderMime, own: true, minutesAgo: minutesAgo);
      return GroupMessage(
          id: x.id, author: x.author, own: true, ts: x.ts, kind: 'file', fileName: x.fileName, file: x.file, //
          delivery: GroupDelivery(id: x.id, deliveredTo: 1, recipients: 2));
    }

    d.groupLinesMap[demoGroupId(1)] = [
      demoText(1, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 40),
      demoText(2, 'Ok', own: true, minutesAgo: 30, delivered: (2, 2)),
      demoText(3, 'Good', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 25),
      ownFile(4, photo, 20),
      demoText(5, 'Nice', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 15),
      ownFile(6, pdf, 10),
    ];
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    await m.refreshGroups();
    await m.loadGroupMessages(demoGroupId(1));
    t.view.physicalSize = const Size(390, 3000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: GroupChatView(demoGroupId(1))),
      ),
    ));
    await t.pumpAndSettle();
    for (final x in m.linesOf(demoGroupId(1)).where((x) => x.own)) {
      expect(find.byKey(Key('group-delivery-${x.id}')), findsOneWidget, reason: 'my ${x.kind}: who has it');
    }
  });
}

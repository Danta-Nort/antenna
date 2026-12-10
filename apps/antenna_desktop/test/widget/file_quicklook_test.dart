// SPDX-License-Identifier: AGPL-3.0-only
// Files on the phone (D-220), the class tests of docs/CHECKLIST.md "Media": a file shows what it holds, not its
// format (its title and a content icon, never `contract.pdf` as the headline), in every chat type, received and sent;
// a tap on any file that is not a photo or a video opens it in Antenna's own Quick Look through one path; and Quick
// Look only ever gets the copy the gate lets through (D-165): never a file still on its way, being checked, waiting,
// held, flagged, from a contact the photo gate keeps out, or with a broken container. Videos are not changed here.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/message_ops.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/message_marks.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import 'camera_media_test.dart' show FakeMediaShow;

/// A person (level 4), Support (its fixed level 2; every contact is Normal by default) and a person with an agent.
final _mia = contact('Mia Chen', 71, trust: 4, closeness: 'normal');
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername, closeness: 'normal');
final _lena = contact('Lena Ortiz', 79,
    trust: 3,
    peerKind: 'mixed',
    closeness: 'normal',
    agents: [PeerAgent(name: 'helper', state: 'active', sinceMs: ms(ago(days: 1)))]);

/// The kinds of file a person sends, by name and type, with the title each must show.
const _kinds = [
  ('contract.pdf', 'application/pdf', 'contract'),
  ('Letter to the bank.docx', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'Letter to the bank'),
  ('Budget 2027.xlsx', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', 'Budget 2027'),
  ('notes.txt', 'text/plain', 'notes'),
  ('photos.zip', 'application/zip', 'photos'),
  ('song.mp3', 'audio/mpeg', 'song'),
];

void main() {
  late Directory dir;
  late FakeMediaShow os;
  final wasPhoneOs = isPhoneOs;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-quicklook-');
    os = FakeMediaShow(phone: true)..dir = dir;
    MediaShow.instance = os;
    isPhoneOs = true;
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
  });
  tearDown(() {
    MediaShow.instance = null;
    OutgoingStaging.instance = null;
    isPhoneOs = wasPhoneOs;
    dir.deleteSync(recursive: true);
  });

  var seq = 0;

  /// Where each file's bytes are (file ID → path): a received file's saved copy, a sent file's own.
  final paths = <String, String>{};

  /// File [name] of [c] with the history line the chat shows it by: received (saved where the daemon saves it) or sent
  /// (the owner's own, still where it was sent from). [agent]: in the contact's agent's chat.
  (FileInfo, HistoryItem) doc(ContactInfo c, String name, String mime,
      {bool incoming = true,
      String state = 'accepted',
      String? verdict = 'clean',
      List<FileFinding> findings = const [],
      List<String> labels = const [],
      FileHeld? held,
      String? agent}) {
    final n = ++seq;
    final folder = Directory('${dir.path}/f$n')..createSync();
    final path = '${folder.path}/$name';
    File(path).writeAsStringSync('content of $name');
    final at = ms(ago(minutes: 60 - n));
    final message = hex(0xD0C0 + n);
    final f = FileInfo(
      id: hex(0xF1A0 + n, 32),
      contact: c.label,
      linkId: c.linkId,
      direction: incoming ? 'in' : 'out',
      name: name,
      size: 2048,
      blake3: hex(0xB3B0 + n),
      senderMime: mime,
      mime: incoming && verdict != null ? mime : null,
      verdict: incoming ? verdict : null,
      findings: findings,
      labels: labels,
      held: held,
      state: state,
      savedPath: incoming ? path : null,
      messageId: message,
      createdMs: at,
    );
    paths[f.id] = path;
    final h = HistoryItem(
        seq: 700 + n,
        id: message,
        direction: incoming ? 'in' : 'out',
        kind: 'file',
        text: 'file: $name (2048 bytes, $mime, blake3 ${hex(0xB3B0 + n, 16)})',
        ts: at,
        localMs: at,
        lamport: 700 + n,
        status: incoming ? 'received' : 'delivered',
        viaAgent: incoming ? agent : null,
        to: !incoming && agent != null ? 'agent' : null,
        toAgent: incoming ? null : agent);
    return (f, h);
  }

  Future<(AppModel, FakeDaemon)> model({List<FileInfo> files = const [], void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia, _support, _lena], history: demoHistory());
    setUp?.call(d);
    for (final f in files) {
      d.fileMap[f.id] = f;
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = true;
    await m.connect();
    return (m, d);
  }

  Future<void> host(WidgetTester t, AppModel m, Widget Function(BuildContext context, AppModel m) body) async {
    t.view.physicalSize = const Size(390, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Builder(builder: (context) => body(context, AppScope.of(context)))),
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
  }

  Future<void> settle(WidgetTester t) async {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  String shownText(WidgetTester t) =>
      [for (final w in t.widgetList<RichText>(find.byType(RichText))) w.text.toPlainText()].join('\n');

  /// Every kind's title shows and no name with its extension does.
  void titlesShow(WidgetTester t, {required String where, List<String> names = const []}) {
    final text = shownText(t);
    for (final (name, _, title) in _kinds) {
      expect(text, isNot(contains(name)), reason: '$where: "$name" shows its format as its headline');
      expect(text, contains(title), reason: '$where: "$title" is what it is called');
    }
  }

  Widget timeline(BuildContext context, AppModel m, ContactInfo c) =>
      ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!));

  /// Received and sent files of every kind in [c]'s chat ([agent]: its agent's chat).
  Future<(AppModel, List<FileInfo>)> linkChat(WidgetTester t, ContactInfo c, {String? agent}) async {
    final made = [
      for (final (name, mime, _) in _kinds) doc(c, name, mime, agent: agent),
      for (final (name, mime, _) in _kinds) doc(c, 'sent-$name', mime, incoming: false, agent: agent),
    ];
    final (m, _) = await model(files: [for (final (f, _) in made) f]);
    // The owner's own sent files, where this window sent them from
    for (final (f, _) in made.where((x) => !x.$1.incoming)) {
      m.noteGroupFileSent(f.id, origin: paths[f.id]);
    }
    m.chats[c.linkId] = ChatThread()..entries.addAll([for (final (_, h) in made) ChatEntry.fromHistory(h)]);
    m.showThread(c.linkId, agent == null ? ThreadKey.person : ThreadKey.agent(agent));
    await host(t, m, (context, m) => timeline(context, m, c));
    await settle(t);
    return (m, [for (final (f, _) in made) f]);
  }

  for (final (where, c, agent) in [
    ('a person\'s chat', _mia, null),
    ('Support', _support, null),
    ('an agent\'s chat', _lena, 'helper'),
  ]) {
    testWidgets('a file shows its title and a content icon, not its format, in $where, received and sent', (t) async {
      final (_, files) = await linkChat(t, c, agent: agent);
      expect(find.byType(FileRowCompact), findsNWidgets(files.length), reason: '$where: every file is in the chat');
      titlesShow(t, where: where);
      final icons = {for (final w in t.widgetList<Icon>(find.byType(Icon))) w.icon};
      expect(icons, containsAll([Icons.picture_as_pdf_outlined, Icons.article_outlined, Icons.table_chart_outlined]),
          reason: '$where: the icon says what it holds');
    });

    testWidgets('a tap on a received or a sent file opens it in Quick Look, the saved copy, in $where', (t) async {
      final (_, files) = await linkChat(t, c, agent: agent);
      for (final f in files) {
        await t.ensureVisible(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
        await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
        await settle(t);
        expect(os.previewed, isNotEmpty, reason: '$where: ${f.name} opens in Quick Look');
        expect(os.previewed.last, paths[f.id], reason: '$where: ${f.name}: the saved copy, or the owner\'s own');
      }
      expect(os.previewed, hasLength(files.length), reason: '$where: one Quick Look per tap, never the share sheet');
      expect(os.shared, isEmpty);
    });
  }

  testWidgets('a group: titles, not formats, and a tap opens Quick Look, received and sent', (t) async {
    final gid = demoGroupId(1);
    final received = [for (final (name, mime, _) in _kinds) doc(_mia, name, mime).$1];
    final sent = [for (final (name, mime, _) in _kinds) doc(_mia, 'sent-$name', mime, incoming: false).$1];
    final (m, d) = await model(
        files: [...received, ...sent],
        setUp: (d) => d
          ..protoVersion = 8
          ..groupList.add(demoFamily()));
    var i = 0;
    d.groupLinesMap[gid] = [
      for (final f in [...received, ...sent])
        GroupMessage(
          id: 'd${(++i).toString().padLeft(63, '0')}',
          author: f.incoming ? demoMember(1) : demoMember(0),
          contact: f.incoming ? _mia.label : '',
          linkId: _mia.linkId,
          own: !f.incoming,
          ts: groupNow - 60000 + i,
          kind: 'file',
          fileName: f.name,
          file: GroupFileRef(id: f.id, size: f.size, senderMime: f.senderMime, linkId: _mia.linkId),
        ),
    ];
    for (final f in sent) {
      m.noteGroupFileSent(f.id, origin: paths[f.id]);
    }
    await m.refreshGroups();
    await m.loadGroupMessages(gid);
    await host(t, m, (context, m) => GroupChatView(gid));
    await settle(t);
    titlesShow(t, where: 'a group');
    for (final f in [...received, ...sent]) {
      final row = find.byKey(Key('file-row-${f.id.substring(0, 8)}'));
      await t.ensureVisible(row);
      await t.tap(row);
      await settle(t);
      expect(os.previewed.last, paths[f.id], reason: 'a group: ${f.name} opens in Quick Look');
    }
    expect(os.previewed, hasLength(received.length + sent.length));
  });

  testWidgets('Note to Self: titles, not formats, and a tap on a saved note file opens Quick Look', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    var n = 0;
    for (final (name, mime, _) in _kinds) {
      final p = File('${dir.path}/note-${++n}-$name')..writeAsStringSync('note $name');
      d.noteList.add(NoteInfo(
          id: 'n$n',
          seq: n,
          ts: ms(ago(minutes: 30 - n)),
          kind: 'file',
          file: NoteFileInfo(name: name, size: 12, mime: mime, state: 'saved', path: p.path)));
    }
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    titlesShow(t, where: 'Note to Self');
    for (var i = 1; i <= _kinds.length; i++) {
      // A note's audio file is its voice line; every other kind is a file line
      final line = find.byKey(Key('note-file-n$i'));
      if (line.evaluate().isEmpty) continue;
      await t.ensureVisible(line);
      await t.tap(line);
      await settle(t);
      expect(os.previewed.last, contains('note-$i-'), reason: 'Note to Self: ${_kinds[i - 1].$1} opens in Quick Look');
    }
    expect(os.previewed, isNotEmpty);
  });

  testWidgets('a quote of a file says its title', (t) async {
    final (f, h) = doc(_mia, 'contract.pdf', 'application/pdf');
    final (m, _) = await model(files: [f]);
    m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
    await host(
        t,
        m,
        (context, m) => QuoteInBubble(
            chat: MsgChat.link(_mia.linkId),
            reply: ReplyView(id: f.messageId!, snippet: f.name, own: false, found: true),
            messageId: hex(0xAB)));
    expect(shownText(t), contains('contract'));
    expect(shownText(t), isNot(contains('contract.pdf')));
  });

  testWidgets('a video is not changed here: its own look and player, never Quick Look', (t) async {
    final (f, h) = doc(_mia, 'clip.mp4', 'video/mp4');
    final (m, _) = await model(files: [f]);
    m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
    await host(t, m, (context, m) => timeline(context, m, _mia));
    await settle(t);
    expect(fileLookOf(m, f), FileLook.video);
    expect(find.byType(ChatVideo), findsOneWidget);
    await t.tap(find.byType(ChatVideo));
    await settle(t);
    expect(os.previewed, isEmpty, reason: 'a video plays in the system player, never in Quick Look');
  });

  group('the gate: Quick Look never gets a file the gate holds', () {
    // Each received in a blocked state, with a real file at its saved path, so only the gate can keep it out
    final blocked = <(String, FileInfo Function())>[
      ('offered', () => doc(_mia, 'a.pdf', 'application/pdf', state: 'offered', verdict: null).$1),
      ('downloaded', () => doc(_mia, 'b.pdf', 'application/pdf', state: 'downloaded', verdict: null).$1),
      ('checking', () => doc(_mia, 'c.pdf', 'application/pdf', state: 'downloaded', verdict: null).$1),
      ('waiting for the owner', () => doc(_mia, 'd.pdf', 'application/pdf', state: 'checked').$1),
      (
        'held by the gate',
        () => doc(_mia, 'e.pdf', 'application/pdf',
            state: 'checked', verdict: 'suspicious', held: const FileHeld(code: 'executable')).$1
      ),
      (
        'a threat the owner kept',
        () => doc(_mia, 'f.pdf', 'application/pdf',
            verdict: 'threat',
            findings: const [FileFinding(code: 'pdf_javascript', severity: 'threat', detail: 'script')]).$1
      ),
      (
        'suspicious, kept',
        () => doc(_mia, 'g.pdf', 'application/pdf',
            verdict: 'suspicious',
            findings: const [FileFinding(code: 'pdf_launch', severity: 'suspicious', detail: 'launch')]).$1
      ),
      (
        'a failed check, kept',
        () => doc(_mia, 'h.pdf', 'application/pdf',
            verdict: 'failed', findings: const [FileFinding(code: 'timeout', severity: 'threat', detail: 'slow')]).$1
      ),
      (
        'a broken container',
        () => doc(_mia, 'i.pdf', 'application/pdf', labels: const ['malformed_media']).$1
      ),
      (
        'a contact the photo gate keeps out (level 2, Limited)',
        () => doc(contact('Sam Reed', 83, trust: 2, closeness: 'limited'), 'j.pdf', 'application/pdf').$1
      ),
    ];
    for (final (why, make) in blocked) {
      testWidgets('$why: a tap does not open Quick Look', (t) async {
        final f = make();
        final (m, _) = await model(files: [f]);
        await host(t, m, (context, m) => SingleChildScrollView(child: FileRow(f, outgoing: false)));
        await settle(t);
        final id = f.id.substring(0, 8);
        final row = find.byKey(Key('file-row-$id'));
        await t.tap(row.evaluate().isNotEmpty ? row : find.byKey(Key('file-$id')), warnIfMissed: false);
        await settle(t);
        expect(os.previewed, isEmpty, reason: '$why: never handed to Quick Look');
        expect(os.shared, isEmpty, reason: '$why: nor to another app');
      });
    }

    testWidgets('the control: the same file passed and saved opens', (t) async {
      final f = doc(_mia, 'k.pdf', 'application/pdf').$1;
      final unopened = doc(_mia, 'l.pdf', 'application/pdf',
          verdict: 'failed',
          findings: const [FileFinding(code: 'sandbox_unavailable', severity: 'threat', detail: 'not here')]).$1;
      final (m, _) = await model(files: [f, unopened]);
      await host(t, m, (context, m) => Column(children: [FileRow(f, outgoing: false), FileRow(unopened, outgoing: false)]));
      await settle(t);
      await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
      await settle(t);
      await t.tap(find.byKey(Key('file-row-${unopened.id.substring(0, 8)}')));
      await settle(t);
      expect(os.previewed, [f.savedPath, unopened.savedPath],
          reason: 'clean, and a person\'s file the phone saved unopened (D-165 as built)');
    });
  });
}

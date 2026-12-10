// SPDX-License-Identifier: AGPL-3.0-only
// Mine on the right, theirs on the left (T-37, T-43; the class test of docs/CHECKLIST.md "The look of a
// conversation"). A tester's fresh chat (the history head "contact added today", the day pill, two short texts of the
// contact, then one short text of mine) showed mine about a third of the way in from the left, as if the contact had
// written it, although every row puts mine at its end. The class: in every chat type of the phone (a person, Support,
// an agent, a group, Note to Self) and for every kind of message (a text, a photo, an album, a voice message, a file,
// a video, a circle, a reply with its quote), from the first message of a fresh chat, my message ends within the list's
// padding of the screen's right edge and the other side's starts within it at the left (a group's member after their
// picture). Each case has both sides: two short texts of the other side and then the kind from me, and the mirror.
// A 390 x 844 phone with its notch and home bar; short words, which shrink a loosened row the most.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/circles.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/circle_bubble.dart' show CircleFloatHost, clearCircleFramesForTest;
import 'package:antenna_desktop/ui/chat/message_row.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_circles.dart';
import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_notes.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

enum _Chat { person, support, agent, group, notes }

enum _Kind { text, photo, album, voice, file, video, circle, reply }

/// The phone: an iPhone's points, its notch and its home bar.
const _size = Size(390, 844);
const _top = 47.0;
const _bottom = 34.0;

/// Added half an hour ago: the history head says "today", and every message is under one day pill.
final _mia = contact('Mia Chen', 71, trust: 4, created: ago(minutes: 30));
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername, created: ago(minutes: 30));
final _agent = contact('Build helper', 79, trust: 3, peerKind: 'agent', created: ago(minutes: 30));

/// The OS's decoders: a video's first frame and its size.
final class _Os implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(48, 27), width: 1920, height: 1080, durationMs: 4200);

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(40, 30), width: 1600, height: 1200);

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A HEIC's first box, as an iPhone camera writes it.
final _heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits, ...List.filled(64, 1)];

typedef _Spec = ({String name, String mime, List<int> bytes, FileMediaInfo? media});

_Spec _photo(int i) => (
      name: 'IMG_40$i.png',
      mime: 'image/png',
      bytes: plainPng(40, 30),
      media: const FileMediaInfo(width: 1600, height: 1200),
    );

List<_Spec> _specs(_Kind k) => switch (k) {
      _Kind.photo => [_photo(0)],
      _Kind.album => [for (var i = 0; i < 3; i++) _photo(i)],
      _Kind.voice => [
          (
            name: 'voice-20261203-101500.m4a',
            mime: 'audio/mp4',
            bytes: List.filled(512, 5),
            media: FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: [for (var i = 0; i < 48; i++) i * 5]),
          )
        ],
      _Kind.file => [(name: 'menu.pdf', mime: 'application/pdf', bytes: List.filled(512, 7), media: null)],
      _Kind.video => [
          (
            name: 'clip.mp4',
            mime: 'video/mp4',
            bytes: [...mp4Head, ...List.filled(256, 3)],
            media: const FileMediaInfo(width: 1920, height: 1080, durationMs: 4200, poster: true),
          )
        ],
      _Kind.circle => [
          (
            name: 'circle-20261203-101500.mp4',
            mime: 'video/mp4',
            bytes: [...mp4Head, ...List.filled(256, 4)],
            media: const FileMediaInfo(width: 720, height: 720, durationMs: 4200, poster: true),
          )
        ],
      _Kind.text || _Kind.reply => const [],
    };

/// A built case: the IDs of the other side's rows and of mine, and the list's side padding.
final class _Case {
  _Case({required this.mine, required this.theirs, required this.pad, this.avatar = 0});
  final List<String> mine;
  final List<String> theirs;
  final double pad;

  /// A group's member has their picture before the message: its width and gap.
  final double avatar;
}

/// The other side's short texts, then [kind] from [ownKind] (`true`: mine), or the mirror.
Future<_Case> _build(WidgetTester t, Directory dir, _Chat chat, _Kind kind, {required bool ownKind}) async {
  final d = FakeDaemon(contacts: [...demoContacts(), _mia, _support, _agent], history: demoHistory())
    ..protoVersion = 9
    ..supportBuilt = true
    ..notesEnabled = true;
  final at = ms(ago(minutes: 5));
  final specs = _specs(kind);
  final mine = <String>[];
  final theirs = <String>[];
  late final Widget view;
  late final Future<void> Function(AppModel m) open;
  late final double pad;
  var avatar = 0.0;

  switch (chat) {
    case _Chat.person || _Chat.support || _Chat.agent:
      final c = switch (chat) { _Chat.person => _mia, _Chat.support => _support, _ => _agent };
      final items = <HistoryItem>[];
      var seq = 900;
      HistoryItem text(bool out, String words, {ReplyView? reply}) => HistoryItem(
          seq: ++seq,
          id: hex(seq * 7 + 3 + c.linkId.hashCode % 97),
          direction: out ? 'out' : 'in',
          kind: 'text',
          text: words,
          ts: at + seq * 1000,
          localMs: at + seq * 1000,
          lamport: seq,
          status: out ? 'delivered' : 'received',
          reply: reply);
      // The two short texts of the side that does not send the kind
      for (final w in ['Hi', 'Free at 8?']) {
        final x = text(!ownKind, w);
        items.add(x);
        (ownKind ? theirs : mine).add(x.id);
      }
      final side = ownKind ? mine : theirs;
      if (specs.isEmpty) {
        final x = text(ownKind, 'Ok',
            reply: kind == _Kind.reply ? ReplyView(id: items.last.id, snippet: 'Free at 8?', own: !ownKind, found: true) : null);
        items.add(x);
        side.add(x.id);
      }
      for (final (i, s) in specs.indexed) {
        final saved = File('${dir.path}/c-$i-${s.name}')..writeAsBytesSync(s.bytes);
        final ms0 = at + (++seq) * 1000;
        final f = FileInfo(
          id: hex(0xA1B0 + c.linkId.hashCode % 997 * 64 + kind.index * 8 + i, 32),
          contact: c.label,
          linkId: c.linkId,
          direction: ownKind ? 'out' : 'in',
          name: s.name,
          size: s.bytes.length,
          blake3: hex(0xB3 + i),
          senderMime: s.mime,
          mime: s.mime,
          verdict: 'clean',
          state: ownKind ? 'sent' : 'accepted',
          savedPath: saved.path,
          messageId: hex(0xC0DE + c.linkId.hashCode % 997 * 64 + kind.index * 8 + i),
          createdMs: ms0,
          media: s.media,
        );
        d.fileMap[f.id] = f;
        if (s.mime.startsWith('image/')) d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
        items.add(HistoryItem(
            seq: seq,
            id: f.messageId!,
            direction: f.direction,
            kind: 'file',
            text: 'file: ${s.name} (${s.bytes.length} bytes, ${s.mime}, blake3 ${hex(0xB3 + i, 16)})',
            ts: ms0,
            localMs: ms0,
            lamport: seq,
            status: ownKind ? 'delivered' : 'received'));
        // An album is one row: its first photo's
        if (i == 0) side.add(f.messageId!);
      }
      d.historyMap[c.linkId] = items;
      view = const ChatView(header: false);
      open = (m) => m.select(c.linkId);
      pad = 28;

    case _Chat.group:
      final gid = demoGroupId(1);
      final alice = 'a1' * 16;
      d.groupList.add(demoFamily());
      final lines = <GroupMessage>[];
      var n = 0;
      GroupMessage text(bool own, String words, {ReplyView? reply}) {
        final x = demoText(++n, words, own: own, contact: own ? null : 'alice', linkId: own ? null : alice, minutesAgo: 6 - n);
        return reply == null
            ? x
            : GroupMessage(
                id: x.id, author: x.author, contact: x.contact, linkId: x.linkId, own: x.own, ts: x.ts, kind: x.kind,
                text: x.text, reply: reply);
      }

      for (final w in ['Hi', 'Free at 8?']) {
        final x = text(!ownKind, w);
        lines.add(x);
        (ownKind ? theirs : mine).add(x.id);
      }
      final side = ownKind ? mine : theirs;
      if (specs.isEmpty) {
        final x = text(ownKind, 'Ok',
            reply: kind == _Kind.reply ? ReplyView(id: lines.last.id, snippet: 'Free at 8?', own: !ownKind, found: true) : null);
        lines.add(x);
        side.add(x.id);
      }
      for (final (i, s) in specs.indexed) {
        final saved = File('${dir.path}/g-$i-${s.name}')..writeAsBytesSync(s.bytes);
        final id = '${'abcdef'[i]}${kind.index}${'0' * 30}';
        final ts = groupNow - 60000 + i * 1000;
        d.fileMap[id] = FileInfo(
            id: id,
            contact: ownKind ? '' : 'alice',
            linkId: alice,
            direction: ownKind ? 'out' : 'in',
            name: s.name,
            size: s.bytes.length,
            blake3: '00' * 32,
            senderMime: s.mime,
            state: ownKind ? 'sent' : 'accepted',
            mime: s.mime,
            verdict: 'clean',
            savedPath: saved.path,
            createdMs: ts,
            media: s.media);
        if (s.mime.startsWith('image/')) d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
        final x = GroupMessage(
          id: 'd1${'$i'.padLeft(62, '0')}',
          author: ownKind ? demoMember(0) : demoMember(1),
          contact: ownKind ? null : 'alice',
          linkId: ownKind ? null : alice,
          own: ownKind,
          ts: ts,
          kind: 'file',
          fileName: s.name,
          file: GroupFileRef(
              id: id,
              size: s.bytes.length,
              senderMime: s.mime,
              width: s.media?.width,
              height: s.media?.height,
              durationMs: s.media?.durationMs,
              linkId: alice),
        );
        lines.add(x);
        if (i == 0) side.add(x.id);
      }
      d.groupLinesMap[gid] = lines;
      view = GroupChatView(gid);
      open = (m) async {
        await m.refreshFiles();
        await m.refreshGroups();
        await m.loadGroupMessages(gid);
      };
      pad = 12;
      avatar = 44;

    case _Chat.notes:
      // Every note is mine; a note's photo is a camera photo, which the OS decodes
      var n = 0;
      NoteInfo note(String words, {NoteReplyInfo? reply}) {
        final x = demoNote(++n, words, minutesAgo: 6 - n);
        return NoteInfo(id: x.id, seq: x.seq, ts: x.ts, kind: x.kind, text: x.text, reply: reply);
      }

      for (final w in ['Hi', 'Free at 8?']) {
        final x = note(w);
        d.noteList.add(x);
        mine.add(x.id);
      }
      if (specs.isEmpty) {
        final x = note('Ok',
            reply: kind == _Kind.reply ? NoteReplyInfo(id: d.noteList.last.id, snippet: 'Free at 8?', found: true) : null);
        d.noteList.add(x);
        mine.add(x.id);
      }
      for (final (i, s0) in specs.indexed) {
        final s = s0.mime.startsWith('image/')
            ? (name: s0.name.replaceAll('.png', '.HEIC'), mime: 'image/heic', bytes: _heic, media: s0.media)
            : s0;
        final saved = File('${dir.path}/n-$i-${s.name}')..writeAsBytesSync(s.bytes);
        final x = NoteInfo(
            id: 'n$i',
            seq: 100 + i,
            ts: ms(ago(minutes: 2)) + i * 1000,
            kind: 'file',
            file: NoteFileInfo(
                name: s.name,
                size: s.bytes.length,
                mime: s.mime,
                state: 'saved',
                path: saved.path,
                durationMs: s.media?.durationMs));
        d.noteList.add(x);
        if (i == 0) mine.add(x.id);
      }
      view = const NotesChatView();
      open = (m) => m.refreshNotes();
      pad = 12;
  }

  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await open(m);
  t.view.physicalSize = _size;
  t.view.devicePixelRatio = 1;
  t.view.padding = const FakeViewPadding(top: _top, bottom: _bottom);
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: SafeArea(child: CircleFloatHost(child: view))),
    ),
  ));
  await _settle(t);
  return _Case(mine: mine, theirs: theirs, pad: pad, avatar: avatar);
}

/// Real work (files, decoding) outside the fake clock, then a few frames.
Future<void> _settle(WidgetTester t, [int ms = 200]) async {
  await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  for (var i = 0; i < 3; i++) {
    await t.pump(const Duration(milliseconds: 50));
    final images = t.widgetList<Image>(find.byType(Image)).toList();
    await t.runAsync(() async {
      for (final img in images) {
        await precacheImage(img.image, t.element(find.byWidget(img).first))
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      }
    });
  }
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// Where message [id] is drawn: the union of every box of its row narrower than the list's content, so a row that
/// keeps the full width reports its message, and one that was shrunk reports where the shrunk message stands.
Rect? _drawn(WidgetTester t, String id, double content) {
  final row = find.byWidgetPredicate((w) => w is MessageRow && w.target.id == id);
  if (row.evaluate().isEmpty) return null;
  Rect? out;
  void visit(RenderObject r) {
    if (r is RenderBox && r.hasSize && r.size.width < content - 1 && r.size.width > 0 && r.size.height > 0) {
      final rect = r.localToGlobal(Offset.zero) & r.size;
      out = out == null ? rect : out!.expandToInclude(rect);
    }
    r.visitChildren(visit);
  }

  visit(t.renderObject(row.first));
  return out;
}

/// The sides of [c] on screen, every one that is wrong named.
List<String> _wrong(WidgetTester t, _Case c, String where) {
  final content = _size.width - 2 * c.pad;
  final wrong = <String>[];
  for (final id in c.mine) {
    final r = _drawn(t, id, content);
    if (r == null) {
      wrong.add('$where: my $id has no row');
      continue;
    }
    // Within the list's padding of the right edge (a row may keep a few points of its own)
    if (r.right < _size.width - c.pad - 8) wrong.add('$where: mine ends at ${r.right.toStringAsFixed(1)} ($r)');
  }
  for (final id in c.theirs) {
    final r = _drawn(t, id, content);
    if (r == null) {
      wrong.add('$where: their $id has no row');
      continue;
    }
    if (r.left > c.pad + c.avatar + 8) wrong.add('$where: theirs starts at ${r.left.toStringAsFixed(1)} ($r)');
  }
  return wrong;
}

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

void main() {
  late Directory dir;
  late FakeCirclePlayers players;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-sides-');
    players = FakeCirclePlayers();
    CircleHub.reset();
    MediaShow.instance = _Os();
    VoiceNotes.instance = FakeVoiceNotes();
    clearCircleFramesForTest();
  });
  tearDown(() {
    CircleHub.reset();
    players.dispose();
    MediaShow.instance = null;
    VoiceNotes.instance = null;
    dir.deleteSync(recursive: true);
  });

  // The tester's own chat, as the phone opens it: the list, a tap on the contact, the chat on its own screen
  testWidgets('a fresh chat opened from the list: two short texts of theirs, then one short of mine', (t) async {
    final d = FakeDaemon(contacts: [_mia], history: {
      _mia.linkId: [
        msg(901, false, 'Hi', ago(minutes: 5)),
        msg(902, false, 'Free at 8?', ago(minutes: 4)),
        msg(903, true, 'Ok', ago(minutes: 3)),
      ],
    })
      ..protoVersion = 9;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    t.view.physicalSize = _size;
    t.view.devicePixelRatio = 1;
    t.view.padding = const FakeViewPadding(top: _top, bottom: _bottom);
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(Key('contact-${_mia.label}')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('chat-history-start')), findsOneWidget, reason: 'the history head');
    final c = _Case(mine: [hex(903 * 7 + 3)], theirs: [hex(901 * 7 + 3), hex(902 * 7 + 3)], pad: 28);
    expect(_wrong(t, c, 'the fresh chat'), isEmpty);
  });

  // The same chat as it happens: opened empty, their texts arriving while it is open, mine sent from the composer; on
  // the iPhone's platform too (its gestures and text selection)
  for (final ios in [false, true]) {
    testWidgets('a fresh chat as it happens: their texts arrive, mine goes from the composer${ios ? ', iOS' : ''}',
        (t) async {
      if (ios) debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final d = FakeDaemon(contacts: [_mia], history: {_mia.linkId: []})..protoVersion = 9;
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
      await m.connect();
      t.view.physicalSize = _size;
      t.view.devicePixelRatio = 1;
      t.view.padding = const FakeViewPadding(top: _top, bottom: _bottom);
      addTearDown(t.view.reset);
      await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byKey(Key('contact-${_mia.label}')));
      await t.pumpAndSettle();
      final theirs = <String>[];
      for (final (i, w) in ['Hi', 'Free at 8?'].indexed) {
        final h = msg(901 + i, false, w, fixedNow);
        d.historyMap[_mia.linkId]!.add(h);
        m.handleEvent(MessageEvent(contact: _mia.label, linkId: _mia.linkId, message: h));
        await t.pumpAndSettle();
        theirs.add(h.id);
      }
      await t.enterText(find.byKey(const Key('composer')), 'Ok');
      await t.pump();
      await t.tap(find.byKey(const Key('send')));
      await t.pumpAndSettle();
      final mine = m.visibleChat(_mia.linkId).last;
      expect(mine.outgoing, isTrue);
      final c = _Case(mine: [mine.id], theirs: theirs, pad: 28);
      expect(_wrong(t, c, 'the fresh chat as it happens'), isEmpty);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  for (final chat in _Chat.values) {
    for (final kind in _Kind.values) {
      for (final ownKind in chat == _Chat.notes ? [true] : [true, false]) {
        final where = '${chat.name} chat, ${ownKind ? 'my' : 'their'} ${kind.name}';
        testWidgets('$where: mine on the right, theirs on the left, from the first message', (t) async {
          final c = await _build(t, dir, chat, kind, ownKind: ownKind);
          expect(_wrong(t, c, where), isEmpty);
          await t.pumpWidget(const SizedBox());
        });
      }
    }
  }
}

// SPDX-License-Identifier: AGPL-3.0-only
// One video message (D-213) through every chat type, on both sides (the class test of docs/CHECKLIST.md
// "Media", in the style of gallery_test.dart): the same `circle-….mp4` goes from the phone into a person's chat, Support,
// an agent's chat, a group and Note to Self; the sender sees it as a circle playing from the sender's own file at once
// (never a file row, never a plain video); the receiver sees the same circle where the D-165 gate lets a received video
// be decoded, and the gate's own look (nothing handed to a player) where it does not (Support's level 2). One renderer
// ([CircleView]) everywhere, one classifier ([isVideoNote]).

import 'dart:io';

import 'package:antenna_desktop/host/circle_player.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/circles.dart';
import 'package:antenna_desktop/state/media.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/circle_bubble.dart';
import 'package:antenna_desktop/ui/chat/composer.dart' show PhoneComposerExtras;
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_circles.dart';
import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// The OS's decoder: a circle's first frame, its square size and its length (what the sender describes).
final class _Os implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(48, 48), width: 720, height: 720, durationMs: 4200);

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A person (level 4), the Support chat (its fixed level 2) and a person with an agent (level 3).
final _mia = contact('Mia Chen', 71, trust: 4);
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);
final _lena = contact('Lena Ortiz', 79,
    trust: 3, peerKind: 'mixed', agents: [PeerAgent(name: 'helper', state: 'active', sinceMs: ms(ago(days: 1)))]);

void main() {
  late Directory dir;
  late FakeCirclePlayers players;
  late FakeVideoNotes camera;
  setUp(() {
    camera = FakeVideoNotes();
    PhoneComposerExtras.video = camera;
    dir = Directory.systemTemp.createTempSync('antenna-circles-chats-');
    players = FakeCirclePlayers();
    CircleHub.reset();
    MediaShow.instance = _Os();
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
    // The iPhone's setting (main_phone.dart): a contact's circle plays by itself too (D-226 item 4)
    CirclePlayers.decodesInApp = false;
    clearCircleFramesForTest();
  });
  tearDown(() {
    PhoneComposerExtras.video = null;
    CircleHub.reset();
    players.dispose();
    MediaShow.instance = null;
    VoiceFolder.instance = null;
    CirclePlayers.decodesInApp = true;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> model({List<FileInfo> files = const [], void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia, _support, _lena], history: demoHistory())
      ..shareAsNode = true;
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
    t.view.physicalSize = const Size(390, 1600);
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

  Widget timeline(BuildContext context, AppModel m, ContactInfo c) =>
      CircleFloatHost(child: ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!)));

  Future<void> settle(WidgetTester t, [int ms = 300]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// A take as the recorder leaves it: an MP4 named circle-….mp4 in the app's folder of takes.
  String take() {
    final p = VoiceFolder.instance!.newTake(videoNoteFileName(DateTime(2026, 12, 3, 10, 15)));
    File(p).writeAsBytesSync([...mp4Head, ...List.filled(256, 3)]);
    return p;
  }

  /// The sender's circle in the window: exactly one circle, playing (muted, by itself) from the sender's own file.
  void sentCircleShows(WidgetTester t, AppModel m, {required String where}) {
    final views = t.widgetList<CircleView>(find.byType(CircleView)).toList();
    expect(views, hasLength(1), reason: '$where: one circle');
    final own = views.single.path;
    expect(own, isNotNull, reason: '$where: it plays from the sender\'s own file at once');
    expect(File(own!).existsSync(), isTrue);
    expect(players.liveOf(own)?.playing, isTrue, reason: '$where: on screen, it plays by itself');
    expect(find.byType(FileRowCompact), findsNothing, reason: '$where: never a file row');
    expect(find.byType(ChatVideo), findsNothing, reason: '$where: never a plain video');
  }

  /// A circle received from [c] (saved and checked clean), with the history line the chat shows it by.
  (FileInfo, HistoryItem) received(ContactInfo c, int seed) {
    final saved = File('${dir.path}/in-$seed-circle.mp4')..writeAsBytesSync([...mp4Head, ...List.filled(128, seed)]);
    final at = ms(ago(minutes: 3));
    final message = hex(0xC0DE + seed);
    final f = FileInfo(
      id: hex(0xA1B0 + seed, 32),
      contact: c.label,
      linkId: c.linkId,
      direction: 'in',
      name: 'circle-20261203-101500.mp4',
      size: 384,
      blake3: hex(0xB3 + seed),
      senderMime: 'video/mp4',
      mime: 'video/mp4',
      verdict: 'clean',
      state: 'accepted',
      savedPath: saved.path,
      messageId: message,
      createdMs: at,
      media: const FileMediaInfo(width: 720, height: 720, durationMs: 4200, poster: true),
    );
    final h = HistoryItem(
        seq: 900 + seed,
        id: message,
        direction: 'in',
        kind: 'file',
        text: 'file: ${f.name} (384 bytes, video/mp4, blake3 ${hex(0xB3 + seed, 16)})',
        ts: at,
        localMs: at,
        lamport: 900 + seed,
        status: 'received');
    return (f, h);
  }

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support), ('an agent\'s chat', _lena)]) {
    testWidgets('the sender sees a circle at once, playing from its own file, in $where', (t) async {
      final (m, d) = await model();
      m.showThread(c.linkId, c == _lena ? const ThreadKey.agent('helper') : ThreadKey.person);
      await host(t, m, (context, m) => timeline(context, m, c));
      final path = take();
      await t.runAsync(() => m.sendVideoNote(c.linkId, path, durationMs: 4200));
      for (final h in d.historyMap[c.linkId]!.where((h) => h.kind == 'file')) {
        m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: h));
      }
      await settle(t);
      final f = m.files.values.single;
      expect(isVideoNote(f), isTrue, reason: '$where: the one classifier');
      expect(fileLookOf(m, f), FileLook.circle);
      expect(d.described.single.$2, 720, reason: '$where: described square, as any camera video');
      if (c == _lena) expect(d.shareAddresses.single.$2, 'helper', reason: 'to the agent of the chat');
      sentCircleShows(t, m, where: where);
    });
  }

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support), ('an agent\'s chat', _lena)]) {
    testWidgets('the receiver sees the same circle where the gate lets it be decoded, in $where', (t) async {
      final (f, h) = received(c, c.linkId.hashCode % 97);
      final (m, _) = await model(files: [f]);
      m.chats[c.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
      m.showThread(c.linkId, ThreadKey.person);
      await host(t, m, (context, m) => timeline(context, m, c));
      await settle(t);
      expect(isVideoNote(f), isTrue);
      if (c == _support) {
        // Level 2, not a person kept close: the D-165 gate holds a received video, so no circle and no player
        expect(fileLookOf(m, f), isNot(FileLook.circle), reason: 'the gate\'s own look, never weaker');
        expect(find.byType(CircleView), findsNothing);
        expect(players.made, isEmpty, reason: 'nothing of it reaches a player');
      } else {
        expect(fileLookOf(m, f), FileLook.circle);
        expect(find.byType(CircleView), findsOneWidget);
        expect(players.liveOf(f.savedPath!)?.playing, isTrue, reason: 'the saved, checked file plays by itself');
        expect(find.byType(FileRowCompact), findsNothing);
      }
    });
  }

  testWidgets('a group: the sender\'s circle from its own file, the receiver\'s from the saved one', (t) async {
    final gid = demoGroupId(1);
    final (in1, _) = received(_mia, 61);
    final (m, d) = await model(
        files: [in1],
        setUp: (d) => d
          // A group's sent file is listed by the daemon (not the one-to-one send's history line)
          ..shareAsNode = false
          ..protoVersion = 8
          ..groupList.add(demoFamily()));
    d.groupLinesMap[gid] = [
      GroupMessage(
        id: 'd1${'1'.padLeft(62, '0')}',
        author: demoMember(1),
        contact: _mia.label,
        linkId: _mia.linkId,
        own: false,
        ts: groupNow - 60000,
        kind: 'file',
        fileName: in1.name,
        file: GroupFileRef(id: in1.id, size: in1.size, senderMime: 'video/mp4', linkId: _mia.linkId),
      ),
    ];
    await m.refreshFiles();
    await m.refreshGroups();
    await m.loadGroupMessages(gid);
    await host(t, m, (context, m) => GroupChatView(gid));
    await settle(t);
    expect(find.byType(CircleView), findsOneWidget, reason: 'the receiver\'s circle');
    expect(players.liveOf(in1.savedPath!)?.playing, isTrue);
    // The owner records one with the group's bar (the camera where Send is): always the original, and its take kept
    // for the sender's own circle
    expect(find.byKey(const Key('group-mic')), findsOneWidget);
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('group-mic'))));
    await t.pump(const Duration(milliseconds: 300));
    await settle(t);
    expect(camera.calls, ['start']);
    expect(find.byKey(const Key('circle-record-preview')), findsOneWidget);
    await g.up();
    await settle(t, 600);
    expect(camera.calls, ['start', 'stop']);
    await t.runAsync(() => m.refreshFiles());
    await t.runAsync(() => m.loadGroupMessages(gid));
    await settle(t);
    final sent = d.groupFileSends.single;
    expect(sent.original, isTrue, reason: 'never a smaller copy');
    expect(sent.path.split('/').last, startsWith('circle-'));
    expect((sent.width, sent.height, sent.durationMs), (720, 720, 4200));
    expect(find.byType(CircleView), findsNWidgets(2));
    final own = t.widgetList<CircleView>(find.byType(CircleView)).map((v) => v.path).whereType<String>();
    expect(own.where((p) => p.contains('/voice/sent/')), hasLength(1), reason: 'the sender plays its kept take');
    expect(find.byType(FileRowCompact), findsNothing);
  });

  testWidgets('Note to Self: the circle saved here and the one from another own device are the same circle', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    final other = File('${dir.path}/note-circle.mp4')..writeAsBytesSync([...mp4Head, ...List.filled(64, 9)]);
    d.noteList.add(NoteInfo(
        id: 'n1',
        seq: 1,
        ts: ms(ago(minutes: 5)),
        kind: 'file',
        from: 'iPad',
        file: NoteFileInfo(name: 'circle-20261203-090000.mp4', size: 84, mime: 'video/mp4', state: 'saved', path: other.path)));
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    expect(find.byType(CircleView), findsOneWidget, reason: 'from another own device');
    expect(players.liveOf(other.path)?.playing, isTrue);
    final path = take();
    final failed = await t.runAsync(() => m.sendNoteFiles([path]));
    expect(failed, isEmpty);
    await settle(t);
    expect(find.byType(CircleView), findsNWidgets(2), reason: 'saved here');
    // The daemon's copy of the take plays (the take itself is gone once the note is saved)
    final saved = m.notes.singleWhere((n) => n.id != 'n1').file!.path!;
    expect(players.liveOf(saved)?.playing, isTrue);
    expect(find.byKey(const Key('note-file-n1')), findsNothing, reason: 'never a file line');
  });

  testWidgets('Note to Self: a circle says the length its device read; one whose take is not here is its line, not a '
      'grey circle that does nothing', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    final here = File('${dir.path}/note-circle-2.mp4')..writeAsBytesSync([...mp4Head, ...List.filled(64, 9)]);
    NoteInfo note(String id, int seq, NoteFileInfo f) =>
        NoteInfo(id: id, seq: seq, ts: ms(ago(minutes: 9 - seq)), kind: 'file', from: 'iPad', file: f);
    d.noteList.addAll([
      // From another own device: no recording of this phone's knows its length, the daemon's check does (D-218)
      note('n2', 1,
          NoteFileInfo(
              name: 'circle-20261203-091000.mp4', size: 84, mime: 'video/mp4', state: 'saved', path: here.path, durationMs: 6000)),
      // No longer on this device
      note('n3', 2, const NoteFileInfo(name: 'circle-20261203-092000.mp4', size: 84, mime: 'video/mp4', state: 'gone')),
      // Saved, says the daemon, but the take is not where it says (a build before the circles were kept)
      note('n4', 3,
          NoteFileInfo(
              name: 'circle-20261203-093000.mp4',
              size: 84,
              mime: 'video/mp4',
              state: 'saved',
              path: '${dir.path}/not-here.mp4')),
    ]);
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    expect(find.byType(CircleView), findsOneWidget, reason: 'only the one whose take is here');
    expect(t.widget<CircleView>(find.byType(CircleView)).durationMs, 6000, reason: 'not 0:00 before it plays');
    for (final id in ['n3', 'n4']) {
      expect(find.byKey(Key('circle-note-$id')), findsNothing, reason: '$id: no dead circle');
      expect(find.byKey(Key('note-file-$id')), findsOneWidget, reason: '$id: its line');
    }
    expect(find.text(l10nFor('en').notesGone), findsNWidgets(2), reason: 'saying why it does not play');
  });

  testWidgets('Note to Self: a circle recorded here keeps its length before it plays, not 0:00', (t) async {
    final (m, _) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    await m.refreshNotes();
    // As the bar saves it: the note's file, its length kept by the note's ID
    expect(await t.runAsync(() => m.sendNoteVoice(take(), durationMs: 4200, waveform: const [])), isNull);
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    expect(t.widget<CircleView>(find.byType(CircleView)).durationMs, 4200);
  });
}

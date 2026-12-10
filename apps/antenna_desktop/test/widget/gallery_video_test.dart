// SPDX-License-Identifier: AGPL-3.0-only
// A video from the phone's gallery, the "+" strip or the files is a video in the chat, never a file (the owner's report
// of 2026-12-04: one he sent showed as a file chip). The phone sends the app's own copy of the pick and deleted it
// after the send, so the sender's bubble had nothing to show and fell back to the file's row; now the copy is kept in
// the app's folder (`VoiceFolder.keepSentVideo`, as a video message's take is) and the bubble keeps its first frame,
// Play and the length, after a restart too, in a person's chat, Support and a group. A received one is a video where
// the D-165 gate lets it be decoded, and keeps its row where not; Note to Self shows a saved video as a video too. A
// video message stays a circle.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// A QuickTime movie's first box, as the Photos library hands one over (`ftyp`, brand `qt  `).
final _mov = [0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 2, 0, ...'qt  '.codeUnits, ...List.filled(64, 7)];

/// The OS's decoders and player on an iPhone (D-165): a poster and a length for any video it is handed.
final class _Os implements MediaShow {
  final posters = <String>[];
  final played = <String>[];

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async {
    posters.add(path);
    return MediaRender(bytes: plainPng(64, 36), width: 1920, height: 1080, durationMs: 12000);
  }

  @override
  Future<void> play(String path, {required String title}) async => played.add(path);

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _mia = contact('Mia Chen', 71, trust: 4);
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);
final _stranger = contact('Sam Lee', 75, trust: 1);

final en = l10nFor('en');

void main() {
  late Directory dir;
  late _Os os;
  final shownBefore = MediaShow.instance;
  final stagingBefore = OutgoingStaging.instance;
  final folderBefore = VoiceFolder.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-gallery-video-');
    os = _Os();
    MediaShow.instance = os;
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/staging');
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
  });
  tearDown(() {
    MediaShow.instance = shownBefore;
    OutgoingStaging.instance = stagingBefore;
    VoiceFolder.instance = folderBefore;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> model({FakeDaemon? daemon, List<FileInfo> files = const []}) async {
    final d = daemon ??
        (FakeDaemon(contacts: [...demoContacts(), _mia, _support, _stranger], history: demoHistory())..shareAsNode = true);
    for (final f in files) {
      d.fileMap[f.id] = f;
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = true;
    await m.connect();
    return (m, d);
  }

  Future<void> host(WidgetTester t, AppModel m, Widget Function(BuildContext context, AppModel m) body) async {
    t.view.physicalSize = const Size(390, 1200);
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
      ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!));

  Future<void> settle(WidgetTester t, [int ms = 400]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  String k(FileInfo f) => f.id.substring(0, 8);

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support)]) {
    testWidgets('a video picked from the gallery is a video on the sender, in $where, after a restart too', (t) async {
      final (m, d) = await model();
      final picked = File('${dir.path}/IMG_5001.MOV')..writeAsBytesSync(_mov);
      // The phone sends the app's own copy of the pick, as the "+" strip and the picker stage it
      final staged = (await t.runAsync(() => OutgoingStaging.instance!.stageFile(picked.path)))!;
      expect(staged.owned, isTrue);
      m.stageAttachment(c.linkId, staged);
      await host(t, m, (context, m) => timeline(context, m, c));
      expect(await t.runAsync(() => m.sendStaged(c.linkId)), isTrue);
      for (final h in d.historyMap[c.linkId]!.where((h) => h.kind == 'file')) {
        m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: h));
      }
      await settle(t, 800);

      final f = m.files.values.singleWhere((f) => f.name == 'IMG_5001.MOV');
      expect(File(staged.path).existsSync(), isFalse, reason: 'the staged copy is gone');
      final kept = VoiceFolder.instance!.sentVideoPath(f.messageId!);
      expect(kept, isNotNull, reason: 'the video is kept for its bubble');
      expect(File(kept!).readAsBytesSync(), _mov);
      expect(fileLookOf(m, f), FileLook.video);
      expect(find.byKey(Key('chat-video-${k(f)}')), findsOneWidget, reason: 'a video, not a file');
      expect(find.byType(FileRowCompact), findsNothing);
      expect(find.byKey(Key('chat-video-length-${k(f)}')), findsOneWidget, reason: 'with its length');
      await t.tap(find.byKey(Key('chat-video-play-${k(f)}')));
      await t.pump();
      expect(os.played, [picked.path], reason: 'a tap plays it in the system player (the pick, while it is there)');
      // The picker's copies are swept: the kept one stands in
      picked.deleteSync();
      expect(m.localFileOf(f), kept);

      // A restart: the window knows nothing of the pick, the kept copy is found by the offer's message ID
      final (again, _) = await model(daemon: d);
      final g = again.files[f.id] ?? f;
      expect(again.localFileOf(g), kept);
      expect(fileLookOf(again, g), FileLook.video);
    });
  }

  testWidgets('a group\'s sent video is kept by its file ID and stays a video', (t) async {
    final (m, _) = await model();
    final picked = File('${dir.path}/IMG_5002.MOV')..writeAsBytesSync(_mov);
    final f = demoFile(1,
        from: _mia, direction: 'out', name: 'IMG_5002.MOV', size: _mov.length, mime: 'video/quicktime', state: 'sent', at: ago(minutes: 1));
    await t.runAsync(() async {
      m.noteGroupFileSent(f.id, origin: picked.path);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    picked.deleteSync();
    expect(m.localFileOf(f), VoiceFolder.instance!.sentVideoPath(f.id));
    expect(m.localFileOf(f), isNotNull, reason: 'the picked copy is gone, the kept one is there');
    expect(fileLookOf(m, f), FileLook.video);
  });

  testWidgets('a received video is a video where the D-165 gate lets it be decoded, and its row where not', (t) async {
    FileInfo received(int seed, ContactInfo from) {
      final name = 'IMG_600$seed.MOV';
      final saved = File('${dir.path}/$name')..writeAsBytesSync(_mov);
      return demoFile(seed,
          from: from,
          name: name,
          size: _mov.length,
          mime: 'video/quicktime',
          state: 'accepted',
          verdict: 'clean',
          savedPath: saved.path,
          at: ago(minutes: 2));
    }

    final shown = received(2, _mia);
    final held = received(3, _stranger);
    final (m, _) = await model(files: [shown, held]);
    expect(fileLookOf(m, shown), FileLook.video, reason: 'from a contact at level 4');
    expect(fileLookOf(m, held), FileLook.row, reason: 'level 1: nothing is decoded (D-159, D-165)');
  });

  testWidgets('a video message from the gallery\'s side of the bar stays a circle, and is not kept twice', (t) async {
    final (m, d) = await model();
    final take = File('${dir.path}/circle-20261204-120000.mp4')
      ..writeAsBytesSync([0, 0, 0, 20, ...'ftypisom'.codeUnits, 0, 0, 2, 0, ...'isom'.codeUnits, ...List.filled(64, 3)]);
    final staged = (await t.runAsync(() => OutgoingStaging.instance!.stageFile(take.path)))!;
    m.stageAttachment(_mia.linkId, staged);
    expect(await t.runAsync(() => m.sendStaged(_mia.linkId)), isTrue);
    await settle(t);
    final f = d.fileMap.values.singleWhere((f) => f.name == 'circle-20261204-120000.mp4');
    expect(VoiceFolder.instance!.sentVideoPath(f.messageId ?? f.id), isNull, reason: 'a circle keeps its take its own way');
  });

  testWidgets('Note to Self shows a saved video as a video: its first frame, its length, a tap plays it', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true;
    final f = File('${dir.path}/note-video.mov')..writeAsBytesSync(_mov);
    d.noteList.add(NoteInfo(
        id: 'nv1',
        seq: 1,
        ts: ms(ago(minutes: 5)),
        kind: 'file',
        file: NoteFileInfo(name: 'IMG_7001.MOV', size: _mov.length, mime: 'video/quicktime', state: 'saved', path: f.path)));
    final (m, _) = await model(daemon: d);
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    expect(find.byKey(const Key('note-video-nv1')), findsOneWidget, reason: 'a video, not a file line');
    expect(find.byKey(const Key('path-video-length-nv1')), findsOneWidget);
    await t.tap(find.byKey(const Key('path-video-play-nv1')));
    await t.pump();
    expect(os.played, [f.path]);
  });
}

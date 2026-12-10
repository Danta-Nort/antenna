// SPDX-License-Identifier: AGPL-3.0-only
// One pick of photos is one album, on both sides, in every chat (T-27, the maintainer's rule: "attached 10–15 photos:
// that is one gallery"; a swipe up or down on a photo closes it). Twelve photos of every kind a phone sends (HEIC from
// the camera, PNG, JPEG under odd names, WebP, GIF, a screenshot) go from the phone; the sender sees one album of
// twelve in the order picked (nine tiles and "+3", D-228), in a person's chat, in Support and in an agent's chat; the receiver sees the same album;
// each opens in the one viewer and a vertical swipe closes it. Photos typed by content, not by name; a sent photo is a
// picture even when its preview copy could not be written; an older received photo the check typed only loosely is a
// photo too; a group's and Note to Self's photos are the same album with the same viewer.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/image_viewer.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// A HEIC's first box, as an iPhone camera writes it (`ftyp`, brand `heic`, compatible `mif1`, `heic`).
final _heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits, ...List.filled(64, 1)];

/// A real 4 × 3 lossless WebP and GIF.
const _webp = [
  0x52, 0x49, 0x46, 0x46, 0x1E, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4C, 0x11, 0x00, 0x00, //
  0x00, 0x2F, 0x03, 0x80, 0x00, 0x00, 0x07, 0x50, 0xA8, 0x22, 0x17, 0xA5, 0xFF, 0x81, 0x88, 0xE8, 0x7F, 0x00, 0x00,
];
const _gif = [
  0x47, 0x49, 0x46, 0x38, 0x37, 0x61, 0x04, 0x00, 0x03, 0x00, 0x81, 0x00, 0x00, 0xC8, 0x50, 0x28, 0x00, 0x00, 0x00, //
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x03, 0x00, 0x00, 0x08, 0x08, 0x00,
  0x01, 0x08, 0x1C, 0x48, 0x50, 0x60, 0x40, 0x00, 0x3B,
];

final _jpeg = File('test/goldens/assets/photo_square.jpg').readAsBytesSync();

/// The pick, in its order: 3 HEIC, 3 PNG (one with no extension), 3 JPEG (one `.JFIF`), a WebP, a GIF, a screenshot.
final _twelve = <(String, List<int>, String)>[
  ('IMG_4001.HEIC', _heic, 'image/heic'),
  ('IMG_4002.png', plainPng(120, 90), 'image/png'),
  ('IMG_4003.jpeg', _jpeg, 'image/jpeg'),
  ('IMG_4004.heic', _heic, 'image/heic'),
  ('photo', plainPng(90, 120), 'image/png'),
  ('IMG_4006.JFIF', _jpeg, 'image/jpeg'),
  ('sticker.webp', _webp, 'image/webp'),
  ('IMG_4008.HEIC', _heic, 'image/heic'),
  ('IMG_4009.PNG', plainPng(80, 80), 'image/png'),
  ('loop.gif', _gif, 'image/gif'),
  ('IMG_4011.jpg', _jpeg, 'image/jpeg'),
  ('Screenshot 2026-12-03 at 10.15.00.png', plainPng(117, 253), 'image/png'),
];

/// The OS's decoders on an iPhone (D-165): a display copy of any camera photo it is handed.
final class _Os implements MediaShow {
  final photos = <String>[];

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async {
    photos.add(path);
    return MediaRender(bytes: plainPng(64, 48), width: 4032, height: 3024);
  }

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

final en = l10nFor('en');

void main() {
  late Directory dir;
  late _Os os;
  final shownBefore = MediaShow.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-gallery-');
    os = _Os();
    MediaShow.instance = os;
  });
  tearDown(() {
    MediaShow.instance = shownBefore;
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
      ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!));

  /// Real work (files, the engine's decoding) outside the fake clock, then a few frames.
  Future<void> settle(WidgetTester t, [int ms = 400]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  String k(FileInfo f) => f.id.substring(0, 8);

  /// Pictures decode outside FakeAsync (a picture not decoded yet has no size to put a finger on).
  Future<void> decode(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.pump();
      final images = t.widgetList<Image>(find.byType(Image)).toList();
      await t.runAsync(() async {
        for (final img in images) {
          await precacheImage(img.image, t.element(find.byWidget(img)));
        }
      });
    }
    await t.pump();
  }

  /// A vertical swipe on the open photo, the finger moving [step] px a frame for ten frames, then let go.
  /// [decodeFirst]: decode the pictures on screen first (a note's file is read by the viewer itself, which a widget test
  /// cannot finish inside a frame: the viewer then holds its placeholder, which swipes the same).
  Future<void> swipe(WidgetTester t, double step, {bool decodeFirst = true}) async {
    if (decodeFirst) await decode(t);
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('image-viewer-zoom'))));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(Offset(0, step));
      await t.pump();
    }
    await g.up();
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Each photo of the album opens in the one viewer; a swipe down (even ones) or up (odd ones) closes it.
  /// [all]: the album, when larger than [photos]: the viewer pages through all of it.
  Future<void> viewerOpensAndSwipesAway(WidgetTester t, List<FileInfo> photos, {List<FileInfo>? all}) async {
    for (final (i, f) in photos.indexed) {
      await t.tap(find.byKey(Key('chat-picture-${k(f)}')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byType(ImageViewer), findsOneWidget, reason: '${f.name}: the viewer');
      expect(t.widget<ImageViewer>(find.byType(ImageViewer)).images.map((x) => x.id), containsAllInOrder((all ?? photos).map((p) => p.id)),
          reason: 'it pages through the album');
      await swipe(t, i.isEven ? 25 : -25);
      expect(find.byType(ImageViewer), findsNothing, reason: '${f.name}: a swipe ${i.isEven ? 'down' : 'up'} closes it');
    }
  }

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support), ('an agent\'s chat', _lena)]) {
    testWidgets('twelve photos of every kind picked at once are one album of twelve on the sender, in $where', (t) async {
      final (m, d) = await model();
      m.showThread(c.linkId, c == _lena ? const ThreadKey.agent('helper') : ThreadKey.person);
      for (final (name, bytes, _) in _twelve) {
        final f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
        m.stageAttachment(c.linkId, StagedFile(f.path));
      }
      await host(t, m, (context, m) => timeline(context, m, c));
      expect(await t.runAsync(() => m.sendStaged(c.linkId)), isTrue);
      for (final h in d.historyMap[c.linkId]!.where((h) => h.kind == 'file')) {
        m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: h));
      }
      await settle(t, 1500);

      expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
      final album = t.widget<ChatAlbum>(find.byType(ChatAlbum));
      expect(album.files.map((f) => f.name), [for (final x in _twelve) x.$1], reason: 'all twelve, in the order picked');
      expect(find.byType(FileRowCompact), findsNothing, reason: 'no photo is a file row');
      expect(find.text(en.filesWithdraw), findsNothing, reason: 'no "Cancel sending" row');
      // Twelve are one compact bubble (D-228): nine tiles, "+3" over the ninth
      expect(find.text('+3'), findsOneWidget);
      for (final (i, f) in album.files.indexed) {
        expect(fileLookOf(m, f), FileLook.picture, reason: f.name);
        if (i >= 9) {
          expect(find.byKey(Key('chat-picture-${k(f)}')), findsNothing, reason: '${f.name}: behind "+3"');
          expect(await t.runAsync(() => m.sentPreviewBytes(f)), isNotNull, reason: '${f.name}: its picture is kept');
        } else if (f.mime == 'image/heic') {
          expect(find.byKey(Key('chat-picture-img-${k(f)}')), findsOneWidget, reason: '${f.name}: decoded by the OS');
        } else {
          // Its preview copy (read from disk in the bubble, which a widget test cannot finish inside a frame)
          expect(await t.runAsync(() => m.sentPreviewBytes(f)), isNotNull, reason: '${f.name}: its picture is kept');
        }
      }
      await viewerOpensAndSwipesAway(t, [album.files.first, album.files[3], album.files[8]], all: album.files);
    });
  }

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support)]) {
    testWidgets('the same twelve arrive as one album of twelve on the receiver, in $where', (t) async {
      final files = <FileInfo>[];
      final items = <HistoryItem>[];
      final at = ago(minutes: 3);
      for (final (i, (name, bytes, mime)) in _twelve.indexed) {
        final saved = File('${dir.path}/in-$i-$name')..writeAsBytesSync(bytes);
        // IDs of this chat's own (the window caches pictures by file ID)
        final id = hex(0xA1B0 + c.linkId.hashCode % 997 * 64 + i, 32);
        final message = hex(0xC0DE + c.linkId.hashCode % 997 * 64 + i);
        files.add(FileInfo(
          id: id,
          contact: c.label,
          linkId: c.linkId,
          direction: 'in',
          name: name,
          size: bytes.length,
          blake3: hex(0xB3 + i),
          senderMime: mime,
          mime: mime,
          verdict: 'clean',
          state: 'accepted',
          savedPath: saved.path,
          messageId: message,
          createdMs: ms(at) + i * 1000,
        ));
        items.add(HistoryItem(
            seq: 900 + i,
            id: message,
            direction: 'in',
            kind: 'file',
            text: 'file: $name (${bytes.length} bytes, $mime, blake3 ${hex(0xB3 + i, 16)})',
            ts: ms(at) + i * 1000,
            localMs: ms(at) + i * 1000,
            lamport: 900 + i,
            status: 'received'));
      }
      final (m, d) = await model(files: files);
      for (final f in files) {
        if (!f.mime!.contains('heic')) d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      }
      m.chats[c.linkId] = ChatThread()..entries.addAll(items.map(ChatEntry.fromHistory));
      m.showThread(c.linkId, ThreadKey.person);
      await host(t, m, (context, m) => timeline(context, m, c));
      await settle(t);

      expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
      final album = t.widget<ChatAlbum>(find.byType(ChatAlbum));
      expect(album.files.map((f) => f.name), [for (final x in _twelve) x.$1]);
      expect(find.byType(FileRowCompact), findsNothing);
      expect(find.text('+3'), findsOneWidget, reason: 'the same compact bubble as on the sender (D-228)');
      for (final (i, f) in album.files.indexed) {
        final camera = f.mime == 'image/heic';
        if (i >= 9) {
          expect(find.byKey(Key('chat-picture-${k(f)}')), findsNothing, reason: '${f.name}: behind "+3"');
          if (camera) expect(os.photos, isNot(contains(f.savedPath)), reason: '${f.name}: nothing decoded for it');
        } else if (camera && c == _support) {
          // The D-165 gate holds a camera original from a contact at level 2: the photo's tile, nothing decoded
          expect(find.byKey(Key('chat-photo-placeholder-${k(f)}')), findsOneWidget, reason: f.name);
          expect(os.photos, isNot(contains(f.savedPath)), reason: '${f.name}: never handed to the decoders');
        } else {
          expect(find.byKey(Key('chat-picture-img-${k(f)}')), findsOneWidget, reason: '${f.name}: its picture');
        }
      }
      await viewerOpensAndSwipesAway(t, [album.files.first, album.files[1], album.files[8]], all: album.files);
    });
  }

  testWidgets('an older received photo the check typed loosely, or with no safe preview, is a photo, never a file row',
      (t) async {
    final loose = FileInfo(
      id: hex(0xD00, 32),
      contact: _mia.label,
      linkId: _mia.linkId,
      direction: 'in',
      name: 'IMG_0100.JPG',
      size: 2000,
      blake3: hex(0xD01),
      senderMime: 'image/jpeg',
      mime: 'application/octet-stream',
      verdict: 'clean',
      state: 'accepted',
      messageId: hex(0xD02),
      createdMs: ms(ago(hours: 30)),
    );
    final bare = FileInfo(
      id: hex(0xD10, 32),
      contact: _mia.label,
      linkId: _mia.linkId,
      direction: 'in',
      name: 'IMG_0101.png',
      size: 2000,
      blake3: hex(0xD11),
      mime: 'image/png',
      verdict: 'clean',
      state: 'accepted',
      messageId: hex(0xD12),
      createdMs: ms(ago(hours: 20)),
    );
    final (m, d) = await model(files: [loose, bare]);
    d.previewMap[loose.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
    HistoryItem line(FileInfo f, int seq) => HistoryItem(
        seq: seq,
        id: f.messageId!,
        direction: 'in',
        kind: 'file',
        text: 'file: ${f.name} (2000 bytes, ${f.senderMime}, blake3 ${hex(seq, 16)})',
        ts: f.createdMs,
        localMs: f.createdMs,
        lamport: seq,
        status: 'received');
    m.chats[_mia.linkId] = ChatThread()..entries.addAll([line(loose, 1), line(bare, 2)].map(ChatEntry.fromHistory));
    m.showThread(_mia.linkId, ThreadKey.person);
    await host(t, m, (context, m) => timeline(context, m, _mia));
    await settle(t);
    expect(fileLookOf(m, loose), FileLook.picture);
    expect(fileLookOf(m, bare), FileLook.picture);
    expect(find.byKey(Key('chat-picture-img-${k(loose)}')), findsOneWidget, reason: 'its safe preview');
    expect(find.byKey(Key('chat-photo-placeholder-${k(bare)}')), findsOneWidget, reason: 'nothing to show: its tile');
    expect(find.byType(FileRowCompact), findsNothing);
  });

  testWidgets('sent photos stay pictures in the album when their preview copies cannot be written (T-27)', (t) async {
    // As on the iPhone before the fix: the previews' folder cannot be made (a file stands where it should be)
    final before = SentPreviews.instance;
    final blocker = File('${dir.path}/blocked')..writeAsStringSync('x');
    SentPreviews.instance = SentPreviews('${blocker.path}/sent-previews');
    addTearDown(() => SentPreviews.instance = before);
    final (m, d) = await model();
    m.showThread(_support.linkId, ThreadKey.person);
    final picked = <String>[];
    for (final (name, bytes, _) in _twelve.take(4)) {
      final f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
      // The composer's own copy, as the phone stages a picked photo; the picker's file goes (its folder is swept)
      final staged = (await t.runAsync(() => OutgoingStaging.instance!.stageFile(f.path)))!;
      f.deleteSync();
      m.stageAttachment(_support.linkId, staged);
      picked.add(name);
    }
    await host(t, m, (context, m) => timeline(context, m, _support));
    expect(await t.runAsync(() => m.sendStaged(_support.linkId)), isTrue);
    for (final h in d.historyMap[_support.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: _support.label, linkId: _support.linkId, message: h));
    }
    await settle(t, 1500);
    expect(find.byType(FileRowCompact), findsNothing, reason: 'no photo became a file row');
    final album = t.widget<ChatAlbum>(find.byType(ChatAlbum));
    expect(album.files.map((f) => f.name), picked);
    for (final f in album.files) {
      expect(fileLookOf(m, f), FileLook.picture, reason: f.name);
      expect(await t.runAsync(() => m.sentPreviewBytes(f)), isNotNull, reason: '${f.name}: its picture, held in memory');
    }
  });

  testWidgets('a group\'s photos from one member are the same album with the same viewer', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    final alice = 'a1' * 16;
    final files = <FileInfo>[];
    final lines = <GroupMessage>[];
    for (var i = 0; i < 6; i++) {
      final id = '${'abcdef'[i]}8${'0' * 30}';
      // The last two have no record here yet: tiles of the album all the same
      if (i < 4) {
        files.add(FileInfo(
            id: id,
            contact: 'alice',
            linkId: alice,
            direction: 'in',
            name: 'IMG_50$i.png',
            size: 100,
            blake3: '00' * 32,
            state: 'accepted',
            mime: 'image/png',
            verdict: 'clean',
            createdMs: groupNow));
        d.fileMap[id] = files.last;
        d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      }
      lines.add(GroupMessage(
        id: 'd1${'$i'.padLeft(62, '0')}',
        author: demoMember(1),
        contact: 'alice',
        linkId: alice,
        own: false,
        ts: groupNow + i * 1000,
        kind: 'file',
        fileName: 'IMG_50$i.png',
        file: GroupFileRef(id: id, size: 100, senderMime: 'image/png', linkId: alice),
      ));
    }
    d.groupLinesMap[demoGroupId(1)] = lines;
    await m.refreshFiles();
    await m.refreshGroups();
    await m.loadGroupMessages(demoGroupId(1));
    await host(t, m, (context, m) => GroupChatView(demoGroupId(1)));
    await settle(t);
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files, hasLength(4), reason: 'four known, two on their way');
    expect(find.byKey(Key('chat-album-waiting-e8${'0' * 30}')), findsOneWidget);
    await viewerOpensAndSwipesAway(t, files);
  });

  testWidgets('Note to Self\'s photos saved together are the same album with the same viewer', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    for (var i = 0; i < 3; i++) {
      final f = File('${dir.path}/note-$i.png')..writeAsBytesSync(plainPng(60, 40));
      d.noteList.add(NoteInfo(
          id: 'n$i',
          seq: i + 1,
          ts: ms(ago(minutes: 5)) + i * 1000,
          kind: 'file',
          file: NoteFileInfo(name: 'IMG_70$i.png', size: 100, mime: 'image/png', state: 'saved', path: f.path)));
    }
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(Key('chat-album-local-n$i')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byType(ImageViewer), findsOneWidget);
      expect(t.widget<ImageViewer>(find.byType(ImageViewer)).images, hasLength(3));
      await swipe(t, 25, decodeFirst: false);
      expect(find.byType(ImageViewer), findsNothing);
    }
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// One photo thumbnail everywhere (T-33, docs/CHECKLIST.md "Media"). A HEIC picked into the Support composer was a
// file row ("IMG_….heic 2.0 MB ×") while the album showed the same photo: the composer, the sending tile and the
// chip each decided their own subset of photos (`MediaClass.picture` only) on top of the one classifier. The class
// test: a HEIC (decoded by the OS, faked here as in `gallery_test.dart`), a PNG and a JPEG named `.jfif` each show as
// a picture, never a row, in the composer's square, the tile of a Send under way, the album on the sender's and on the
// receiver's side and the viewer's strip; in a person's chat, Support, a group and Note to Self. "Shows as a picture"
// means pixels were decoded into the tile, not only that a tile exists. A picture too large to read whole still gets
// its thumbnail, decoded at the tile's size.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/attachments.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/image_viewer.dart';
import 'package:antenna_desktop/ui/files/photo_thumb.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// A HEIC's first box, as an iPhone camera writes it.
final _heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits, ...List.filled(64, 1)];

final _jpeg = File('test/goldens/assets/photo_square.jpg').readAsBytesSync();

/// The three kinds, as the tester's phone sends them.
final _kinds = <(String, List<int>, String)>[
  ('IMG_7001.HEIC', _heic, 'image/heic'),
  ('IMG_7002.png', plainPng(120, 90), 'image/png'),
  ('IMG_7003.jfif', _jpeg, 'image/jpeg'),
];

/// The OS's decoders (D-165): a display copy of any photo it is handed, at most the asked size.
final class _Os implements MediaShow {
  final photos = <(String, int)>[];

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async {
    photos.add((path, maxPixels));
    return MediaRender(bytes: plainPng(64, 48), width: 4032, height: 3024);
  }

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _mia = contact('Mia Chen', 71, trust: 4);
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);

final en = l10nFor('en');

void main() {
  late Directory dir;
  late _Os os;
  final shownBefore = MediaShow.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-thumb-');
    os = _Os();
    MediaShow.instance = os;
  });
  tearDown(() {
    MediaShow.instance = shownBefore;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> model({List<FileInfo> files = const [], void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia, _support], history: demoHistory())..shareAsNode = true;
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

  /// A chat's timeline with the composer's files under it (the composer's own widget for them).
  Widget chat(BuildContext context, AppModel m, ContactInfo c) => Column(children: [
        Expanded(child: ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!))),
        StagedAttachments(m.contactById(c.linkId)!),
      ]);

  /// Real work (files, the OS fake, the engine's decoding) outside the fake clock, then every picture on screen
  /// decoded, a few times over (a decoded copy may lead to another picture). A load a frame started inside the fake
  /// clock never finishes there, so the cache is emptied, each picture decoded again outside it, and the thumbnails
  /// rebuilt onto the decoded copies.
  Future<void> decode(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump();
      final images = [
        for (final e in find.byType(Image).evaluate()) (e.widget as Image, e),
      ];
      await t.runAsync(() async {
        imageCache.clear();
        for (final (img, e) in images) {
          await precacheImage(img.image, e, onError: (_, _) {})
              .timeout(const Duration(seconds: 3), onTimeout: () {});
        }
      });
      for (final (_, e) in images) {
        if (!e.mounted) continue;
        e.visitAncestorElements((parent) {
          parent.markNeedsBuild();
          return false;
        });
      }
      await t.pump();
    }
  }

  /// [tile] shows a decoded picture (pixels in it), not a placeholder, an icon or a row.
  void showsPicture(WidgetTester t, Finder tile, String reason) {
    expect(tile, findsOneWidget, reason: '$reason: its tile');
    final raws = t.widgetList<RawImage>(find.descendant(of: tile, matching: find.byType(RawImage)));
    expect(raws.any((r) => r.image != null), isTrue, reason: '$reason: a picture, decoded');
  }

  /// The viewer is open: its strip shows every one of [ids] as a picture.
  Future<void> stripShowsPictures(WidgetTester t, List<String> ids, String where) async {
    expect(find.byType(ImageViewer), findsOneWidget, reason: '$where: the viewer');
    await decode(t);
    for (final id in ids) {
      showsPicture(t, find.byKey(Key('image-viewer-strip-$id')), '$where: the strip\'s $id');
    }
    Navigator.of(t.element(find.byType(ImageViewer))).pop();
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(ImageViewer), findsNothing);
  }

  void noRows(String where) {
    expect(find.byType(FileRowCompact), findsNothing, reason: '$where: no photo is a file row');
    expect(find.byType(AttachmentChip), findsNothing, reason: '$where: no photo is a chip');
  }

  String k(FileInfo f) => f.id.substring(0, 8);

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support)]) {
    testWidgets('a HEIC, a PNG and a .jfif are pictures in the composer, on their way and in the album, in $where',
        (t) async {
      final (m, d) = await model();
      m.showThread(c.linkId, ThreadKey.person);
      for (final (name, bytes, _) in _kinds) {
        final f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
        m.stageAttachment(c.linkId, StagedFile(f.path));
      }
      await host(t, m, (context, m) => chat(context, m, c));
      final staged = m.stagedOf(c.linkId).toList();

      // The composer: three squares of the pictures themselves
      await decode(t);
      expect(find.byType(AttachmentTile), findsNWidgets(3), reason: 'every photo kind is a square');
      noRows(where);
      for (final a in staged) {
        showsPicture(t, find.byKey(Key('attachment-${a.id}')), '${a.name} in the composer');
      }
      expect(os.photos.map((p) => p.$1), contains(staged.first.file.path), reason: 'the HEIC through the OS');
      expect(os.photos.every((p) => p.$2 <= 512), isTrue, reason: 'decoded at the square\'s size, not whole');

      // Its viewer's strip: the same thumbnails
      await t.tap(find.byKey(Key('attachment-open-${staged.first.id}')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      await stripShowsPictures(t, [for (final a in staged) a.id], '$where, the composer');

      // On their way: each its tile with the picture
      for (final (name, _, _) in _kinds) {
        d.shareHolds[name] = Completer<void>();
      }
      unawaited(m.sendStaged(c.linkId));
      await t.pump();
      expect(find.byType(SendingTile), findsNWidgets(3));
      await decode(t);
      noRows(where);
      for (final a in staged) {
        showsPicture(t, find.byKey(Key('chat-sending-${a.id}')), '${a.name} on its way');
      }

      // Sent: the album on the sender's side
      for (final (name, _, _) in _kinds) {
        d.shareHolds[name]!.complete();
      }
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      for (final h in d.historyMap[c.linkId]!.where((h) => h.kind == 'file')) {
        m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: h));
      }
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1500)));
      await t.pump();
      expect(find.byType(SendingTile), findsNothing);
      final album = t.widget<ChatAlbum>(find.byType(ChatAlbum)).files;
      expect(album.map((f) => f.name), [for (final x in _kinds) x.$1]);
      await decode(t);
      noRows(where);
      for (final f in album) {
        showsPicture(t, find.byKey(Key('chat-picture-${k(f)}')), '${f.name} sent');
      }
      await t.tap(find.byKey(Key('chat-picture-${k(album.first)}')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      await stripShowsPictures(t, [for (final f in album) f.id], '$where, the sender');
    });
  }

  testWidgets('a photo too large to read whole is still a square of its picture in the composer, decoded small',
      (t) async {
    final (m, _) = await model();
    m.showThread(_mia.linkId, ThreadKey.person);
    final f = File('${dir.path}/IMG_7100.png')..writeAsBytesSync(plainPng(40, 30));
    // Larger than the engine reads whole (sparse: the bytes past the picture are a hole on disk)
    f.openSync(mode: FileMode.append)
      ..truncateSync(ownPictureEngineLimit + 1)
      ..closeSync();
    m.stageAttachment(_mia.linkId, StagedFile(f.path));
    await host(t, m, (context, m) => chat(context, m, _mia));
    await decode(t);
    final a = m.stagedOf(_mia.linkId).single;
    expect(find.byType(AttachmentTile), findsOneWidget, reason: 'a square, not a chip with an icon');
    showsPicture(t, find.byKey(Key('attachment-${a.id}')), 'the large photo');
    expect(os.photos.single, (f.path, 256), reason: 'the OS reads only what a small copy needs');
  });

  for (final (where, c) in [('a person\'s chat', _mia), ('Support', _support)]) {
    testWidgets('the three arrive as pictures in the album and the strip on the receiver, in $where', (t) async {
      final files = <FileInfo>[];
      final items = <HistoryItem>[];
      final at = ago(minutes: 3);
      for (final (i, (name, bytes, mime)) in _kinds.indexed) {
        final saved = File('${dir.path}/in-$i-$name')..writeAsBytesSync(bytes);
        final id = hex(0xB1C0 + c.linkId.hashCode % 997 * 64 + i, 32);
        final message = hex(0xC1DE + c.linkId.hashCode % 997 * 64 + i);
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
        if (f.mime != 'image/heic') d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      }
      m.chats[c.linkId] = ChatThread()..entries.addAll(items.map(ChatEntry.fromHistory));
      m.showThread(c.linkId, ThreadKey.person);
      await host(t, m, (context, m) => chat(context, m, c));
      await decode(t);
      noRows(where);
      final album = t.widget<ChatAlbum>(find.byType(ChatAlbum)).files;
      expect(album.map((f) => f.name), [for (final x in _kinds) x.$1]);
      final shown = <String>[];
      for (final f in album) {
        if (f.mime == 'image/heic' && c == _support) {
          // The D-165 gate holds a camera original from a contact at level 2: the photo's tile, nothing decoded
          expect(find.byKey(Key('chat-photo-placeholder-${k(f)}')), findsOneWidget, reason: f.name);
          expect(os.photos.map((p) => p.$1), isNot(contains(f.savedPath)));
          continue;
        }
        showsPicture(t, find.byKey(Key('chat-picture-${k(f)}')), '${f.name} received');
        shown.add(f.id);
      }
      await t.tap(find.byKey(Key('chat-picture-${k(album.last)}')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      await stripShowsPictures(t, shown, '$where, the receiver');
    });
  }

  testWidgets('a group\'s photos of the three kinds are pictures in its album and the strip', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    final lines = <GroupMessage>[];
    final files = <FileInfo>[];
    for (final (i, (name, bytes, mime)) in _kinds.indexed) {
      final id = '${'abc'[i]}9${'0' * 30}';
      final saved = File('${dir.path}/group-$name')..writeAsBytesSync(bytes);
      // Mia's photos: a contact at level 4, so her HEIC passes the D-165 gate
      files.add(FileInfo(
          id: id,
          contact: _mia.label,
          linkId: _mia.linkId,
          direction: 'in',
          name: name,
          size: bytes.length,
          blake3: '00' * 32,
          state: 'accepted',
          mime: mime,
          senderMime: mime,
          verdict: 'clean',
          savedPath: saved.path,
          createdMs: groupNow + i * 1000));
      d.fileMap[id] = files.last;
      if (mime != 'image/heic') d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      lines.add(GroupMessage(
        id: 'd2${'$i'.padLeft(62, '0')}',
        author: demoMember(1),
        contact: _mia.label,
        linkId: _mia.linkId,
        own: false,
        ts: groupNow + i * 1000,
        kind: 'file',
        fileName: name,
        file: GroupFileRef(id: id, size: bytes.length, senderMime: mime, linkId: _mia.linkId),
      ));
    }
    d.groupLinesMap[demoGroupId(1)] = lines;
    await m.refreshFiles();
    await m.refreshGroups();
    await m.loadGroupMessages(demoGroupId(1));
    await host(t, m, (context, m) => GroupChatView(demoGroupId(1)));
    await decode(t);
    noRows('a group');
    expect(find.byType(ChatAlbum), findsOneWidget);
    for (final f in files) {
      showsPicture(t, find.byKey(Key('chat-picture-${k(f)}')), '${f.name} in the group');
    }
    await t.tap(find.byKey(Key('chat-picture-${k(files.first)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await stripShowsPictures(t, [for (final f in files) f.id], 'a group');
  });

  testWidgets('Note to Self: the three kinds are pictures in an album, alone, and in the strip', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    var seq = 0;
    void note(String id, String name, List<int> bytes, String mime, {int minutes = 5}) {
      final f = File('${dir.path}/note-$id-$name')..writeAsBytesSync(bytes);
      d.noteList.add(NoteInfo(
          id: id,
          seq: ++seq,
          ts: ms(ago(minutes: minutes)) + seq * 1000,
          kind: 'file',
          file: NoteFileInfo(name: name, size: bytes.length, mime: mime, state: 'saved', path: f.path)));
    }

    // Saved together: one album of three; then each alone, a text between them
    for (final (i, (name, bytes, mime)) in _kinds.indexed) {
      note('a$i', name, bytes, mime, minutes: 30);
    }
    for (final (i, (name, bytes, mime)) in _kinds.indexed) {
      d.noteList.add(NoteInfo(id: 't$i', seq: ++seq, ts: ms(ago(minutes: 20 - i * 5)), kind: 'text', text: 'and $i'));
      note('s$i', name, bytes, mime, minutes: 18 - i * 5);
    }
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await decode(t);
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'the three saved together');
    for (var i = 0; i < 3; i++) {
      showsPicture(t, find.byKey(Key('chat-album-local-a$i')), '${_kinds[i].$1} in the notes\' album');
      showsPicture(t, find.byKey(Key('note-photo-s$i')), '${_kinds[i].$1} alone in the notes');
    }
    await t.tap(find.byKey(const Key('chat-album-local-a0')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await stripShowsPictures(t, ['a0', 'a1', 'a2', 's0', 's1', 's2'], 'Note to Self');
  });
}

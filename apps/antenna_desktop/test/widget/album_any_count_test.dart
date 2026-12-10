// SPDX-License-Identifier: AGPL-3.0-only
// One multi-select is one album, any count up to the picker's (D-228; the maintainer's rule: "a person taps attach,
// picks 10–15 photos: that is one gallery"). An album larger than nine is one compact bubble on the sender and on the
// receiver: its first nine tiles, the last with "+N" for the photos not drawn. In a person's chat, a group and Note to
// Self the 45 adjacent photos of one pick are one album; any tile, "+N" included, opens the one viewer at its photo,
// and the viewer pages through all 45. A bubble of 100 is built without decoding more than its nine tiles; the time to
// build it is printed with the test (the number in D-228 comes from this test).

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart' show StagedFile;
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/files.dart' show StagedAttachment;
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/image_viewer.dart';
import 'package:antenna_desktop/ui/files/photo_thumb.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final _mia = contact('Mia Chen', 71, trust: 4);

final en = l10nFor('en');

void main() {
  late Directory dir;
  final shownBefore = MediaShow.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-album-');
    MediaShow.instance = null;
  });
  tearDown(() {
    MediaShow.instance = shownBefore;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> model(
      {List<FileInfo> files = const [], bool phone = true, void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory());
    setUp?.call(d);
    for (final f in files) {
      d.fileMap[f.id] = f;
      d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = phone;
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

  Future<void> settle(WidgetTester t, [int ms = 400]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  String k(FileInfo f) => f.id.substring(0, 8);

  /// [n] photos of one pick in [c]'s chat, a second apart: received, or sent by this node ([out]).
  (List<FileInfo>, List<HistoryItem>) pick(ContactInfo c, int n, {bool out = false}) {
    final files = <FileInfo>[];
    final items = <HistoryItem>[];
    final at = ms(ago(minutes: 10));
    for (var i = 0; i < n; i++) {
      final id = hex(0xA1B0 + (out ? 4096 : 0) + i, 32);
      final message = hex(0xC0DE + (out ? 4096 : 0) + i);
      final name = 'IMG_${1000 + i}.png';
      files.add(FileInfo(
        id: id,
        contact: c.label,
        linkId: c.linkId,
        direction: out ? 'out' : 'in',
        name: name,
        size: 100,
        blake3: hex(0xB3 + i),
        senderMime: 'image/png',
        mime: 'image/png',
        verdict: 'clean',
        state: 'accepted',
        messageId: message,
        createdMs: at + i * 1000,
      ));
      items.add(HistoryItem(
          seq: 900 + i,
          id: message,
          direction: out ? 'out' : 'in',
          kind: 'file',
          text: 'file: $name (100 bytes, image/png, blake3 ${hex(0xB3 + i, 16)})',
          ts: at + i * 1000,
          localMs: at + i * 1000,
          lamport: 900 + i,
          status: out ? 'delivered' : 'received'));
    }
    return (files, items);
  }

  /// [c]'s chat with [files] and their [items] in it.
  Future<AppModel> chatOf(WidgetTester t, ContactInfo c, List<FileInfo> files, List<HistoryItem> items,
      {bool phone = true}) async {
    final (m, _) = await model(files: files, phone: phone);
    m.chats[c.linkId] = ChatThread()..entries.addAll(items.map(ChatEntry.fromHistory));
    m.showThread(c.linkId, ThreadKey.person);
    await host(t, m, (context, m) => timeline(context, m, c));
    await settle(t);
    return m;
  }

  /// One bubble of [all] drawn as nine tiles with "+N" (N: the photos not drawn) over the ninth.
  void oneCompactBubble(WidgetTester t, List<FileInfo> all, {required String side}) {
    expect(find.byType(ChatAlbum), findsOneWidget, reason: '$side: one pick of ${all.length} is one bubble');
    final album = t.widget<ChatAlbum>(find.byType(ChatAlbum));
    expect(album.files.map((f) => f.id), [for (final f in all) f.id], reason: '$side: every photo, in the order picked');
    for (final (i, f) in all.indexed) {
      expect(find.byKey(Key('chat-picture-${k(f)}')), i < 9 ? findsOneWidget : findsNothing,
          reason: '$side: ${f.name} ${i < 9 ? 'is a tile' : 'is behind "+N"'}');
    }
    expect(find.byKey(Key('chat-album-more-${k(all.first)}')), findsOneWidget, reason: '$side: the "+N" tile');
    expect(find.text('+${all.length - 9}'), findsOneWidget, reason: '$side: N counts the photos not drawn');
    final ninth = t.getRect(find.byKey(Key('chat-picture-${k(all[8])}')));
    expect(t.getRect(find.byKey(Key('chat-album-more-${k(all.first)}'))), ninth, reason: 'over the ninth tile');
    final bubble = t.getSize(find.byType(ChatAlbum));
    expect(bubble.height, lessThanOrEqualTo(bubble.width + 1), reason: '$side: compact, three rows of three');
  }

  testWidgets('a 45-photo album received is one bubble of nine tiles with "+36"', (t) async {
    final (files, items) = pick(_mia, 45);
    await chatOf(t, _mia, files, items);
    oneCompactBubble(t, files, side: 'the receiver');
  });

  testWidgets('a 45-photo album sent is the same one bubble on the sender', (t) async {
    final (files, items) = pick(_mia, 45, out: true);
    await chatOf(t, _mia, files, items);
    oneCompactBubble(t, files, side: 'the sender');
  });

  testWidgets('a 9-photo album draws every tile and no "+N"', (t) async {
    final (files, items) = pick(_mia, 9);
    await chatOf(t, _mia, files, items);
    expect(find.byType(ChatAlbum), findsOneWidget);
    for (final f in files) {
      expect(find.byKey(Key('chat-picture-${k(f)}')), findsOneWidget);
    }
    expect(find.byKey(Key('chat-album-more-${k(files.first)}')), findsNothing);
  });

  /// The viewer's pages.
  Finder pages() => find.descendant(of: find.byType(ImageViewer), matching: find.byType(PageView));

  /// The viewer's page now.
  int page(WidgetTester t) => t.widget<PageView>(pages()).controller!.page!.round();

  testWidgets('any tile of 45, "+N" too, opens the viewer at its photo; a swipe goes through all 45', (t) async {
    final (files, items) = pick(_mia, 45);
    await chatOf(t, _mia, files, items);
    for (final at in [0, 4, 8]) {
      // The ninth tap is on "+36" itself: the tile under it opens
      await t.tap(
          find.byKey(Key(at == 8 ? 'chat-album-more-${k(files.first)}' : 'chat-picture-${k(files[at])}')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byType(ImageViewer), findsOneWidget, reason: 'tile ${at + 1} opens the viewer');
      final viewer = t.widget<ImageViewer>(find.byType(ImageViewer));
      expect(viewer.images.map((x) => x.id), [for (final f in files) f.id], reason: 'all 45, in order');
      expect(viewer.initialIndex, at, reason: 'at the photo of that tile');
      if (at == 8) {
        // From "+36" a swipe sideways reaches the last photo of the album, and back to the first
        for (var i = 8; i < 44; i++) {
          await t.fling(pages(), const Offset(-300, 0), 1500, warnIfMissed: false);
          for (var f = 0; f < 6; f++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }
        expect(page(t), 44, reason: 'the 45th photo');
        for (var i = 44; i > 0; i--) {
          await t.fling(pages(), const Offset(300, 0), 1500, warnIfMissed: false);
          for (var f = 0; f < 6; f++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }
        expect(page(t), 0, reason: 'the first photo');
      }
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      for (var f = 0; f < 6; f++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      if (find.byType(ImageViewer).evaluate().isNotEmpty) {
        await t.tap(find.byKey(const Key('image-viewer-close')).first);
        for (var f = 0; f < 6; f++) {
          await t.pump(const Duration(milliseconds: 100));
        }
      }
      expect(find.byType(ImageViewer), findsNothing);
    }
  });

  testWidgets('a computer: "+N" opens the viewer at that photo, and its arrows reach the 45th', (t) async {
    final (files, items) = pick(_mia, 45);
    await chatOf(t, _mia, files, items, phone: false);
    await t.tap(find.byKey(Key('chat-album-more-${k(files.first)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text(en.filesImageOf(9, 45)), findsOneWidget, reason: 'the ninth of 45');
    for (var i = 9; i < 45; i++) {
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text(en.filesImageOf(45, 45)), findsOneWidget, reason: 'the last photo of the album');
  });

  testWidgets('a group: 45 adjacent photos of one member are one album with "+36"', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    final alice = 'a1' * 16;
    final lines = <GroupMessage>[];
    final files = <FileInfo>[];
    for (var i = 0; i < 45; i++) {
      final id = '${(0x100 + i).toRadixString(16)}8${'0' * 28}';
      files.add(FileInfo(
          id: id,
          contact: 'alice',
          linkId: alice,
          direction: 'in',
          name: 'IMG_5$i.png',
          size: 100,
          blake3: '00' * 32,
          state: 'accepted',
          mime: 'image/png',
          verdict: 'clean',
          createdMs: groupNow + i * 1000));
      d.fileMap[id] = files.last;
      d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      lines.add(GroupMessage(
        id: 'd1${'$i'.padLeft(62, '0')}',
        author: demoMember(1),
        contact: 'alice',
        linkId: alice,
        own: false,
        ts: groupNow - 60000 + i * 1000,
        kind: 'file',
        fileName: 'IMG_5$i.png',
        file: GroupFileRef(id: id, size: 100, senderMime: 'image/png', linkId: alice),
      ));
    }
    d.groupLinesMap[demoGroupId(1)] = lines;
    await m.refreshFiles();
    await m.refreshGroups();
    await m.loadGroupMessages(demoGroupId(1));
    await host(t, m, (context, m) => GroupChatView(demoGroupId(1)));
    await settle(t);
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album of 45');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).items, hasLength(45));
    expect(find.text('+36'), findsOneWidget);
    await t.tap(find.text('+36'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    final viewer = t.widget<ImageViewer>(find.byType(ImageViewer));
    expect(viewer.images, hasLength(45), reason: 'the viewer holds every photo of the album');
    expect(viewer.initialIndex, 8);
  });

  testWidgets('Note to Self: 45 photos saved together are one album with "+36"', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    for (var i = 0; i < 45; i++) {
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
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album of 45');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).items, hasLength(45));
    expect(find.text('+36'), findsOneWidget);
    expect(find.byKey(const Key('chat-album-local-n9')), findsNothing, reason: 'the tenth is behind "+N"');
    await t.tap(find.text('+36'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    final viewer = t.widget<ImageViewer>(find.byType(ImageViewer));
    expect(viewer.images, hasLength(45));
    expect(viewer.initialIndex, 8);
  });

  testWidgets('a Send of 12 with one photo that did not go draws every tile, so its Retry is never behind "+N"',
      (t) async {
    final (m, _) = await model();
    StagedAttachment going(int i, {bool failed = false}) {
      final path = (File('${dir.path}/send/IMG_${4000 + i}.png')
            ..createSync(recursive: true)
            ..writeAsBytesSync(plainPng(40, 30)))
          .path;
      return StagedAttachment(id: 'send-$i', file: StagedFile(path))..error = failed ? 'transfer_failed' : null;
    }

    final ok = [for (var i = 0; i < 12; i++) going(i)];
    await host(t, m, (context, m) => ChatAlbum(const [], gallery: const [], sending: ok, linkId: _mia.linkId));
    expect(find.byType(SendingTile), findsNWidgets(9), reason: 'on its way: the compact bubble');
    expect(find.text('+3'), findsOneWidget);

    final oneFailed = [for (var i = 0; i < 12; i++) going(i, failed: i == 10)];
    await host(t, m, (context, m) => ChatAlbum(const [], gallery: const [], sending: oneFailed, linkId: _mia.linkId));
    expect(find.byType(SendingTile), findsNWidgets(12), reason: 'every tile, the failed eleventh among them');
    expect(find.byKey(const Key('chat-sending-failed-send-10')), findsOneWidget, reason: 'its Retry and Remove');
    expect(find.text('+3'), findsNothing);
  });

  testWidgets('a 100-photo album is one bubble built at once, nine thumbnails asked for', (t) async {
    final (files, items) = pick(_mia, 100);
    final (m, _) = await model(files: files);
    m.chats[_mia.linkId] = ChatThread()..entries.addAll(items.map(ChatEntry.fromHistory));
    m.showThread(_mia.linkId, ThreadKey.person);
    t.view.physicalSize = const Size(390, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final clock = Stopwatch()..start();
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Builder(builder: (context) => timeline(context, m, _mia))),
      ),
    ));
    clock.stop();
    debugPrint('album of 100: the chat with its bubble built and laid out in ${clock.elapsedMilliseconds} ms '
        '(debug, ${Platform.operatingSystem})');
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one bubble of 100');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files, hasLength(100));
    expect(find.text('+91'), findsOneWidget);
    expect(find.byType(PhotoThumb), findsNWidgets(9), reason: 'only the tiles drawn decode anything');
    expect(clock.elapsedMilliseconds, lessThan(3000), reason: 'no freeze: built in one frame');
  });
}

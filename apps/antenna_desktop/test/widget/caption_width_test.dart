// SPDX-License-Identifier: AGPL-3.0-only
// A caption's width (T-29, T-43; the class test of docs/CHECKLIST.md "The look of a conversation"). A text sent right
// after a photo is drawn under it as its caption; a tester's one-sentence caption under a narrow portrait photo wrapped
// into a column of about one word per line, because the caption took exactly the photo's width. The class: in a chat
// with a person, a group and Note to Self, on both sides, under a narrow portrait, a wide landscape and a square
// photo, a caption is never narrower than the same text as a plain bubble in the same chat, never wider than the
// widest plain bubble, never narrower than the photo, and the photo stands at the outer edge (mine at the right,
// theirs at the left), its edge in line with the caption's. A short caption and one longer than a line. A 390 x 844
// phone.

import 'dart:io';
import 'dart:math' as math;

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_notes.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

enum _Chat { person, group, notes }

/// A photo's shape: its pixels.
enum _Shape {
  portrait(900, 2400),
  landscape(1600, 900),
  square(1000, 1000);

  const _Shape(this.w, this.h);
  final int w;
  final int h;
}

const _size = Size(390, 844);

/// One sentence, shorter than a line of the widest bubble; and a longer one that wraps in it.
const _short = 'See you at the north gate at eight';
const _long = 'We are at the north gate by the fountain, the one with the blue benches, see you there at eight';

/// A paragraph that fills the widest bubble: how wide a bubble gets in this chat.
const _wide = 'This is a long plain message, long enough to fill the widest bubble this chat draws on the screen '
    'of a phone, and then some more words to be sure of it.';

final _mia = contact('Mia Chen', 71, trust: 4, created: ago(minutes: 30));

/// The OS decodes a note's camera photo at its shape (the file's name says which).
final class _Os implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(48, 27), width: 1920, height: 1080, durationMs: 4200);

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async {
    final s = _Shape.values.firstWhere((s) => path.contains(s.name));
    return MediaRender(bytes: plainPng(s.w ~/ 20, s.h ~/ 20), width: s.w, height: s.h);
  }

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits, ...List.filled(64, 1)];

/// What a case measures: the plain bubbles' finders (the same text, the widest) and the caption's.
typedef _Case = ({Finder plain, Finder widest, Finder caption});

/// The chat: the widest plain bubble, the caption's text as a plain bubble, then a photo of [shape] and its caption,
/// all from one side ([mine]).
Future<_Case> _build(WidgetTester t, Directory dir, _Chat chat, _Shape shape, String words, {required bool mine}) async {
  final d = FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory())
    ..protoVersion = 9
    ..notesEnabled = true;
  // A file ID of its own per case: a picture's size is remembered by its ID
  final tag = '${chat.index}${shape.index}${mine ? 1 : 0}${words.length}';
  late final Widget view;
  late final Future<void> Function(AppModel m) open;
  late final _Case found;
  final photoAt = ms(ago(minutes: 3));
  final png = plainPng(shape.w ~/ 5, shape.h ~/ 5);

  switch (chat) {
    case _Chat.person:
      HistoryItem text(int seq, String w, int at) => HistoryItem(
          seq: seq,
          id: hex(seq * 7 + 3 + int.parse(tag)),
          direction: mine ? 'out' : 'in',
          kind: 'text',
          text: w,
          ts: at,
          localMs: at,
          lamport: seq,
          status: mine ? 'delivered' : 'received');
      final widest = text(901, _wide, photoAt - 600000);
      final plain = text(902, words, photoAt - 300000);
      final fileId = hex(0xCAB0 + int.parse(tag), 32);
      final file = FileInfo(
          id: fileId,
          contact: _mia.label,
          linkId: _mia.linkId,
          direction: mine ? 'out' : 'in',
          name: 'IMG_${shape.name}.png',
          size: png.length,
          blake3: hex(0xB3 + shape.index),
          senderMime: 'image/png',
          mime: 'image/png',
          verdict: 'clean',
          state: mine ? 'sent' : 'accepted',
          savedPath: (File('${dir.path}/$tag.png')..writeAsBytesSync(png)).path,
          messageId: hex(0xCAC0 + int.parse(tag)),
          createdMs: photoAt,
          media: FileMediaInfo(width: shape.w, height: shape.h));
      d.fileMap[fileId] = file;
      d.previewMap[fileId] = FilePreview(kind: 'image', imagesPng: [png]);
      final photo = HistoryItem(
          seq: 903,
          id: file.messageId!,
          direction: file.direction,
          kind: 'file',
          text: 'file: ${file.name} (${png.length} bytes, image/png, blake3 ${hex(0xB3, 16)})',
          ts: photoAt,
          localMs: photoAt,
          lamport: 903,
          status: mine ? 'delivered' : 'received');
      final caption = text(904, words, photoAt + 2000);
      d.historyMap[_mia.linkId] = [widest, plain, photo, caption];
      view = const ChatView(header: false);
      open = (m) async {
        await m.refreshFiles();
        await m.select(_mia.linkId);
      };
      Finder bubble(String id) => find.byKey(Key('reactable-$id'));
      found = (plain: bubble(plain.id), widest: bubble(widest.id), caption: bubble(caption.id));

    case _Chat.group:
      final gid = demoGroupId(1);
      final alice = 'a1' * 16;
      d.groupList.add(demoFamily());
      GroupMessage text(int n, String w, int minutesAgo) =>
          demoText(n, w, own: mine, contact: mine ? null : 'alice', linkId: mine ? null : alice, minutesAgo: minutesAgo);
      final widest = text(1, _wide, 20);
      final plain = text(2, words, 10);
      final fileId = 'ca${tag.padLeft(30, '0')}';
      d.fileMap[fileId] = FileInfo(
          id: fileId,
          contact: mine ? '' : 'alice',
          linkId: alice,
          direction: mine ? 'out' : 'in',
          name: 'IMG_${shape.name}.png',
          size: png.length,
          blake3: '00' * 32,
          senderMime: 'image/png',
          state: mine ? 'sent' : 'accepted',
          mime: 'image/png',
          verdict: 'clean',
          savedPath: (File('${dir.path}/g$tag.png')..writeAsBytesSync(png)).path,
          createdMs: groupNow - 180000,
          media: FileMediaInfo(width: shape.w, height: shape.h));
      d.previewMap[fileId] = FilePreview(kind: 'image', imagesPng: [png]);
      final photo = GroupMessage(
        id: 'd1${'3'.padLeft(62, '0')}',
        author: mine ? demoMember(0) : demoMember(1),
        contact: mine ? null : 'alice',
        linkId: mine ? null : alice,
        own: mine,
        ts: groupNow - 180000,
        kind: 'file',
        fileName: 'IMG_${shape.name}.png',
        file: GroupFileRef(
            id: fileId, size: png.length, senderMime: 'image/png', width: shape.w, height: shape.h, linkId: alice),
      );
      final x = text(4, words, 0);
      final caption = GroupMessage(
          id: x.id, author: photo.author, contact: x.contact, linkId: x.linkId, own: x.own, ts: groupNow - 178000,
          kind: 'text', text: words);
      d.groupLinesMap[gid] = [widest, plain, photo, caption];
      view = GroupChatView(gid);
      open = (m) async {
        await m.refreshFiles();
        await m.refreshGroups();
        await m.loadGroupMessages(gid);
      };
      Finder bubble(String id) => find.byKey(Key('group-bubble-$id'));
      found = (plain: bubble(plain.id), widest: bubble(widest.id), caption: bubble(caption.id));

    case _Chat.notes:
      final widest = demoNote(1, _wide, minutesAgo: 20);
      final plain = demoNote(2, words, minutesAgo: 10);
      final saved = File('${dir.path}/n$tag-${shape.name}.HEIC')..writeAsBytesSync(_heic);
      final photo = NoteInfo(
          id: 'p$tag',
          seq: 3,
          ts: photoAt,
          kind: 'file',
          file: NoteFileInfo(name: 'IMG_${shape.name}.HEIC', size: _heic.length, mime: 'image/heic', state: 'saved', path: saved.path));
      final caption = NoteInfo(id: 'c$tag', seq: 4, ts: photoAt + 2000, kind: 'text', text: words);
      d.noteList.addAll([widest, plain, photo, caption]);
      view = const NotesChatView();
      open = (m) => m.refreshNotes();
      // A note's text bubble is the note's own gesture's child
      Finder bubble(String id) =>
          find.descendant(of: find.byKey(Key('note-$id')), matching: find.byType(ConstrainedBox)).first;
      found = (plain: bubble(plain.id), widest: bubble(widest.id), caption: bubble(caption.id));
  }

  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await open(m);
  t.view.physicalSize = _size;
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
  await _settle(t);
  return found;
}

Future<void> _settle(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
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

/// The photo above the caption: the first box of the captioned pair.
Rect _media(WidgetTester t) {
  final pair = t.renderObject<RenderBox>(find.byKey(const Key('album-caption')));
  RenderBox? first;
  pair.visitChildren((c) => first ??= c as RenderBox);
  return first!.localToGlobal(Offset.zero) & first!.size;
}

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-caption-');
    MediaShow.instance = _Os();
  });
  tearDown(() {
    MediaShow.instance = null;
    dir.deleteSync(recursive: true);
  });

  for (final chat in _Chat.values) {
    for (final shape in _Shape.values) {
      for (final mine in chat == _Chat.notes ? [true] : [true, false]) {
        for (final words in [_short, _long]) {
          final where = '${chat.name} chat, ${mine ? 'my' : 'their'} ${shape.name} photo, '
              '${words == _short ? 'a short' : 'a long'} caption';
          testWidgets('$where: as wide as its words, the photo at the outer edge', (t) async {
            final c = await _build(t, dir, chat, shape, words, mine: mine);
            expect(find.byKey(const Key('album-caption')), findsOneWidget, reason: '$where: the caption under it');
            final plain = t.getRect(c.plain);
            final widest = t.getRect(c.widest);
            final caption = t.getRect(c.caption);
            final media = _media(t);
            final wrong = <String>[
              if (caption.width < plain.width - 0.5)
                'narrower (${caption.width.toStringAsFixed(1)}) than its plain bubble (${plain.width.toStringAsFixed(1)})',
              // The photo may be wider than any plain bubble (a landscape photo): then the caption is the photo's width
              if (caption.width > math.max(widest.width, media.width) + 0.5)
                'wider (${caption.width.toStringAsFixed(1)}) than the widest bubble (${widest.width.toStringAsFixed(1)}) '
                    'and the photo (${media.width.toStringAsFixed(1)})',
              if (caption.width < media.width - 0.5)
                'narrower (${caption.width.toStringAsFixed(1)}) than the photo (${media.width.toStringAsFixed(1)})',
              if (mine && (media.right - caption.right).abs() > 0.5)
                'the photo\'s right edge ${media.right.toStringAsFixed(1)}, the caption\'s ${caption.right.toStringAsFixed(1)}',
              if (!mine && (media.left - caption.left).abs() > 0.5)
                'the photo\'s left edge ${media.left.toStringAsFixed(1)}, the caption\'s ${caption.left.toStringAsFixed(1)}',
              if (mine && (widest.right - caption.right).abs() > 0.5)
                'mine not at the right edge: ${caption.right.toStringAsFixed(1)}, a plain one ${widest.right.toStringAsFixed(1)}',
              if (!mine && (widest.left - caption.left).abs() > 0.5)
                'theirs not at the left edge: ${caption.left.toStringAsFixed(1)}, a plain one ${widest.left.toStringAsFixed(1)}',
            ];
            expect(wrong, isEmpty, reason: '$where: media $media, caption $caption, plain $plain, widest $widest');
            await t.pumpWidget(const SizedBox());
          });
        }
      }
    }
  }
}

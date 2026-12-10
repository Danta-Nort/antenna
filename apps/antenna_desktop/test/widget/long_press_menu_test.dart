// SPDX-License-Identifier: AGPL-3.0-only
// The phone's long-press menu is one path for every message (T-41, the class test of docs/CHECKLIST.md "The look of a
// conversation"): in a chat with a person, Support, an agent's chat, a group and Note to Self, a long press on a short
// text, a 3,000-character text, a tall photo, a photo of a six-photo album (not its first), a photo with its caption, a
// voice message, a file, a video and a circle lifts the message over the blurred chat, with the reaction bar above it
// and the menu under it, as Telegram, iMessage and Signal show it: none of the three covers another, all of them inside
// the screen's safe area, and the lifted message is the one pressed (the whole album for an album's photo). A message
// taller than the room between the bar and the menu is drawn smaller to show whole; a text taller still scrolls in its
// box. The tester's report: on a photo of an album, or a "post", the bar and Forward / Select sat over the content
// instead. Select then shows the pressed message selected (the whole album for an album) with no second tap, the
// report's other half, and one tap on the row takes all of it out again.
// Gestures are real pointer events on a 390 × 844 phone with its notch and home bar.

import 'dart:io';
import 'dart:math' as math;

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/circles.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/circle_bubble.dart' show CircleFloatHost, clearCircleFramesForTest;
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_circles.dart';
import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_notes.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

enum _Chat { person, support, agent, group, notes }

enum _Kind { shortText, longText, photo, album, captioned, voice, file, video, circle }

/// The phone: an iPhone's points, its notch and its home bar.
const _size = Size(390, 844);
const _top = 47.0;
const _bottom = 34.0;

/// A person (level 4), the Support chat (its fixed level 2) and an agent (level 3).
final _mia = contact('Mia Chen', 71, trust: 4);
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);
final _agent = contact('Build helper', 79, trust: 3, peerKind: 'agent');

/// About 3,000 characters of words: taller than the phone's screen, shown whole (under "Read more").
final _long = List.filled(60, 'The build of the night went green on every target we ship.').join(' ');

/// The OS's decoders: a video's first frame and its size.
final class _Os implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(48, 27), width: 1920, height: 1080, durationMs: 4200);

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(40, 120), width: 1000, height: 3000);

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A HEIC's first box, as an iPhone camera writes it.
final _heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits, ...List.filled(64, 1)];

/// One file of the case: its name, type, bytes and described size.
typedef _Spec = ({String name, String mime, List<int> bytes, FileMediaInfo? media});

_Spec _photo(int i) => (
      name: 'IMG_40$i.png',
      mime: 'image/png',
      bytes: plainPng(40, 120),
      media: const FileMediaInfo(width: 1000, height: 3000),
    );

List<_Spec> _specs(_Kind k) => switch (k) {
      _Kind.photo || _Kind.captioned => [_photo(0)],
      // Six: taller than the room between the bar and the menu, as a "post" of photos is
      _Kind.album => [for (var i = 0; i < 6; i++) _photo(i)],
      _Kind.voice => [
          (
            name: 'voice-20261203-101500.m4a',
            mime: 'audio/mp4',
            bytes: List.filled(512, 5),
            media: FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: [for (var i = 0; i < 48; i++) i * 5]),
          )
        ],
      _Kind.file => [(name: 'boarding_pass.pdf', mime: 'application/pdf', bytes: List.filled(512, 7), media: null)],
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
      _Kind.shortText || _Kind.longText => const [],
    };

/// A case on screen: the view, what the finger presses, and the messages Select must select.
final class _Case {
  _Case(this.view, this.press, this.selected);
  final Widget view;
  final Finder press;
  final Set<String> selected;
}

Finder _key(String k) => find.byKey(Key(k));

Future<_Case> _build(WidgetTester t, Directory dir, _Chat chat, _Kind kind) async {
  final d = FakeDaemon(contacts: [...demoContacts(), _mia, _support, _agent], history: demoHistory())
    ..protoVersion = 9
    ..supportBuilt = true
    ..notesEnabled = true;
  final at = ms(ago(minutes: 3));
  final specs = _specs(kind);
  final text = kind == _Kind.longText ? _long : (kind == _Kind.captioned ? 'Our new office' : 'See you at eight');
  late final Widget view;
  late final Finder press;
  late final Set<String> selected;
  Future<void> Function(AppModel m) open;

  switch (chat) {
    case _Chat.person || _Chat.support || _Chat.agent:
      final c = switch (chat) { _Chat.person => _mia, _Chat.support => _support, _ => _agent };
      final items = <HistoryItem>[];
      final files = <FileInfo>[];
      for (final (i, s) in specs.indexed) {
        final saved = File('${dir.path}/in-$i-${s.name}')..writeAsBytesSync(s.bytes);
        final f = FileInfo(
          id: hex(0xA1B0 + c.linkId.hashCode % 997 * 64 + kind.index * 8 + i, 32),
          contact: c.label,
          linkId: c.linkId,
          direction: 'in',
          name: s.name,
          size: s.bytes.length,
          blake3: hex(0xB3 + i),
          senderMime: s.mime,
          mime: s.mime,
          verdict: 'clean',
          state: 'accepted',
          savedPath: saved.path,
          messageId: hex(0xC0DE + c.linkId.hashCode % 997 * 64 + kind.index * 8 + i),
          createdMs: at + i * 1000,
          media: s.media,
        );
        files.add(f);
        d.fileMap[f.id] = f;
        if (s.mime.startsWith('image/')) d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 120)]);
        items.add(HistoryItem(
            seq: 900 + i,
            id: f.messageId!,
            direction: 'in',
            kind: 'file',
            text: 'file: ${s.name} (${s.bytes.length} bytes, ${s.mime}, blake3 ${hex(0xB3 + i, 16)})',
            ts: f.createdMs,
            localMs: f.createdMs,
            lamport: 900 + i,
            status: 'received'));
      }
      if (specs.isEmpty || kind == _Kind.captioned) {
        final x = msg(950, false, text, DateTime.fromMillisecondsSinceEpoch(at + 5000));
        items.add(x);
      }
      d.historyMap[c.linkId] = items;
      view = const ChatView(header: false);
      open = (m) => m.select(c.linkId);
      final first = items.first.id;
      press = switch (kind) {
        _Kind.shortText || _Kind.longText => _key('reactable-$first'),
        _Kind.photo || _Kind.captioned => _key('chat-picture-${files.first.id.substring(0, 8)}'),
        _Kind.album => _key('chat-picture-${files[1].id.substring(0, 8)}'),
        _ => _key('message-row-$first'),
      };
      selected = switch (kind) {
        _Kind.album => {for (final x in items) x.id},
        _ => {first},
      };

    case _Chat.group:
      final gid = demoGroupId(1);
      final alice = 'a1' * 16;
      d.groupList.add(demoFamily());
      final lines = <GroupMessage>[];
      for (final (i, s) in specs.indexed) {
        final saved = File('${dir.path}/group-$i-${s.name}')..writeAsBytesSync(s.bytes);
        final id = '${'abcdef'[i]}${kind.index}${'0' * 30}';
        final f = FileInfo(
            id: id,
            contact: 'alice',
            linkId: alice,
            direction: 'in',
            name: s.name,
            size: s.bytes.length,
            blake3: '00' * 32,
            senderMime: s.mime,
            state: 'accepted',
            mime: s.mime,
            verdict: 'clean',
            savedPath: saved.path,
            createdMs: groupNow - 60000 + i * 1000,
            media: s.media);
        d.fileMap[id] = f;
        if (s.mime.startsWith('image/')) d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 120)]);
        lines.add(GroupMessage(
          id: 'd1${'$i'.padLeft(62, '0')}',
          author: demoMember(1),
          contact: 'alice',
          linkId: alice,
          own: false,
          ts: groupNow - 60000 + i * 1000,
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
        ));
      }
      if (specs.isEmpty || kind == _Kind.captioned) {
        lines.add(demoText(9, text, contact: 'alice', linkId: alice));
      }
      d.groupLinesMap[gid] = lines;
      view = GroupChatView(gid);
      open = (m) async {
        await m.refreshFiles();
        await m.refreshGroups();
        await m.loadGroupMessages(gid);
      };
      final first = lines.first.id;
      press = switch (kind) {
        _Kind.shortText || _Kind.longText => _key('group-bubble-$first'),
        _Kind.photo || _Kind.captioned => _key('chat-picture-${lines.first.file!.id.substring(0, 8)}'),
        _Kind.album => _key('chat-picture-${lines[1].file!.id.substring(0, 8)}'),
        _ => _key('message-row-$first'),
      };
      selected = switch (kind) {
        _Kind.album => {for (final x in lines) x.id},
        _ => {first},
      };

    case _Chat.notes:
      // A note's photo is the owner's own file: a camera photo, which the OS decodes (the engine's decoding of a
      // picture file does not finish inside a widget test, and an undecoded picture has no height to press)
      final notes = [
        for (final s in specs)
          s.mime.startsWith('image/')
              ? (name: s.name.replaceAll('.png', '.HEIC'), mime: 'image/heic', bytes: _heic, media: s.media)
              : s,
      ];
      for (final (i, s) in notes.indexed) {
        final saved = File('${dir.path}/note-$i-${s.name}')..writeAsBytesSync(s.bytes);
        d.noteList.add(NoteInfo(
            id: 'n$i',
            seq: i + 1,
            ts: at + i * 1000,
            kind: 'file',
            file: NoteFileInfo(
                name: s.name,
                size: s.bytes.length,
                mime: s.mime,
                state: 'saved',
                path: saved.path,
                durationMs: s.media?.durationMs)));
      }
      if (specs.isEmpty || kind == _Kind.captioned) d.noteList.add(demoNote(9, text, minutesAgo: 1));
      view = const NotesChatView();
      open = (m) => m.refreshNotes();
      final first = d.noteList.first.id;
      press = switch (kind) {
        _Kind.album => _key('chat-album-local-n1'),
        _ => _key('note-$first'),
      };
      selected = switch (kind) {
        _Kind.album => {for (final n in d.noteList) n.id},
        _ => {first},
      };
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
  return _Case(view, press, selected);
}

/// Real work (files, decoding) outside the fake clock, then a few frames; pictures decode outside FakeAsync too (a
/// picture not decoded yet has no size to put a finger on).
Future<void> _settle(WidgetTester t, [int ms = 300]) async {
  await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  for (var i = 0; i < 3; i++) {
    await t.pump(const Duration(milliseconds: 50));
    final images = t.widgetList<Image>(find.byType(Image)).toList();
    await t.runAsync(() async {
      for (final img in images) {
        // A note's own file decodes through the engine, which may not finish inside a test: bounded
        await precacheImage(img.image, t.element(find.byWidget(img).first))
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      }
    });
  }
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// The part of [f] inside the chat's list, on screen.
Rect _visible(WidgetTester t, Finder f) {
  final r = t.getRect(f.first);
  final list = t.getRect(find.ancestor(of: f.first, matching: find.byType(Scrollable)).first);
  return r.intersect(list);
}

bool _overlap(Rect a, Rect b) => a.overlaps(b) && a.intersect(b).width > 0.5 && a.intersect(b).height > 0.5;

void main() {
  late Directory dir;
  late FakeCirclePlayers players;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-lp-menu-');
    players = FakeCirclePlayers();
    CircleHub.reset();
    MediaShow.instance = _Os();
    clearCircleFramesForTest();
  });
  tearDown(() {
    CircleHub.reset();
    players.dispose();
    MediaShow.instance = null;
    dir.deleteSync(recursive: true);
  });

  /// A long press on what [c] presses, and the menu open.
  Future<void> longPress(WidgetTester t, _Case c, String where) async {
    expect(c.press, findsOneWidget, reason: '$where: what the finger presses');
    await t.longPressAt(_visible(t, c.press).center);
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(_key('reaction-menu-actions'), findsNothing, reason: '$where: never the old menu at the finger');
    expect(_key('message-menu'), findsOneWidget, reason: '$where: the message menu');
  }

  for (final chat in _Chat.values) {
    for (final kind in _Kind.values) {
      final where = '${chat.name} chat, ${kind.name}';
      testWidgets('$where: a long press lifts it, the bar above and the menu under, none over another', (t) async {
        final c = await _build(t, dir, chat, kind);
        await longPress(t, c, where);
        expect(_key('message-menu-lifted'), findsOneWidget, reason: '$where: the message is lifted');
        final lifted = t.getRect(_key('message-menu-lifted'));
        final menu = t.getRect(_key('message-menu'));
        const safe = Rect.fromLTRB(0, _top, 390, 844 - _bottom);
        bool inside(Rect r) => safe.inflate(0.5).contains(r.topLeft) && safe.inflate(0.5).contains(r.bottomRight);
        expect(lifted.height, greaterThan(20), reason: '$where: the lifted message shows');
        expect(menu.top, greaterThanOrEqualTo(lifted.bottom - 0.5), reason: '$where: the menu is under the message');
        expect(_overlap(menu, lifted), isFalse, reason: '$where: the menu covers the message ($menu over $lifted)');
        expect(inside(lifted), isTrue, reason: '$where: the message inside the screen ($lifted)');
        expect(inside(menu), isTrue, reason: '$where: the menu inside the screen ($menu)');
        // Reactions: a chat with a contact (a person, Support, an agent); not yet a group's or a note
        final reacts = chat != _Chat.group && chat != _Chat.notes;
        expect(_key('reaction-bar'), reacts ? findsOneWidget : findsNothing, reason: '$where: the reaction bar');
        if (reacts) {
          final bar = t.getRect(_key('reaction-bar'));
          expect(bar.bottom, lessThanOrEqualTo(lifted.top + 0.5), reason: '$where: the bar is above the message');
          expect(_overlap(bar, lifted), isFalse, reason: '$where: the bar covers the message ($bar over $lifted)');
          expect(_overlap(bar, menu), isFalse, reason: '$where: the bar and the menu');
          expect(inside(bar), isTrue, reason: '$where: the bar inside the screen ($bar)');
        }
        // A tall message: a photo or an album is made smaller to show whole; a text taller than that scrolls
        final scroll = find.descendant(of: _key('message-menu-lifted'), matching: _key('message-menu-lifted-scroll'));
        if (kind == _Kind.longText) {
          expect(scroll, findsOneWidget, reason: '$where: the long text scrolls in its box');
        } else {
          expect(scroll, findsNothing, reason: '$where: shown whole');
        }
        if (kind == _Kind.album || kind == _Kind.photo || kind == _Kind.captioned) {
          final pictures = find.descendant(
              of: _key('message-menu-lifted'),
              matching: chat == _Chat.notes
                  ? find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
                      RegExp(r'^(chat-album-local|note-photo)-').hasMatch((w.key! as ValueKey<String>).value))
                  : find.byWidgetPredicate((w) =>
                      w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('chat-picture-box-') ||
                      w.key is ValueKey<String> && RegExp(r'^chat-picture-[0-9a-f]{8}$').hasMatch((w.key! as ValueKey<String>).value)));
          expect(pictures, findsWidgets, reason: '$where: the pressed message is the one lifted');
          if (kind == _Kind.album) {
            expect(pictures.evaluate().length, greaterThanOrEqualTo(_specs(kind).length),
                reason: '$where: the whole album is lifted, not one photo');
          }
          for (final e in pictures.evaluate()) {
            final r = t.getRect(find.byWidget(e.widget).first);
            // A lift may draw it a little larger (2 %), as a lifted thing does; never cut
            final room = lifted.inflate(math.max(1.0, 0.02 * math.max(r.width, r.height)));
            expect(room.contains(r.topLeft) && room.contains(r.bottomRight), isTrue,
                reason: '$where: every picture of it shows whole ($r in $lifted)');
          }
        }
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('$where: Select shows the pressed message selected at once', (t) async {
        final c = await _build(t, dir, chat, kind);
        final m = AppScope.read(t.element(c.press.first));
        await longPress(t, c, where);
        expect(_key('message-menu-select'), findsOneWidget, reason: '$where: Select');
        await t.tap(_key('message-menu-select'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
        expect(m.selectedMessages.map((x) => x.id).toSet(), c.selected, reason: '$where: what Select selected');
        expect(find.text(en.msgSelectedCount(c.selected.length)), findsOneWidget, reason: '$where: the count');
        // The row's own circle: the row's message (an album's first photo)
        final row = _key('select-row-${c.selected.first}');
        expect(row, findsOneWidget, reason: '$where: the row in selection mode');
        expect(t.widget<Semantics>(row).properties.selected, isTrue, reason: '$where: the pressed row shows selected');
        // A tap on the row takes all of it out, and selection mode ends
        await t.tapAt(_visible(t, row).center);
        await t.pump();
        expect(m.selectedMessages, isEmpty, reason: '$where: one tap takes the whole row out');
        expect(_key('selection-header'), findsNothing);
        await t.pumpWidget(const SizedBox());
      });
    }
  }
}

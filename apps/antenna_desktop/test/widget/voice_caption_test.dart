// SPDX-License-Identifier: AGPL-3.0-only
// A voice message goes with photos and stays with them (owner's report, 2026-12-04: no voice message could be recorded
// for picked photos, and a photo next to a voice message showed as a lone photo and a separate voice bubble). The
// class: a voice message right after photos is their caption by the one rule a typed caption follows
// (`captionFollows`): the send review records it beside Send and sends the photos with it in one Send, the chat's bar
// sends it after the files waiting there, and every chat draws it under the album as wide as it, on the sender's
// side and the receiver's, on a phone and a computer, for one photo and for an album. A voice message that comes
// later is a message of its own.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// The system's photo picker: hands out [paths].
final class _Picker implements MediaManyPicker {
  _Picker(this.paths);
  List<String> paths;
  @override
  Future<List<String>> pickMany() async => paths;
}

Finder _key(String k) => find.byKey(Key(k));

/// The voice bubble or file row drawn under the album, inside the caption.
Finder _voiceUnderAlbum() => find.descendant(
    of: _key('album-caption'), matching: find.byWidgetPredicate((w) => '${w.key}'.contains("'voice-caption-")));

void main() {
  late Directory dir;
  late FakeVoiceNotes voice;
  late List<String> photos;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-voice-caption-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    voice = FakeVoiceNotes();
    VoiceNotes.instance = voice;
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
    PhoneComposerExtras.voice = voice;
    photos = [
      for (var i = 0; i < 3; i++)
        (File('${dir.path}/picked/IMG_00${i + 1}.png')..createSync(recursive: true)..writeAsBytesSync(plainPng(120, 90)))
            .path,
    ];
  });
  tearDown(() {
    MediaManyPicker.instance = null;
    OutgoingStaging.instance = null;
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    PhoneComposerExtras.voice = null;
    dir.deleteSync(recursive: true);
  });

  /// Real work (copies, the daemon's replies) outside the fake clock, then a few frames.
  Future<void> settle(WidgetTester t, [int ms = 300]) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms ~/ 6)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<(AppModel, FakeDaemon)> model({bool phone = true, void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..shareAsNode = true;
    setUp?.call(d);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
    await m.connect();
    return (m, d);
  }

  Future<void> app(WidgetTester t, AppModel m, Widget home, {Size size = const Size(390, 844)}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: home));
    await t.pump(const Duration(milliseconds: 300));
  }

  /// The node reports each sent offer (as it does after a Send), then frames.
  Future<void> reported(WidgetTester t, AppModel m, FakeDaemon d) async {
    for (final h in d.historyMap[emily.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: emily.label, linkId: emily.linkId, message: h));
    }
    await settle(t, 600);
    await t.pump(const Duration(milliseconds: 500));
  }

  /// Hold the microphone [mic] and let go ([lock]: slide up first, then the bar's Send).
  Future<void> record(WidgetTester t, String mic, {bool lock = false}) async {
    final g = await t.startGesture(t.getCenter(_key(mic)));
    await settle(t, 120);
    expect(_key('voice-strip-holding'), findsOneWidget, reason: 'recording');
    if (lock) {
      await g.moveBy(const Offset(0, -100));
      await t.pump();
    }
    await g.up();
    await settle(t, 600);
    if (lock) {
      await t.tap(_key('voice-send'));
      await settle(t, 600);
    }
  }

  String name(String path) => path.split('/').last;

  for (final n in [2, 1]) {
    for (final lock in [false, true]) {
      testWidgets('the send review: $n photo(s) and a voice message ${lock ? 'locked, then Send' : 'released'} go in one '
          'Send and show as one group, the voice message under the photos', (t) async {
        MediaManyPicker.instance = _Picker(photos.take(n).toList());
        final (m, d) = await model();
        await m.select(emily.linkId);
        await app(t, m, const Scaffold(body: ChatView(header: false)));
        await t.tap(_key('attach'));
        await settle(t);
        await t.pumpAndSettle();
        expect(_key('review'), findsOneWidget);
        expect(_key('review-mic'), findsOneWidget, reason: 'the microphone beside Send while the caption is empty');
        await t.enterText(_key('review-caption'), 'look');
        await t.pump();
        expect(_key('review-mic'), findsNothing, reason: 'a typed caption: Send only');
        await t.enterText(_key('review-caption'), '');
        await t.pump();

        await record(t, 'review-mic', lock: lock);
        expect(_key('review'), findsNothing, reason: 'the voice message is the review\'s Send');
        expect([for (final p in d.shared) name(p)].take(n), [for (final p in photos.take(n)) name(p)]);
        expect(d.shared, hasLength(n + 1), reason: 'the photos, then the voice message, nothing else');
        expect(name(d.shared.last), startsWith('voice-'));
        expect(d.described.single.$4, 2400, reason: 'the voice message keeps its length');

        await reported(t, m, d);
        expect(_key('album-caption'), findsOneWidget, reason: 'the photos and the voice message are one group');
        expect(_voiceUnderAlbum(), findsOneWidget, reason: 'the voice message under the photos');
        expect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatVoice)), findsOneWidget);
        if (n > 1) {
          expect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatAlbum)), findsOneWidget);
        }
        expect(find.byType(ChatVoice), findsOneWidget, reason: 'no separate voice bubble beside the group');
        // As wide as the photos above it (the group is as wide as they are), and under them
        final group = t.getRect(_key('album-caption'));
        final under = t.getRect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatVoice)));
        expect(under.width, moreOrLessEquals(group.width, epsilon: 1), reason: 'the voice message as wide as the photos');
        expect(under.top, greaterThan(group.top + 40), reason: 'under them');
        expect(under.right, greaterThan(390 - 40), reason: 'mine: on the right');
      });
    }
  }

  testWidgets('the chat\'s bar: photos waiting and a voice message recorded go as one group', (t) async {
    final (m, d) = await model();
    await m.select(emily.linkId);
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    for (final p in photos.take(2)) {
      m.stageAttachment(emily.linkId, StagedFile(p));
    }
    await settle(t);
    await record(t, 'composer-mic');
    expect(d.shared, hasLength(3));
    expect(name(d.shared.last), startsWith('voice-'));
    await reported(t, m, d);
    expect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatAlbum)), findsOneWidget);
    expect(_voiceUnderAlbum(), findsOneWidget, reason: 'the voice message under the album');
  });

  testWidgets('a group has no voice messages: its review offers no microphone', (t) async {
    MediaManyPicker.instance = _Picker(photos);
    final (m, _) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    await m.refreshGroups();
    await app(t, m, Scaffold(body: GroupChatView(demoGroupId(1))));
    await t.tap(_key('group-attach'));
    await settle(t);
    await t.pumpAndSettle();
    expect(_key('review'), findsOneWidget);
    expect(_key('review-mic'), findsNothing);
    expect(_key('review-send'), findsOneWidget);
  });

  /// [n] photos then a voice message received from Emily, [gap] after the last photo.
  Future<(AppModel, FakeDaemon)> received(int n, {Duration gap = const Duration(seconds: 20), bool phone = true}) async {
    final at = ms(ago(minutes: 10));
    final items = <HistoryItem>[];
    late FakeDaemon d;
    FileInfo file(int i, String name, String mime, int when, {FileMediaInfo? media}) {
      final id = hex(0xCA0 + i, 32);
      final f = FileInfo(
          id: id,
          contact: emily.label,
          linkId: emily.linkId,
          direction: 'in',
          name: name,
          size: 100,
          blake3: hex(0xB3 + i),
          senderMime: mime,
          mime: mime,
          verdict: 'clean',
          state: 'accepted',
          savedPath: mime == voiceMime ? '${dir.path}/$name' : null,
          messageId: hex(0xCB0 + i),
          createdMs: when,
          media: media);
      d.fileMap[id] = f;
      items.add(HistoryItem(
          seq: 900 + i,
          id: hex(0xCB0 + i),
          direction: 'in',
          kind: 'file',
          text: 'file: $name (100 bytes, $mime, blake3 ${hex(0xB3 + i, 16)})',
          ts: when,
          localMs: when,
          lamport: 900 + i,
          status: 'delivered'));
      return f;
    }

    // The history is the node's before the window connects, as after a restart
    final (m, _) = await model(
        phone: phone,
        setUp: (fake) {
          d = fake;
          for (var i = 0; i < n; i++) {
            final f = file(i, 'IMG_10$i.png', 'image/png', at + i * 1000);
            d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
          }
          File('${dir.path}/voice-20261204-101500.m4a').writeAsStringSync('voice');
          file(n, 'voice-20261204-101500.m4a', voiceMime, at + (n - 1) * 1000 + gap.inMilliseconds,
              media: FileMediaInfo(
                  width: 0, height: 0, durationMs: 4200, waveform: [for (var i = 0; i < 64; i++) i * 4]));
          d.historyMap[emily.linkId] = items;
        });
    await m.refreshFiles();
    await m.select(emily.linkId);
    return (m, d);
  }

  for (final (where, phone, size) in [('a phone', true, const Size(390, 844)), ('a computer', false, const Size(1200, 800))]) {
    for (final n in [2, 1]) {
      testWidgets('the receiver on $where: $n photo(s) and the voice message after them are one group', (t) async {
        if (!phone) VoiceNotes.instance = null;
        final (m, _) = await received(n, phone: phone);
        // The phone's chat screen; on a computer the same timeline its conversation pane lists
        await app(
            t,
            m,
            phone
                ? const Scaffold(body: ChatView(header: false))
                : Scaffold(
                    body: Builder(
                        builder: (context) => ListView(
                            children: buildTimeline(
                                context, AppScope.of(context), AppScope.of(context).contactById(emily.linkId)!)))),
            size: size);
        await settle(t);
        expect(_key('album-caption'), findsOneWidget, reason: 'the photos and the voice message are one group');
        expect(_voiceUnderAlbum(), findsOneWidget, reason: 'the voice message under the photos, not a row of its own');
        if (n > 1) {
          expect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatAlbum)), findsOneWidget);
        }
        if (phone) {
          expect(find.descendant(of: _key('album-caption'), matching: find.byType(ChatVoice)), findsOneWidget);
          expect(find.byType(ChatVoice), findsOneWidget, reason: 'no separate voice bubble');
        }
      });
    }
  }

  testWidgets('a voice message five minutes after the photos is a message of its own', (t) async {
    final (m, _) = await received(2, gap: const Duration(minutes: 5));
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    await settle(t);
    expect(find.byType(ChatAlbum), findsOneWidget);
    expect(find.byType(ChatVoice), findsOneWidget);
    expect(_voiceUnderAlbum(), findsNothing, reason: 'later: not their caption');
  });

  testWidgets('Note to Self: photos and a voice message from the review are saved and shown as one group', (t) async {
    MediaManyPicker.instance = _Picker(photos.take(2).toList());
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    await m.refreshNotes();
    await app(t, m, const Scaffold(body: NotesChatView()));
    await t.tap(_key('notes-photos'));
    await settle(t);
    await t.pumpAndSettle();
    expect(_key('review-mic'), findsOneWidget);
    await record(t, 'review-mic');
    await settle(t, 600);
    expect(d.noteFileSends.map((r) => name(r.path)).take(2), ['IMG_001.png', 'IMG_002.png']);
    expect(name(d.noteFileSends.last.path), startsWith('voice-'));
    expect(_voiceUnderAlbum(), findsOneWidget, reason: 'the voice message under the album');
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// A received voice message never shows 0:00 or a flat line (D-218, the owner's report of 2026-12-04: the sender's own
// voice message had its length and waveform, the receiver's showed 0:00 and a flat waveform). The class test of
// docs/CHECKLIST.md "Media": one voice message through a person's chat, a group and Note to Self, on a phone (the one
// bubble, [VoiceBody]) and a computer (its file row), described by the contact or only by the length the receiving
// node's check read from its container (the daemon puts it in `media`), and a note from another own device or written
// here. Where nobody described the loudness, the neutral waveform; where nobody knows the length yet, a dash.

import 'dart:io';

import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

final _mia = contact('Mia Chen', 71, trust: 4);

/// The waveform a sender's window describes (64 samples, D-165 as built).
final _described = [for (var i = 0; i < 64; i++) (i * 37) % 256];

void main() {
  late Directory dir;
  late FakeVoiceNotes voice;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-voice-chats-');
    voice = FakeVoiceNotes();
    VoiceNotes.instance = voice;
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
  });
  tearDown(() {
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    dir.deleteSync(recursive: true);
  });

  /// A voice message received from [c], saved and checked clean; [media] as the daemon lists it.
  (FileInfo, HistoryItem) received(ContactInfo c, int seed, FileMediaInfo? media) {
    final saved = File('${dir.path}/in-$seed-voice.m4a')..writeAsStringSync('voice $seed');
    final at = ms(ago(minutes: 3));
    final message = hex(0xC0DE + seed);
    final f = FileInfo(
      id: hex(0xA1B0 + seed, 32),
      contact: c.label,
      linkId: c.linkId,
      direction: 'in',
      name: 'voice-20261204-101500.m4a',
      size: 9569,
      blake3: hex(0xB3 + seed),
      senderMime: voiceMime,
      mime: voiceMime,
      verdict: 'clean',
      state: 'accepted',
      savedPath: saved.path,
      messageId: message,
      createdMs: at,
      media: media,
    );
    final h = HistoryItem(
        seq: 900 + seed,
        id: message,
        direction: 'in',
        kind: 'file',
        text: 'file: ${f.name} (9569 bytes, audio/mp4, blake3 ${hex(0xB3 + seed, 16)})',
        ts: at,
        localMs: at,
        lamport: 900 + seed,
        status: 'received');
    return (f, h);
  }

  Future<(AppModel, FakeDaemon)> model(
      {List<FileInfo> files = const [], bool phone = true, void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory());
    setUp?.call(d);
    for (final f in files) {
      d.fileMap[f.id] = f;
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = phone;
    await m.connect();
    return (m, d);
  }

  Future<void> host(WidgetTester t, AppModel m, Widget Function(BuildContext context, AppModel m) body,
      {double width = 390}) async {
    t.view.physicalSize = Size(width, 1600);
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

  /// The one voice bubble on screen: its length as shown and the waveform it draws.
  (String, List<int>) bubble(WidgetTester t, {String? id}) {
    final body = id == null
        ? t.widget<VoiceBody>(find.byType(VoiceBody))
        : t.widgetList<VoiceBody>(find.byType(VoiceBody)).singleWhere((b) => b.id == id);
    final short = body.id.substring(0, 8);
    final time = t.widget<Text>(find.byKey(Key('voice-time-$short'))).data!;
    final wave = t.widget<VoiceWaveform>(find.byKey(Key('voice-wave-$short'))).waveform;
    return (time, wave);
  }

  void notFlat(List<int> wave, String where) {
    expect(wave.toSet().length, greaterThan(1), reason: '$where: never a flat line');
    expect(wave.any((v) => v > 0), isTrue, reason: '$where: never empty');
  }

  Widget timeline(BuildContext context, AppModel m, ContactInfo c) =>
      ListView(children: buildTimeline(context, m, m.contactById(c.linkId)!));

  // The daemon's two answers for a received voice message: the contact's description, or the check's own length
  for (final (how, media) in [
    ('described by the contact', FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: _described)),
    ('described by nobody, the length the node read', const FileMediaInfo(width: 0, height: 0, durationMs: 4200)),
  ]) {
    testWidgets('a person\'s chat on a phone, $how: 0:04 and a waveform', (t) async {
      final (f, h) = received(_mia, 1, media);
      final (m, _) = await model(files: [f]);
      m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
      m.showThread(_mia.linkId, ThreadKey.person);
      await host(t, m, (context, m) => timeline(context, m, _mia));
      await settle(t);
      final (time, wave) = bubble(t);
      expect(time, '0:04');
      notFlat(wave, how);
      if (media.waveform != null) expect(wave, _described, reason: 'the contact\'s own waveform when it said one');
    });

    testWidgets('a group on a phone, $how: 0:04 and a waveform', (t) async {
      final gid = demoGroupId(1);
      final (f, _) = received(_mia, 2, media);
      final (m, d) = await model(
          files: [f],
          setUp: (d) => d
            ..protoVersion = 8
            ..groupList.add(demoFamily()));
      d.groupLinesMap[gid] = [
        GroupMessage(
          id: 'd1${'2'.padLeft(62, '0')}',
          author: demoMember(1),
          contact: _mia.label,
          linkId: _mia.linkId,
          own: false,
          ts: groupNow - 60000,
          kind: 'file',
          fileName: f.name,
          file: GroupFileRef(id: f.id, size: f.size, senderMime: voiceMime, linkId: _mia.linkId),
        ),
      ];
      await m.refreshFiles();
      await m.refreshGroups();
      await m.loadGroupMessages(gid);
      await host(t, m, (context, m) => GroupChatView(gid));
      await settle(t);
      final (time, wave) = bubble(t);
      expect(time, '0:04');
      notFlat(wave, 'a group');
    });
  }

  testWidgets('Note to Self: from another own device and written here, both with their length', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    final other = File('${dir.path}/note-voice.m4a')..writeAsStringSync('voice');
    d.noteList.add(NoteInfo(
        id: hex(0x2001, 32),
        seq: 1,
        ts: ms(ago(minutes: 5)),
        kind: 'file',
        from: 'iPad',
        file: NoteFileInfo(
            name: 'voice-20261204-090000.m4a',
            size: 9569,
            mime: voiceMime,
            state: 'saved',
            path: other.path,
            durationMs: 4200)));
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    var (time, wave) = bubble(t);
    expect(time, '0:04', reason: 'from another own device: the length its check read');
    notFlat(wave, 'a note from another own device');

    // Recorded here: its own length and waveform, as a sent voice message keeps them
    final take = VoiceFolder.instance!.newTake('voice-20261204-091000.m4a');
    File(take).writeAsStringSync('take');
    final err = await t.runAsync(() => m.sendNoteVoice(take, durationMs: 7300, waveform: _described));
    expect(err, isNull);
    await settle(t);
    (time, wave) = bubble(t, id: d.noteList.last.id);
    expect(time, '0:07');
    expect(wave, _described, reason: 'this device\'s own recording');
    expect(File(take).existsSync(), isFalse, reason: 'the daemon keeps its own copy; the take goes');
  });

  testWidgets('a length nobody knows yet is a dash, never 0:00, and the waveform is never flat', (t) async {
    // An older daemon lists a checked voice message with no description and no length of its own
    final (f, h) = received(_mia, 3, null);
    final (m, _) = await model(files: [f]);
    m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
    m.showThread(_mia.linkId, ThreadKey.person);
    await host(t, m, (context, m) => timeline(context, m, _mia));
    await settle(t);
    final (time, wave) = bubble(t);
    expect(time, en.voiceLengthUnknown);
    expect(find.text('0:00'), findsNothing);
    notFlat(wave, 'nothing described');
    // The same seed draws the same shape: the bubble does not change as it redraws
    expect(neutralWaveform(f.id), neutralWaveform(f.id));
    expect(neutralWaveform(f.id), isNot(neutralWaveform(hex(0x99, 32))));
  });

  testWidgets('a computer: the voice message\'s row says its length', (t) async {
    VoiceNotes.instance = null;
    final (f, h) = received(_mia, 4, const FileMediaInfo(width: 0, height: 0, durationMs: 4200));
    final (m, _) = await model(files: [f], phone: false);
    m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
    m.showThread(_mia.linkId, ThreadKey.person);
    await host(t, m, (context, m) => timeline(context, m, _mia), width: 900);
    await settle(t);
    expect(find.byType(VoiceBody), findsNothing, reason: 'nothing plays voice messages here');
    final size = t.widget<Text>(find.byKey(Key('file-row-size-${f.id.substring(0, 8)}'))).data!;
    expect(size, startsWith('0:04 · '));
  });
}

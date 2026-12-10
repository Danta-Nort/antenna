// SPDX-License-Identifier: AGPL-3.0-only
// What the phone kept of a message it sent goes with the message. A voice message's sound, a video message's take and a
// video sent from the gallery are kept in the app's folder (`VoiceFolder`, `sent/` and `meta/`) for this side's own
// bubble; deleted, for everyone or for this device, the message leaves nothing of them behind, as a sent document's
// copy goes (D-220). A received file is never this side's to drop, and a message of someone else's leaves the kept
// copies of others alone.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/message_actions.dart';
import 'package:antenna_desktop/state/message_ops.dart';
import 'package:antenna_desktop/ui/chat/message_targets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final _mov = [0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 2, 0, ...'qt  '.codeUnits, ...List.filled(64, 7)];
final _m4a = [0, 0, 0, 20, ...'ftypM4A '.codeUnits, 0, 0, 2, 0, ...'M4A '.codeUnits, ...List.filled(64, 5)];

final _mia = contact('Mia Chen', 71, trust: 4);

void main() {
  late Directory dir;
  final stagingBefore = OutgoingStaging.instance;
  final folderBefore = VoiceFolder.instance;
  final shownBefore = MediaShow.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-sent-delete-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/staging');
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
    MediaShow.instance = null;
  });
  tearDown(() {
    OutgoingStaging.instance = stagingBefore;
    VoiceFolder.instance = folderBefore;
    MediaShow.instance = shownBefore;
    dir.deleteSync(recursive: true);
  });

  VoiceFolder folder() => VoiceFolder.instance!;
  String root() => folder().root;

  Future<(AppModel, FakeDaemon)> model([FakeDaemon? daemon]) async {
    final d = daemon ?? (FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory())..shareAsNode = true);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    return (m, d);
  }

  /// The daemon's history lines of the files just sent, as the window hears them.
  void heard(AppModel m, FakeDaemon d) {
    for (final h in d.historyMap[_mia.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: _mia.label, linkId: _mia.linkId, message: h));
    }
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 300));

  List<String> kept() => [
        for (final sub in ['sent', 'meta'])
          if (Directory('${root()}/$sub').existsSync())
            for (final f in Directory('${root()}/$sub').listSync().whereType<File>()) '$sub/${f.uri.pathSegments.last}',
      ]..sort();

  for (final everyone in [true, false]) {
    final how = everyone ? 'for everyone' : 'for me';

    test('a voice message deleted $how leaves neither its sound nor its length and waveform', () async {
      final (m, d) = await model();
      final take = File(folder().newTake('Voice message.m4a'))..writeAsBytesSync(_m4a);
      await m.sendVoice(_mia.linkId, take.path, durationMs: 4200, waveform: const [1, 5, 9]);
      heard(m, d);
      final f = m.files.values.singleWhere((f) => f.name == 'Voice message.m4a');
      final key = f.messageId!;
      expect(folder().sentPath(key), isNotNull, reason: 'kept for its bubble');
      expect(folder().sentInfo(key)?.$1, 4200);

      await m.deleteMessages([targetOfFile(m, f)!], everyone: everyone);
      expect(folder().sentPath(key), isNull, reason: 'its sound went with it');
      expect(folder().sentInfo(key), isNull, reason: 'and its length and waveform');
      expect(kept(), isEmpty);
    });

    test('a video message deleted $how leaves no take', () async {
      final (m, d) = await model();
      final take = File(folder().newTake('circle-20261206-090000.mp4'))
        ..writeAsBytesSync([0, 0, 0, 20, ...'ftypisom'.codeUnits, 0, 0, 2, 0, ...'isom'.codeUnits, ...List.filled(64, 3)]);
      await m.sendVideoNote(_mia.linkId, take.path, durationMs: 3000);
      heard(m, d);
      final f = m.files.values.singleWhere((f) => f.name == 'circle-20261206-090000.mp4');
      expect(folder().sentPath(f.messageId!, ext: 'mp4'), isNotNull);

      await m.deleteMessages([targetOfFile(m, f)!], everyone: everyone);
      expect(folder().sentPath(f.messageId!, ext: 'mp4'), isNull);
      expect(kept(), isEmpty);
    });

    test('a video sent from the gallery and deleted $how leaves no kept copy', () async {
      final (m, d) = await model();
      final picked = File('${dir.path}/IMG_5101.MOV')..writeAsBytesSync(_mov);
      final staged = (await OutgoingStaging.instance!.stageFile(picked.path));
      m.stageAttachment(_mia.linkId, staged);
      expect(await m.sendStaged(_mia.linkId), isTrue);
      heard(m, d);
      await settle();
      final f = m.files.values.singleWhere((f) => f.name == 'IMG_5101.MOV');
      expect(folder().sentVideoPath(f.messageId!), isNotNull);

      await m.deleteMessages([targetOfFile(m, f)!], everyone: everyone);
      expect(folder().sentVideoPath(f.messageId!), isNull);
      expect(m.localFileOf(f) == null || m.localFileOf(f) == picked.path, isTrue,
          reason: 'the kept copy no longer stands in for it');
      expect(kept(), isEmpty);
    });
  }

  test('a group\'s video message deleted goes by its file ID', () async {
    final (m, d) = await model();
    const group = 'g1';
    final fileId = hex(0xB7, 32);
    final take = File(folder().newTake('circle-20261206-091500.mp4'))..writeAsBytesSync(_m4a);
    folder().keepSent(take.path, fileId, durationMs: 2500, waveform: const []);
    final msgId = hex(0xC1, 64);
    d.groupLinesMap[group] = [GroupMessage(id: msgId, author: '0' * 64, own: true, ts: 0, kind: 'file')];
    expect(folder().sentPath(fileId, ext: 'mp4'), isNotNull);

    await m.deleteMessages([
      MessageTarget(
          chat: const MsgChat.group(group),
          id: msgId,
          kind: MsgKind.video,
          chatKind: ChatKind.group,
          mine: true,
          sentAt: fixedNow,
          fileId: fileId),
    ], everyone: true);
    expect(folder().sentPath(fileId, ext: 'mp4'), isNull);
    expect(kept(), isEmpty);
  });

  test('a received file and the other messages\' kept copies stay', () async {
    final (m, d) = await model();
    // One of ours stays: only the deleted message's copies go
    final take = File(folder().newTake('Voice message.m4a'))..writeAsBytesSync(_m4a);
    await m.sendVoice(_mia.linkId, take.path, durationMs: 1800, waveform: const [2, 4]);
    heard(m, d);
    final ours = m.files.values.singleWhere((f) => f.name == 'Voice message.m4a');
    final before = kept();
    expect(before, hasLength(2));

    // A received video, saved where the daemon puts it, with a kept copy under its message ID by mistake of nobody's:
    // it is not this side's, so nothing of it is touched
    final saved = File('${dir.path}/received/IMG_7001.MOV')
      ..createSync(recursive: true)
      ..writeAsBytesSync(_mov);
    final received = demoFile(4,
        from: _mia,
        name: 'IMG_7001.MOV',
        size: _mov.length,
        mime: 'video/quicktime',
        state: 'accepted',
        verdict: 'clean',
        savedPath: saved.path,
        at: ago(minutes: 3));
    final theirs = MessageTarget(
        chat: MsgChat.link(_mia.linkId),
        id: received.messageId ?? hex(0xD4, 64),
        kind: MsgKind.video,
        chatKind: ChatKind.direct,
        mine: false,
        sentAt: fixedNow,
        fileId: received.id);
    await folder().keepSentVideo(saved.path, received.id);
    d.historyMap[_mia.linkId]!.add(HistoryItem(
        seq: 7001, id: theirs.id, direction: 'in', kind: 'file', text: '', ts: 0, localMs: 0, lamport: 99, status: 'read'));

    await m.deleteMessages([theirs], everyone: false);
    expect(saved.existsSync(), isTrue, reason: 'a received file is the daemon\'s, never dropped here');
    expect(folder().sentVideoPath(received.id), isNotNull, reason: 'not ours to drop');
    expect(folder().sentPath(ours.messageId!), isNotNull, reason: 'another message\'s copy stays');
  });

  test('a voice note deleted from Note to Self leaves no length and waveform', () async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true;
    final id = hex(0xE5, 32);
    d.noteList.add(NoteInfo(
        id: id,
        seq: 1,
        ts: ms(ago(minutes: 5)),
        kind: 'file',
        file: const NoteFileInfo(name: 'Voice message.m4a', size: 84, mime: 'audio/mp4', state: 'saved')));
    final (m, _) = await model(d);
    await m.refreshNotes();
    folder().keepInfo(id, durationMs: 3100, waveform: const [3, 3, 3]);
    expect(folder().sentInfo(id)?.$1, 3100);

    await m.deleteMessages([
      MessageTarget(
          chat: const MsgChat.notes(),
          id: id,
          kind: MsgKind.voice,
          chatKind: ChatKind.notes,
          mine: true,
          sentAt: fixedNow),
    ], everyone: false);
    expect(folder().sentInfo(id), isNull);
    expect(kept(), isEmpty);
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// What this side shows of the files it sent, after the app restarted and the daemon lists them no more (field report
// of 2026-12-01: sent voice messages fell to 0:00 with an empty waveform, a sent photo stayed on "Cancel sending" after
// the contact had it). A sent file's card is rebuilt from its history line, keyed by the offer's message ID: a voice
// message keeps its length and waveform by that key, whether or not its sound is still on the phone; the contact's
// receipts move the card on whichever page they are; and a delivered offer reads "Delivered", not "sending".

import 'dart:io';

import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final _amira = contact('Amira Haddad', 61, trust: 3);

late Directory _tmp;

/// A file this node sent, as the daemon answered its `share_file`.
FileInfo _sent(int seed, String name, String mime) => demoFile(seed,
    from: _amira, name: name, size: 9569, mime: mime, state: 'sent', verdict: 'clean', at: ago(minutes: 5),
    direction: 'out');

/// Its history line, as a restarted app reads it: the card has no file ID, only the message's.
HistoryItem _line(int seq, FileInfo f, {String status = 'delivered'}) {
  final l = fileMsg(seq, f, ago(minutes: 5));
  return HistoryItem(
      seq: l.seq,
      id: l.id,
      direction: 'out',
      kind: 'file',
      text: l.text,
      ts: l.ts,
      localMs: l.localMs,
      lamport: l.lamport,
      status: status);
}

HistoryItem _accepted(int seq, String messageId) => HistoryItem(
    seq: seq,
    id: hex(0xACC0 + seq, 64),
    direction: 'in',
    kind: 'receipt',
    text: '',
    ts: ms(ago(minutes: 1)),
    localMs: ms(ago(minutes: 1)),
    lamport: seq,
    status: 'received',
    receipt: ReceiptInfo(
        seq: seq,
        ts: ms(ago(minutes: 1)),
        actor: 'owner',
        action: 'accept_file',
        decision: 'accepted',
        reason: '',
        source: 'dag',
        author: 'contact',
        refs: [messageId]));

Future<AppModel> _model() async {
  final d = FakeDaemon(contacts: [_amira]);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return m;
}

Future<void> _show(WidgetTester t, AppModel m, Widget child) async {
  t.view.physicalSize = const Size(390, 300);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Center(child: child)),
    ),
  ));
  await t.pump();
}

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('sent-after-restart-');
    VoiceNotes.instance = FakeVoiceNotes();
    VoiceFolder.instance = VoiceFolder('${_tmp.path}/voice');
  });
  tearDown(() {
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    _tmp.deleteSync(recursive: true);
  });

  testWidgets('a sent voice message keeps 0:04 and its waveform after a restart, with or without its sound', (t) async {
    final m = await _model();
    final f = _sent(1, 'voice-20261201-101500.m4a', 'audio/mp4');
    // Recorded and sent: the take is kept by the offer's message ID
    final take = VoiceFolder.instance!.newTake(f.name);
    File(take).writeAsStringSync('aac');
    final wave = [for (var i = 0; i < 64; i++) (i * 4) % 256];
    VoiceFolder.instance!.keepSent(take, f.messageId!, durationMs: 4200, waveform: wave);
    // The app restarts: a new folder object, the card from the history line (its id is the message ID)
    VoiceFolder.instance = VoiceFolder('${_tmp.path}/voice');
    m.applyFileReceipts([_line(3, f)], linkId: _amira.linkId);
    final card = m.fileByMessage(f.messageId!)!;
    expect(card.id, f.messageId, reason: 'no file ID in a history line');
    expect(fileLookOf(m, card), FileLook.voice);
    await _show(t, m, ChatVoice(card));
    final k = card.id.substring(0, 8);
    expect(find.text('0:04'), findsOneWidget);
    expect(find.byKey(Key('voice-note-$k')), findsNothing, reason: 'its sound is here: it plays');
    expect(ChatVoice.ownInfo(card)?.$2, wave);
    // The sound is gone (deleted, an old install): the length and waveform stay, and it says it cannot play here
    File(VoiceFolder.instance!.sentPath(f.messageId!)!).deleteSync();
    await _show(t, m, ChatVoice(card, key: const ValueKey('again')));
    expect(find.text('0:04'), findsOneWidget, reason: 'never 0:00');
    expect(find.text(en.voiceNotOnPhone), findsOneWidget);
    expect(ChatVoice.ownInfo(card)?.$2, wave);
  });

  testWidgets('a voice message an earlier build kept by its file ID is found by its size', (t) async {
    final m = await _model();
    final f = _sent(2, 'voice-20261201-101600.m4a', 'audio/mp4');
    final sent = Directory('${_tmp.path}/voice/sent')..createSync(recursive: true);
    File('${sent.path}/${f.id}.m4a').writeAsBytesSync(List.filled(f.size, 1));
    File('${sent.path}/${f.id}.json').writeAsStringSync('{"duration_ms": 4200, "waveform": [1, 2, 3]}');
    File('${sent.path}/${'b' * 32}.m4a').writeAsBytesSync(List.filled(f.size + 1, 1), flush: true);
    m.applyFileReceipts([_line(3, f)], linkId: _amira.linkId);
    final card = m.fileByMessage(f.messageId!)!;
    expect(ChatVoice.ownInfo(card)?.$1, 4200);
    expect(ChatVoice.ownInfo(card)?.$2, [1, 2, 3]);
    expect(VoiceFolder.instance!.sentPath(f.messageId!), isNotNull);
    expect(File('${sent.path}/${'b' * 32}.m4a').existsSync(), isTrue, reason: 'another size is another take');
  });

  test('the first builds\' folder beside the core moves to Application Support, nothing overwritten', () {
    final old = Directory('${_tmp.path}/group/voice/sent')..createSync(recursive: true);
    File('${old.path}/${'c' * 64}.m4a').writeAsStringSync('old');
    File('${old.path}/${'c' * 64}.json').writeAsStringSync('{"duration_ms": 1000, "waveform": [9]}');
    final folder = VoiceFolder('${_tmp.path}/support/voice')..adoptFolder('${_tmp.path}/group/voice');
    expect(folder.sentPath('c' * 64), isNotNull);
    expect(folder.sentInfo('c' * 64)?.$1, 1000);
    expect(folder.sentInfo('c' * 64)?.$2, [9]);
    expect(File('${old.path}/${'c' * 64}.m4a').existsSync(), isFalse);
  });

  test('a sent file\'s card follows the contact\'s receipt, in the same page or a later one', () async {
    final m = await _model();
    final photo = _sent(3, 'IMG_2096.png', 'image/png');
    final voice = _sent(4, 'voice-20261201-101700.m4a', 'audio/mp4');
    // After a restart: the receipt about the photo is on the same page as its line
    m.applyFileReceipts([_line(5, photo), _accepted(6, photo.messageId!)], linkId: _amira.linkId);
    expect(m.fileByMessage(photo.messageId!)!.state, 'accepted');
    // The voice message's line first, its receipt on a later page
    m.applyFileReceipts([_line(7, voice)], linkId: _amira.linkId);
    expect(m.fileByMessage(voice.messageId!)!.state, 'sent');
    m.applyFileReceipts([_accepted(8, voice.messageId!)], linkId: _amira.linkId);
    expect(m.fileByMessage(voice.messageId!)!.state, 'accepted');
    // Negative control: a receipt about another offer moves nothing
    final other = _sent(5, 'notes.txt', 'text/plain');
    m.applyFileReceipts([_line(9, other), _accepted(10, hex(0xDEAD, 64))], linkId: _amira.linkId);
    expect(m.fileByMessage(other.messageId!)!.state, 'sent');
  });

  test('a delivered offer reads "Delivered", not "sending"; an undelivered one says nothing on the phone', () async {
    final m = await _model();
    final photo = _sent(6, 'IMG_2097.png', 'image/png');
    final late = _sent(7, 'IMG_2098.png', 'image/png');
    final seen = _sent(8, 'IMG_2099.png', 'image/png');
    m.chats.putIfAbsent(_amira.linkId, ChatThread.new).merge([
      ChatEntry.fromHistory(_line(11, photo)),
      ChatEntry.fromHistory(_line(12, late, status: 'queued')),
      ChatEntry.fromHistory(_line(13, seen, status: 'read')),
    ]);
    expect(offerDelivered(m, photo), isTrue);
    expect(fileStateLook(en, m, photo)!.$1, en.filesRowOutDelivered);
    expect(offerDelivered(m, seen), isTrue, reason: 'read comes after delivered, never back to sending');
    expect(offerDelivered(m, late), isFalse);
    expect(fileStateLook(en, m, late), isNull);
    m.phone = false;
    expect(fileStateLook(en, m, late)!.$1, en.filesRowSent, reason: 'a computer says Sent');
  });
}

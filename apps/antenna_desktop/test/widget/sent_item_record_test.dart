// SPDX-License-Identifier: AGPL-3.0-only
// A sent item stays what it is from the tap through delivery and restart (the class of T-9, T-23, T-25, T-26 and
// T-27). A photo, an album and a voice message this phone sent look the same the moment Send is tapped, once the
// contact's node has them, after the files are read again, after a restart, and after a restart on a device that kept
// none of its own copies (no preview copy, no recording): what each one is comes from the core's record of the files
// this node sent (`files_sent`, CONTROL §14), never from what the window happened to remember. A picture whose preview
// copy could not be made is still a picture.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart' show fileWords;
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

final en = l10nFor('en');

/// The two photos picked together (one album) and the voice message sent after them.
const _album = ['IMG_4101.jpeg', 'IMG_4102.jpeg'];
const _voice = 'voice-20261205-101500.m4a';

/// What the take reports: 2.4 s, so "0:02".
const _voiceMs = 2400;
final _wave = [for (var i = 0; i < 64; i++) (i * 4) % 256];

late Directory _dir;
late SentPreviews? _previewsBefore;

void main() {
  setUp(() {
    _dir = Directory.systemTemp.createTempSync('antenna-sent-record-');
    _previewsBefore = SentPreviews.instance;
    SentPreviews.instance = SentPreviews('${_dir.path}/previews');
    VoiceNotes.instance = FakeVoiceNotes();
    VoiceFolder.instance = VoiceFolder('${_dir.path}/voice');
  });
  tearDown(() {
    SentPreviews.instance = _previewsBefore;
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    _dir.deleteSync(recursive: true);
  });

  /// The phone with [d], Emily's chat open.
  Future<AppModel> open(WidgetTester t, FakeDaemon d) async {
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    // A new app: nothing of the previous one's screens stays
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    return m;
  }

  /// Real work (files, the engine's decoding) outside the fake clock, then a few frames.
  Future<void> settle(WidgetTester t, [int ms = 300]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// The node's event for every offer of Emily's chat, as it comes a moment after the daemon's reply.
  void offersArrive(AppModel m, FakeDaemon d) {
    for (final h in d.historyMap[emily.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: emily.label, linkId: emily.linkId, message: h));
    }
  }

  /// The contact's node saved every file this phone sent: its receipts, in the history and as events; the core's
  /// record of each sent file says `accepted` from then on.
  void delivered(AppModel m, FakeDaemon d) {
    final h = d.historyMap[emily.linkId]!;
    final offers = [for (final x in h) if (x.kind == 'file' && x.outgoing) x.id];
    var seq = 90000;
    for (final id in offers) {
      final r = HistoryItem(
          seq: ++seq,
          id: hex(seq, 64),
          direction: 'in',
          kind: 'receipt',
          text: '',
          ts: ms(fixedNow),
          localMs: ms(fixedNow),
          lamport: seq,
          status: 'received',
          receipt: ReceiptInfo(
              seq: seq,
              ts: ms(fixedNow),
              actor: 'owner',
              action: 'accept_file',
              decision: 'accepted',
              reason: '',
              source: 'dag',
              author: 'contact',
              refs: [id]));
      h.add(r);
      m.handleEvent(MessageEvent(contact: emily.label, linkId: emily.linkId, message: r));
    }
    for (final f in d.fileMap.values.toList()) {
      if (!f.incoming) d.fileMap[f.id] = f.withState('accepted');
    }
  }

  /// The sent item named [name] as the chat knows it.
  FileInfo sentItem(AppModel m, String name) {
    final ids = [
      for (final e in m.chatOf(emily.linkId))
        if (e.outgoing && m.fileByMessage(e.id)?.name == name) e.id
    ];
    expect(ids, hasLength(1), reason: '$name is one message in the chat');
    return m.fileByMessage(ids.single)!;
  }

  /// Every sent item looks as it did at the tap: the album of two pictures, the voice message with its length and
  /// waveform, and no file row anywhere; each is the core's record (its file ID, not a stand-in built from a line).
  void sameLook(WidgetTester t, AppModel m, FakeDaemon d, String phase) {
    for (final name in _album) {
      final f = sentItem(m, name);
      expect(fileLookOf(m, f), FileLook.picture, reason: '$phase: $name is a picture');
      expect(d.fileMap[f.id]?.name, name, reason: '$phase: $name is the core\'s record of the file');
      expect(fileWords(en, f), en.notifyPhoto, reason: '$phase: $name in the chat list');
    }
    final v = sentItem(m, _voice);
    expect(fileLookOf(m, v), FileLook.voice, reason: '$phase: the voice message');
    expect(d.fileMap[v.id]?.name, _voice, reason: '$phase: the voice message is the core\'s record of the file');
    expect(fileWords(en, v), '${en.composerVoice} 0:02', reason: '$phase: the voice message in the chat list');
    expect(find.byType(ChatAlbum), findsOneWidget, reason: '$phase: one album');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files.map((f) => f.name), _album, reason: phase);
    expect(find.byType(FileRowCompact), findsNothing, reason: '$phase: no sent item is a file row');
    expect(find.byType(ChatVoice), findsOneWidget, reason: '$phase: the voice message\'s bubble');
    expect(find.descendant(of: find.byType(ChatVoice), matching: find.text('0:02')), findsOneWidget,
        reason: '$phase: its length, never 0:00 or a dash');
    final body = t.widget<VoiceBody>(find.byType(VoiceBody));
    expect(body.waveform, _wave, reason: '$phase: its waveform');
  }

  /// Send the album and the voice message from Emily's chat; each photo's bytes are [photo].
  Future<void> send(WidgetTester t, AppModel m, FakeDaemon d, List<int> Function(String name) photo) async {
    for (final name in _album) {
      final f = File('${_dir.path}/$name')..writeAsBytesSync(photo(name));
      m.stageAttachment(emily.linkId, StagedFile(f.path));
    }
    await t.pump();
    await t.tap(find.byKey(const Key('send')));
    await settle(t);
    final take = File('${_dir.path}/take.m4a')
      ..writeAsBytesSync([0, 0, 0, 0x14, ...'ftypM4A '.codeUnits, 0, 0, 0, 0, ...'M4A '.codeUnits]);
    final voice = File('${_dir.path}/$_voice')..writeAsBytesSync(take.readAsBytesSync());
    await m.sendVoice(emily.linkId, voice.path, durationMs: _voiceMs, waveform: _wave);
    await settle(t);
  }

  /// The whole life of the three items, the same look at every step.
  Future<void> lifeOf(WidgetTester t, List<int> Function(String name) photo) async {
    // The node as it is: the share's reply, its history line and its record of the sent file; its check reads the
    // voice message's length from the file
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
      ..shareAsNode = true
      ..shareLengths[_voice] = _voiceMs;
    final m = await open(t, d);
    await send(t, m, d, photo);
    offersArrive(m, d);
    await settle(t, 1000);
    sameLook(t, m, d, 'at the tap');

    delivered(m, d);
    await settle(t);
    sameLook(t, m, d, 'delivered');

    await m.refreshFiles();
    await settle(t);
    sameLook(t, m, d, 'after the files are read again');

    // A restart: a fresh model over the same daemon; the app's folders are still there
    final again = await open(t, d);
    await settle(t, 1000);
    sameLook(t, again, d, 'after a restart');

    // A restart on a device that kept nothing of its own: no preview copy, no recording
    SentPreviews.instance = SentPreviews('${_dir.path}/previews-new');
    VoiceFolder.instance = VoiceFolder('${_dir.path}/voice-new');
    final bare = await open(t, d);
    await settle(t, 1000);
    sameLook(t, bare, d, 'after a restart without the app\'s own copies');
  }

  group('a sent item stays what it is from the tap through delivery and restart', () {
    testWidgets('a photo album and a voice message', (t) async {
      final jpeg = File('test/goldens/assets/photo_square.jpg').readAsBytesSync();
      await lifeOf(t, (_) => jpeg);
    });

    testWidgets('a picture whose preview copy could not be made is still a picture', (t) async {
      // A PNG by its signature that no decoder reads: the preview copy fails to build
      await lifeOf(t, (name) => [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, ...name.codeUnits, ...List.filled(64, 7)]);
    });
  });
}

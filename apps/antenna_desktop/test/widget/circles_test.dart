// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (D-213), as Telegram has them (the owner, 2026-12-03): a tap on the microphone turns it into
// the camera and back (kept for the app); a hold records a circle, a slide left cancels it, a slide up locks it (flip
// the camera, Stop to look at it with sound, Send); it goes as `circle-….mp4`, described as a square video with its
// length. In the chat a circle plays by itself, muted, on a loop while it is on screen (reduced motion: not; on the
// Mac a contact's waits for a tap, D-226 item 4, which one test sets apart); a tap
// plays it from the start with sound and a ring along its edge; a tap pauses and resumes; a drag along the ring jumps
// there; scrolled away it keeps playing in a floating circle at the top right, which a swipe to the right puts away.
// One thing plays with sound at a time, a circle or a voice message. The camera, the player and the daemon are fakes.

import 'dart:io';
import 'dart:math' as math;

import 'package:antenna_desktop/host/circle_player.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/video_notes.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/circles.dart';
import 'package:antenna_desktop/state/media.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/circle_bubble.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_circles.dart';
import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';
import '../support/png.dart';
import 'received_media_out_of_process_test.dart' show FakeThumbnails;

final en = l10nFor('en');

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

/// The OS's decoder: a video's first frame, its square size and its length.
final class _Os implements MediaShow {
  final videos = <String>[];

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async {
    videos.add(path);
    return MediaRender(bytes: plainPng(48, 48), width: 720, height: 720, durationMs: 4200);
  }

  @override
  bool get canShare => true;

  @override
  bool get canSaveToPhotos => true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _amira = contact('Amira Haddad', 61, trust: 3);
final _low = contact('Lena Novak', 62, trust: 2);

late Directory _tmp;
late FakeVoiceNotes _voice;
late FakeVideoNotes _camera;
late FakeCirclePlayers _players;
late _Os _os;

Finder _key(String k) => find.byKey(Key(k));

/// A circle of [from]: received unless [out], saved at a real path when accepted, described square unless [w]×[h].
FileInfo circleFile(int seed, ContactInfo from,
    {String name = 'circle-20261203-101500.mp4',
    String state = 'accepted',
    String? verdict = 'clean',
    String mime = 'video/mp4',
    int w = 720,
    int h = 720,
    bool out = false,
    bool poster = true}) {
  final path = '${_tmp.path}/$seed-$name';
  File(path).writeAsBytesSync([...mp4Head, ...List.filled(64, seed % 256)]);
  final at = ms(ago(minutes: 3)) + seed;
  return FileInfo(
    id: hex(0xC1C1 + seed, 32),
    contact: from.label,
    linkId: from.linkId,
    direction: out ? 'out' : 'in',
    name: name,
    size: 84,
    blake3: hex(0xB3 + seed),
    senderMime: mime,
    state: state,
    verdict: verdict,
    mime: verdict == null ? null : mime,
    savedPath: !out && state == 'accepted' ? path : null,
    messageId: hex(0xC1C1 + seed + 7),
    createdMs: at,
    media: FileMediaInfo(width: w, height: h, durationMs: 4200, poster: poster),
  );
}

/// The phone, the person's chat open, the bar with voice and video messages.
Future<(AppModel, FakeDaemon)> _chat(WidgetTester t) async {
  final d = FakeDaemon(contacts: [_amira, ...demoContacts()], history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(_key('contact-${_amira.label}'));
  await t.pumpAndSettle();
  return (m, d);
}

Future<void> _settle(WidgetTester t, [int frames = 6]) async {
  for (var i = 0; i < frames; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// A list with [files]' bubbles as the conversation draws them, [gap] of empty space after them (to scroll them away).
Future<AppModel> _bubbles(WidgetTester t, List<FileInfo> files,
    {List<ContactInfo>? contacts, double gap = 0, bool reduceMotion = false, double height = 800}) async {
  final d = FakeDaemon(contacts: contacts ?? [_amira, _low, ...demoContacts()], history: demoHistory());
  for (final f in files) {
    d.fileMap[f.id] = f;
    d.posterMap[f.id] = plainPng(40, 40);
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = Size(390, height);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
          child: Scaffold(
            body: CircleFloatHost(
              child: ListView(key: const Key('list'), children: [
                for (final f in files)
                  Builder(builder: (context) {
                    final cur = AppScope.of(context).files[f.id] ?? f;
                    return Padding(
                      padding: const EdgeInsets.all(8),
                      child: fileLookOf(AppScope.of(context), cur) == FileLook.circle
                          ? Align(alignment: Alignment.centerLeft, child: CircleBubble(cur))
                          : Text('not a circle ${cur.id}', key: Key('no-circle-${cur.id.substring(0, 8)}')),
                    );
                  }),
                SizedBox(height: gap),
              ]),
            ),
          ),
        ),
      ),
    ),
  ));
  await _settle(t);
  return m;
}

String _k(FileInfo f) => f.id.substring(0, 8);

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('circles-');
    _voice = FakeVoiceNotes();
    _camera = FakeVideoNotes();
    _players = FakeCirclePlayers();
    _os = _Os();
    CircleHub.reset();
    VoiceNotes.instance = _voice;
    VideoNotes.instance = _camera;
    VoiceFolder.instance = VoiceFolder('${_tmp.path}/voice');
    PhoneComposerExtras.voice = _voice;
    PhoneComposerExtras.video = _camera;
    MediaShow.instance = _os;
    CirclePlayers.muted = false;
    // The iPhone's setting (main_phone.dart): its player runs in mediaplaybackd, so a contact's circle plays by itself
    // as well (D-226 item 4); the Mac's is the test that sets it to true
    CirclePlayers.decodesInApp = false;
    clearCircleFramesForTest();
  });
  tearDown(() {
    CircleHub.reset();
    VoiceNotes.instance = null;
    VideoNotes.instance = null;
    VoiceFolder.instance = null;
    PhoneComposerExtras.voice = null;
    PhoneComposerExtras.video = null;
    MediaShow.instance = null;
    OsThumbnails.instance = null;
    CirclePlayers.decodesInApp = true;
    _players.dispose();
    _tmp.deleteSync(recursive: true);
  });

  group('the one classifier', () {
    test('a circle is a video by content, named circle-….mp4, square when its size is known', () {
      expect(isVideoNote(circleFile(1, _amira)), isTrue);
      expect(isVideoNote(circleFile(2, _amira, name: 'IMG_0001.mp4')), isFalse, reason: 'a square video, no circle name');
      expect(isVideoNote(circleFile(3, _amira, w: 1280, h: 720)), isFalse, reason: 'a circle name, not square');
      expect(isVideoNote(circleFile(4, _amira, name: 'circle-1.mp4', mime: 'audio/mp4')), isFalse,
          reason: 'the check says audio: no circle');
      final voice = circleFile(5, _amira, name: 'voice-20261203-101500.m4a', mime: 'audio/mp4', w: 0, h: 0);
      expect(isVoiceNote(voice), isTrue);
      expect(isVideoNote(voice), isFalse);
      expect(isVideoNote(circleFile(6, _amira, mime: 'application/pdf')), isFalse, reason: 'a document named .mp4');
      // Its own, before anyone typed or described it: the name and the bytes' class
      expect(isVideoNoteTyped(MediaClass.video, 'circle-20261203-101500.mp4'), isTrue);
      expect(isVideoNoteTyped(MediaClass.video, 'CIRCLE-x.MP4'), isTrue);
      expect(isVideoNoteTyped(MediaClass.video, 'circle-x.mov'), isFalse);
      expect(isVideoNoteTyped(MediaClass.picture, 'circle-x.mp4'), isFalse);
      expect(videoNoteFileName(DateTime(2026, 12, 3, 9, 5, 7)), 'circle-20261203-090507.mp4');
    });

    testWidgets('a circle shows as one wherever the D-165 gate lets it be decoded, and keeps the gate\'s look otherwise',
        (t) async {
      final saved = circleFile(10, _amira);
      final coming = circleFile(11, _amira, state: 'offered', verdict: null);
      final low = circleFile(12, _low);
      final dirty = circleFile(13, _amira, verdict: 'suspicious');
      final sent = circleFile(14, _amira, out: true, state: 'sent');
      final m = await _bubbles(t, [saved, coming, low, dirty, sent]);
      expect(fileLookOf(m, saved), FileLook.circle);
      expect(fileLookOf(m, coming), FileLook.circle, reason: 'on its way: its first frame and a ring');
      expect(fileLookOf(m, low), isNot(FileLook.circle), reason: 'level 2, not a person kept close: never decoded');
      expect(fileLookOf(m, dirty), isNot(FileLook.circle), reason: 'the check did not pass it');
      expect(fileLookOf(m, sent), FileLook.circle, reason: 'the owner\'s own');
      expect(_key('circle-arriving-${_k(coming)}'), findsOneWidget);
      expect(_key('circle-poster-${_k(coming)}'), findsOneWidget, reason: 'the daemon\'s rebuilt first frame');
      expect(_players.of(saved.savedPath!), isNotEmpty);
      expect(_players.made.where((p) => p.path.contains('-12-') || p.path.contains('-13-')), isEmpty,
          reason: 'nothing the gate holds reaches a player');
    });
  });

  group('the input bar', () {
    testWidgets('a tap switches the microphone to the camera and back, says so above the field, and is kept', (t) async {
      final (_, d) = await _chat(t);
      expect(_key('composer-mic-voice'), findsOneWidget);
      await t.tap(_key('composer-mic'));
      await _settle(t);
      expect(_key('composer-mic-video'), findsOneWidget, reason: 'the camera now, in the same place');
      expect(find.text(en.circleHintVideo), findsOneWidget);
      expect(_camera.calls, isEmpty, reason: 'a tap opens no camera');
      expect(_voice.calls, isEmpty);
      expect(VoiceFolder.instance!.recordsVideo, isTrue, reason: 'kept for the app');
      await t.pump(const Duration(milliseconds: 2100));
      await t.tap(_key('composer-mic'));
      await _settle(t);
      expect(_key('composer-mic-voice'), findsOneWidget);
      expect(find.text(en.circleHintVoice), findsOneWidget);
      expect(VoiceFolder.instance!.recordsVideo, isFalse);
      expect(d.shared, isEmpty);
    });

    testWidgets('hold on the camera records a circle: live round preview, ring, flip; release sends circle-….mp4',
        (t) async {
      VoiceFolder.instance!.recordsVideo = true;
      final (_, d) = await _chat(t);
      expect(_key('composer-mic-video'), findsOneWidget, reason: 'the last choice, after a start');
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await t.pump(const Duration(milliseconds: 300));
      await _settle(t);
      expect(_camera.calls, ['start']);
      expect(_key('circle-record-preview'), findsOneWidget);
      expect(_key('circle-live'), findsOneWidget, reason: 'the camera\'s texture in the circle');
      expect(_key('circle-strip-holding'), findsOneWidget);
      expect(_key('voice-lock-hint'), findsOneWidget);
      expect(_key('circle-flip'), findsOneWidget);
      await g.up();
      await _settle(t);
      expect(_camera.calls, ['start', 'stop']);
      expect(d.shared, hasLength(1));
      expect(d.shared.single.split('/').last, startsWith('circle-'));
      expect(d.shared.single, endsWith('.mp4'));
      final (id, w, h, length, poster) = d.described.single;
      expect((w, h, length), (720, 720, 4200), reason: 'described as a square video with its length');
      expect(poster, isNotNull, reason: 'its first frame');
      expect(VoiceFolder.instance!.sentPath(d.fileMap[id]!.messageId ?? id, ext: 'mp4'), isNotNull,
          reason: 'kept for this side\'s own circle');
      expect(_key('circle-record-preview'), findsNothing);
    });

    testWidgets('slide left cancels a circle: nothing goes, the take is deleted', (t) async {
      VoiceFolder.instance!.recordsVideo = true;
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await t.pump(const Duration(milliseconds: 300));
      await _settle(t);
      final take = _camera.recording!;
      await g.moveBy(const Offset(-140, 0));
      await _settle(t);
      expect(_camera.calls, ['start', 'cancel']);
      await g.up();
      await _settle(t);
      expect(d.shared, isEmpty);
      expect(File(take).existsSync(), isFalse);
      expect(_key('circle-record-preview'), findsNothing);
    });

    for (final android in [false, true]) {
    testWidgets('slide up locks: flip the camera, Stop plays the take round with sound, then Send'
        '${android ? ' (Android: the player kept to the takes)' : ''}', (t) async {
      if (android) CirclePlayers.only = CirclePlayers.inside('${VoiceFolder.instance!.root}/rec');
      VoiceFolder.instance!.recordsVideo = true;
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await t.pump(const Duration(milliseconds: 300));
      await _settle(t);
      await g.moveBy(const Offset(0, -100));
      await g.up();
      await _settle(t);
      expect(_key('circle-strip-locked'), findsOneWidget);
      expect(d.shared, isEmpty, reason: 'locked: letting go does not send');
      expect(find.byTooltip('Send video message'), findsOneWidget, reason: 'VoiceOver says what is sent');
      await t.tap(_key('circle-flip'));
      await _settle(t);
      expect(_camera.calls, ['start', 'flip']);
      await t.tap(_key('circle-stop'));
      await _settle(t);
      expect(_key('circle-strip-review'), findsOneWidget);
      final take = _players.liveOf(_camera.recording!)!;
      expect(take.playing, isTrue, reason: 'the take plays in its circle');
      expect(take.volume, 1, reason: 'with sound');
      expect(take.looping, isFalse);
      // Played to its end: the take stays in its circle at its first frame, never a black circle
      take.advance(5000);
      await _settle(t);
      expect(take.closed, isFalse, reason: 'its player stays until it is sent or deleted');
      expect((take.playing, take.positionMs), (false, 0));
      expect(_key('fake-circle-video-${_camera.recording}'), findsOneWidget);
      expect(_key('circle-preview-cover'), findsOneWidget, reason: 'its first frame over it, not a black circle');
      // And plays again from the start with a tap
      await t.tap(_key('circle-preview-play'));
      await _settle(t);
      expect((take.playing, take.volume), (true, 1.0));
      await t.tap(_key('voice-send'));
      await _settle(t);
      expect(d.shared, hasLength(1));
      expect(take.closed, isTrue, reason: 'its player goes with the take');
    });
    }

    testWidgets('a minute is the most: the take stops by itself and waits to be sent', (t) async {
      VoiceFolder.instance!.recordsVideo = true;
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await t.pump(const Duration(milliseconds: 300));
      await _settle(t);
      _camera.end(videoNoteMaxMs);
      await _settle(t);
      expect(_key('circle-strip-review'), findsOneWidget);
      await g.up();
      await _settle(t);
      expect(d.shared, isEmpty, reason: 'nothing goes without Send');
      await t.tap(_key('voice-send'));
      await _settle(t);
      expect(d.described.single.$4, 4200);
    });

    testWidgets('the camera taken by a call before its first picture: no take waits, nothing goes', (t) async {
      VoiceFolder.instance!.recordsVideo = true;
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await t.pump(const Duration(milliseconds: 300));
      await _settle(t);
      final take = _camera.recording!;
      // Android's recorder: a camera lost while it warmed up ends the take with no file (`ended {durationMs: 0}`)
      _camera.end(0);
      await _settle(t);
      expect(_key('circle-strip-review'), findsNothing);
      expect(_key('circle-record-preview'), findsNothing);
      expect(File(take).existsSync(), isFalse);
      await g.up();
      await _settle(t);
      expect(d.shared, isEmpty);
    });

    testWidgets('the camera and the microphone are asked for after a plain sentence; after a no, Settings', (t) async {
      VoiceFolder.instance!.recordsVideo = true;
      await _chat(t);
      _camera.perm = MicPermission.undetermined;
      await t.tap(_key('composer-mic'));
      await t.pumpAndSettle();
      expect(_key('circle-camera-sheet'), findsOneWidget);
      expect(find.text(en.circleCameraBody), findsOneWidget);
      await t.tap(_key('circle-camera-go'));
      await t.pumpAndSettle();
      expect(_camera.calls, ['request']);
      _camera.perm = MicPermission.denied;
      await t.tap(_key('composer-mic'));
      await t.pumpAndSettle();
      expect(find.text(en.circleCameraDeniedBody), findsOneWidget);
      await t.tap(_key('circle-camera-go'));
      await t.pumpAndSettle();
      expect(_camera.calls.last, 'settings');
    });
  });

  group('the bubble', () {
    testWidgets('on the iPhone a contact\'s circle plays by itself, muted, on a loop; a tap plays it with sound',
        (t) async {
      expect(CirclePlayers.decodesInApp, isFalse, reason: 'the iPhone\'s setting');
      final f = circleFile(20, _amira);
      expect(f.incoming, isTrue);
      await _bubbles(t, [f]);
      final p = _players.liveOf(f.savedPath!)!;
      expect((p.playing, p.volume, p.looping), (true, 0.0, true), reason: 'muted autoplay on a loop');
      expect(_key('circle-ring-${_k(f)}'), findsNothing, reason: 'no ring while it plays by itself');
      final semantics = t.ensureSemantics();
      expect(find.bySemanticsLabel(en.circleLabel('0:04')), findsOneWidget);
      semantics.dispose();
      p.advance(1500);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(p.calls.sublist(p.calls.length - 4), ['loop false', 'volume 1.0', 'seek 0', 'play']);
      expect((p.playing, p.volume, p.looping, p.positionMs), (true, 1.0, false, 0));
      expect(_key('circle-ring-${_k(f)}'), findsOneWidget, reason: 'the ring shows how far');
      // A tap again pauses, and again resumes
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(p.playing, isFalse);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(p.playing, isTrue);
      // Played to its end: back to its muted loop, no ring
      p.advance(5000);
      await _settle(t);
      expect(CircleHub.instance.sound, isNull);
      expect((p.playing, p.volume, p.looping), (true, 0.0, true));
      expect(_key('circle-ring-${_k(f)}'), findsNothing);
    });

    testWidgets('on the Mac a contact\'s circle waits for a tap (the player decodes in the app); the owner\'s plays',
        (t) async {
      CirclePlayers.decodesInApp = true;
      final thumbs = FakeThumbnails();
      OsThumbnails.instance = thumbs;
      final theirs = circleFile(25, _amira);
      final mine = circleFile(26, _amira, out: true, state: 'sent');
      final own = File('${_tmp.path}/voice/sent/${mine.messageId}.mp4')..createSync(recursive: true);
      own.writeAsBytesSync([...mp4Head, ...List.filled(64, 26)]);
      await _bubbles(t, [theirs, mine]);
      expect(_players.of(theirs.savedPath!), isEmpty, reason: 'no player opens a contact\'s bytes by itself');
      expect(_key('circle-poster-${_k(theirs)}'), findsOneWidget);
      expect(thumbs.asked.map((a) => a.$1), contains(theirs.savedPath), reason: 'its first frame: the OS thumbnailer');
      expect(_os.videos, isNot(contains(theirs.savedPath)), reason: 'never the in-process decoder');
      expect(find.descendant(of: _key('circle-${_k(theirs)}'), matching: find.byIcon(Icons.play_arrow_rounded)),
          findsOneWidget);
      expect(_players.liveOf(own.path)?.playing, isTrue, reason: 'the owner\'s own plays by itself, muted');
      await t.tap(_key('circle-tap-${_k(theirs)}'));
      await _settle(t);
      final p = _players.liveOf(theirs.savedPath!)!;
      expect((p.playing, p.volume), (true, 1.0), reason: 'a tap plays it from the start with sound');
    });

    testWidgets('on Android only the person\'s own take plays in the app; a contact\'s circle never reaches its player',
        (t) async {
      // As main_phone.dart sets Android: the player opens the recorder's takes only (D-226: no out-of-process decoder)
      CirclePlayers.decodesInApp = true;
      CirclePlayers.only = CirclePlayers.inside('${VoiceFolder.instance!.root}/rec');
      final theirs = circleFile(27, _amira);
      final mine = circleFile(28, _amira, out: true, state: 'sent');
      final own = File('${_tmp.path}/voice/sent/${mine.messageId}.mp4')..createSync(recursive: true);
      own.writeAsBytesSync([...mp4Head, ...List.filled(64, 28)]);
      await _bubbles(t, [theirs, mine]);
      expect(CirclePlayers.plays(theirs.savedPath!), isFalse);
      expect(_players.made, isEmpty, reason: 'nothing in the chat opens a player, a contact\'s circle least of all');
      await t.tap(_key('circle-tap-${_k(theirs)}'));
      await _settle(t);
      expect(_players.of(theirs.savedPath!), isEmpty, reason: 'a tap opens it full screen, never the in-app player');
      expect(CircleHub.instance.sound, isNull);
    });

    test('a player kept to one folder refuses every path outside it', () {
      final only = CirclePlayers.inside('/data/app/voice/rec');
      expect(only('/data/app/voice/rec/0a1b2c3d/circle-20261206-101500.mp4'), isTrue, reason: 'a take');
      for (final outside in [
        '/data/app/links/55175417/shared/circle-20261206-101500.mp4', // a contact's, saved by the daemon
        '/data/app/voice/sent/9f8e7d6c.mp4', // one already sent
        '/data/app/voice/rec/../sent/9f8e7d6c.mp4',
        '/data/app/voice/rec/./x/../../../links/a.mp4',
        '/data/app/voice/recordings/a.mp4', // a sibling folder whose name starts the same
        '/data/app/voice/rec',
        '/data/app/voice/rec//a.mp4',
        'data/app/voice/rec/a.mp4',
      ]) {
        expect(only(outside), isFalse, reason: outside);
      }
    });

    testWidgets('the ring glides at the screen\'s refresh between the player\'s reports, never stepping', (t) async {
      final f = circleFile(21, _amira);
      await _bubbles(t, [f]);
      final p = _players.liveOf(f.savedPath!)!;
      await t.tap(_key('circle-tap-${_k(f)}'));
      for (var i = 0; i < 4; i++) {
        await t.pump();
      }
      expect((p.playing, p.positionMs), (true, 0));
      double ring() =>
          (t.widget<CustomPaint>(find.descendant(of: _key('circle-ring-${_k(f)}'), matching: find.byType(CustomPaint)))
                  .painter! as CircleRingPainter)
              .progress;
      // The player reports every 100 ms (video_player's own pace); the ring moves on every 16 ms frame between them
      final seen = <double>[ring()];
      for (var report = 0; report < 10; report++) {
        for (var frame = 0; frame < 6; frame++) {
          await t.pump(const Duration(milliseconds: 16));
          seen.add(ring());
        }
        p.advance(100);
        await t.pump(const Duration(milliseconds: 4));
        seen.add(ring());
      }
      final steps = [for (var i = 1; i < seen.length; i++) seen[i] - seen[i - 1]];
      expect(steps.every((d) => d >= 0), isTrue, reason: 'never back: $steps');
      // One frame of a 4.2 s circle is about 0.4 %; a 100 ms step would be 2.4 %
      expect(steps.reduce(math.max), lessThan(0.012), reason: 'no step: $steps');
      expect(steps.where((d) => d > 0).length, greaterThan(steps.length * 0.8), reason: 'it moves on nearly every frame');
      expect(seen.last, closeTo(p.positionMs / 4200, 0.05), reason: 'and it keeps to the player: no drift');
      // Paused: it stays where the player is
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      final paused = ring();
      await t.pump(const Duration(milliseconds: 500));
      expect(ring(), paused);
    });

    testWidgets('its first frame covers the player until it has drawn: opened, at its end, restarted', (t) async {
      final f = circleFile(22, _amira);
      await _bubbles(t, [f]);
      final p = _players.liveOf(f.savedPath!)!;
      // Just opened: the iPhone's player is black until its first frame
      expect(p.playing, isTrue);
      expect(_key('circle-cover-${_k(f)}'), findsOneWidget, reason: 'opened, not drawn yet: its first frame');
      p.advance(100);
      await _settle(t);
      expect(_key('circle-cover-${_k(f)}'), findsNothing, reason: 'playing on: the video itself');
      // A tap starts it again from its start: covered until it moves on
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(_key('circle-cover-${_k(f)}'), findsOneWidget);
      p.advance(100);
      await _settle(t);
      expect(_key('circle-cover-${_k(f)}'), findsNothing);
      // Played to its end, back to its muted loop: the first frame over the turn, not a black disc
      p.advance(5000);
      await _settle(t);
      expect(CircleHub.instance.sound, isNull);
      expect((p.playing, p.volume, p.looping, p.positionMs), (true, 0.0, true, 0));
      expect(_key('circle-cover-${_k(f)}'), findsOneWidget, reason: 'the first frame over the turn');
      p.advance(100);
      await _settle(t);
      expect(_key('circle-cover-${_k(f)}'), findsNothing, reason: 'gone once it plays on from the start');
      // Paused part way with sound: its own picture stays
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      p.advance(1000);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(p.playing, isFalse);
      expect(_key('circle-cover-${_k(f)}'), findsNothing);
    });

    testWidgets('with sound it takes the audio session as a voice message does, and hands it back after', (t) async {
      final f = circleFile(25, _amira);
      await _bubbles(t, [f], gap: 2000);
      final p = _players.liveOf(f.savedPath!)!;
      expect(_voice.calls, isEmpty, reason: 'muted on a loop: mixed with other apps, the session untouched');
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(_voice.calls, ['takeAudio'], reason: 'other apps\' audio pauses, as for a voice message');
      // Played to its end: the session goes back
      p.advance(5000);
      await _settle(t);
      expect(_voice.calls, ['takeAudio', 'releaseAudio']);
      expect((p.playing, p.volume), (true, 0.0), reason: 'and it plays on muted, mixed again');
      // Swiped away from the floating circle: back too
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      await t.drag(_key('list'), const Offset(0, -900));
      await _settle(t);
      await t.drag(_key('circle-floating'), const Offset(300, 0));
      await t.pumpAndSettle();
      expect(_voice.calls, ['takeAudio', 'releaseAudio', 'takeAudio', 'releaseAudio']);
      // Leaving the chat while it plays with sound: back too
      await t.drag(_key('list'), const Offset(0, 900));
      await _settle(t);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      await t.pumpWidget(const SizedBox());
      await _settle(t);
      expect(_voice.calls.where((c) => c == 'releaseAudio'), hasLength(3));
      expect(_voice.calls.last, 'releaseAudio');
    });

    testWidgets('while a call is on, a tap plays nothing with sound', (t) async {
      final f = circleFile(26, _amira);
      await _bubbles(t, [f]);
      _voice.audioBusy = true;
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(CircleHub.instance.sound, isNull);
      expect(_players.liveOf(f.savedPath!)!.volume, 0);
    });

    testWidgets('a drag along the ring jumps there: the angle is the position, 12 o\'clock the start', (t) async {
      final f = circleFile(21, _amira);
      await _bubbles(t, [f]);
      final p = _players.liveOf(f.savedPath!)!;
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      final box = t.getRect(_key('circle-${_k(f)}'));
      // Start at 3 o'clock on the ring, move down to 6 o'clock along it
      final g = await t.startGesture(Offset(box.right - 10, box.center.dy));
      await g.moveBy(const Offset(0, 30));
      await t.pump();
      await g.moveTo(Offset(box.center.dx, box.bottom - 10));
      await t.pump();
      await g.up();
      await _settle(t);
      final seeks = [for (final c in p.calls) if (c.startsWith('seek ')) int.parse(c.substring(5))];
      expect(seeks.last, closeTo(2100, 120), reason: 'half of 4.2 s at 6 o\'clock');
      expect(seeks.any((s) => s > 1050 && s < 2100), isTrue, reason: 'it follows the finger');
      expect(p.playing, isTrue, reason: 'a drag is no tap');
      expect(ringFraction(const Offset(100, 0), 200), closeTo(0, 0.01));
      expect(ringFraction(const Offset(200, 100), 200), closeTo(0.25, 0.01));
      expect(ringFraction(const Offset(0, 100), 200), closeTo(0.75, 0.01));
    });

    testWidgets('with reduced motion nothing plays by itself: its first frame until a tap', (t) async {
      final f = circleFile(22, _amira);
      await _bubbles(t, [f], reduceMotion: true);
      expect(_players.made, isEmpty);
      expect(_key('circle-poster-${_k(f)}'), findsOneWidget);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      final p = _players.liveOf(f.savedPath!)!;
      expect((p.playing, p.volume), (true, 1.0));
    });

    testWidgets('under UI tests every player is silent, the one tapped too', (t) async {
      CirclePlayers.muted = true;
      final f = circleFile(23, _amira);
      await _bubbles(t, [f]);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(_players.liveOf(f.savedPath!)!.volume, 0);
    });

    testWidgets('a few players at most: the circles past them show their first frame', (t) async {
      final files = [for (var i = 0; i < 6; i++) circleFile(30 + i, _amira)];
      await _bubbles(t, files, height: 4000);
      expect(_players.made.where((p) => !p.closed), hasLength(lessThanOrEqualTo(CircleHub.maxLive)));
      expect(find.byType(CircleView), findsNWidgets(6));
    });

    testWidgets('one sound at a time: a circle stops a voice message, and a voice message stops the circle',
        (t) async {
      final f = circleFile(24, _amira);
      await _bubbles(t, [f]);
      final voice = VoicePlayback.shared!;
      await voice.toggle('v1', '${_tmp.path}/v.m4a', durationHintMs: 1000);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(_voice.calls, contains('stopPlaying'), reason: 'the circle stopped the voice message');
      expect(voice.current, isNull);
      expect(CircleHub.instance.sound, f.id);
      await voice.toggle('v2', '${_tmp.path}/v.m4a', durationHintMs: 1000);
      await _settle(t);
      expect(CircleHub.instance.sound, isNull, reason: 'the voice message stopped the circle\'s sound');
      expect(_players.liveOf(f.savedPath!)!.volume, 0, reason: 'back to its muted loop');
    });
  });

  group('the floating circle', () {
    testWidgets('scrolled away it keeps playing at the top right; a tap pauses; a swipe right puts it away', (t) async {
      final f = circleFile(40, _amira);
      await _bubbles(t, [f], gap: 2000);
      await t.tap(_key('circle-tap-${_k(f)}'));
      await _settle(t);
      expect(_key('circle-floating'), findsNothing, reason: 'on screen: no floating one');
      await t.drag(_key('list'), const Offset(0, -900));
      await _settle(t);
      expect(_key('circle-floating'), findsOneWidget);
      final r = t.getRect(_key('circle-floating'));
      expect(r.width, floatingCircleSide);
      expect(r.right, greaterThan(390 - 40), reason: 'at the right');
      expect(r.top, lessThan(40), reason: 'at the top');
      final p = _players.liveOf(f.savedPath!)!;
      expect(p.playing, isTrue);
      await t.tap(_key('circle-floating'));
      await _settle(t);
      expect(p.playing, isFalse, reason: 'a tap pauses');
      await t.tap(_key('circle-floating'));
      await _settle(t);
      expect(p.playing, isTrue, reason: 'and resumes');
      await t.drag(_key('circle-floating'), const Offset(300, 0));
      await t.pumpAndSettle();
      expect(_key('circle-floating'), findsNothing);
      expect(CircleHub.instance.sound, isNull, reason: 'swiped away: it stops');
      expect(p.closed, isTrue, reason: 'off screen, its player goes');
      // Back on screen it plays by itself again
      await t.drag(_key('list'), const Offset(0, 900));
      await _settle(t);
      expect(_players.liveOf(f.savedPath!)?.playing, isTrue);
    });

    testWidgets('one at a time: another circle with sound replaces it; leaving the chat stops it', (t) async {
      final a = circleFile(41, _amira);
      final b = circleFile(42, _amira);
      await _bubbles(t, [a, b], gap: 2000);
      await t.tap(_key('circle-tap-${_k(a)}'));
      await _settle(t);
      await t.tap(_key('circle-tap-${_k(b)}'));
      await _settle(t);
      expect(CircleHub.instance.sound, b.id);
      expect(_players.liveOf(a.savedPath!)!.volume, 0, reason: 'the first went back to its muted loop');
      await t.drag(_key('list'), const Offset(0, -1200));
      await _settle(t);
      expect(_key('circle-floating'), findsOneWidget, reason: 'only the one with sound floats');
      await t.pumpWidget(const SizedBox());
      await _settle(t);
      expect(CircleHub.instance.sound, isNull);
      expect(_players.made.every((p) => p.closed), isTrue, reason: 'leaving the chat stops every circle');
    });
  });
}

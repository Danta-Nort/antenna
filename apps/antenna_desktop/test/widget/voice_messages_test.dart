// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages on the phone (D-165 as built), as in Telegram, WhatsApp and Signal: the microphone sits where Send is
// while the field is empty; hold to record, release to send, slide left to cancel, slide up to lock (then Stop and
// Send); the bubble shows the waveform and length the contact described before the sound arrives, plays at 1×, 1.5×
// and 2×, and a received one plays only from level 3 and above, as the D-159 gate says. The recorder and player are a
// fake of the iPhone's (test/support/fake_voice.dart); the daemon is the fake one.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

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

final _amira = contact('Amira Haddad', 61, trust: 3);
final _stranger = contact('Lena Novak', 62, trust: 2);

/// A contact whose node runs an agent that takes files at once (as a support agent's node does).
final _helpdesk = contact('Helpdesk', 64,
    trust: 3, agents: const [PeerAgent(name: 'helper', state: 'active', sinceMs: 0)]);

late Directory _tmp;
late FakeVoiceNotes _voice;

Finder _key(String k) => find.byKey(Key(k));

/// The phone, the person's chat open (of [who], Amira by default), voice messages on.
Future<(AppModel, FakeDaemon)> _chat(WidgetTester t, {ContactInfo? who}) async {
  final d = FakeDaemon(contacts: [_amira, _helpdesk, ...demoContacts()], history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(_key('contact-${(who ?? _amira).label}'));
  await t.pumpAndSettle();
  return (m, d);
}

/// Let the recorder's and the send's futures run.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// A received voice message from [from], described with a waveform; saved at a real path when accepted.
FileInfo _received(FakeDaemon d, int seed, ContactInfo from, {String state = 'accepted', String? verdict = 'clean'}) {
  final path = '${_tmp.path}/$seed-voice.m4a';
  File(path).writeAsStringSync('voice $seed');
  final base = demoFile(seed,
      from: from,
      name: 'voice-20261201-101500.m4a',
      size: 9569,
      mime: voiceMime,
      state: state,
      verdict: verdict,
      dest: state == 'accepted' ? 'shared' : null,
      savedPath: state == 'accepted' ? path : null,
      at: ago(minutes: 2));
  final f = FileInfo(
    id: base.id,
    contact: base.contact,
    linkId: base.linkId,
    direction: base.direction,
    name: base.name,
    size: base.size,
    blake3: base.blake3,
    senderMime: base.senderMime,
    state: base.state,
    verdict: base.verdict,
    mime: base.mime,
    dest: base.dest,
    savedPath: base.savedPath,
    messageId: base.messageId,
    createdMs: base.createdMs,
    media: FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: [for (var i = 0; i < 64; i++) (i * 4) % 256]),
  );
  d.fileMap[f.id] = f;
  d.acceptSavedPaths[f.id] = path;
  return f;
}

Future<void> _bubble(WidgetTester t, AppModel m, FileInfo f) async {
  t.view.physicalSize = const Size(390, 400);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Center(
          child: Builder(builder: (context) {
            final cur = AppScope.of(context).files[f.id] ?? f;
            return fileLookOf(AppScope.of(context), cur) == FileLook.voice
                ? ChatVoice(cur)
                : const Text('not a voice bubble', key: Key('no-voice'));
          }),
        ),
      ),
    ),
  ));
  await t.pump();
}

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('voice-');
    _voice = FakeVoiceNotes();
    VoiceNotes.instance = _voice;
    VoiceFolder.instance = VoiceFolder('${_tmp.path}/voice');
    PhoneComposerExtras.voice = _voice;
  });
  tearDown(() {
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    PhoneComposerExtras.voice = null;
    _tmp.deleteSync(recursive: true);
  });

  // Owner, 2026-12-01: with a photo attached the microphone vanished, and the phone showed the computer's hint
  testWidgets('a photo waiting in the composer: the microphone stays beside Send, and no hint text on the phone',
      (t) async {
    final (m, _) = await _chat(t);
    final photo = File('${_tmp.path}/IMG_0001.jpg')..writeAsBytesSync(List.filled(64, 1));
    m.stageAttachment(_amira.linkId, StagedFile(photo.path));
    await _settle(t);
    expect(m.stagedOf(_amira.linkId), hasLength(1));
    expect(_key('composer-mic'), findsOneWidget, reason: 'a voice message can be recorded while the photo waits');
    expect(_key('send'), findsOneWidget);
    expect(_key('staged-attachments-to'), findsNothing);
    await t.enterText(_key('composer'), 'look');
    await t.pump();
    expect(_key('composer-mic'), findsNothing, reason: 'typed text: Send only');
  });

  // Support T-21 (owner, 2026-12-02): "I attach a screenshot, then record a voice note and press Send: only the voice
  // note goes". One Send sends everything the composer holds, in the order it was added: the files, then the voice.
  group('one Send for everything in the composer (T-21)', () {
    File file(String name) => File('${_tmp.path}/$name')..writeAsBytesSync(List.filled(64, 1));
    String name(String path) => path.split('/').last;

    /// Hold the microphone and let go ([lock]: slide up first, then the bar's Send).
    Future<void> record(WidgetTester t, {bool lock = false}) async {
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      if (lock) {
        await g.moveBy(const Offset(0, -100));
        await t.pump();
      }
      await g.up();
      await _settle(t);
      if (lock) {
        await t.tap(_key('voice-send'));
        await _settle(t);
      }
    }

    testWidgets('a screenshot, then a voice message released: both go, the screenshot first, nothing stays', (t) async {
      final (m, d) = await _chat(t);
      final shot = file('Screenshot 2026-12-02 at 10.15.00.png');
      m.stageAttachment(_amira.linkId, StagedFile(shot.path));
      await _settle(t);
      await record(t);
      expect(d.shared, hasLength(2), reason: 'the screenshot went with the voice message');
      expect(name(d.shared.first), name(shot.path));
      expect(name(d.shared.last), startsWith('voice-'));
      expect(d.described.single.$4, 2400, reason: 'the voice message is still described');
      expect(m.stagedOf(_amira.linkId), isEmpty, reason: 'no second Send needed');
      expect(_key('staged-attachments'), findsNothing);
      expect(_key('composer-mic'), findsOneWidget);
    });

    testWidgets('several files, then a locked voice message and its Send: all of them, in their order', (t) async {
      final (m, d) = await _chat(t);
      final names = ['IMG_0001.jpg', 'Screenshot 1.png', 'notes.pdf'];
      for (final n in names) {
        m.stageAttachment(_amira.linkId, StagedFile(file(n).path));
      }
      await _settle(t);
      await record(t, lock: true);
      expect([for (final p in d.shared) name(p)].take(3), names);
      expect(d.shared, hasLength(4));
      expect(name(d.shared.last), startsWith('voice-'));
      expect(m.stagedOf(_amira.linkId), isEmpty);
    });

    testWidgets('a refused file keeps its chip with the reason; the others and the voice message go', (t) async {
      final (m, d) = await _chat(t);
      final refused = file('big.mov'), shot = file('Screenshot 2.png');
      d.shareErrors[refused.path] = const XControlException('file_quota_exceeded', 'the daily volume is used up');
      final a = m.stageAttachment(_amira.linkId, StagedFile(refused.path));
      m.stageAttachment(_amira.linkId, StagedFile(shot.path));
      await _settle(t);
      await record(t);
      expect([for (final p in d.shared) name(p)].take(2), ['big.mov', 'Screenshot 2.png']);
      expect(name(d.shared.last), startsWith('voice-'));
      expect(m.stagedOf(_amira.linkId), [a], reason: 'what did not go stays in the tray');
      expect(a.error, isNotNull);
      expect(_key('attachment-${a.id}'), findsOneWidget);
    });

    testWidgets('a voice message finished while the files of a Send are still going waits for them', (t) async {
      final (m, d) = await _chat(t);
      d.shareDelay = const Duration(milliseconds: 400);
      final shot = file('Screenshot 3.png');
      m.stageAttachment(_amira.linkId, StagedFile(shot.path));
      await _settle(t);
      await t.tap(_key('send'));
      await t.pump(const Duration(milliseconds: 50));
      await record(t);
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(d.shared, hasLength(2), reason: 'the screenshot once, the voice message once');
      expect(name(d.shared.first), name(shot.path));
      expect(name(d.shared.last), startsWith('voice-'));
      expect(m.stagedOf(_amira.linkId), isEmpty);
    });
  });

  group('the rules', () {
    test('the waveform: the loudest moment of each span, scaled to 255, at most 64 samples', () {
      expect(waveformOf(const []), [0]);
      expect(waveformOf(List.filled(200, 0)), List.filled(64, 0));
      final w = waveformOf([for (var i = 0; i < 640; i++) i < 320 ? 0.1 : 0.4]);
      expect(w.length, 64);
      expect(w.first, 64, reason: 'a quiet voice keeps its shape: 0.1 of a loudest 0.4');
      expect(w.last, 255);
      expect(waveformOf([0.5, 1.0, 0.25]), [128, 255, 64], reason: 'a short take: one sample each');
      expect(barsOf([0, 255], 4), [0.0, 0.0, 1.0, 1.0]);
      expect(barsOf([10, 255, 20, 30], 2), [1.0, 30 / 255]);
    });

    test('speeds step 1× → 1.5× → 2× → 1×, and names are the recording time', () {
      expect(nextVoiceRate(1), 1.5);
      expect(nextVoiceRate(1.5), 2);
      expect(nextVoiceRate(2), 1);
      expect([for (final r in voiceRates) voiceRateLabel(r)], ['1×', '1.5×', '2×']);
      expect(voiceFileName(DateTime(2026, 12, 1, 7, 5, 9)), 'voice-20261201-070509.m4a');
    });

    test('a received voice message is one by this device\'s check, and plays only from level 3, clean', () {
      FileInfo f({String? mime, String sender = '', String? verdict, List<int>? wave, String dir = 'in'}) => FileInfo(
          id: 'a' * 32,
          contact: 'c',
          linkId: 'l',
          direction: dir,
          name: 'voice.m4a',
          size: 1,
          blake3: '',
          state: 'checked',
          createdMs: 0,
          mime: mime,
          senderMime: sender,
          verdict: verdict,
          media: wave == null ? null : FileMediaInfo(width: 0, height: 0, durationMs: 1000, waveform: wave));
      expect(isVoiceNote(f(mime: voiceMime)), isTrue);
      expect(isVoiceNote(f(mime: 'video/mp4', wave: [1])), isFalse, reason: 'the check named it something else');
      expect(isVoiceNote(f(sender: voiceMime)), isFalse, reason: 'the sender\'s claim alone is not enough');
      expect(isVoiceNote(f(wave: [1, 2])), isTrue, reason: 'described, before the check');
      expect(isVoiceNote(f(dir: 'out')), isTrue, reason: 'the owner\'s own, by its name');
      expect(voicePlayable(f(mime: voiceMime, verdict: 'clean'), level: 3), isTrue);
      expect(voicePlayable(f(mime: voiceMime, verdict: 'clean'), level: 2), isFalse);
      expect(voicePlayable(f(mime: voiceMime, verdict: 'suspicious'), level: 5), isFalse);
      expect(voicePlayable(f(wave: [1]), level: 3), isNull, reason: 'not checked yet');
    });
  });

  group('recording', () {
    testWidgets('the microphone is where Send is while the field is empty', (t) async {
      await _chat(t);
      expect(_key('composer-mic'), findsOneWidget);
      expect(_key('send'), findsNothing);
      await t.enterText(_key('composer'), 'hi');
      await t.pump();
      expect(_key('send'), findsOneWidget);
      expect(_key('composer-mic'), findsNothing);
      await t.enterText(_key('composer'), '');
      await t.pump();
      expect(_key('composer-mic'), findsOneWidget);
    });

    testWidgets('hold records with a timer and a live waveform; release sends it with its length and waveform',
        (t) async {
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      expect(_voice.calls, ['start']);
      expect(_key('voice-strip-holding'), findsOneWidget);
      expect(_key('voice-elapsed'), findsOneWidget);
      expect(_key('voice-live'), findsOneWidget);
      expect(_key('voice-lock-hint'), findsOneWidget);
      expect(find.text(en.voiceSlideToCancel), findsOneWidget);
      expect(_key('attach'), findsNothing, reason: 'the recording fills the bar');
      _voice
        ..level(0.4)
        ..level(0.9);
      await t.pump(const Duration(milliseconds: 300));
      await g.up();
      await _settle(t);
      expect(_voice.calls, ['start', 'stop']);
      expect(d.shared, hasLength(1));
      expect(d.shared.single, endsWith('.m4a'));
      expect(d.shared.single.split('/').last, startsWith('voice-'));
      final id = d.described.single.$1;
      expect((d.described.single.$2, d.described.single.$3, d.described.single.$4), (0, 0, 2400));
      expect(d.describedWaveforms[id], waveformOf(_voice.takeLevels));
      // The take is kept for this side's own bubble, its folder of takes is empty again
      expect(VoiceFolder.instance!.sentPath(id), isNotNull);
      expect(VoiceFolder.instance!.sentInfo(id)?.$1, 2400);
      expect(Directory('${_tmp.path}/voice/rec').listSync(), isEmpty);
      expect(_key('voice-strip-holding'), findsNothing);
      expect(_key('attach'), findsOneWidget);
    });

    testWidgets('slide left cancels: nothing is sent and the take is deleted', (t) async {
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      final take = _voice.recording!;
      expect(File(take).existsSync(), isTrue);
      await g.moveBy(const Offset(-60, 0));
      await t.pump();
      expect(_key('voice-strip-holding'), findsOneWidget, reason: 'not far enough yet');
      await g.moveBy(const Offset(-80, 0));
      await _settle(t);
      expect(_voice.calls, ['start', 'cancel']);
      expect(_key('voice-strip-holding'), findsNothing);
      await g.up();
      await _settle(t);
      expect(d.shared, isEmpty);
      expect(File(take).existsSync(), isFalse);
    });

    testWidgets('slide up locks: the finger lets go and recording goes on; Stop, then Send', (t) async {
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.moveBy(const Offset(0, -100));
      await t.pump();
      expect(_key('voice-strip-locked'), findsOneWidget);
      expect(_key('voice-stop'), findsOneWidget);
      expect(_key('voice-send'), findsOneWidget);
      expect(_key('voice-delete'), findsOneWidget);
      await g.up();
      await _settle(t);
      expect(d.shared, isEmpty, reason: 'locked: letting go does not send');
      expect(_voice.calls, ['start']);
      await t.tap(_key('voice-stop'));
      await _settle(t);
      expect(_voice.calls, ['start', 'stop']);
      expect(_key('voice-strip-review'), findsOneWidget);
      await t.tap(_key('voice-preview'));
      await _settle(t);
      expect(_voice.calls.last, 'play voice-draft 1.0');
      await t.tap(_key('voice-send'));
      await _settle(t);
      expect(d.shared, hasLength(1));
      expect(d.described.single.$4, 2400);
      expect(_key('voice-strip-review'), findsNothing);
    });

    testWidgets('locked, delete sends nothing', (t) async {
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.moveBy(const Offset(0, -100));
      await g.up();
      await _settle(t);
      await t.tap(_key('voice-delete'));
      await _settle(t);
      expect(_voice.calls, ['start', 'cancel']);
      expect(d.shared, isEmpty);
      expect(_key('composer-mic'), findsOneWidget);
    });

    testWidgets('a tap is not a message: "Hold to record" above the field, never over the microphone', (t) async {
      final (_, d) = await _chat(t);
      _voice.takeMs = 120;
      final micBefore = t.getRect(_key('composer-mic'));
      await t.tap(_key('composer-mic'));
      await _settle(t);
      expect(d.shared, isEmpty);
      expect(_key('voice-hold-hint'), findsOneWidget);
      expect(find.text(en.voiceHoldToRecord), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing, reason: 'not a bar over the input');
      // Above the input field, not over the microphone, which stays where it was and takes a tap
      final hint = t.getRect(_key('voice-hold-hint'));
      final field = t.getRect(_key('composer'));
      final mic = t.getRect(_key('composer-mic'));
      expect(hint.bottom, lessThanOrEqualTo(field.top));
      expect(hint.overlaps(mic), isFalse);
      expect(mic, micBefore);
      expect(t.hitTestOnBinding(mic.center).path.any((e) => e.target is RenderPointerListener), isTrue);
      // Gone by itself after about two seconds
      await t.pump(const Duration(milliseconds: 2100));
      expect(_key('voice-hold-hint'), findsNothing);
    });

    testWidgets('the microphone is asked for after a plain sentence; after a no, Settings', (t) async {
      final (_, d) = await _chat(t);
      _voice.perm = MicPermission.undetermined;
      await t.tap(_key('composer-mic'));
      await t.pumpAndSettle();
      expect(_key('voice-mic-sheet'), findsOneWidget);
      expect(find.text(en.voiceMicBody), findsOneWidget);
      await t.tap(_key('voice-mic-go'));
      await t.pumpAndSettle();
      expect(_voice.calls, ['request'], reason: 'nothing is recorded on the press that asked');
      expect(d.shared, isEmpty);
      _voice.perm = MicPermission.denied;
      await t.tap(_key('composer-mic'));
      await t.pumpAndSettle();
      expect(find.text(en.voiceMicDeniedBody), findsOneWidget);
      await t.tap(_key('voice-mic-go'));
      await t.pumpAndSettle();
      expect(_voice.calls, ['request', 'settings']);
    });
  });

  group('the bubble', () {
    Future<(AppModel, FakeDaemon)> model(List<ContactInfo> cs) async {
      final d = FakeDaemon(contacts: cs);
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
      await m.connect();
      return (m, d);
    }

    testWidgets('waveform and length before playing; play, then the speed steps 1× → 1.5× → 2×', (t) async {
      final (m, d) = await model([_amira]);
      final f = _received(d, 1, _amira);
      await m.refreshFiles();
      await _bubble(t, m, f);
      final k = f.id.substring(0, 8);
      expect(_key('chat-voice-$k'), findsOneWidget);
      expect(_key('voice-wave-$k'), findsOneWidget);
      expect(find.text('0:04'), findsOneWidget);
      expect(_key('voice-speed-$k'), findsNothing, reason: 'the speed shows while it plays');
      await t.tap(_key('voice-play-$k'));
      await _settle(t);
      expect(_voice.calls, ['play ${f.id} 1.0']);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      expect(find.text('1×'), findsOneWidget);
      await t.tap(_key('voice-speed-$k'));
      await _settle(t);
      expect(find.text('1.5×'), findsOneWidget);
      expect(_voice.calls.last, 'rate 1.5');
      await t.tap(_key('voice-speed-$k'));
      await _settle(t);
      expect(find.text('2×'), findsOneWidget);
      _voice.emit(VoicePlayerState(id: f.id, positionMs: 1200, durationMs: 4200, playing: true));
      await _settle(t);
      expect(find.text('0:03'), findsOneWidget, reason: 'the time left counts down');
      await t.tap(_key('voice-play-$k'));
      await _settle(t);
      expect(_voice.calls.last, 'pause');
      _voice.emit(VoicePlayerState(id: f.id, positionMs: 4200, durationMs: 4200, playing: false, ended: true));
      await _settle(t);
      expect(_key('voice-speed-$k'), findsNothing);
      expect(find.text('0:04'), findsOneWidget);
    });

    testWidgets('before it arrives: the contact\'s waveform and length, nothing to play yet', (t) async {
      final (m, d) = await model([_amira]);
      final f = _received(d, 2, _amira, state: 'offered', verdict: null);
      await m.refreshFiles();
      await _bubble(t, m, f);
      final k = f.id.substring(0, 8);
      expect(_key('voice-wave-$k'), findsOneWidget);
      expect(find.text('0:04'), findsOneWidget);
      expect(find.text(en.filesRowDownloading), findsOneWidget);
      await t.tap(_key('voice-play-$k'));
      await _settle(t);
      expect(_voice.calls, isEmpty);
    });

    testWidgets('a clean one that waits for the owner: Play accepts it, then plays the saved file', (t) async {
      final (m, d) = await model([_amira]);
      final f = _received(d, 3, _amira, state: 'checked');
      await m.refreshFiles();
      await _bubble(t, m, f);
      await t.tap(_key('voice-play-${f.id.substring(0, 8)}'));
      await _settle(t);
      expect(d.calls, contains('file_accept'));
      expect(d.acceptForces, [false], reason: 'the plain accept, never a forced one');
      expect(_voice.calls, ['play ${f.id} 1.0']);
    });

    testWidgets('from level 2, not a person kept close enough, it is not decoded: its file row', (t) async {
      final (m, d) = await model([_stranger, _amira]);
      final f = _received(d, 4, _stranger);
      await m.refreshFiles();
      await _bubble(t, m, f);
      expect(_key('no-voice'), findsOneWidget);
      // Negative control of the gate: the same file from level 3 is a voice bubble
      expect(fileLookOf(m, _received(d, 5, _amira)), FileLook.voice);
    });

    testWidgets('a person kept Normal or closer at level 2: saved by the node and played, no accept', (t) async {
      final person = _stranger.copyWith(closeness: 'normal');
      final limited = contact('Mira Okafor', 63, trust: 2).copyWith(closeness: 'limited');
      final (m, d) = await model([person, limited]);
      final f = _received(d, 7, person);
      final held = _received(d, 8, limited);
      await m.refreshFiles();
      expect(voicePlayable(m.files[f.id]!, level: 2, closeness: 'family'), isTrue);
      expect(voicePlayable(m.files[f.id]!, level: 1, closeness: 'family'), isFalse, reason: 'level 1 takes no files');
      expect(fileLookOf(m, m.files[held.id]!), isNot(FileLook.voice), reason: 'Limited keeps the old path');
      await _bubble(t, m, f);
      await t.tap(_key('voice-play-${f.id.substring(0, 8)}'));
      await _settle(t);
      expect(d.calls, isNot(contains('file_accept')), reason: 'the node saved it by itself');
      expect(_voice.calls, ['play ${f.id} 1.0']);
    });

    testWidgets('where nothing plays voice messages (a computer), it stays a file row', (t) async {
      final (m, d) = await model([_amira]);
      final f = _received(d, 6, _amira);
      await m.refreshFiles();
      VoiceNotes.instance = null;
      expect(fileLookOf(m, m.files[f.id]!), isNot(FileLook.voice));
      expect(fileLookOf(m, m.files[f.id]!), isNot(FileLook.mediaPending), reason: 'a waveform is no photo placeholder');
    });
  });
  // Support T-23 (a family tester, 2026-12-03): "I send a voice message and it disappears: I don't see it in my chat,
  // only your reply; later, while I was attaching photos, it appeared", in Support's chat and in an agent's. The node
  // lists only received files (`files_pending`), so a reload of the files (the app back from the background, `lagged`)
  // dropped the sent one; its history line had been read while the file was still known, so no card stood in for it.
  group('a sent voice message stays in the chat (T-23)', () {
    Future<void> sendAndComeBack(WidgetTester t, AppModel m, FakeDaemon d, ContactInfo c) async {
      d.shareAsNode = true;
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.up();
      await _settle(t);
      final sent = m.files.values.where((f) => !f.incoming).single;
      final bubble = _key('chat-voice-${sent.id.substring(0, 8)}');
      // The offer's history line comes after the share's reply, as the node's event often does
      m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: d.historyMap[c.linkId]!.last));
      await _settle(t);
      expect(bubble, findsOneWidget, reason: 'the voice message is in the chat once sent');
      // The contact answers (an agent at once)
      final reply = HistoryItem(
          seq: 99999,
          id: 'a' * 64,
          direction: 'in',
          kind: 'text',
          text: 'Thanks, got it',
          ts: ms(fixedNow),
          localMs: ms(fixedNow),
          lamport: 99,
          status: 'received',
          viaAgent: m.openThreadOf(c.linkId).agent);
      d.historyMap[c.linkId]!.add(reply);
      m.handleEvent(MessageEvent(contact: c.label, linkId: c.linkId, message: reply));
      await _settle(t);
      // The person was in another app meanwhile and comes back: the screens' data is read again
      await m.afterResume(unlocked: true);
      await _settle(t);
      expect(find.text('Thanks, got it'), findsOneWidget);
      expect(bubble, findsOneWidget, reason: 'the sent voice message is still in the chat after the reload');
      expect(_key('voice-wave-${sent.id.substring(0, 8)}'), findsOneWidget);
    }

    testWidgets('in a person\'s chat', (t) async {
      final (m, d) = await _chat(t);
      await sendAndComeBack(t, m, d, _amira);
    });

    testWidgets('in an agent\'s chat', (t) async {
      final (m, d) = await _chat(t, who: _helpdesk);
      await m.openThread(_helpdesk.linkId, const ThreadKey.agent('helper'));
      await t.pumpAndSettle();
      expect(m.openThreadOf(_helpdesk.linkId), const ThreadKey.agent('helper'));
      await sendAndComeBack(t, m, d, _helpdesk);
      expect(d.shareAddresses.single, ('agent', 'helper'), reason: 'the voice message went to the agent');
    });
  });
}

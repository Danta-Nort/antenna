// SPDX-License-Identifier: AGPL-3.0-only
// The words of a voice message while it is recorded (D-223, docs/proposals/LIVE-TRANSCRIPT.md, experimental): with
// Settings › Experimental › "Voice message text" off (the default) the recorder is called exactly as before and nothing
// listens; on, the phone's on-device recogniser's words form above the bar, settled ones plain and unsettled ones dimmed
// and italic, and the settled words go with the voice message; locked, Text puts them into the field and deletes the
// audio; a long press on Send sends without them; a cancel keeps nothing. The receiver's bubble shows them under the
// waveform, collapsed to two lines with "Show more", in English and Russian. The recorder is the fake of the iPhone's
// (test/support/fake_voice.dart), the daemon the fake one.

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/voice.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart';
import 'package:antenna_desktop/ui/chat/voice_recorder.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/settings/settings_tree.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_voice.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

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

late Directory _tmp;
late FakeVoiceNotes _voice;

Finder _key(String k) => find.byKey(Key(k));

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

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// The composer's recorder, as the bar drives it.
VoiceRecording _rec(WidgetTester t) {
  final strip = t.widget<VoiceStrip>(find.byType(VoiceStrip));
  return strip.rec;
}

/// Everything under the app's voice folder that holds words: the takes' folders and the sent records.
List<String> _wordsOnDisk(String text) => [
      for (final e in Directory('${_tmp.path}/voice').listSync(recursive: true))
        if (e is File && e.readAsStringSync().contains(text)) e.path,
    ];

const _said = 'See you at six by the north entrance';

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('voice-text-');
    _voice = FakeVoiceNotes()
      ..takeTranscript = const VoiceTranscript(text: _said, lang: 'en-US', confidence: 0.92);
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

  void flag(bool on) => VoiceFolder.instance!.voiceText = on;

  group('off (the default)', () {
    testWidgets('the recorder is called as before, nothing listens, nothing shows, no words go', (t) async {
      expect(VoiceFolder.instance!.voiceText, isFalse, reason: 'off by default');
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      _voice.hear('words nobody asked for');
      await _settle(t);
      expect(_voice.calls, ['start'], reason: 'the call of before: no language, no recogniser');
      expect(_voice.listenedIn, isNull);
      expect(_key('voice-words'), findsNothing);
      await g.up();
      await _settle(t);
      expect(d.described, hasLength(1));
      expect(d.describedTranscripts, isEmpty);
      expect(_key('voice-to-text'), findsNothing);
    });
  });

  group('on', () {
    testWidgets('the words form above the bar while held and go with the voice message', (t) async {
      flag(true);
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      expect(_voice.calls, ['start listen en'], reason: 'the app\'s language');
      expect(_key('voice-words'), findsNothing, reason: 'nothing until the first word, no "Listening…"');
      _voice.hear('see you', settled: false);
      await _settle(t);
      expect(_key('voice-words'), findsOneWidget);
      final volatile = t.widget<Text>(_key('voice-words-text')).textSpan! as TextSpan;
      expect((volatile.children!.single as TextSpan).style!.fontStyle, FontStyle.italic,
          reason: 'unsettled words are dimmed and italic, so colour does not carry the meaning alone');
      _voice.hear('See you at six', settled: true);
      _voice.hear('by the north', settled: false);
      await _settle(t);
      final spans = (t.widget<Text>(_key('voice-words-text')).textSpan! as TextSpan).children!;
      expect([for (final s in spans) (s as TextSpan).text], ['See you at six ', 'by the north']);
      await g.up();
      await _settle(t);
      final id = d.described.single.$1;
      expect(d.describedTranscripts[id]?.text, _said, reason: 'the settled transcript the recorder gave at the stop');
      expect(d.describedTranscripts[id]?.lang, 'en-US');
      expect(_key('voice-words'), findsNothing, reason: 'gone with the take');
      // This side keeps its own words beside the length and waveform, for its own bubble
      final key = d.fileMap[id]?.messageId ?? id;
      expect(VoiceFolder.instance!.sentTranscript(key)?.text, _said);
    });

    testWidgets('locked: Text puts the words into the field and deletes the audio take', (t) async {
      flag(true);
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.moveBy(const Offset(0, -100));
      await t.pump();
      await g.up();
      await _settle(t);
      _voice.hear('See you at six', settled: true);
      await _settle(t);
      final take = _voice.recording!;
      expect(File(take).existsSync(), isTrue);
      expect(_key('voice-to-text'), findsOneWidget);
      await t.tap(_key('voice-to-text'));
      await _settle(t);
      expect(t.widget<TextField>(_key('composer')).controller!.text, _said);
      expect(File(take).existsSync(), isFalse, reason: 'the audio take is deleted');
      expect(d.shared, isEmpty, reason: 'nothing sent: the person edits and sends the text');
      expect(_key('composer-mic'), findsNothing, reason: 'the field has text: Send');
    });

    testWidgets('a long press on Send offers "Send without text": the voice message goes without its words',
        (t) async {
      flag(true);
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.moveBy(const Offset(0, -100));
      await t.pump();
      await g.up();
      await _settle(t);
      await t.longPress(_key('voice-send'));
      await t.pumpAndSettle();
      expect(find.text(en.voiceSendWithoutText), findsOneWidget);
      await t.tap(_key('voice-send-without-text'));
      await _settle(t);
      await t.pumpAndSettle();
      expect(d.described, hasLength(1), reason: 'the voice message and its waveform still go');
      expect(d.describedTranscripts, isEmpty);
      expect(_wordsOnDisk(_said), isEmpty);
    });

    testWidgets('a cancel leaves no words in the state or on the disk', (t) async {
      flag(true);
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      _voice.hear('the gate code is 4417', settled: true);
      _voice.hear('and the', settled: false);
      await _settle(t);
      final rec = _rec(t);
      expect(rec.settledText, 'the gate code is 4417');
      await g.moveBy(const Offset(-60, 0));
      await t.pump();
      await g.moveBy(const Offset(-80, 0));
      await _settle(t);
      await g.up();
      await _settle(t);
      expect(rec.phase, VoicePhase.idle);
      expect(rec.settled, isEmpty);
      expect(rec.volatile, isNull);
      expect(_key('voice-words'), findsNothing);
      expect(_wordsOnDisk('4417'), isEmpty);
      expect(d.shared, isEmpty);
      expect(d.describedTranscripts, isEmpty);
      // Words heard after the cancel are not taken either
      _voice.hear('late words', settled: true);
      await _settle(t);
      expect(rec.settled, isEmpty);
    });

    testWidgets('words the recogniser mostly doubts are not attached', (t) async {
      flag(true);
      _voice.takeTranscript = const VoiceTranscript(text: 'mumble', lang: 'en-US', confidence: 0.3);
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.up();
      await _settle(t);
      expect(d.described, hasLength(1));
      expect(d.describedTranscripts, isEmpty);
    });

    testWidgets('a phone that cannot recognise on the device does not listen', (t) async {
      flag(true);
      _voice.transcribes = false;
      final (_, d) = await _chat(t);
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      expect(_voice.calls, ['start']);
      await g.up();
      await _settle(t);
      expect(d.describedTranscripts, isEmpty);
    });

    testWidgets('words the scanner refused are not shown in this side\'s own bubble either', (t) async {
      flag(true);
      _voice.takeTranscript = const VoiceTranscript(text: 'the key is AKIAIOSFODNN7EXAMPLE', lang: 'en-US');
      final (_, d) = await _chat(t);
      d.transcriptFate = 'secret';
      final g = await t.startGesture(t.getCenter(_key('composer-mic')));
      await _settle(t);
      await g.up();
      await _settle(t);
      final id = d.described.single.$1;
      final key = d.fileMap[id]?.messageId ?? id;
      expect(VoiceFolder.instance!.sentTranscript(key), isNull);
      expect(_wordsOnDisk('AKIAIOSFODNN7EXAMPLE'), isEmpty);
    });
  });

  group('the bubble', () {
    FileInfo received(String text) {
      final base = demoFile(71,
          from: _amira,
          name: 'voice-20261205-090000.m4a',
          size: 9569,
          mime: voiceMime,
          state: 'offered',
          at: ago(minutes: 2));
      return FileInfo(
        id: base.id,
        contact: base.contact,
        linkId: base.linkId,
        direction: base.direction,
        name: base.name,
        size: base.size,
        blake3: base.blake3,
        senderMime: base.senderMime,
        state: base.state,
        mime: base.mime,
        messageId: base.messageId,
        createdMs: base.createdMs,
        media: FileMediaInfo(
            width: 0,
            height: 0,
            durationMs: 4200,
            waveform: [for (var i = 0; i < 64; i++) (i * 4) % 256],
            transcript: FileTranscript(text: text, lang: 'en-US')),
      );
    }

    Future<void> bubble(WidgetTester t, FileInfo f, String lang) async {
      final d = FakeDaemon(contacts: [_amira]);
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
        ..phone = true;
      d.fileMap[f.id] = f;
      await m.connect();
      t.view.physicalSize = const Size(390, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(AppScope(
        model: m,
        child: MaterialApp(
          locale: Locale(lang),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: Center(child: ChatVoice(f))),
        ),
      ));
      await t.pump();
    }

    for (final (lang, l) in [('en', en), ('ru', ru)]) {
      testWidgets('a received transcript shows under the waveform, collapsed, with Show more ($lang)', (t) async {
        final long = List.filled(4, '\u0412\u0441\u0442\u0440\u0435\u0442\u0438\u043c\u0441\u044f \u0432 \u0448\u0435\u0441\u0442\u044c \u0443 \u0441\u0435\u0432\u0435\u0440\u043d\u043e\u0433\u043e \u0432\u0445\u043e\u0434\u0430, \u0432\u043e\u0437\u044c\u043c\u0438 \u043a\u043b\u044e\u0447\u0438.' /* Russian words, as \u escapes (the l10n guard) */).join(' ');
        final f = received(long);
        await bubble(t, f, lang);
        final short = f.id.substring(0, 8);
        expect(_key('voice-transcript-$short'), findsOneWidget);
        expect(find.text(l.voiceTranscript), findsOneWidget);
        final text = t.widget<Text>(_key('voice-transcript-text'));
        expect(text.maxLines, 2);
        expect(text.data, long, reason: 'plain text as the contact sent it');
        expect(find.text(l.voiceTranscriptMore), findsOneWidget);
        await t.tap(_key('voice-transcript-more'));
        await t.pump();
        expect(t.widget<Text>(_key('voice-transcript-text')).maxLines, isNull);
        expect(find.text(l.voiceTranscriptLess), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('a short transcript has no Show more; a voice message without one has no text at all', (t) async {
      final f = received('See you at six');
      await bubble(t, f, 'en');
      expect(find.text('See you at six'), findsOneWidget);
      expect(_key('voice-transcript-more'), findsNothing);
      final plain = FileInfo(
        id: f.id,
        contact: f.contact,
        linkId: f.linkId,
        direction: f.direction,
        name: f.name,
        size: f.size,
        blake3: f.blake3,
        senderMime: f.senderMime,
        state: f.state,
        mime: f.mime,
        messageId: f.messageId,
        createdMs: f.createdMs,
        media: const FileMediaInfo(width: 0, height: 0, durationMs: 4200, waveform: [1, 2, 3]),
      );
      await bubble(t, plain, 'en');
      expect(_key('voice-transcript-${f.id.substring(0, 8)}'), findsNothing);
      expect(find.text(en.voiceTranscript), findsNothing);
    });
  });

  group('the setting', () {
    testWidgets('Settings › Experimental › Voice message text: off by default, a switch that keeps its choice',
        (t) async {
      final d = FakeDaemon(contacts: [_amira]);
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
      await m.connect();
      await t.pumpWidget(AppScope(
        model: m,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: SingleChildScrollView(child: VoiceTextSetting())),
        ),
      ));
      expect(find.text(en.voiceTextSetting), findsOneWidget);
      expect(t.widget<Switch>(find.byType(Switch)).value, isFalse);
      await t.tap(_key('voice-text-switch'));
      await t.pump();
      expect(VoiceFolder.instance!.voiceText, isTrue);
      expect(VoiceFolder('${_tmp.path}/voice').voiceText, isTrue, reason: 'kept across starts');
      final item = [for (final c in settingsTree) ...c.items].singleWhere((i) => i.id == 'voice-text');
      expect(item.phone, isNotNull);
      expect(item.desktop, isNull, reason: 'only a phone records voice messages');
      expect(settingsTree.singleWhere((c) => c.items.contains(item)).id, 'experimental');
    });
  });
}

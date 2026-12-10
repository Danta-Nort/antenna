// SPDX-License-Identifier: AGPL-3.0-only
// The language of a voice message's words (D-223, docs/proposals/LIVE-TRANSCRIPT.md §4, experimental): the chip on
// the words strip shows the language the phone listens in; a tap lists the languages it can hear, and a pick hears the
// take again in that one (the rest of a take being recorded, then the whole of it from its file once stopped; a stopped
// take from its file at once), replacing the words; the voice file itself never changes. The chat's language is the
// phone's to remember: the window names the chat at the start. A language whose model is not on the phone says so in
// plain words with one button; nothing is fetched without that tap; the fetch shows its progress, says what to do when
// it fails, and the words come when it is in. With "Voice message text" off, none of this appears and the recorder is
// called exactly as before. In English and Russian. The phone here is the real channel client (`ChannelVoiceNotes`)
// talking to a scripted `antenna/voice` handler: every call the window makes is checked as it goes over the channel.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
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

const _channel = MethodChannel('antenna/voice');

/// The iPhone's side of `antenna/voice`, scripted: what the Runner answers and what it was asked.
final class _Phone {
  final calls = <MethodCall>[];

  /// Where each language's model is (`ready` when not named).
  final models = <String, String>{};

  /// What a take heard again from its file in a language says.
  final heard = <String, String>{
    'ru-RU': 'Vstretimsya v shest u severnogo vhoda',
    'en-US': 'Meet at six by the north entrance',
  };

  /// The settled words of the take at its stop.
  Map<String, Object?>? stopWords = {'text': 'Free yet', 'lang': 'en-US', 'confidence': 0.9};

  /// Holds a `recognise` until completed (to see the strip while the take is heard again).
  Completer<void>? holdRecognise;

  /// Holds a `download` until completed with `null` (done) or an error.
  Completer<PlatformException?>? holdDownload;

  String? take;

  static const _names = {
    'en-US': ('English (United States)', 'English'),
    'ru-RU': ('Russian (Russia)', 'Russian'),
    'de-DE': ('German (Germany)', 'German'),
  };

  Map<String, Object?> described(String lang) => {
        'lang': lang,
        'name': _names[lang]?.$1 ?? lang,
        'language': _names[lang]?.$2 ?? lang,
        'model': models[lang] ?? 'ready',
      };

  List<String> get methods => [for (final c in calls) c.method];

  Iterable<MethodCall> named(String m) => calls.where((c) => c.method == m);

  Future<Object?> handle(MethodCall c) async {
    calls.add(c);
    final a = (c.arguments as Map?) ?? const {};
    switch (c.method) {
      case 'permission':
        return 'granted';
      case 'canTranscribe':
        return true;
      case 'start':
        final p = take = a['path'] as String;
        File(p).writeAsBytesSync([0, 0, 0, 0x14, ...'ftypM4A '.codeUnits, 0, 0, 0, 0, ...'M4A '.codeUnits]);
        return null;
      case 'stop':
        return {
          'durationMs': 2400,
          'levels': [for (var i = 0; i < 48; i++) (i % 12) / 11],
          'transcript': ?stopWords,
        };
      case 'languages':
        return [for (final l in ['de-DE', 'ru-RU', 'en-US']) described(l)];
      case 'relisten':
        return described(a['lang'] as String);
      case 'recognise':
        await holdRecognise?.future;
        final lang = a['lang'] as String;
        final d = described(lang);
        return {
          ...d,
          if (d['model'] == 'ready' && heard[lang] != null)
            'transcript': {'text': heard[lang], 'lang': lang, 'confidence': 0.9},
        };
      case 'download':
        final e = await holdDownload?.future;
        if (e != null) throw e;
        models[a['lang'] as String] = 'ready';
        return true;
      default:
        return null;
    }
  }

  /// The Runner calls the window.
  Future<void> tell(WidgetTester t, String method, Map<String, Object?> args) async {
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        _channel.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> listening(WidgetTester t, String lang) => tell(t, 'listening', described(lang));

  Future<void> words(WidgetTester t, String text, String lang, {bool settled = true}) =>
      tell(t, 'transcript', {'text': text, 'settled': settled, 'confidence': 0.9, 'lang': lang});
}

late Directory _tmp;
late _Phone _phone;

final _amira = contact('Amira Haddad', 61, trust: 3);

Finder _key(String k) => find.byKey(Key(k));

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<FakeDaemon> _chat(WidgetTester t, String lang) async {
  final d = FakeDaemon(contacts: [_amira, ...demoContacts()], history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
      model: m, appearance: Appearance(lang: LangChoice.values.byName(lang)), home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(_key('contact-${_amira.label}'));
  await t.pumpAndSettle();
  return d;
}

/// Hold the microphone, then slide up: recording hands-free.
Future<void> _recordLocked(WidgetTester t) async {
  final g = await t.startGesture(t.getCenter(_key('composer-mic')));
  await _settle(t);
  await g.moveBy(const Offset(0, -100));
  await t.pump();
  await g.up();
  await _settle(t);
}

String _mark(WidgetTester t) => t.widget<Text>(_key('voice-lang-mark')).data!;

String _words(WidgetTester t) => t.widget<Text>(_key('voice-words-text')).textSpan!.toPlainText();

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('voice-lang-');
    _phone = _Phone();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, _phone.handle);
    final notes = ChannelVoiceNotes();
    VoiceNotes.instance = notes;
    VoiceFolder.instance = VoiceFolder('${_tmp.path}/voice');
    PhoneComposerExtras.voice = notes;
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    PhoneComposerExtras.voice = null;
    _tmp.deleteSync(recursive: true);
  });

  void flag(bool on) => VoiceFolder.instance!.voiceText = on;

  testWidgets('off: the recorder is called exactly as before, and nothing of the language appears or is asked',
      (t) async {
    await _chat(t, 'en');
    await _recordLocked(t);
    final start = _phone.named('start').single.arguments as Map;
    expect(start.keys, ['path'], reason: 'the call of before, byte for byte: no language, no chat');
    // Even if a phone said something about languages, the window shows nothing and asks nothing
    await _phone.listening(t, 'ru-RU');
    await _phone.tell(t, 'download', {'lang': 'ru-RU', 'progress': 0.5});
    expect(_key('voice-words'), findsNothing);
    expect(_key('voice-lang-chip'), findsNothing);
    await t.tap(_key('voice-stop'));
    await _settle(t);
    expect(_key('voice-lang-chip'), findsNothing);
    expect(_phone.methods, isNot(contains('canTranscribe')));
    for (final m in ['languages', 'relisten', 'recognise', 'download']) {
      expect(_phone.methods, isNot(contains(m)), reason: m);
    }
  });

  for (final (lang, l) in [('en', l10nFor('en')), ('ru', l10nFor('ru'))]) {
    group(lang, () {
      testWidgets('the chip shows the language; a pick while recording hears the rest in it and the whole take again',
          (t) async {
        flag(true);
        final d = await _chat(t, lang);
        await _recordLocked(t);
        final start = _phone.named('start').single.arguments as Map;
        expect(start['listen'], lang, reason: "the app's language, after the chat's and the keyboard's");
        expect(start['chat'], _amira.linkId, reason: "the phone starts in this chat's last language");
        await _phone.listening(t, 'en-US');
        await _phone.words(t, 'Free yet', 'en-US');
        expect(_mark(t), 'EN');
        final semantics = t.ensureSemantics();
        expect(find.bySemanticsLabel(l.voiceLangChipLabel('English (United States)')), findsOneWidget);
        semantics.dispose();
        await t.tap(_key('voice-lang-chip'));
        await t.pumpAndSettle();
        expect(_phone.named('languages').single.arguments, {'ui': lang});
        expect(find.text(l.voiceLangTitle), findsOneWidget);
        expect(find.text('Russian (Russia)'), findsOneWidget);
        await t.tap(_key('voice-lang-ru-RU'));
        await t.pumpAndSettle();
        expect(_phone.named('relisten').single.arguments, {'lang': 'ru-RU'});
        expect(_mark(t), 'RU');
        expect(find.textContaining('Free yet', findRichText: true), findsNothing,
            reason: 'the words heard in the wrong language go');
        await _phone.words(t, 'vstretimsya', 'ru-RU');
        expect(_words(t).trim(), 'vstretimsya');
        await t.tap(_key('voice-send'));
        await _settle(t);
        await t.pumpAndSettle();
        final again = _phone.named('recognise').single.arguments as Map;
        expect(again['path'], _phone.take, reason: 'the whole take, from its file');
        expect(again['lang'], 'ru-RU');
        expect(again['chat'], _amira.linkId);
        final id = d.described.single.$1;
        expect(d.describedTranscripts[id]?.text, _phone.heard['ru-RU']);
        expect(d.describedTranscripts[id]?.lang, 'ru-RU');
      });

      testWidgets('stopped: a pick hears the take again from its file and its words replace the old ones', (t) async {
        flag(true);
        final d = await _chat(t, lang);
        await _recordLocked(t);
        await _phone.listening(t, 'en-US');
        await _phone.words(t, 'Free yet', 'en-US');
        await t.tap(_key('voice-stop'));
        await _settle(t);
        final take = _phone.take!;
        final bytes = File(take).readAsBytesSync();
        expect(_words(t), 'Free yet');
        expect(_mark(t), 'EN', reason: 'the chip stays once stopped');
        _phone.holdRecognise = Completer();
        await t.tap(_key('voice-lang-chip'));
        await t.pumpAndSettle();
        await t.tap(_key('voice-lang-ru-RU'));
        await _settle(t);
        expect(_key('voice-lang-hearing'), findsOneWidget);
        expect(find.text(l.voiceLangHearing('RU')), findsOneWidget,
            reason: 'the name the phone gives comes with its answer; until then the mark');
        expect(find.textContaining('Free yet', findRichText: true), findsNothing);
        _phone.holdRecognise!.complete();
        await _settle(t);
        final again = _phone.named('recognise').single.arguments as Map;
        expect(again, {'path': take, 'lang': 'ru-RU', 'chat': _amira.linkId, 'ui': lang});
        expect(_words(t), _phone.heard['ru-RU'], reason: 'the new words replace the old ones');
        expect(_key('voice-lang-hearing'), findsNothing);
        expect(_mark(t), 'RU');
        expect(File(take).readAsBytesSync(), bytes, reason: 'the voice file itself never changes');
        expect(_phone.methods, isNot(contains('relisten')), reason: 'a stopped take is not listened to');
        await t.tap(_key('voice-send'));
        await _settle(t);
        await t.pumpAndSettle();
        final id = d.described.single.$1;
        expect(d.describedTranscripts[id]?.text, _phone.heard['ru-RU']);
        expect(d.describedTranscripts[id]?.lang, 'ru-RU');
      });

      testWidgets('a language not on the phone: one button; nothing downloads without its tap; progress, then words',
          (t) async {
        flag(true);
        _phone.models['ru-RU'] = 'download';
        await _chat(t, lang);
        await _recordLocked(t);
        await _phone.listening(t, 'ru-RU');
        expect(_mark(t), 'RU');
        expect(find.text(l.voiceLangMissing('Russian')), findsOneWidget);
        expect(find.text(l.voiceLangGet('Russian')), findsOneWidget);
        // Negative: time passes, the strip is redrawn, the language is said again: still no download
        await t.pump(const Duration(seconds: 5));
        await _phone.listening(t, 'ru-RU');
        expect(_phone.methods, isNot(contains('download')), reason: 'nothing is fetched without the tap');
        _phone.holdDownload = Completer();
        await t.tap(_key('voice-lang-get'));
        await _settle(t);
        expect(_phone.named('download').single.arguments, {'lang': 'ru-RU'});
        await _phone.tell(t, 'download', {'lang': 'ru-RU', 'progress': 0.45});
        expect(find.text(l.voiceLangGetting('Russian', 45)), findsOneWidget);
        final bar = find.descendant(of: _key('voice-lang-progress'), matching: find.byType(LinearProgressIndicator));
        expect(t.widget<LinearProgressIndicator>(bar).value, 0.45);
        expect(_key('voice-lang-get'), findsNothing, reason: 'one download at a time');
        _phone.holdDownload!.complete(null);
        await _settle(t);
        expect(_key('voice-lang-progress'), findsNothing);
        expect(_phone.named('relisten').single.arguments, {'lang': 'ru-RU'}, reason: 'live words once it is in');
        await _phone.words(t, 'vstretimsya', 'ru-RU');
        expect(_words(t).trim(), 'vstretimsya');
        // The take began without words: once stopped, the whole of it is heard from its file
        await t.tap(_key('voice-stop'));
        await _settle(t);
        expect((_phone.named('recognise').single.arguments as Map)['lang'], 'ru-RU');
        expect(_words(t), _phone.heard['ru-RU']);
        expect(_phone.named('download'), hasLength(1));
      });

      testWidgets('a failed download says what to do, and Try again fetches again', (t) async {
        flag(true);
        _phone.models['de-DE'] = 'download';
        await _chat(t, lang);
        await _recordLocked(t);
        await _phone.listening(t, 'en-US');
        await t.tap(_key('voice-stop'));
        await _settle(t);
        // A language not on the phone, picked once stopped: the take is not heard; the strip offers to get it
        await t.tap(_key('voice-lang-chip'));
        await t.pumpAndSettle();
        expect(find.text(l.voiceLangNotOnPhone), findsOneWidget, reason: 'the list says which ones need a download');
        await t.tap(_key('voice-lang-de-DE'));
        await _settle(t);
        expect(find.text(l.voiceLangGet('German')), findsOneWidget);
        expect(_phone.methods, isNot(contains('download')));
        _phone.holdDownload = Completer()
          ..complete(PlatformException(code: 'download_failed', message: 'network'));
        await t.tap(_key('voice-lang-get'));
        await _settle(t);
        expect(find.text(l.voiceLangFailedNetwork('German')), findsOneWidget);
        _phone.holdDownload = Completer()..complete(PlatformException(code: 'download_failed', message: 'space'));
        await t.tap(_key('voice-lang-retry'));
        await _settle(t);
        expect(_phone.named('download'), hasLength(2));
        expect(find.text(l.voiceLangFailedSpace('German')), findsOneWidget);
        _phone.holdDownload = null;
        await t.tap(_key('voice-lang-retry'));
        await _settle(t);
        expect(_phone.named('download'), hasLength(3));
        expect(_key('voice-lang-failed'), findsNothing);
        expect(_phone.named('recognise').last.arguments, containsPair('lang', 'de-DE'),
            reason: 'once in, the stopped take is heard again in it');
      });

      testWidgets('iOS 17–25: a language only Settings can add says where, with no download button', (t) async {
        flag(true);
        _phone.models['ru-RU'] = 'settings';
        await _chat(t, lang);
        await _recordLocked(t);
        await _phone.listening(t, 'ru-RU');
        expect(find.text(l.voiceLangSettings('Russian')), findsOneWidget);
        expect(_key('voice-lang-get'), findsNothing);
        expect(_phone.methods, isNot(contains('download')));
      });
    });
  }
}

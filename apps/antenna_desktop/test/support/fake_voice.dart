// SPDX-License-Identifier: AGPL-3.0-only
// The iPhone's recorder and player for widget tests (lib/host/voice_notes.dart): records nothing, plays nothing, and
// says what it was asked.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/voice_notes.dart';

final class FakeVoiceNotes implements VoiceNotes {
  MicPermission perm = MicPermission.granted;
  final calls = <String>[];

  /// What [stop] reports.
  int takeMs = 2400;
  List<double> takeLevels = [for (var i = 0; i < 48; i++) (i % 12) / 11];

  /// The file [start] wrote.
  String? recording;

  /// The phone recognises speech on the device (D-223).
  bool transcribes = true;

  /// The language [start] was asked to listen in; `null`: it was not.
  String? listenedIn;

  /// The chat [start] named for its language memory.
  String? listenedChat;

  /// What [languages] lists.
  List<VoiceLanguage> langs = const [];
  final _listening = StreamController<VoiceLanguage>.broadcast();
  final _downloads = StreamController<VoiceDownloadProgress>.broadcast();

  /// The phone says which language a take listens in.
  void listen(VoiceLanguage l) => _listening.add(l);

  @override
  Stream<VoiceLanguage> get listening => _listening.stream;

  @override
  Stream<VoiceDownloadProgress> get downloads => _downloads.stream;

  @override
  Future<List<VoiceLanguage>> languages({String? ui}) async {
    calls.add('languages');
    return langs;
  }

  @override
  Future<VoiceLanguage?> relisten(String lang) async {
    calls.add('relisten $lang');
    return VoiceLanguage(tag: lang, model: VoiceModel.ready);
  }

  @override
  Future<VoiceRecognised?> recognise(String path, String lang, {String? chat, String? ui}) async {
    calls.add('recognise $lang');
    return VoiceRecognised(VoiceLanguage(tag: lang, model: VoiceModel.ready), null);
  }

  @override
  Future<void> download(String lang) async => calls.add('download $lang');

  /// What [stop] reports as the settled words, when it listened.
  VoiceTranscript? takeTranscript;
  final _words = StreamController<VoiceWords>.broadcast();

  /// The recogniser hears [text].
  void hear(String text, {bool settled = true, double confidence = 0.9, String lang = 'en-US'}) =>
      _words.add(VoiceWords(text: text, settled: settled, confidence: confidence, lang: lang));

  @override
  Future<bool> canTranscribe() async => transcribes;

  @override
  Stream<VoiceWords> get words => _words.stream;
  final _levels = StreamController<double>.broadcast();
  final _playback = StreamController<VoicePlayerState>.broadcast();

  void level(double v) => _levels.add(v);

  void emit(VoicePlayerState s) => _playback.add(s);

  @override
  Future<MicPermission> permission() async => perm;

  @override
  Future<bool> requestPermission() async {
    calls.add('request');
    perm = MicPermission.granted;
    return true;
  }

  @override
  Future<void> openSettings() async => calls.add('settings');

  @override
  Future<void> start(String path, {String? listenIn, String? chat}) async {
    calls.add(listenIn == null ? 'start' : 'start listen $listenIn');
    listenedIn = listenIn;
    listenedChat = chat;
    recording = path;
    // An MPEG-4 audio file's first box, so the fake daemon has bytes to read
    File(path).writeAsBytesSync([0, 0, 0, 0x14, ...'ftypM4A '.codeUnits, 0, 0, 0, 0, ...'M4A '.codeUnits]);
  }

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Future<VoiceTake> stop() async {
    calls.add('stop');
    return VoiceTake(durationMs: takeMs, levels: takeLevels, transcript: listenedIn == null ? null : takeTranscript);
  }

  @override
  Future<void> cancel() async {
    calls.add('cancel');
    final p = recording;
    if (p != null && File(p).existsSync()) File(p).deleteSync();
  }

  @override
  Future<void> play(String path, {required String id, double rate = 1, int fromMs = 0}) async {
    calls.add('play $id $rate');
    emit(VoicePlayerState(id: id, positionMs: 0, durationMs: takeMs, playing: true));
  }

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> resume() async => calls.add('resume');

  @override
  Future<void> seek(int ms) async => calls.add('seek $ms');

  @override
  Future<void> setRate(double rate) async => calls.add('rate $rate');

  @override
  Future<void> stopPlaying() async => calls.add('stopPlaying');

  @override
  Stream<VoicePlayerState> get playback => _playback.stream;

  /// `takeAudio` refuses (a call is on).
  bool audioBusy = false;

  @override
  Future<void> takeAudio() async {
    calls.add('takeAudio');
    if (audioBusy) throw Exception('busy');
  }

  @override
  Future<void> releaseAudio() async => calls.add('releaseAudio');
}

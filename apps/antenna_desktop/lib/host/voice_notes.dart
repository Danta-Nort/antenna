// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages on the iPhone (D-165 as built): recording and playing with iOS's own audio stack over the
// `antenna/voice` channel (ios/Runner/AntennaVoice.swift). The window draws everything; the Runner only records,
// plays and reports.
//
// - `permission` → `granted` | `denied` | `undetermined`; `requestPermission` → bool: the microphone, asked on first
//   use with the Info.plist line; `openSettings`: the app's page in Settings, after a no.
// - `start {path}`: AVAudioRecorder writes AAC (MPEG-4 audio, `.m4a`), mono, 24 kHz, 32 kbit/s, into [path]; the
//   loudness comes back about 20 times a second as `level {value: 0…1}` calls.
// - `stop` → `{durationMs, levels: [0…1, …]}`: the file is complete; every loudness sample of the take, which the
//   window turns into the waveform it sends (`state/voice.dart`). `cancel`: stops and deletes the file.
// - The words while recording (D-223, experimental, Settings › Experimental › "Voice message text", off by default):
//   `canTranscribe` → bool, whether this phone recognises speech on the device (the shared AntennaEar package; never a
//   server). `start {path, listen: "<BCP 47>"}` also listens: `transcript {text, settled, confidence, lang}` calls come
//   back, a settled phrase each time the recogniser settles one and the newest unsettled words in between; `stop` then
//   answers `transcript: {text, lang, confidence}` too, the settled words (it waits at most 2 s for the last ones).
//   Without `listen` the call is the one of before the flag, byte for byte, and nothing listens.
// - The language of the words (LIVE-TRANSCRIPT §4; calls an older Runner does not know degrade to "no language list"):
//   `start {…, listen, chat}` listens first in the language last used in that chat (kept on the phone), then the
//   keyboard's, the app's and the system's; `listening {lang, name, language, model}` says which one and whether its
//   model is on the phone (`ready`, `download`, `settings`, `unsupported`). `languages {ui}` → `[{lang, name, language,
//   model}]`; `relisten {lang}` switches the take being recorded to another language (the same map back);
//   `recognise {path, lang, chat, ui}` hears a stopped take again from its file, on the phone (the map and
//   `transcript?`); `download {lang}` fetches a language's model from Apple, only when the person taps "Get
//   <language>", with `download {lang, progress}` calls on the way; it fails as `download_failed` (`network`,
//   `space`, `other`) or `settings` (only a keyboard's dictation language in Settings brings it).
// - `play {path, id, rate, fromMs}`, `pause`, `resume`, `seek {ms}`, `setRate {rate}`, `stopPlaying`: AVAudioPlayer
//   with time-pitch kept at 1.5× and 2×; progress comes back as `playback {id, positionMs, durationMs, playing,
//   ended}` calls. Through the speaker, or the earpiece while the phone is at the ear (the proximity sensor); playing
//   on with the screen locked (the audio background mode); paused by a call or another app's audio, and by unplugged
//   headphones, as the system's players do.
// - `takeAudio`, `releaseAudio`: a video message played with sound (D-213; the window's own player) takes the audio
//   session the way a voice message being played does (other apps' audio pauses), and hands it back the same way.
// Muted under UI tests (`-UITestsMuted YES`, `STILLBYTE_TEST_MUTED=1`): nothing plays through a Mac's speakers.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The microphone's permission for this app.
enum MicPermission { granted, denied, undetermined }

/// A finished take: the file is complete at the path given to [VoiceNotes.start].
@immutable
final class VoiceTake {
  const VoiceTake({required this.durationMs, required this.levels, this.transcript});

  /// Its length.
  final int durationMs;

  /// Every loudness sample of the take, 0…1, about 20 a second.
  final List<double> levels;

  /// The settled words the phone heard while recording (D-223), when it listened and heard any.
  final VoiceTranscript? transcript;

  /// The same take without its words ("Send without text").
  VoiceTake withoutText() => VoiceTake(durationMs: durationMs, levels: levels);

  /// The same take with other words: heard again in another language (the language chip), or none.
  VoiceTake withTranscript(VoiceTranscript? t) => VoiceTake(durationMs: durationMs, levels: levels, transcript: t);
}

/// Where a language's on-device speech model is (D-223, LIVE-TRANSCRIPT §4).
enum VoiceModel {
  /// On the phone: the words can be heard now.
  ready,

  /// The system can fetch it, on the person's tap ("Get … for voice text").
  download,

  /// Only the system's Settings can add it (a keyboard with dictation, iOS 17–25).
  settings,

  /// Not recognised on this phone.
  unsupported;

  static VoiceModel parse(Object? v) => switch (v) {
        'ready' => ready,
        'download' => download,
        'settings' => settings,
        _ => unsupported,
      };
}

/// A language the phone can hear a voice message in: the take's own (`listening`), or one of the list.
@immutable
final class VoiceLanguage {
  const VoiceLanguage({required this.tag, required this.model, this.name = '', this.language = ''});

  /// BCP 47 (`ru-RU`).
  final String tag;
  final VoiceModel model;

  /// Its full name in the app's language (`Russian (Russia)`), and the language's alone (`Russian`); empty when the
  /// phone did not say.
  final String name;
  final String language;

  /// The language's own short mark for the chip: `RU`, `EN`.
  String get mark => tag.split(RegExp('[-_]')).first.toUpperCase();

  /// The language's name for a sentence, else its mark.
  String get shortName => language.isNotEmpty ? language : (name.isNotEmpty ? name : mark);

  /// Read from the channel's map; `null` without a language.
  static VoiceLanguage? fromMap(Object? m) {
    if (m is! Map) return null;
    final tag = m['lang'], name = m['name'], language = m['language'];
    if (tag is! String || tag.isEmpty) return null;
    return VoiceLanguage(
        tag: tag,
        model: VoiceModel.parse(m['model']),
        name: name is String ? name : '',
        language: language is String ? language : '');
  }

  @override
  String toString() => 'VoiceLanguage($tag, ${model.name})';
}

/// A stopped take heard again in [language] ([VoiceNotes.recognise]): its words, when its model was there and the
/// recogniser settled any.
@immutable
final class VoiceRecognised {
  const VoiceRecognised(this.language, this.transcript);
  final VoiceLanguage language;
  final VoiceTranscript? transcript;
}

/// Why fetching a language's model failed: what the person can do about it.
enum VoiceDownloadFailure {
  /// No network: Wi-Fi or mobile data.
  network,

  /// The phone is out of space.
  space,

  /// Only Settings can add the language (iOS 17–25).
  settings,

  /// Anything else: later.
  other,
}

/// [VoiceNotes.download] failed.
final class VoiceDownloadFailed implements Exception {
  const VoiceDownloadFailed(this.reason);
  final VoiceDownloadFailure reason;

  @override
  String toString() => 'VoiceDownloadFailed(${reason.name})';
}

/// How far a language's model has come: 0…1.
@immutable
final class VoiceDownloadProgress {
  const VoiceDownloadProgress(this.lang, this.progress);
  final String lang;
  final double progress;
}

/// The settled words of a take (D-223): what goes with the voice message when it is sent with text.
@immutable
final class VoiceTranscript {
  const VoiceTranscript({required this.text, required this.lang, this.confidence = 1});

  final String text;

  /// The language it was heard in, a BCP 47 tag (`ru-RU`).
  final String lang;

  /// The recogniser's confidence over the settled words, 0…1.
  final double confidence;

  /// Read from the channel's map; `null` when it holds no words.
  static VoiceTranscript? fromMap(Object? m) {
    if (m is! Map) return null;
    final text = m['text'], lang = m['lang'], c = m['confidence'];
    if (text is! String || lang is! String || text.trim().isEmpty) return null;
    return VoiceTranscript(text: text.trim(), lang: lang, confidence: c is num ? c.toDouble().clamp(0, 1) : 1);
  }

  @override
  String toString() => 'VoiceTranscript(${text.length} chars, $lang)';
}

/// Words heard while recording (D-223): a settled phrase, or the newest unsettled words (they replace the previous
/// unsettled ones).
@immutable
final class VoiceWords {
  const VoiceWords({required this.text, required this.settled, this.confidence = 1, this.lang = ''});

  final String text;
  final bool settled;

  /// 0…1; below 0.5 the words stay dimmed.
  final double confidence;
  final String lang;

  @override
  String toString() => 'VoiceWords(${text.length} chars, settled: $settled)';
}

/// What the player is doing.
@immutable
final class VoicePlayerState {
  const VoicePlayerState(
      {required this.id,
      required this.positionMs,
      required this.durationMs,
      required this.playing,
      this.ended = false});

  /// The file the caller named in [VoiceNotes.play].
  final String id;
  final int positionMs;
  final int durationMs;
  final bool playing;

  /// It played to the end (and stopped).
  final bool ended;
}

/// Records and plays voice messages with the platform's own audio stack.
abstract interface class VoiceNotes {
  /// Where the platform has it (the iPhone); `null` elsewhere: the composer shows no microphone, and a voice message
  /// is its file row.
  static VoiceNotes? instance;

  Future<MicPermission> permission();

  /// Asks the person (the system's dialog, once). True when allowed.
  Future<bool> requestPermission();

  /// Opens this app's page in the system's Settings (to allow the microphone after a no).
  Future<void> openSettings();

  /// Starts recording into [path] (its folder exists). [listenIn] (a BCP 47 tag, the app's language; only with the
  /// experimental flag on, D-223): also recognise the words on the device, in [chat]'s last language, else the
  /// keyboard's, else [listenIn] or the nearest the phone has.
  Future<void> start(String path, {String? listenIn, String? chat});

  /// The live loudness while recording, 0…1.
  Stream<double> get levels;

  /// Whether this phone recognises speech on the device (D-223). False where it cannot promise on-device recognition:
  /// then nothing listens.
  Future<bool> canTranscribe();

  /// The words heard while recording with [start]'s `listenIn`.
  Stream<VoiceWords> get words;

  /// The language a take listens in, once the phone has chosen it, and whether its model is there.
  Stream<VoiceLanguage> get listening;

  /// The languages the phone can hear words in, named in [ui]; empty where it cannot say (an older build).
  Future<List<VoiceLanguage>> languages({String? ui});

  /// The take being recorded listens in [lang] from now on; what the phone chose and whether its model is there.
  Future<VoiceLanguage?> relisten(String lang);

  /// The stopped take at [path] heard again in [lang] from its file, on the phone; the file never changes. [chat]
  /// remembers the language for that chat.
  Future<VoiceRecognised?> recognise(String path, String lang, {String? chat, String? ui});

  /// Fetches [lang]'s model from the system: only ever for the person's tap. Throws [VoiceDownloadFailed].
  Future<void> download(String lang);

  /// The progress of [download].
  Stream<VoiceDownloadProgress> get downloads;

  Future<VoiceTake> stop();

  /// Stops and deletes the file.
  Future<void> cancel();

  Future<void> play(String path, {required String id, double rate = 1, int fromMs = 0});

  Future<void> pause();

  Future<void> resume();

  Future<void> seek(int ms);

  Future<void> setRate(double rate);

  Future<void> stopPlaying();

  /// The player's progress and its stops (the end, a call, the headphones unplugged).
  Stream<VoicePlayerState> get playback;

  /// Something else of the app plays with sound now (a video message, D-213): the audio session as for a voice message
  /// being played (other apps' audio pauses). Throws while a call is on.
  Future<void> takeAudio();

  /// It stopped: the session goes back to the other apps, as after a voice message (unless one plays or records).
  Future<void> releaseAudio();
}

/// [VoiceNotes] over the `antenna/voice` channel.
final class ChannelVoiceNotes implements VoiceNotes {
  ChannelVoiceNotes([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/voice') {
    _ch.setMethodCallHandler(_onCall);
  }

  final MethodChannel _ch;
  final _levels = StreamController<double>.broadcast();
  final _playback = StreamController<VoicePlayerState>.broadcast();
  final _words = StreamController<VoiceWords>.broadcast();
  final _listening = StreamController<VoiceLanguage>.broadcast();
  final _downloads = StreamController<VoiceDownloadProgress>.broadcast();

  Future<Object?> _onCall(MethodCall call) async {
    final a = call.arguments;
    if (a is! Map) return null;
    switch (call.method) {
      case 'level':
        final v = a['value'];
        if (v is num) _levels.add(v.toDouble().clamp(0, 1));
      case 'transcript':
        final text = a['text'], c = a['confidence'], lang = a['lang'];
        if (text is String) {
          _words.add(VoiceWords(
              text: text,
              settled: a['settled'] == true,
              confidence: c is num ? c.toDouble().clamp(0, 1) : 1,
              lang: lang is String ? lang : ''));
        }
      case 'listening':
        final l = VoiceLanguage.fromMap(a);
        if (l != null) _listening.add(l);
      case 'download':
        final lang = a['lang'], p = a['progress'];
        if (lang is String && p is num) _downloads.add(VoiceDownloadProgress(lang, p.toDouble().clamp(0, 1)));
      case 'playback':
        final id = a['id'], pos = a['positionMs'], dur = a['durationMs'];
        if (id is String && pos is num && dur is num) {
          _playback.add(VoicePlayerState(
              id: id,
              positionMs: pos.toInt(),
              durationMs: dur.toInt(),
              playing: a['playing'] == true,
              ended: a['ended'] == true));
        }
    }
    return null;
  }

  @override
  Future<MicPermission> permission() async => switch (await _ch.invokeMethod<String>('permission')) {
        'granted' => MicPermission.granted,
        'denied' => MicPermission.denied,
        _ => MicPermission.undetermined,
      };

  @override
  Future<bool> requestPermission() async => await _ch.invokeMethod<bool>('requestPermission') ?? false;

  @override
  Future<void> openSettings() => _ch.invokeMethod<void>('openSettings');

  @override
  Future<void> start(String path, {String? listenIn, String? chat}) =>
      // Without the flag: exactly the call of before (D-223 step 5)
      _ch.invokeMethod<void>('start', {'path': path, 'listen': ?listenIn, 'chat': ?chat});

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Future<bool> canTranscribe() async {
    try {
      return await _ch.invokeMethod<bool>('canTranscribe') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Stream<VoiceWords> get words => _words.stream;

  @override
  Stream<VoiceLanguage> get listening => _listening.stream;

  @override
  Stream<VoiceDownloadProgress> get downloads => _downloads.stream;

  @override
  Future<List<VoiceLanguage>> languages({String? ui}) async {
    try {
      final r = await _ch.invokeMethod<List<Object?>>('languages', {'ui': ?ui});
      return [for (final m in r ?? const []) ?VoiceLanguage.fromMap(m)];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  @override
  Future<VoiceLanguage?> relisten(String lang) async =>
      VoiceLanguage.fromMap(await _ch.invokeMethod<Map<Object?, Object?>>('relisten', {'lang': lang}));

  @override
  Future<VoiceRecognised?> recognise(String path, String lang, {String? chat, String? ui}) async {
    final r = await _ch.invokeMethod<Map<Object?, Object?>>(
        'recognise', {'path': path, 'lang': lang, 'chat': ?chat, 'ui': ?ui});
    final l = VoiceLanguage.fromMap(r);
    if (r == null || l == null) return null;
    return VoiceRecognised(l, VoiceTranscript.fromMap(r['transcript']));
  }

  @override
  Future<void> download(String lang) async {
    try {
      await _ch.invokeMethod<Object?>('download', {'lang': lang});
    } on PlatformException catch (e) {
      throw VoiceDownloadFailed(switch ((e.code, e.message)) {
        ('settings', _) => VoiceDownloadFailure.settings,
        (_, 'network') => VoiceDownloadFailure.network,
        (_, 'space') => VoiceDownloadFailure.space,
        _ => VoiceDownloadFailure.other,
      });
    } on MissingPluginException {
      throw const VoiceDownloadFailed(VoiceDownloadFailure.other);
    }
  }

  @override
  Future<VoiceTake> stop() async {
    final r = await _ch.invokeMethod<Map<Object?, Object?>>('stop') ?? const {};
    final levels = r['levels'];
    return VoiceTake(
      durationMs: (r['durationMs'] as num?)?.toInt() ?? 0,
      levels: levels is List ? [for (final v in levels) if (v is num) v.toDouble().clamp(0, 1)] : const [],
      transcript: VoiceTranscript.fromMap(r['transcript']),
    );
  }

  @override
  Future<void> cancel() => _ch.invokeMethod<void>('cancel');

  @override
  Future<void> play(String path, {required String id, double rate = 1, int fromMs = 0}) =>
      _ch.invokeMethod<void>('play', {'path': path, 'id': id, 'rate': rate, 'fromMs': fromMs});

  @override
  Future<void> pause() => _ch.invokeMethod<void>('pause');

  @override
  Future<void> resume() => _ch.invokeMethod<void>('resume');

  @override
  Future<void> seek(int ms) => _ch.invokeMethod<void>('seek', {'ms': ms});

  @override
  Future<void> setRate(double rate) => _ch.invokeMethod<void>('setRate', {'rate': rate});

  @override
  Future<void> stopPlaying() => _ch.invokeMethod<void>('stopPlaying');

  @override
  Stream<VoicePlayerState> get playback => _playback.stream;

  @override
  Future<void> takeAudio() => _ch.invokeMethod<void>('takeAudio');

  @override
  Future<void> releaseAudio() => _ch.invokeMethod<void>('releaseAudio');
}

/// The app's folder of voice messages, in Application Support (never tmp or Caches, which iOS empties): a take is
/// recorded into a folder of its own under `rec/` with the name the contact will see; once the daemon has it (its
/// `share_file` reply) it moves to `sent/<key>.m4a`, and its length and waveform go to `meta/<key>.json`, apart from the
/// sound, so this side's own bubble keeps both even when the sound is gone. The key is the offer's message ID: the one
/// the conversation knows after a restart too (a sent file's card is rebuilt from its history line, D-165 as built).
/// Only paths relative to [root] are kept; [root] is found again at every start, so a container that moved (an update,
/// the app group's container) still finds them. A video this side sent from the gallery or the files is kept here too
/// ([keepSentVideo]), so its bubble stays a video after the picked copy is gone.
final class VoiceFolder {
  VoiceFolder(String root) : root = root.endsWith('/') && root.length > 1 ? root.substring(0, root.length - 1) : root;

  /// The phone's folder (set at the start; `null` where voice messages are not recorded).
  static VoiceFolder? instance;

  final String root;

  static final _id = RegExp(r'^[0-9a-f]{8,128}$');

  /// A file ID (16 bytes): the key of builds before the message ID was.
  static final _fileId = RegExp(r'^[0-9a-f]{32}$');
  static final _rand = math.Random.secure();

  /// A new path for a take named [name], in a folder of its own (created).
  String newTake(String name) {
    final folder = List.generate(8, (_) => _rand.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final dir = Directory('$root/rec/$folder')..createSync(recursive: true);
    return '${dir.path}/$name';
  }

  /// Keep the take at [path] as the sent voice message [key] (its offer's message ID), with its length and waveform;
  /// returns where the sound is now, or `null` when it could not be moved (the length and waveform are kept anyway).
  /// A video message (D-213, `.mp4`) is kept the same way, as `sent/<key>.mp4`, with its length and no waveform.
  String? keepSent(String path, String key,
      {required int durationMs, required List<int> waveform, VoiceTranscript? transcript}) {
    if (!_id.hasMatch(key)) return null;
    _writeMeta(key, durationMs, waveform, transcript);
    if (!path.startsWith('$root/rec/')) return null;
    try {
      final dest = Directory('$root/sent')..createSync(recursive: true);
      final to = '${dest.path}/$key.${_extOf(path)}';
      File(path).renameSync(to);
      _dropFolder(path);
      return to;
    } on FileSystemException {
      return null;
    }
  }

  /// Keep only the length and waveform of this side's own voice message [key] (a note's ID, D-218): the sound is the
  /// daemon's copy.
  void keepInfo(String key, {required int durationMs, required List<int> waveform}) {
    if (_id.hasMatch(key)) _writeMeta(key, durationMs, waveform);
  }

  void _writeMeta(String key, int durationMs, List<int> waveform, [VoiceTranscript? transcript]) {
    if (transcript != null) {
      _text[key] = transcript;
    } else {
      _text.remove(key);
    }
    try {
      final dir = Directory('$root/meta')..createSync(recursive: true);
      File('${dir.path}/$key.json').writeAsStringSync(jsonEncode({
        'duration_ms': durationMs,
        'waveform': waveform,
        if (transcript != null) 'transcript': {'text': transcript.text, 'lang': transcript.lang},
      }));
      _info[key] = (durationMs, waveform);
    } on FileSystemException {
      _info[key] = (durationMs, waveform);
    }
  }

  final Map<String, VoiceTranscript> _text = {};

  /// The words this side sent with its own voice message [key] (D-223), or `null`: kept beside its length and
  /// waveform, in the app's own folder, and gone with them.
  VoiceTranscript? sentTranscript(String key) {
    if (!_id.hasMatch(key)) return null;
    final known = _text[key];
    if (known != null) return known;
    try {
      final j = jsonDecode(File('$root/meta/$key.json').readAsStringSync());
      if (j is! Map) return null;
      final t = VoiceTranscript.fromMap(j['transcript']);
      if (t != null) _text[key] = t;
      return t;
    } on Object {
      return null;
    }
  }

  /// Settings › Experimental › "Voice message text" (D-223): off by default; the phone's own choice, kept here.
  bool get voiceText {
    try {
      return File('$root/voice-text').readAsStringSync().trim() == 'on';
    } on FileSystemException {
      return false;
    }
  }

  set voiceText(bool on) {
    try {
      Directory(root).createSync(recursive: true);
      File('$root/voice-text').writeAsStringSync(on ? 'on' : 'off');
    } on FileSystemException catch (e) {
      debugPrint('voice: text setting: ${e.osError?.message ?? e.message}');
    }
  }

  /// Where this side's own sent voice message [key] is ([ext] `mp4`: a video message), or `null` (deleted, or never
  /// kept here).
  String? sentPath(String key, {String ext = 'm4a'}) {
    if (!_id.hasMatch(key)) return null;
    final p = '$root/sent/$key.$ext';
    return File(p).existsSync() ? p : null;
  }

  static String _extOf(String path) => path.toLowerCase().endsWith('.mp4') ? 'mp4' : 'm4a';

  /// The extensions a sent video is kept under, its own when it has one of them.
  static const _videoExts = ['mov', 'mp4', 'm4v'];

  /// Keep the video at [path] that this side sent (a photo library's or a file's, not a video message) as
  /// `sent/<key>.<ext>` ([key]: the offer's message ID, or a group file's ID), so its bubble keeps its first frame, its
  /// length and Play once the picked copy is gone and after a restart (the owner's report of 2026-12-04: a video from
  /// the gallery showed as a file). [move]: [path] is the app's own copy, about to be deleted, so it moves; a file of
  /// the person's is copied. Returns the kept path, or `null`.
  Future<String?> keepSentVideo(String path, String key, {bool move = false}) async {
    if (!_id.hasMatch(key)) return null;
    final dot = path.lastIndexOf('.');
    final own = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
    final ext = _videoExts.contains(own) ? own : 'mov';
    try {
      final dest = Directory('$root/sent');
      await dest.create(recursive: true);
      final to = '${dest.path}/$key.$ext';
      if (await File(to).exists()) return to;
      final from = File(path);
      if (move) {
        try {
          await from.rename(to);
          return to;
        } on FileSystemException {
          // Another volume: copied below, deleted by its owner
        }
      }
      // Copied beside, then renamed: a half copy is never taken for the video
      await from.copy('$to.part');
      await File('$to.part').rename(to);
      return to;
    } on FileSystemException catch (e) {
      debugPrint('voice: sent video not kept: ${e.osError?.message ?? e.message}');
      return null;
    }
  }

  /// This side's own sent video [key], kept by [keepSentVideo] (or a video message's take), or `null`.
  String? sentVideoPath(String key) {
    if (!_id.hasMatch(key)) return null;
    for (final ext in _videoExts) {
      final p = '$root/sent/$key.$ext';
      if (File(p).existsSync()) return p;
    }
    return null;
  }

  /// Forget this side's own sent message [key], deleted for everyone or for this device: its sound or video, length,
  /// waveform and words (`sent/` and `meta/` only, never a received file).
  void dropSent(String key) {
    if (!_id.hasMatch(key)) return;
    _info.remove(key);
    _text.remove(key);
    for (final f in ['sent/$key.m4a', for (final e in _videoExts) 'sent/$key.$e', 'meta/$key.json']) {
      try {
        File('$root/$f').deleteSync();
      } on FileSystemException {
        // Never kept, or already gone
      }
    }
  }

  /// What the input bar's button records, as the person last chose it (`video`: video messages, D-213), kept for the
  /// whole app as Telegram does.
  bool get recordsVideo {
    try {
      return File('$root/record-mode').readAsStringSync().trim() == 'video';
    } on FileSystemException {
      return false;
    }
  }

  set recordsVideo(bool on) {
    try {
      Directory(root).createSync(recursive: true);
      File('$root/record-mode').writeAsStringSync(on ? 'video' : 'voice');
    } on FileSystemException catch (e) {
      debugPrint('voice: record mode: ${e.osError?.message ?? e.message}');
    }
  }

  final Map<String, (int, List<int>)> _info = {};

  /// The length and waveform of this side's own sent voice message [key], or `null`. A miss is not remembered: the
  /// record may be written a moment later (the daemon's `file` event can come before the send's reply).
  (int, List<int>)? sentInfo(String key) {
    if (!_id.hasMatch(key)) return null;
    final known = _info[key];
    if (known != null) return known;
    for (final p in ['$root/meta/$key.json', '$root/sent/$key.json']) {
      try {
        final j = jsonDecode(File(p).readAsStringSync());
        if (j is! Map || j['duration_ms'] is! int || j['waveform'] is! List) continue;
        final v = (j['duration_ms'] as int, [for (final w in j['waveform'] as List) if (w is int) w.clamp(0, 255)]);
        return _info[key] = v;
      } on Object {
        continue;
      }
    }
    return null;
  }

  /// A voice message an earlier build kept under its file ID (`sent/<file id>.m4a` and `.json`), found by the size
  /// the history line gives for [key]'s offer, moves to [key]. Sizes of recordings differ; one that matches two old
  /// takes is left alone. Returns whether one moved.
  bool adoptLegacy(String key, int size) {
    if (!_id.hasMatch(key) || _fileId.hasMatch(key) || sentInfo(key) != null) return false;
    final dir = Directory('$root/sent');
    try {
      if (!dir.existsSync()) return false;
      final matches = [
        for (final e in dir.listSync())
          if (e is File && e.path.endsWith('.m4a'))
            if (_fileId.hasMatch(e.uri.pathSegments.last.replaceAll('.m4a', '')) && e.lengthSync() == size) e,
      ];
      if (matches.length != 1) return false;
      final old = matches.single.path.substring(0, matches.single.path.length - 4);
      final info = sentInfo(old.split('/').last);
      matches.single.renameSync('${dir.path}/$key.m4a');
      if (info != null) {
        _writeMeta(key, info.$1, info.$2);
        File('$old.json').deleteSync();
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Bring the voice messages of an older folder ([from], beside the core's data in the app group's container) here,
  /// once at the start. Nothing is overwritten.
  void adoptFolder(String from) {
    final old = from.endsWith('/') ? from.substring(0, from.length - 1) : from;
    if (old == root) return;
    try {
      final sent = Directory('$old/sent');
      if (!sent.existsSync()) return;
      final dest = Directory('$root/sent')..createSync(recursive: true);
      for (final e in sent.listSync()) {
        if (e is! File) continue;
        final to = '${dest.path}/${e.uri.pathSegments.last}';
        if (File(to).existsSync()) continue;
        try {
          e.renameSync(to);
        } on FileSystemException {
          // Another volume: copy, then delete
          e
            ..copySync(to)
            ..deleteSync();
        }
      }
    } on FileSystemException catch (e) {
      debugPrint('voice: older folder: ${e.osError?.message ?? e.message}');
    }
  }

  /// Delete a take that will not be sent, with its folder.
  void discard(String path) {
    if (!path.startsWith('$root/rec/')) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } on FileSystemException {
      // Gone already
    }
    _dropFolder(path);
  }

  void _dropFolder(String path) {
    try {
      final dir = File(path).parent;
      if (dir.path.startsWith('$root/rec/') && dir.listSync().isEmpty) dir.deleteSync();
    } on FileSystemException {
      // Left for the next start
    }
  }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages (D-165 as built): a recording is an ordinary file offer, MPEG-4 audio (AAC, mono), described to the
// contact by its length and a waveform of [waveformSamples] loudness numbers (`media-voice/0`, PROTOCOL §27.3), so its
// bubble shows both before the sound arrives. A received one plays only from the saved, checked file, from a contact at
// level 3 or above or a person kept Normal or closer (the gate of `camera_media.dart`; the node saves a person's voice
// messages by itself, like their photos), with the phone's own decoder; one from anyone else is its file row. Pure rules here, and the one player every bubble shares ([VoicePlayback]).

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../host/voice_notes.dart';
import '../protocol/x_control.dart';
import 'camera_media.dart';

/// The type the file check names a voice message (`antenna_files`, the `M4A ` brand).
const voiceMime = 'audio/mp4';

/// Loudness samples the waveform of a sent voice message has (the protocol allows up to 128).
const waveformSamples = 64;

/// A take shorter than this is dropped, as a tap on the microphone is not a message.
const minVoiceMs = 600;

/// The player's name for the take being listened to before it is sent.
const voiceDraftId = 'voice-draft';

/// The player's speeds, in the order the bubble's button steps through them.
const voiceRates = [1.0, 1.5, 2.0];

final _voiceName = RegExp(r'\.m4a$', caseSensitive: false);

/// [f] is a voice message: a received file by this device's check (or, before the check, by the contact's description
/// with a waveform), a sent one by its type or its name.
bool isVoiceNote(FileInfo f) {
  // What the core's record of a sent file says it is (D-222)
  if (f.mediaKind != null) return f.mediaKind == 'voice';
  if (f.incoming) {
    final mime = f.mime;
    if (mime != null) return mime == voiceMime;
    return f.media?.waveform != null;
  }
  final mime = f.mime ?? (f.senderMime.isEmpty ? null : f.senderMime);
  if (mime != null) return mime == voiceMime;
  return _voiceName.hasMatch(f.name);
}

/// Whether a received voice message from a contact at [level] kept at [closeness] may be played here once saved: the
/// gate of photos (level 3 and above, or a person kept Normal or closer from level 2 whose files the node saves by
/// itself, [personMediaFrom]; checked clean, the container parsed whole), and not yet refused by the check. `null`
/// while that cannot be known yet (downloading, checking), `false` when it never can.
bool? voicePlayable(FileInfo f, {required int level, String? closeness}) {
  if (!f.incoming) return true;
  if (level < 3 && !personMediaFrom(level, closeness)) return false;
  if (f.verdict != null && f.verdict != 'clean') return false;
  if (f.labels.any(mediaUnverifiedLabels.contains) || f.findings.any((x) => mediaUnverifiedLabels.contains(x.code))) {
    return false;
  }
  return f.verdict == 'clean' ? true : null;
}

/// The waveform of a take: [levels] (0…1, in time order) cut into [samples] equal spans, each its loudest moment,
/// scaled so the loudest span is 255 (a quiet voice keeps its shape). Silence is all zeros; an empty take is `[0]`.
List<int> waveformOf(List<double> levels, {int samples = waveformSamples}) {
  if (levels.isEmpty || samples < 1) return const [0];
  final n = math.min(samples, levels.length);
  final peaks = List<double>.filled(n, 0);
  for (var i = 0; i < levels.length; i++) {
    final b = i * n ~/ levels.length;
    final v = levels[i].isNaN ? 0.0 : levels[i].clamp(0.0, 1.0);
    if (v > peaks[b]) peaks[b] = v;
  }
  final top = peaks.reduce(math.max);
  if (top <= 0) return List.filled(n, 0);
  return [for (final p in peaks) (p / top * 255).round().clamp(0, 255)];
}

/// The waveform a voice message is drawn with when nobody described its loudness (D-218: an older sender, a file shared
/// without a description, a forward, a note from another own device): a calm, even shape of [samples] values between a
/// third and two thirds, never flat, the same for the same [seed] (the file's or note's ID) so a bubble does not change
/// as it redraws. It stands for "a voice message", not for its sound, so it is drawn only where no real waveform is.
List<int> neutralWaveform(String seed, {int samples = waveformSamples}) {
  var h = 0x811c9dc5;
  for (final c in seed.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0xffffffff;
  }
  final phase = (h % 628) / 100;
  return [
    for (var i = 0; i < samples; i++)
      (128 + 40 * math.sin(i * 0.55 + phase) + 22 * math.sin(i * 1.7 + 2 * phase)).round().clamp(85, 190),
  ];
}

/// What a voice message's bubble draws: [described] when it has loudness in it, else [neutralWaveform] of [seed].
List<int> shownWaveform(List<int>? described, String seed) =>
    described != null && described.any((v) => v > 0) ? described : neutralWaveform(seed);

/// [waveform] (0…255) spread or squeezed to [bars] values 0…1 for drawing: a bar is the loudest of the samples it
/// covers, or the sample under it when there are fewer samples than bars.
List<double> barsOf(List<int> waveform, int bars) {
  if (bars < 1) return const [];
  if (waveform.isEmpty) return List.filled(bars, 0);
  return [
    for (var b = 0; b < bars; b++)
      () {
        final from = b * waveform.length ~/ bars;
        final to = math.max(from + 1, (b + 1) * waveform.length ~/ bars);
        var m = 0;
        for (var i = from; i < to && i < waveform.length; i++) {
          m = math.max(m, waveform[i]);
        }
        return m / 255;
      }(),
  ];
}

/// The speed after [rate] on the bubble's button: 1× → 1.5× → 2× → 1×.
double nextVoiceRate(double rate) {
  final i = voiceRates.indexOf(rate);
  return voiceRates[(i + 1) % voiceRates.length];
}

/// The label of [rate]: `1×`, `1.5×`, `2×`.
String voiceRateLabel(double rate) => '${rate == rate.roundToDouble() ? rate.toInt() : rate}×';

/// The name a recording is sent under: `voice-20261201-174512.m4a` (the contact sees it in its file row and folder).
String voiceFileName(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return 'voice-${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}.m4a';
}

/// What plays with sound in the app: one voice message or one video message (D-213) at a time. Starting one stops the
/// other, as in Telegram; a recording stops both.
abstract final class SoundFocus {
  static String? _owner;
  static VoidCallback? _stop;

  /// Who has the sound now (`voice`, `circle`), or `null`.
  static String? get owner => _owner;

  /// [owner] starts playing with sound: whoever had it stops ([stop] is how [owner] is stopped in turn).
  static void take(String owner, VoidCallback stop) {
    final before = _stop;
    final other = _owner != null && _owner != owner;
    _owner = owner;
    _stop = stop;
    if (other) before?.call();
  }

  /// [owner] stopped by itself.
  static void release(String owner) {
    if (_owner != owner) return;
    _owner = null;
    _stop = null;
  }

  /// Whatever plays with sound stops (a recording starts, a call).
  static void stopAll() {
    final stop = _stop;
    _owner = null;
    _stop = null;
    stop?.call();
  }
}

/// The one player of the conversation: one voice message plays at a time, at the speed last chosen.
class VoicePlayback extends ChangeNotifier {
  VoicePlayback(this.notes) {
    _sub = notes.playback.listen(_on);
  }

  /// The player of [VoiceNotes.instance], made once per instance; `null` where there is none.
  static VoicePlayback? get shared {
    final n = VoiceNotes.instance;
    if (n == null) return null;
    if (_shared?.notes != n) {
      _shared?.dispose();
      _shared = VoicePlayback(n);
    }
    return _shared;
  }

  static VoicePlayback? _shared;

  final VoiceNotes notes;
  late final StreamSubscription<VoicePlayerState> _sub;
  bool _disposed = false;

  /// The file playing or paused (its ID), `null` when nothing is.
  String? current;
  int positionMs = 0;
  int durationMs = 0;
  bool playing = false;

  /// The speed, kept for the next message too (as in Telegram and WhatsApp).
  double rate = 1;

  /// How far [id] has played, 0…1 (0 when it is not the current one).
  double progressOf(String id) =>
      current == id && durationMs > 0 ? (positionMs / durationMs).clamp(0.0, 1.0).toDouble() : 0;

  bool isPlaying(String id) => current == id && playing;

  void _on(VoicePlayerState s) {
    if (s.id != current) return;
    positionMs = s.positionMs;
    if (s.durationMs > 0) durationMs = s.durationMs;
    playing = s.playing && !s.ended;
    if (s.ended) {
      current = null;
      positionMs = 0;
      SoundFocus.release(_focus);
    }
    _notify();
  }

  /// This player's name in [SoundFocus].
  static const _focus = 'voice';

  void _takeFocus() => SoundFocus.take(_focus, () => unawaited(stop()));

  /// Play [id] from [path], or pause or resume it when it is the current one.
  Future<void> toggle(String id, String path, {int durationHintMs = 0}) async {
    if (current == id) {
      playing = !playing;
      if (playing) _takeFocus();
      _notify();
      await (playing ? notes.resume() : notes.pause());
      return;
    }
    _takeFocus();
    current = id;
    positionMs = 0;
    durationMs = durationHintMs;
    playing = true;
    _notify();
    try {
      await notes.play(path, id: id, rate: rate);
    } on Object catch (e) {
      debugPrint('voice: not played: $e');
      if (current == id) {
        current = null;
        playing = false;
        _notify();
      }
    }
  }

  /// Jump [id] to [fraction] of its length (a drag or tap on its waveform while it is the current one).
  Future<void> seek(String id, double fraction) async {
    if (current != id || durationMs <= 0) return;
    positionMs = (durationMs * fraction.clamp(0, 1)).round();
    _notify();
    await notes.seek(positionMs);
  }

  /// The next speed (1× → 1.5× → 2×), for what plays now and what plays next.
  Future<void> cycleRate() async {
    rate = nextVoiceRate(rate);
    _notify();
    if (current != null) await notes.setRate(rate);
  }

  /// Stop whatever plays (a chat closed, a recording starts).
  Future<void> stop() async {
    SoundFocus.release(_focus);
    if (current == null) return;
    current = null;
    playing = false;
    positionMs = 0;
    _notify();
    await notes.stopPlaying();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_sub.cancel());
    super.dispose();
  }
}

/// Where a recording in the composer is (the input bar's microphone, D-165 as built).
enum VoicePhase {
  /// Nothing is recorded.
  idle,

  /// Recording while the finger holds the microphone: release sends, a slide left cancels, a slide up locks.
  holding,

  /// Recording with the finger off (slid up): Stop or Send, or delete.
  locked,

  /// Stopped: listen to it, then Send or delete.
  review,
}

/// A take recorded while a finger holds the input bar's button: a voice message, or a video message (D-213,
/// `circles.dart`). The one gesture code (`voice_recorder.dart`) drives either: hold, slide left to cancel, slide up to
/// lock, Stop to look or listen first.
abstract interface class HoldRecording implements Listenable {
  VoicePhase get phase;

  /// Time recorded so far.
  int get elapsedMs;

  /// Start recording (the finger is on the button). False when the recorder refused.
  Future<bool> start();

  /// The finger slid up: recording goes on without it.
  void lock();

  /// Stop to look or listen before sending ([VoicePhase.review]).
  Future<void> stopForReview();

  /// Delete the take, whatever its phase.
  Future<void> cancel();
}

/// Below this confidence a heard word stays dimmed, and a transcript whose settled words are mostly below it is not
/// attached (D-223, LIVE-TRANSCRIPT §4).
const voiceTextMinConfidence = 0.5;

/// How long a Send waits for a take heard again from its file after its language changed while recording; then it
/// goes without words rather than with the words of only part of it.
const voiceTextRehearMax = Duration(seconds: 10);

/// One recording of the composer: the take on the platform's recorder, its time and its live loudness; with the
/// experimental "Voice message text" on (D-223), the words the phone hears while it records, and the language they
/// are heard in (LIVE-TRANSCRIPT §4): a chip switches it, which hears the take again; a language whose model is not on
/// the phone is fetched only when the person taps "Get …".
class VoiceRecording extends ChangeNotifier implements HoldRecording {
  VoiceRecording(this.notes, this.folder, {DateTime Function()? clock, this.listenIn, this.chat})
      : _clock = clock ?? DateTime.now;

  final VoiceNotes notes;
  final VoiceFolder folder;
  final DateTime Function() _clock;

  /// The language to listen in (a BCP 47 tag), asked at each start; `null`: the app's. Only used while the flag is on.
  final String? Function()? listenIn;

  /// The chat the take is for (its link ID), whose last language the phone starts in; `null`: no memory (a note).
  final String? Function()? chat;

  /// The language the words are heard in, once the phone has said ([VoiceNotes.listening]); the chip shows it.
  VoiceLanguage? language;

  /// The language's model is being fetched: 0…1; `null` when not.
  double? downloadProgress;

  /// The last fetch failed, and why.
  VoiceDownloadFailure? downloadFailed;

  /// The stopped take is being heard again from its file in [language].
  bool rehearing = false;

  /// The language changed after the take began (a pick, or a model that came in mid-take): once stopped, the whole
  /// take is heard again from its file, so its words are all in one language.
  bool _rehearAtStop = false;

  /// The person changed the language during this take (or its model came in mid-take): the strip keeps the chip.
  bool get languageChanged => _rehearAtStop;

  /// Each pick or fetch; an answer for an older one is dropped.
  int _pick = 0;
  StreamSubscription<VoiceLanguage>? _listening;

  /// The phrases the recogniser settled during this take (D-223).
  final List<VoiceWords> settled = [];

  /// Its newest unsettled words, replaced as it hears more.
  VoiceWords? volatile;

  /// This take listens (the flag is on and the phone recognises on the device).
  bool listening = false;

  /// The settled words so far, one line.
  String get settledText => [for (final w in settled) w.text.trim()].where((t) => t.isNotEmpty).join(' ');

  StreamSubscription<VoiceWords>? _words;

  @override
  VoicePhase phase = VoicePhase.idle;

  /// The take's file while there is one.
  String? path;

  /// The take once stopped ([VoicePhase.review]).
  VoiceTake? take;

  /// The loudness so far (0…1), for the live waveform.
  final List<double> live = [];

  final _watch = Stopwatch();
  Timer? _tick;
  StreamSubscription<double>? _levels;
  bool _disposed = false;

  @override
  int get elapsedMs => take?.durationMs ?? _watch.elapsedMilliseconds;

  /// Start recording (the finger is on the microphone). False when the recorder refused (the reason is in the log).
  @override
  Future<bool> start() async {
    if (phase != VoicePhase.idle) return false;
    final p = folder.newTake(voiceFileName(_clock()));
    path = p;
    live.clear();
    _dropWords();
    take = null;
    phase = VoicePhase.holding;
    _watch
      ..reset()
      ..start();
    _levels = notes.levels.listen((v) {
      live.add(v);
      _notify();
    });
    _tick = Timer.periodic(const Duration(milliseconds: 200), (_) => _notify());
    _notify();
    unawaited(VoicePlayback.shared?.stop());
    SoundFocus.stopAll();
    // Off: the recorder's call of before, byte for byte (D-223 step 5); on: only where the phone promises to recognise
    // on the device
    String? lang;
    if (folder.voiceText) {
      try {
        if (await notes.canTranscribe()) lang = listenIn?.call() ?? 'en';
      } on Object catch (e) {
        debugPrint('voice: no words: $e');
      }
    }
    listening = lang != null;
    if (listening) {
      _listening = notes.listening.listen((l) {
        if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
        language = l;
        _notify();
      });
      _words = notes.words.listen((w) {
        if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
        if (w.settled) {
          if (w.text.trim().isNotEmpty) settled.add(w);
          volatile = null;
        } else {
          volatile = w.text.trim().isEmpty ? null : w;
        }
        _notify();
      });
    }
    try {
      await (lang == null ? notes.start(p) : notes.start(p, listenIn: lang, chat: chat?.call()));
      return true;
    } on Object catch (e) {
      debugPrint('voice: not recording: $e');
      await _reset(discard: true);
      return false;
    }
  }

  @override
  void lock() {
    if (phase != VoicePhase.holding) return;
    phase = VoicePhase.locked;
    _notify();
  }

  /// Stop to listen before sending ([VoicePhase.review]).
  @override
  Future<void> stopForReview() async {
    if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
    take = await _stop();
    phase = VoicePhase.review;
    _notify();
  }

  /// The take to send: stopped if still recording; `null` (and deleted) when it is shorter than [minVoiceMs]. Its
  /// transcript is the one to attach ([attachable]); [withText] false: "Send without text".
  Future<(String, VoiceTake)?> finish({bool withText = true}) async {
    final p = path;
    if (p == null || phase == VoicePhase.idle) return null;
    final t = take ?? await _stop();
    if (t.durationMs < minVoiceMs) {
      await _reset(discard: true);
      return null;
    }
    final words = withText ? attachable(t.transcript) : null;
    await _reset(discard: false);
    return (p, words == null ? t.withoutText() : VoiceTake(durationMs: t.durationMs, levels: t.levels, transcript: words));
  }

  /// "Text" while locked (D-223): stop, keep the settled words for the message field, delete the audio take. `null`
  /// when nothing was heard.
  Future<String?> toText() async {
    if (phase != VoicePhase.holding && phase != VoicePhase.locked && phase != VoicePhase.review) return null;
    final t = take ?? await _stop();
    final text = t.transcript?.text ?? (settledText.isEmpty ? null : settledText);
    await _reset(discard: true);
    return text;
  }

  /// The words a take was heard with, as they go with it: settled words the recogniser mostly trusts, or nothing.
  /// The take's own settled transcript ([VoiceTake.transcript]), else what settled while recording.
  VoiceTranscript? attachable(VoiceTranscript? heard) {
    if (!listening) return null;
    final t = heard ??
        (settledText.isEmpty
            ? null
            : VoiceTranscript(text: settledText, lang: settled.last.lang, confidence: _settledConfidence()));
    if (t == null || t.text.trim().isEmpty || t.confidence < voiceTextMinConfidence) return null;
    return t;
  }

  /// The settled phrases' confidence, weighted by their length.
  double _settledConfidence() {
    var n = 0, sum = 0.0;
    for (final w in settled) {
      n += w.text.length;
      sum += w.confidence * w.text.length;
    }
    return n == 0 ? 0 : sum / n;
  }

  @override
  Future<void> cancel() async {
    if (phase == VoicePhase.idle) return;
    if (phase != VoicePhase.review) {
      try {
        await notes.cancel();
      } on Object catch (e) {
        debugPrint('voice: cancel: $e');
      }
    }
    await _reset(discard: true);
  }

  Future<VoiceTake> _stop() async {
    _watch.stop();
    _tick?.cancel();
    unawaited(_levels?.cancel());
    _levels = null;
    try {
      final t = await notes.stop();
      unawaited(_words?.cancel());
      _words = null;
      unawaited(_listening?.cancel());
      _listening = null;
      volatile = null;
      final take = VoiceTake(
          durationMs: t.durationMs > 0 ? t.durationMs : _watch.elapsedMilliseconds,
          levels: t.levels,
          transcript: listening ? t.transcript : null);
      final lang = language;
      final p = path;
      if (!listening || !_rehearAtStop || lang == null || p == null) return take;
      // Its language changed mid-take: the words of only the part after the change are not the take's words
      settled.clear();
      if (lang.model != VoiceModel.ready) return take.withTranscript(null);
      return take.withTranscript(await _rehear(p, lang.tag, ++_pick, wait: voiceTextRehearMax));
    } on Object catch (e) {
      debugPrint('voice: stop: $e');
      return VoiceTake(durationMs: 0, levels: List.of(live));
    }
  }

  /// Nothing of the words is kept (a cancel, a send, the next take): LIVE-TRANSCRIPT §5.
  void _dropWords() {
    unawaited(_words?.cancel());
    _words = null;
    unawaited(_listening?.cancel());
    _listening = null;
    settled.clear();
    volatile = null;
    listening = false;
    language = null;
    downloadProgress = null;
    downloadFailed = null;
    rehearing = false;
    _rehearAtStop = false;
    _pick++;
  }

  /// The languages the phone can hear words in, named in [ui] (the language list of the chip).
  Future<List<VoiceLanguage>> languages({String? ui}) async {
    try {
      return await notes.languages(ui: ui);
    } on Object catch (e) {
      debugPrint('voice: no language list: $e');
      return const [];
    }
  }

  /// The chip: hear the take in [tag] instead. The words so far were heard in the other language and go; while
  /// recording the phone listens in [tag] from now on and the whole take is heard again once it stops; a stopped take
  /// is heard again from its file now. A language whose model is not on the phone only says so: nothing is fetched.
  Future<void> pickLanguage(String tag, {String? ui}) async {
    if (!listening || phase == VoicePhase.idle) return;
    final mine = ++_pick;
    settled.clear();
    volatile = null;
    downloadProgress = null;
    downloadFailed = null;
    final was = language;
    language = VoiceLanguage(tag: tag, model: VoiceModel.ready, name: was?.tag == tag ? was!.name : '',
        language: was?.tag == tag ? was!.language : '');
    if (phase == VoicePhase.review) {
      take = take?.withTranscript(null);
      _notify();
      final p = path;
      if (p == null) return;
      final t = await _rehear(p, tag, mine, ui: ui);
      if (mine == _pick && phase == VoicePhase.review) take = take?.withTranscript(t);
      _notify();
      return;
    }
    _rehearAtStop = true;
    _notify();
    try {
      final l = await notes.relisten(tag);
      if (mine != _pick || l == null) return;
      language = l;
    } on Object catch (e) {
      debugPrint('voice: relisten: $e');
    }
    _notify();
  }

  /// The stopped take heard again in [tag]: its words, or `null` (none settled, its model not on the phone, a newer
  /// pick, or longer than [wait]).
  Future<VoiceTranscript?> _rehear(String p, String tag, int mine, {String? ui, Duration? wait}) async {
    rehearing = true;
    _notify();
    try {
      var call = notes.recognise(p, tag, chat: chat?.call(), ui: ui ?? listenIn?.call());
      if (wait != null) call = call.timeout(wait, onTimeout: () => null);
      final r = await call;
      if (mine != _pick || r == null) return null;
      language = r.language;
      return r.language.model == VoiceModel.ready ? r.transcript : null;
    } on Object catch (e) {
      debugPrint('voice: not heard again: $e');
      return null;
    } finally {
      if (mine == _pick) rehearing = false;
    }
  }

  /// "Get … for voice text": the person tapped it, so the language's model is fetched now, with its
  /// progress; once in, the words come (live while recording, the take heard again once stopped). The only path to a
  /// download (LIVE-TRANSCRIPT §4).
  Future<void> getLanguage() async {
    final l = language;
    if (!listening || l == null || l.model != VoiceModel.download || downloadProgress != null) return;
    final mine = _pick;
    downloadFailed = null;
    downloadProgress = 0;
    _notify();
    final sub = notes.downloads.listen((d) {
      if (d.lang != l.tag || downloadProgress == null || mine != _pick) return;
      downloadProgress = d.progress;
      _notify();
    });
    try {
      await notes.download(l.tag);
    } on Object catch (e) {
      if (mine == _pick) {
        downloadProgress = null;
        downloadFailed = e is VoiceDownloadFailed ? e.reason : VoiceDownloadFailure.other;
        _notify();
      }
      return;
    } finally {
      unawaited(sub.cancel());
    }
    if (mine != _pick) return;
    downloadProgress = null;
    language = VoiceLanguage(tag: l.tag, model: VoiceModel.ready, name: l.name, language: l.language);
    _notify();
    await pickLanguage(l.tag);
  }

  Future<void> _reset({required bool discard}) async {
    _watch
      ..stop()
      ..reset();
    _tick?.cancel();
    unawaited(_levels?.cancel());
    _levels = null;
    final p = path;
    if (VoicePlayback.shared?.current == voiceDraftId) await VoicePlayback.shared?.stop();
    if (discard && p != null) folder.discard(p);
    path = null;
    take = null;
    live.clear();
    _dropWords();
    phase = VoicePhase.idle;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _tick?.cancel();
    unawaited(_levels?.cancel());
    unawaited(_words?.cancel());
    if (phase == VoicePhase.holding || phase == VoicePhase.locked) unawaited(notes.cancel().catchError((Object _) {}));
    final p = path;
    if (p != null) folder.discard(p);
    super.dispose();
  }
}

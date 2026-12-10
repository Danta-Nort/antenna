// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (D-213), as Telegram has them: a round video of up to a minute, recorded from the input
// bar's button and played in the conversation as a circle. A circle is an ordinary file offer (PROTOCOL §19, §27.4):
// MP4 (H.264, AAC), square, named `circle-….mp4` and described with the `media/0` body like any camera video; the one
// classifier says what is one (`media.dart`, [isVideoNote]). Here:
//
// - [VideoNoteRecording]: one take of the composer, on the phone's camera (`host/video_notes.dart`), in the phases of a
//   voice message (hold, locked, review) so the input bar's one gesture code drives both ([HoldRecording]).
// - [ComposerRecorder]: the input bar's button, which records a voice message or a video message: a tap switches, the
//   last choice is kept for the app.
// - [CircleHub]: the conversation's circles while they are on screen: each visible one plays by itself, muted, on a
//   loop, mixed with other apps' audio (a few players at most, the rest show their first frame); a tap plays one from
//   the start with sound, and that one keeps playing in a small floating circle when it scrolls away. One thing plays
//   with sound at a time, a voice message or a circle ([SoundFocus]); the one with sound takes the audio session as a
//   voice message does (other apps' audio pauses) and hands it back when it ends, is put away, or the chat closes.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../host/circle_player.dart';
import '../host/video_notes.dart';
import '../host/voice_notes.dart';
import 'media.dart';
import 'voice.dart';

/// A take shorter than this is dropped: a tap on the button switches between voice and video instead.
const minVideoNoteMs = 1000;

/// The player's name for the take being looked at before it is sent.
const videoNoteDraftId = 'circle-draft';

/// One video message of the composer: the take on the phone's camera, its time, the live picture's texture.
class VideoNoteRecording extends ChangeNotifier implements HoldRecording {
  VideoNoteRecording(this.notes, this.folder, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final VideoNotes notes;
  final VoiceFolder folder;
  final DateTime Function() _clock;

  @override
  VoicePhase phase = VoicePhase.idle;

  /// The take's file while there is one.
  String? path;

  /// The camera's live picture while recording.
  int? texture;

  /// The front camera (the preview is mirrored, never the file). The next take starts on the front one again.
  bool front = true;

  /// The take's length once stopped.
  int? takeMs;

  final _watch = Stopwatch();
  Timer? _tick;
  StreamSubscription<int>? _ended;
  bool _disposed = false;

  @override
  int get elapsedMs => takeMs ?? math.min(_watch.elapsedMilliseconds, videoNoteMaxMs);

  /// How much of the longest take is used, 0…1 (the ring around the preview).
  double get used => (elapsedMs / videoNoteMaxMs).clamp(0.0, 1.0);

  @override
  Future<bool> start() async {
    if (phase != VoicePhase.idle) return false;
    final p = folder.newTake(videoNoteFileName(_clock()));
    path = p;
    takeMs = null;
    texture = null;
    front = true;
    phase = VoicePhase.holding;
    _watch
      ..reset()
      ..start();
    _tick = Timer.periodic(const Duration(milliseconds: 100), (_) => _notify());
    unawaited(VoicePlayback.shared?.stop());
    SoundFocus.stopAll();
    _notify();
    _ended = notes.ended.listen(_onEnded);
    try {
      final live = await notes.start(p, front: front);
      if (phase == VoicePhase.idle) return false;
      texture = live.texture;
      front = live.front;
      _notify();
      return true;
    } on Object catch (e) {
      debugPrint('circle: not recording: $e');
      await _reset(discard: true);
      return false;
    }
  }

  /// The take reached its longest and stopped itself: it waits to be looked at and sent. A take that ended before its
  /// first picture (the camera taken by a call while it warmed up) has no file: nothing waits.
  void _onEnded(int ms) {
    if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
    if (ms <= 0) {
      unawaited(_reset(discard: true));
      return;
    }
    _watch.stop();
    _tick?.cancel();
    takeMs = ms > 0 ? ms : videoNoteMaxMs;
    texture = null;
    phase = VoicePhase.review;
    _notify();
    _playTake();
  }

  /// Stopped: the take plays in its circle, with sound, as it will be sent.
  void _playTake() {
    final p = path;
    if (p != null) unawaited(CircleHub.instance.tap(videoNoteDraftId, p));
  }

  @override
  void lock() {
    if (phase != VoicePhase.holding) return;
    phase = VoicePhase.locked;
    _notify();
  }

  /// The other camera, without stopping the file.
  Future<void> flip() async {
    if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
    try {
      front = await notes.flip();
      _notify();
    } on Object catch (e) {
      debugPrint('circle: flip: $e');
    }
  }

  @override
  Future<void> stopForReview() async {
    if (phase != VoicePhase.holding && phase != VoicePhase.locked) return;
    takeMs = await _stop();
    texture = null;
    phase = VoicePhase.review;
    _notify();
    _playTake();
  }

  /// The take to send and its length: stopped if still recording; `null` (and deleted) when shorter than
  /// [minVideoNoteMs].
  Future<(String, int)?> finish() async {
    final p = path;
    if (p == null || phase == VoicePhase.idle) return null;
    final ms = takeMs ?? await _stop();
    if (ms < minVideoNoteMs) {
      await _reset(discard: true);
      return null;
    }
    await _reset(discard: false);
    return (p, ms);
  }

  @override
  Future<void> cancel() async {
    if (phase == VoicePhase.idle) return;
    if (phase != VoicePhase.review) {
      try {
        await notes.cancel();
      } on Object catch (e) {
        debugPrint('circle: cancel: $e');
      }
    }
    await _reset(discard: true);
  }

  Future<int> _stop() async {
    _watch.stop();
    _tick?.cancel();
    try {
      final ms = await notes.stop();
      return ms > 0 ? ms : _watch.elapsedMilliseconds;
    } on Object catch (e) {
      debugPrint('circle: stop: $e');
      return 0;
    }
  }

  Future<void> _reset({required bool discard}) async {
    _watch
      ..stop()
      ..reset();
    _tick?.cancel();
    unawaited(_ended?.cancel());
    _ended = null;
    final p = path;
    if (CircleHub.instance.sound == videoNoteDraftId) await CircleHub.instance.stopSound();
    await CircleHub.instance.forget(videoNoteDraftId);
    if (discard && p != null) folder.discard(p);
    path = null;
    takeMs = null;
    texture = null;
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
    unawaited(_ended?.cancel());
    if (phase == VoicePhase.holding || phase == VoicePhase.locked) unawaited(notes.cancel().catchError((Object _) {}));
    final p = path;
    if (p != null) folder.discard(p);
    super.dispose();
  }
}

/// What the input bar's button records.
enum RecordMode { voice, video }

/// The input bar's button of one chat (every chat type has the same one): a voice message, or a video message where the
/// phone has the camera for it. A tap switches between them (kept for the app, as Telegram does); a hold records the
/// one shown; the finished take goes to [onVoice] or [onVideo]. A chat that takes only one kind (a group: its files
/// carry no waveform yet) gets a button of that kind alone.
class ComposerRecorder extends ChangeNotifier {
  ComposerRecorder({this.voice, this.video, this.onVoice, this.onVideo})
      : assert((voice != null && onVoice != null) || (video != null && onVideo != null)) {
    voice?.addListener(_changed);
    video?.addListener(_changed);
    mode = canVideo && (!canVoice || folder.recordsVideo) ? RecordMode.video : RecordMode.voice;
  }

  /// The button of a phone's chat: `null` where nothing records (a computer). Without [onVoice] it records video
  /// messages only; without [onVideo] (or a camera) voice messages only.
  static ComposerRecorder? forPhone(
      {Future<void> Function(String path, VoiceTake take)? onVoice,
      Future<void> Function(String path, int durationMs)? onVideo,
      VoiceNotes? voiceNotes,
      VideoNotes? videoNotes,
      String? Function()? listenIn,
      String? Function()? chat}) {
    final folder = VoiceFolder.instance;
    if (folder == null) return null;
    final voice =
        voiceNotes == null || onVoice == null ? null : VoiceRecording(voiceNotes, folder, listenIn: listenIn, chat: chat);
    final video = videoNotes == null || onVideo == null ? null : VideoNoteRecording(videoNotes, folder);
    if (voice == null && video == null) return null;
    return ComposerRecorder(voice: voice, video: video, onVoice: onVoice, onVideo: onVideo);
  }

  final VoiceRecording? voice;
  final VideoNoteRecording? video;
  final Future<void> Function(String path, VoiceTake take)? onVoice;
  final Future<void> Function(String path, int durationMs)? onVideo;

  RecordMode mode = RecordMode.voice;
  bool _disposed = false;

  /// Where takes are recorded and the choice is kept.
  VoiceFolder get folder => voice?.folder ?? video!.folder;

  /// The button can record video messages here.
  bool get canVideo => video != null && onVideo != null;

  /// The button can record voice messages here.
  bool get canVoice => voice != null && onVoice != null;

  /// A tap switches the kind (both are here).
  bool get canSwitch => canVideo && canVoice;

  /// Video messages are what a hold records now.
  bool get isVideo => canVideo && (mode == RecordMode.video || !canVoice);

  /// The recording a hold drives.
  HoldRecording get active => isVideo ? video! : voice!;

  VoicePhase get phase => active.phase;

  /// A tap on the button: video ↔ voice (only where both exist); kept for the next chat and the next start.
  void toggleMode() {
    if (!canSwitch || phase != VoicePhase.idle) return;
    mode = mode == RecordMode.video ? RecordMode.voice : RecordMode.video;
    folder.recordsVideo = mode == RecordMode.video;
    _changed();
  }

  /// Send the take (released, or Send while locked or stopped). False when there was nothing to send (too short: a
  /// tap, not a message). [withText] false: a voice message's "Send without text" (D-223).
  Future<bool> send({bool withText = true}) async {
    if (isVideo) {
      final r = await video!.finish();
      if (r == null) return false;
      await onVideo!(r.$1, r.$2);
      return true;
    }
    final r = await voice!.finish(withText: withText);
    if (r == null) return false;
    await onVoice!(r.$1, r.$2);
    return true;
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    voice
      ?..removeListener(_changed)
      ..dispose();
    video
      ?..removeListener(_changed)
      ..dispose();
    super.dispose();
  }
}

/// A player the hub keeps.
final class _Live {
  _Live(this.player, this.path);
  final CirclePlayer player;
  final String path;
  bool ready = false;
  bool failed = false;

  /// Completes once the player opened or could not.
  final opened = Completer<void>();
}

/// A bubble on screen.
final class _Seen {
  _Seen(this.path, this.autoplay);
  String? path;
  bool autoplay;
}

/// The conversation's circles on screen and the one playing with sound (see the file's head).
class CircleHub extends ChangeNotifier {
  CircleHub();

  static CircleHub? _instance;

  /// The app's one hub.
  static CircleHub get instance => _instance ??= CircleHub();

  /// For tests: a fresh hub (the old one's players closed).
  @visibleForTesting
  static void reset() {
    unawaited(_instance?.leave());
    _instance = null;
  }

  /// Players alive at once, the one with sound among them: the rest of the circles on screen show their first frame.
  static const maxLive = 4;

  final Map<String, _Live> _live = {};
  final Map<String, _Seen> _seen = {};

  /// The circle playing (or paused) with sound, by its ID.
  String? sound;
  String? _soundPath;

  /// The player of [id] once it can show a picture.
  CirclePlayer? playerOf(String id) {
    final l = _live[id];
    return l != null && l.ready ? l.player : null;
  }

  /// [id] could not be played here (its first frame stays).
  bool failed(String id) => _live[id]?.failed ?? false;

  bool isVisible(String id) => _seen.containsKey(id);

  /// The one with sound has scrolled away: the floating circle shows it.
  bool get floating => sound != null && sound != videoNoteDraftId && !_seen.containsKey(sound) && playerOf(sound!) != null;

  /// [id] plays with sound (not paused).
  bool soundPlaying(String id) => sound == id && (playerOf(id)?.playing ?? false);

  /// [id]'s video shows a picture of its own: it has played on from its start, or is paused part way with sound. Until
  /// then (just opened, turned back to its start at its end, started again by a tap) the bubble keeps its first frame
  /// over it: on the iPhone a player's picture is black until it draws its first frame after opening or a seek.
  bool drawn(String id) {
    final p = playerOf(id);
    return p != null && p.positionMs > 0 && (p.playing || sound == id);
  }

  /// How far [id] has played with sound, 0…1 (0 when it plays muted or not at all).
  double progressOf(String id) {
    if (sound != id) return 0;
    final p = playerOf(id);
    if (p == null || p.durationMs <= 0) return 0;
    return (p.positionMs / p.durationMs).clamp(0.0, 1.0);
  }

  /// The bubble of [id] is on screen; [path]: the file it may play (`null`: not yet), [autoplay]: muted on a loop
  /// (off with reduced motion).
  void shown(String id, String? path, {required bool autoplay}) {
    final s = _seen[id];
    if (s != null && s.path == path && s.autoplay == autoplay) return;
    if (s == null) {
      _seen[id] = _Seen(path, autoplay);
    } else {
      s
        ..path = path
        ..autoplay = autoplay;
    }
    _balance();
    _changed();
  }

  /// The bubble of [id] left the screen.
  void hidden(String id) {
    if (_seen.remove(id) == null) return;
    _balance();
    _changed();
  }

  /// A tap on circle [id] at [path]: from the start with sound; the one with sound already: pause or resume.
  Future<void> tap(String id, String path) async {
    if (sound == id) {
      final p = playerOf(id);
      if (p == null) return;
      if (p.playing) {
        await p.pause();
      } else {
        SoundFocus.take(_focus, () => unawaited(stopSound()));
        if (!await _takeAudio()) return;
        if (p.completed) await p.seek(0);
        await p.play();
      }
      _changed();
      return;
    }
    final before = sound;
    sound = id;
    _soundPath = path;
    SoundFocus.take(_focus, () => unawaited(stopSound()));
    if (before != null) await _quiet(before);
    // The audio session as a voice message takes it (other apps' audio pauses); refused while a call is on
    if (!await _takeAudio()) {
      if (sound == id) await stopSound();
      return;
    }
    final l = _ensure(id, path);
    _changed();
    if (l == null) return;
    await _whenReady(l);
    if (sound != id || l.failed) return;
    final p = l.player;
    await p.setLooping(false);
    await p.setVolume(CirclePlayers.soundVolume);
    await p.seek(0);
    await p.play();
    _changed();
  }

  /// Jump the circle with sound to [fraction] of its length (a drag along its ring).
  Future<void> seek(String id, double fraction) async {
    if (sound != id) return;
    final p = playerOf(id);
    if (p == null || p.durationMs <= 0) return;
    await p.seek((p.durationMs * fraction.clamp(0.0, 1.0)).round());
    _changed();
  }

  /// The circle with sound stops (swiped away, played to its end, another sound started): back to its muted loop
  /// where it is on screen.
  Future<void> stopSound() async {
    final id = sound;
    if (id == null) return;
    sound = null;
    _soundPath = null;
    SoundFocus.release(_focus);
    // At once: the floating circle that was swiped away leaves the tree in the same frame
    _changed();
    await _quiet(id);
    await _releaseAudio();
    _changed();
  }

  /// The chat closed: nothing plays any more.
  Future<void> leave() async {
    sound = null;
    _soundPath = null;
    SoundFocus.release(_focus);
    _seen.clear();
    final all = _live.values.toList();
    _live.clear();
    for (final l in all) {
      l.player.removeListener(_tick);
      await l.player.close();
    }
    await _releaseAudio();
    _changed();
  }

  /// The audio session is held for a circle with sound.
  bool _audioHeld = false;

  /// The session as for a voice message being played (`VoiceNotes.takeAudio`, the one policy): false when refused (a
  /// call is on). Nothing to take where there is no such session (a computer).
  Future<bool> _takeAudio() async {
    final notes = VoiceNotes.instance;
    if (notes == null) return true;
    try {
      await notes.takeAudio();
      _audioHeld = true;
      return true;
    } on Object catch (e) {
      debugPrint('circle: no sound now: $e');
      return false;
    }
  }

  /// The session back to the other apps. The circles playing muted pause for that moment (a session with players
  /// running cannot be handed back) and go on mixed with the others' audio.
  Future<void> _releaseAudio() async {
    if (!_audioHeld) return;
    _audioHeld = false;
    final notes = VoiceNotes.instance;
    if (notes == null) return;
    final muted = [
      for (final l in _live.values)
        if (l.ready && l.player.playing) l.player,
    ];
    for (final p in muted) {
      await p.pause();
    }
    try {
      await notes.releaseAudio();
    } on Object catch (e) {
      debugPrint('circle: audio back: $e');
    }
    for (final p in muted) {
      await p.play();
    }
  }

  /// Drop [id]'s player (a take deleted or sent).
  Future<void> forget(String id) async {
    _seen.remove(id);
    final l = _live.remove(id);
    if (l == null) return;
    l.player.removeListener(_tick);
    await l.player.close();
    _changed();
  }

  static const _focus = 'circle';

  /// [id] plays on muted, looped, where it is on screen and may; otherwise its player goes. The take being looked at
  /// keeps its player, still at its first frame (a black circle otherwise, until the take is sent or deleted).
  Future<void> _quiet(String id) async {
    final l = _live[id];
    if (l == null) return;
    final s = _seen[id];
    if (s == null || !s.autoplay) {
      if (s == null && id != videoNoteDraftId) {
        _live.remove(id);
        l.player.removeListener(_tick);
        await l.player.close();
      } else if (l.ready) {
        await l.player.pause();
        await l.player.seek(0);
        await l.player.setVolume(0);
      }
      _balance();
      return;
    }
    if (!l.ready) return;
    await l.player.setVolume(0);
    await l.player.setLooping(true);
    await l.player.seek(0);
    await l.player.play();
  }


  /// Players for the circles on screen that play by themselves, the earliest first, up to [maxLive]; the players of
  /// circles gone from the screen go (not the one with sound, nor the take being looked at).
  void _balance() {
    for (final id in _live.keys.toList()) {
      if (id == sound || id == videoNoteDraftId || _seen.containsKey(id)) continue;
      final l = _live.remove(id)!;
      l.player.removeListener(_tick);
      unawaited(l.player.close());
    }
    for (final e in _seen.entries) {
      if (_live.length >= maxLive) break;
      final path = e.value.path;
      if (!e.value.autoplay || path == null || _live.containsKey(e.key)) continue;
      _ensure(e.key, path);
    }
  }

  /// [id]'s player, opening (muted and looped unless it is the one with sound); `null` where there is no player.
  _Live? _ensure(String id, String path) {
    final have = _live[id];
    if (have != null && have.path == path) return have;
    if (have != null) {
      _live.remove(id);
      have.player.removeListener(_tick);
      unawaited(have.player.close());
    }
    final make = CirclePlayers.create;
    if (make == null || !CirclePlayers.plays(path)) return null;
    final l = _Live(make(path), path);
    _live[id] = l;
    l.player.addListener(_tick);
    unawaited(() async {
      try {
        await l.player.open();
        // Closed while it opened (scrolled away, the chat left): nothing more
        if (_live[id] != l) {
          l.failed = true;
          return;
        }
        l.ready = true;
        if (sound != id) {
          await l.player.setVolume(0);
          await l.player.setLooping(true);
          await l.player.play();
          // A new player makes the session mixable again (video_player's mixWithOthers): the circle with sound keeps it
          if (_audioHeld) await VoiceNotes.instance?.takeAudio().catchError((Object _) {});
        }
      } on Object catch (e) {
        debugPrint('circle: ${id.length > 8 ? id.substring(0, 8) : id}: not playable: $e');
        l.failed = true;
      } finally {
        if (!l.opened.isCompleted) l.opened.complete();
        _changed();
      }
    }());
    return l;
  }

  Future<void> _whenReady(_Live l) => l.opened.future;

  /// A player moved: the rings follow, and the circle with sound that played to its end goes back to its loop.
  void _tick() {
    final id = sound;
    if (id != null) {
      final p = playerOf(id);
      if (p != null && p.completed && !p.playing) {
        unawaited(stopSound());
        return;
      }
    }
    _changed();
  }

  bool _pending = false;

  /// Listeners hear of a change; while the framework builds or unmounts (a circle leaving the screen, the chat
  /// closing), after that frame instead, when the tree may change again.
  void _changed() {
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      notifyListeners();
      return;
    }
    if (_pending) return;
    _pending = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _pending = false;
      notifyListeners();
    });
  }

  /// The circle with sound's file (for the floating circle).
  String? get soundPath => _soundPath;
}

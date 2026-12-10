// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (CONTROL §43, PROTOCOL §26.8, D-176; experimental). The daemon decides:
// who agreed, when recording runs, the outcome after the call (all or nothing). This state follows the daemon's
// `recording` events: it starts this device's [CallRecorder] only while the daemon says `recording`, stops it on
// anything else, answers an ask this device cannot record with "cannot", and holds what the screens show: the
// question to answer, the indicator, a short notice, the choice after the call and the recordings to make a video of.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'calls.dart';
import 'recording_align.dart';

/// This device's recorder of its own camera and microphone (the host's native one; a fake in tests). `null` where
/// the platform has none (Linux): an ask is then answered "this device cannot record".
abstract interface class CallRecorder {
  /// Bytes free where recordings are kept; `null` when unknown.
  Future<int?> freeBytes(String dir);

  /// Records this device's microphone (and with [video] its camera) into `dir/mine`, from now on.
  Future<void> start({required String dir, required bool video});

  /// Stops and finishes the files (`audio.m4a` or `video.mov`, and `timing.json` with [clockInMs] and the capture
  /// timestamps). Safe to call when nothing records.
  Future<void> stop({int? clockInMs});

  /// The screen of this device is being captured (iOS `UIScreen.isCaptured`), as it changes.
  Stream<bool> get screenCaptured;

  /// The recorder stopped writing on its own in the middle (storage full, an encoder error); what it wrote stays.
  Stream<void> get failed;

  /// Puts [left] and [right] (each side's `video.mov` or `audio.m4a`) side by side into `dir/call.mov` (`call.m4a`
  /// when neither has video) and returns its path; [deltaMs]: where [right] starts on [left]'s timeline.
  Future<String> compose({required String dir, required String left, required String right, required double deltaMs});

  /// The microphone track of `path` as mono PCM at [sampleRate], for alignment (at most [seconds] from the start).
  Future<Float32List?> pcm(String path, {required int sampleRate, required int seconds});

  /// Opens the system's share sheet for these files (export to an editor).
  Future<void> share(List<String> paths);
}

/// What one second of recording takes, roughly: 1080p HEVC at about 4 GB an hour, audio far less (RECORDING §2).
const int recordBytesPerSecondVideo = 4 * 1000 * 1000 * 1000 ~/ 3600;
const int recordBytesPerSecondAudio = 24 * 1000;

/// Below this many minutes of free space the app does not start a recording, and does not agree to one.
const int recordMinMinutes = 2;

/// While this device records, its free space is measured this often: for the minutes left on the indicator, and to
/// stop in time (RECORDING §2).
const Duration recordSpaceEvery = Duration(seconds: 10);

/// With less free space than this many seconds of recording, the recording stops for everyone while the files can
/// still be finished cleanly, instead of the writer failing on a full disk.
const int recordStopSeconds = 60;

/// A short line the call screen shows for a few seconds.
enum RecordNotice {
  declined,
  cannot,
  noAnswer,
  withdrawn,
  noSpace,
  failed,
  stoppedByContact,
  unavailableHere,

  /// This device stopped the recording for everyone: its storage was almost full.
  full,

  /// This device stopped the recording for everyone: its recorder stopped writing.
  broke,
}

mixin RecordingMixin on CallsMixin {
  /// The platform's recorder; `null`: this device cannot record itself.
  CallRecorder? callRecorder;

  /// The recordings the daemon reported, by call ID (newest state).
  final Map<String, RecordingInfo> recordingsByCall = {};

  /// What the call screen says for a moment, and about which call.
  RecordNotice? recordNotice;
  String? _noticeCall;
  Timer? _noticeTimer;

  /// Minutes of recording this device's free space allows: measured when this person asks or agrees, then every
  /// [recordSpaceEvery] while this device records.
  int? recordMinutesLeft;

  /// The contact's screen is being captured (their device said so; an honest client's courtesy, RECORDING §6).
  final Set<String> contactCapturesScreen = {};

  String? _capturingCall;
  Future<void>? _finishing;
  Timer? _spaceTimer;
  StreamSubscription<void>? _failSub;

  /// Why this device stopped a recording itself, by call: the note shown instead of "Recording stopped".
  final Map<String, RecordNotice> _ownStop = {};
  StreamSubscription<bool>? _screenSub;

  /// The recording of the call on this device, if any.
  RecordingInfo? get liveRecording {
    final id = activeCall?.id;
    return id == null ? null : recordingsByCall[id];
  }

  /// The call on this device may be recorded now: the daemon allows it, this device records, the call runs, nothing
  /// is asked or recorded yet.
  bool get canAskRecording {
    final c = activeCall;
    if (c == null || c.over || c.stage != CallStage.connected || !c.canRecord || callRecorder == null) return false;
    final r = liveRecording;
    return r == null || r.phase == RecordPhase.declined;
  }

  /// The contact's question that waits for this person's answer.
  RecordingInfo? get recordQuestion {
    final r = liveRecording;
    return r != null && !r.byMe && r.phase == RecordPhase.asking && r.answered == null ? r : null;
  }

  /// A recording whose choice after the call waits for this person, once no call runs (and it was not put aside).
  RecordingInfo? get recordChoice {
    if (activeCall != null && !activeCall!.over) return null;
    for (final r in recordingsByCall.values) {
      if (r.phase == RecordPhase.stopped && r.mine == null && !_choiceAside.contains(r.call)) return r;
    }
    return null;
  }

  final Set<String> _choiceAside = {};

  /// The person closed the choice without choosing: it waits in the chat (the 7 days run on).
  void putRecordChoiceAside(String call) {
    _choiceAside.add(call);
    safeNotify();
  }

  /// The chat's Decide: the choice comes back.
  void bringRecordChoiceBack(String call) {
    _choiceAside.remove(call);
    safeNotify();
  }

  /// The file offers that carried recordings' files (both sides'), which the chat shows as part of the recording.
  Set<String> get recordingFileIds => {
        for (final r in recordingsByCall.values)
          for (final t in r.tracks) ?t.file,
      };

  /// The same files by link, announced name and exact size (`<link>/<name>/<size>`): a file the window knows only from
  /// its own send, before the recording's event names its offer, is still recognised.
  Set<String> get recordingFileKeys => {
        for (final r in recordingsByCall.values)
          for (final t in r.tracks) '${r.linkId}/${t.name}/${t.size}',
      };

  /// [f] is one of a recording's files.
  bool isRecordingFile(FileInfo? f, Set<String> ids, Set<String> keys) =>
      f != null && (ids.contains(f.id) || keys.contains('${f.linkId}/${f.name}/${f.size}'));

  /// The recordings with one contact that still mean something (waiting, being exchanged, ready, discarded).
  List<RecordingInfo> recordingsWith(String linkId) => [
        for (final r in recordingsByCall.values)
          if (r.linkId == linkId && r.phase != RecordPhase.declined && r.phase != RecordPhase.asking) r,
      ]..sort((a, b) => b.askedMs.compareTo(a.askedMs));

  /// After an unlock or a resume: what the daemon holds.
  Future<void> refreshRecordings() async {
    try {
      for (final r in await daemon.recordings()) {
        recordingsByCall[r.call] = r;
        _composeWhenReady(r);
      }
    } on Object catch (_) {
      // An older daemon without recordings: nothing to show.
    }
    safeNotify();
  }

  /// Starts following the screen capture of this device (once, at startup).
  void watchScreenCapture() {
    final rec = callRecorder;
    if (rec == null || _screenSub != null) return;
    _screenSub = rec.screenCaptured.listen((captured) {
      final id = activeCall?.id;
      if (id == null || activeCall!.over) return;
      unawaited(daemon.recordScreen(id, captured: captured).then((_) {}, onError: (Object _) {}));
    });
  }

  /// A `recording` event (or reply).
  void onRecordingEvent(RecordingInfo r) {
    final before = recordingsByCall[r.call];
    recordingsByCall[r.call] = r;
    final mine = activeCall?.id == r.call;
    // Capture follows the daemon, never the other way round
    if (r.capturing && r.dir != null && _capturingCall == null && callRecorder != null) {
      unawaited(_startCapture(r));
    } else if (!r.capturing && _capturingCall == r.call) {
      unawaited(_stopCapture(r));
    }
    if (mine && r.phase == RecordPhase.asking && !r.byMe && r.answered == null && callRecorder == null) {
      // This device cannot record itself: answered for the person, who is told why
      unawaited(daemon.recordConsent(r.call, audio: false, cannot: true).then(onRecordingEvent, onError: (Object _) {}));
      _notice(r.call, RecordNotice.unavailableHere);
    }
    // This side's own Cancel needs no note
    if (mine && r.phase == RecordPhase.declined && before?.phase == RecordPhase.asking && r.byMe &&
        r.reason != 'withdrawn') {
      _notice(
          r.call,
          switch (r.reason) {
            'contact_cannot' => RecordNotice.cannot,
            'no_answer' => RecordNotice.noAnswer,
            _ => RecordNotice.declined,
          });
    }
    if (mine && r.phase == RecordPhase.declined && before?.phase == RecordPhase.asking && !r.byMe) {
      if (r.reason == 'withdrawn') _notice(r.call, RecordNotice.withdrawn);
    }
    if (mine && r.phase == RecordPhase.stopped && before?.phase == RecordPhase.recording) {
      _notice(r.call, _ownStop.remove(r.call) ?? RecordNotice.stoppedByContact);
    }
    _composeWhenReady(r);
    safeNotify();
  }

  /// Once everyone's recording is here, the one video is made by itself (RECORDING §4: every device composes the same
  /// video); one made before (a restart) is found on disk. A failed one waits for the chat's Make the video.
  void _composeWhenReady(RecordingInfo r) {
    final dir = r.dir;
    if (r.phase != RecordPhase.sending || !r.complete || dir == null || callRecorder == null) return;
    if (composed.containsKey(r.call) || composing.contains(r.call) || composeFailed.contains(r.call)) return;
    for (final name in const ['call.mov', 'call.m4a']) {
      if (File('$dir/$name').existsSync()) {
        composed[r.call] = '$dir/$name';
        return;
      }
    }
    unawaited(makeRecordingVideo(r.call));
  }

  /// A `call` event: the contact's screen capture flag rides on it.
  @override
  void onCallInfo(CallInfo info) {
    super.onCallInfo(info);
    if (info.contactCapturesScreen) {
      contactCapturesScreen.add(info.call);
    } else {
      contactCapturesScreen.remove(info.call);
    }
  }

  /// The person taps Record: the daemon asks the contact (voice, and the camera in a video call).
  Future<void> askRecording() async {
    final c = activeCall;
    final rec = callRecorder;
    if (!canAskRecording || c == null || rec == null || c.id == null) return;
    final free = await _freeBytes(rec);
    if (free != null) {
      recordMinutesLeft = free ~/ _bytesPerSecond(c.video) ~/ 60;
      if (recordMinutesLeft! < recordMinMinutes) {
        _notice(c.id!, RecordNotice.noSpace);
        safeNotify();
        return;
      }
    }
    try {
      onRecordingEvent(await daemon.recordAsk(c.id!, video: c.video));
    } on Object catch (e) {
      debugPrint('recording: ask failed: ${e.runtimeType}');
      _notice(c.id!, RecordNotice.failed);
      safeNotify();
    }
  }

  /// The answer to the contact's question. A yes needs room for a few minutes of recording here: without it this device
  /// answers that it cannot record (the asker reads that), and this person is told why.
  Future<void> answerRecording(bool allow) async {
    final q = recordQuestion;
    if (q == null) return;
    final rec = callRecorder;
    if (allow && rec != null) {
      final free = await _freeBytes(rec);
      if (free != null) {
        recordMinutesLeft = free ~/ _bytesPerSecond(q.video) ~/ 60;
        if (recordMinutesLeft! < recordMinMinutes) {
          _notice(q.call, RecordNotice.noSpace);
          try {
            onRecordingEvent(await daemon.recordConsent(q.call, audio: false, cannot: true));
          } on Object catch (e) {
            debugPrint('recording: answer failed: ${e.runtimeType}');
          }
          safeNotify();
          return;
        }
      }
    }
    try {
      onRecordingEvent(
          await daemon.recordConsent(q.call, audio: allow, video: q.video ? allow : null));
    } on Object catch (e) {
      debugPrint('recording: answer failed: ${e.runtimeType}');
    }
  }

  /// Stops the recording (or withdraws the ask) for everyone.
  Future<void> stopRecording() async {
    final r = liveRecording;
    if (r == null || (r.phase != RecordPhase.recording && r.phase != RecordPhase.asking)) return;
    try {
      onRecordingEvent(await daemon.recordStop(r.call));
    } on Object catch (e) {
      debugPrint('recording: stop failed: ${e.runtimeType}');
    }
  }

  /// The choice after the call. "Send" waits until this device finished writing its files.
  Future<void> decideRecording(String call, {required bool send}) async {
    if (send) await _finishing;
    try {
      onRecordingEvent(await daemon.recordDecide(call, send: send));
    } on Object catch (e) {
      debugPrint('recording: choice failed: ${e.runtimeType}');
    }
  }

  /// Deletes a finished recording on this device (the contact keeps theirs).
  Future<void> deleteRecording(String call) async {
    try {
      final left = await daemon.recordDelete(call);
      recordingsByCall.remove(call);
      for (final r in left) {
        recordingsByCall[r.call] = r;
      }
    } on Object catch (e) {
      debugPrint('recording: delete failed: ${e.runtimeType}');
    }
    safeNotify();
  }

  void _notice(String call, RecordNotice n) {
    recordNotice = n;
    _noticeCall = call;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (_noticeCall == call) {
        recordNotice = null;
        safeNotify();
      }
    });
  }

  Future<void> _startCapture(RecordingInfo r) async {
    final rec = callRecorder;
    final dir = r.dir;
    if (rec == null || dir == null) return;
    _capturingCall = r.call;
    try {
      await rec.start(dir: dir, video: r.video);
    } on Object catch (e) {
      // The camera or microphone would not record: stop for everyone rather than record one side only
      debugPrint('recording: capture failed: ${e.runtimeType}');
      _capturingCall = null;
      _notice(r.call, RecordNotice.failed);
      unawaited(daemon.recordStop(r.call).then(onRecordingEvent, onError: (Object _) {}));
      return;
    }
    if (_capturingCall != r.call) return;
    // A side that stops recording in the middle stops it for everyone (one side only is no recording, D-176)
    _failSub = rec.failed.listen((_) => _stopForEveryone(r.call, RecordNotice.broke));
    _spaceTimer = Timer.periodic(recordSpaceEvery, (_) => unawaited(_checkSpace(r.call, r.video)));
    unawaited(_checkSpace(r.call, r.video));
  }

  void _unwatchCapture() {
    _spaceTimer?.cancel();
    _spaceTimer = null;
    unawaited(_failSub?.cancel());
    _failSub = null;
  }

  static int _bytesPerSecond(bool video) => video ? recordBytesPerSecondVideo : recordBytesPerSecondAudio;

  static Future<int?> _freeBytes(CallRecorder rec) async {
    try {
      return await rec.freeBytes('');
    } on Object catch (_) {
      return null;
    }
  }

  /// The free space while this device records: the minutes left, and the stop before the storage is full.
  Future<void> _checkSpace(String call, bool video) async {
    final rec = callRecorder;
    if (rec == null || _capturingCall != call) return;
    final free = await _freeBytes(rec);
    if (free == null || _capturingCall != call) return;
    recordMinutesLeft = free ~/ _bytesPerSecond(video) ~/ 60;
    if (free < _bytesPerSecond(video) * recordStopSeconds) _stopForEveryone(call, RecordNotice.full);
    safeNotify();
  }

  /// This device cannot go on recording: the daemon stops it for everyone, and this person reads why.
  void _stopForEveryone(String call, RecordNotice why) {
    if (_capturingCall != call || _ownStop.containsKey(call)) return;
    _unwatchCapture();
    _ownStop[call] = why;
    _notice(call, why);
    unawaited(daemon.recordStop(call).then(onRecordingEvent, onError: (Object _) {
      _ownStop.remove(call);
    }));
  }

  Future<void> _stopCapture(RecordingInfo r) async {
    final rec = callRecorder;
    _capturingCall = null;
    _unwatchCapture();
    if (rec == null) return;
    final done = Completer<void>();
    _finishing = done.future;
    try {
      await rec.stop(clockInMs: r.clockInMs);
    } on Object catch (e) {
      debugPrint('recording: finishing failed: ${e.runtimeType}');
    } finally {
      done.complete();
    }
  }

  /// Recordings being composed into one video now, and the videos made (call ID → path).
  final Set<String> composing = {};
  final Map<String, String> composed = {};

  /// Recordings whose video could not be made.
  final Set<String> composeFailed = {};

  /// The sample rate the microphones are read at for alignment: enough for the speech envelope, light on memory.
  static const alignRate = 8000;

  /// Makes the one video of a recording both sides sent: the side that asked on the left on every device (the same
  /// layout from the same files), placed on one timeline from the clocks and then the microphones (RECORDING §4).
  Future<void> makeRecordingVideo(String call) async {
    final r = recordingsByCall[call];
    final rec = callRecorder;
    final dir = r?.dir;
    if (r == null || rec == null || dir == null || !r.complete || composing.contains(call)) return;
    composing.add(call);
    composeFailed.remove(call);
    safeNotify();
    try {
      final mine = await _side('$dir/mine');
      final theirs = await _side('$dir/theirs');
      if (mine == null || theirs == null) throw const FileSystemException('a side has no recording');
      final (left, right) = r.byMe ? (mine, theirs) : (theirs, mine);
      final rtt = (left.clockInMs != null && right.clockInMs != null) ? left.clockInMs! + right.clockInMs! : null;
      RecordingTiming timing(_Side s) => RecordingTiming(startWallMs: s.startWallMs, samples: [
            if (s.clockInMs != null && rtt != null)
              ClockSample(localMs: s.clockInMs!.toDouble(), remoteMs: 0, rttMs: rtt.toDouble()),
          ]);
      final pcmL = await rec.pcm(left.media, sampleRate: alignRate, seconds: 600);
      final pcmR = await rec.pcm(right.media, sampleRate: alignRate, seconds: 600);
      final a = await compute(_align, (timing(left), timing(right), pcmL, pcmR));
      composed[call] = await rec.compose(dir: dir, left: left.media, right: right.media, deltaMs: a);
    } on Object catch (e) {
      debugPrint('recording: the video was not made: ${e.runtimeType}');
      composeFailed.add(call);
    } finally {
      composing.remove(call);
      safeNotify();
    }
  }

  /// Hands the separate full-quality files of both sides to the system's share sheet (for an editor).
  Future<void> exportRecordingTracks(String call) async {
    final r = recordingsByCall[call];
    final dir = r?.dir;
    final rec = callRecorder;
    if (r == null || dir == null || rec == null) return;
    final paths = <String>[
      for (final side in ['mine', 'theirs'])
        for (final name in ['video.mov', 'audio.m4a', 'timing.json'])
          if (File('$dir/$side/$name').existsSync()) '$dir/$side/$name',
    ];
    try {
      await rec.share(paths);
    } on Object catch (e) {
      debugPrint('recording: share failed: ${e.runtimeType}');
    }
  }

  /// The composed video of a recording, to share.
  Future<void> shareRecordingVideo(String call) async {
    final p = composed[call];
    if (p == null) return;
    try {
      await callRecorder?.share([p]);
    } on Object catch (e) {
      debugPrint('recording: share failed: ${e.runtimeType}');
    }
  }

  static Future<_Side?> _side(String d) async {
    final media = File('$d/video.mov').existsSync()
        ? '$d/video.mov'
        : File('$d/audio.m4a').existsSync()
            ? '$d/audio.m4a'
            : null;
    if (media == null) return null;
    var start = 0;
    int? clock;
    try {
      final j = jsonDecode(await File('$d/timing.json').readAsString());
      if (j is Map<String, Object?>) {
        start = (j['start_wall_ms'] as num?)?.toInt() ?? 0;
        clock = (j['clock_in_ms'] as num?)?.toInt();
      }
    } on Object catch (_) {
      // No timing: the files' own start (alignment falls back to the microphones, or none)
    }
    return _Side(media, start, clock);
  }

  /// The model goes away or the session ended: nothing keeps recording.
  Future<void> clearRecordings() async {
    if (_capturingCall != null) {
      _capturingCall = null;
      try {
        await callRecorder?.stop();
      } on Object catch (_) {}
    }
    _noticeTimer?.cancel();
    await _screenSub?.cancel();
    _screenSub = null;
    recordingsByCall.clear();
    contactCapturesScreen.clear();
    recordNotice = null;
  }
}

class _Side {
  const _Side(this.media, this.startWallMs, this.clockInMs);
  final String media;
  final int startWallMs;
  final int? clockInMs;
}

double _align((RecordingTiming, RecordingTiming, Float32List?, Float32List?) x) =>
    align(a: x.$1, b: x.$2, pcmA: x.$3, pcmB: x.$4, sampleRate: RecordingMixin.alignRate, twoWay: true).deltaMs;

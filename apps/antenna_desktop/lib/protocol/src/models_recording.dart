// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (x-control/9, CONTROL §43, PROTOCOL §26.8, D-176; experimental): the
// replies and the event. A part of models.dart. The daemon decides; the app records into [RecordingInfo.dir] only while
// [RecordingInfo.phase] is `recording`.

part of 'models.dart';

/// Where a recording stands (`phase`).
abstract final class RecordPhase {
  static const asking = 'asking';
  static const recording = 'recording';
  static const stopped = 'stopped';
  static const sending = 'sending';
  static const discarded = 'discarded';
  static const declined = 'declined';
}

/// A file of a recording.
final class RecordTrackInfo {
  const RecordTrackInfo({required this.mine, required this.name, required this.size, required this.here, this.file});

  factory RecordTrackInfo.fromJson(Json j) => RecordTrackInfo(
    mine: _optStr(j, 'side') == 'mine',
    name: _str(j, 'name'),
    size: _optInt(j, 'size') ?? 0,
    here: _bool(j, 'here'),
    file: _optStr(j, 'file'),
  );

  /// This device recorded it (otherwise the contact's).
  final bool mine;

  /// `audio.m4a`, `video.mov` or `timing.json`.
  final String name;
  final int size;

  /// It is on this device.
  final bool here;

  /// The file offer that carried it.
  final String? file;
}

/// A recording (`recording` reply and event, an item of `recordings`).
final class RecordingInfo {
  const RecordingInfo({
    required this.call,
    required this.contact,
    required this.linkId,
    required this.byMe,
    required this.video,
    required this.phase,
    required this.askedMs,
    this.answered,
    this.startedMs,
    this.stoppedMs,
    this.untilMs,
    this.mine,
    this.theirs,
    this.reason,
    this.dir,
    this.tracks = const [],
    this.clockInMs,
    this.complete = false,
  });

  factory RecordingInfo.fromJson(Json j) => RecordingInfo(
    call: _str(j, 'call'),
    contact: _optStr(j, 'contact') ?? '',
    linkId: _optStr(j, 'link_id') ?? '',
    byMe: _bool(j, 'by_me'),
    video: _strList(j, 'kinds').contains('video'),
    phase: _optStr(j, 'phase') ?? RecordPhase.declined,
    answered: j['answered'] is bool ? j['answered'] as bool : null,
    askedMs: _optInt(j, 'asked_ms') ?? 0,
    startedMs: _optInt(j, 'started_ms'),
    stoppedMs: _optInt(j, 'stopped_ms'),
    untilMs: _optInt(j, 'until_ms'),
    mine: _optStr(j, 'mine'),
    theirs: _optStr(j, 'theirs'),
    reason: _optStr(j, 'reason'),
    dir: _optStr(j, 'dir'),
    tracks: [for (final t in _list(j, 'tracks')) RecordTrackInfo.fromJson(t)],
    clockInMs: _optInt(j, 'clock_in_ms'),
    complete: _bool(j, 'complete'),
  );

  /// 32 hex: the call's ID.
  final String call;
  final String contact;
  final String linkId;

  /// This side asked.
  final bool byMe;

  /// Video is recorded with the voice.
  final bool video;

  /// [RecordPhase].
  final String phase;

  /// This side's answer to the contact's ask.
  final bool? answered;
  final int askedMs;
  final int? startedMs;
  final int? stoppedMs;

  /// When the current wait ends (the answers, or the choice after the call).
  final int? untilMs;

  /// `send` or `discard`.
  final String? mine;
  final String? theirs;

  /// `contact_declined`, `contact_cannot`, `you_declined`, `no_answer`, `withdrawn`, `call_ended`, `level`,
  /// `contact_discarded`, `you_discarded`, `expired`.
  final String? reason;

  /// The recording's folder: this device writes `mine/`, the contact's files arrive in `theirs/`.
  final String? dir;
  final List<RecordTrackInfo> tracks;

  /// The call's clock sample (CONTROL §43): for alignment.
  final int? clockInMs;

  /// Everyone sent and every file is here.
  final bool complete;

  bool get capturing => phase == RecordPhase.recording;

  @override
  String toString() => 'RecordingInfo($phase, byMe: $byMe)';
}

/// `recording`.
final class RecordingReply extends Reply {
  const RecordingReply(this.info);
  final RecordingInfo info;
}

/// `recordings`, newest first.
final class RecordingsReply extends Reply {
  const RecordingsReply(this.recordings);
  final List<RecordingInfo> recordings;
}

/// A recording changed (`recording` event).
final class RecordingEvent extends XEvent {
  const RecordingEvent(this.info);
  final RecordingInfo info;
}

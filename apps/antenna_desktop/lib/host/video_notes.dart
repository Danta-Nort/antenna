// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (D-213) on the iPhone and on Android: recording with the phone's own camera stack over the
// `antenna/videonote` channel (ios/Runner/AntennaVideoNote.swift; on Android android/app/src/main/kotlin/com/stillbyte/
// antenna/AntennaVideoNote.kt with VideoNoteRecorder.kt: Camera2, GLES, MediaCodec and MediaMuxer, the same file). The
// window draws everything (the round preview, the ring timer, the bar); the Runner records, shows the camera's live
// picture through a Flutter texture, and reports.
//
// - `permission` → `granted` | `denied` | `undetermined`: the camera and the microphone together (`denied` when
//   either was refused); `requestPermission` → bool: the system's questions, once each, with the Info.plist lines;
//   `openSettings`: the app's page in Settings, after a no (Android: `denied` once the system no longer asks).
// - `start {path, front}` → `{texture, front}`: an AVCaptureSession on the front camera (the back one when [front] is
//   false or the phone has no front camera) writes the take into [path] with AVAssetWriter: the centre square of the
//   picture, 720 × 720 H.264 (High profile, about 2 Mbit/s, the phone's hardware encoder), AAC mono, MPEG-4. The live
//   picture goes to the texture [texture]; [front] says it is the front camera (the window mirrors the preview, never
//   the file). Refused (`busy`) while a call is on: the call has the camera, the microphone and the audio session
//   (on Android the camera is the call's, and the start fails with `not_recording`). Android draws the same square
//   with GLES, upright from the camera's SENSOR_ORIENTATION; its encoder's own H.264 profile where it has no High.
// - `flip` → `{front}`: the other camera, without stopping the file.
// - `stop` → `{durationMs}`: the file is complete. `cancel`: stops and deletes the file.
// - `ended {durationMs}` (from the Runner): the take reached [videoNoteMaxMs], or the camera was taken away (a call,
//   the app sent to the background), and stopped itself; the file is complete. 0: it ended before its first picture,
//   and there is no file.
// - `muted` → bool: the app runs under UI tests (`-UITestsMuted YES`, `STILLBYTE_TEST_MUTED=1`): every player is
//   silent.
// The audio session is the recorder's while it records and is handed back after (as voice messages do; Android takes
// transient audio focus).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'voice_notes.dart' show MicPermission;

export 'voice_notes.dart' show MicPermission;

/// A started take: the live picture's texture and which camera it is.
@immutable
final class VideoNoteLive {
  const VideoNoteLive({required this.texture, required this.front});

  /// The Flutter texture with the camera's live picture (the centre square).
  final int texture;

  /// The front camera: the preview is mirrored (the file never is).
  final bool front;
}

/// Records video messages with the platform's own camera.
abstract interface class VideoNotes {
  /// Where the platform has it (the iPhone, Android); `null` elsewhere: the input bar's microphone records voice only.
  static VideoNotes? instance;

  /// The camera and the microphone, together.
  Future<MicPermission> permission();

  /// Asks the person (the system's dialogs, once each). True when both are allowed.
  Future<bool> requestPermission();

  /// Opens this app's page in the system's Settings.
  Future<void> openSettings();

  /// Starts recording into [path] (its folder exists), from the front camera unless [front] is false.
  Future<VideoNoteLive> start(String path, {bool front = true});

  /// The other camera, without stopping the file. True when it is the front one now.
  Future<bool> flip();

  /// Stops; the file is complete. Its length.
  Future<int> stop();

  /// Stops and deletes the file.
  Future<void> cancel();

  /// The take reached its longest and stopped itself (its length): the file is complete.
  Stream<int> get ended;

  /// The app runs under UI tests: nothing may sound.
  Future<bool> muted();
}

/// [VideoNotes] over the `antenna/videonote` channel.
final class ChannelVideoNotes implements VideoNotes {
  ChannelVideoNotes([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/videonote') {
    _ch.setMethodCallHandler(_onCall);
  }

  final MethodChannel _ch;
  final _ended = StreamController<int>.broadcast();

  Future<Object?> _onCall(MethodCall call) async {
    final a = call.arguments;
    if (call.method == 'ended' && a is Map && a['durationMs'] is num) _ended.add((a['durationMs'] as num).toInt());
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
  Future<VideoNoteLive> start(String path, {bool front = true}) async {
    final r = await _ch.invokeMethod<Map<Object?, Object?>>('start', {'path': path, 'front': front}) ?? const {};
    final texture = r['texture'];
    if (texture is! int) throw PlatformException(code: 'not_recording', message: 'no texture');
    return VideoNoteLive(texture: texture, front: r['front'] != false);
  }

  @override
  Future<bool> flip() async {
    final r = await _ch.invokeMethod<Map<Object?, Object?>>('flip') ?? const {};
    return r['front'] != false;
  }

  @override
  Future<int> stop() async {
    final r = await _ch.invokeMethod<Map<Object?, Object?>>('stop') ?? const {};
    return (r['durationMs'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<void> cancel() => _ch.invokeMethod<void>('cancel');

  @override
  Stream<int> get ended => _ended.stream;

  @override
  Future<bool> muted() async {
    try {
      return await _ch.invokeMethod<bool>('muted') ?? false;
    } on MissingPluginException {
      return false;
    }
  }
}

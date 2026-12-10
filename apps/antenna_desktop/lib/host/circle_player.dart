// SPDX-License-Identifier: AGPL-3.0-only
// The player of a video message (D-213) in the conversation: the official `video_player` plugin (AVPlayer on
// iOS and macOS, the OS's own decoder) over a file on this device: the daemon's saved copy that passed the check, or
// the owner's own recording. Nothing else is ever opened (the caller passes only those, `ui/chat/circle_bubble.dart`).
// Linux and Windows have no player ([CirclePlayers.create] is `null`): a circle there is its poster, opened like other
// videos. Tests use a fake.

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

/// One video message's player.
abstract interface class CirclePlayer implements Listenable {
  /// Opens the file; throws when it cannot be played.
  Future<void> open();

  /// Opened, with its length known.
  bool get ready;
  int get positionMs;
  int get durationMs;
  bool get playing;

  /// Played to its end (not looping).
  bool get completed;

  Future<void> play();
  Future<void> pause();
  Future<void> seek(int ms);

  /// 0 silent … 1.
  Future<void> setVolume(double v);
  Future<void> setLooping(bool on);

  /// The picture, filling its box (the video is square).
  Widget view();

  /// Lets the player and its file go.
  Future<void> close();
}

/// Where players come from.
abstract final class CirclePlayers {
  /// Makes the player of the file at [path]; `null` where this device has none (Linux, Windows).
  static CirclePlayer Function(String path)? create;

  /// The app runs under UI tests (`-UITestsMuted YES`, `STILLBYTE_TEST_MUTED=1`): every player stays at volume 0.
  static bool muted = false;

  /// The volume of a circle played with sound.
  static double get soundVolume => muted ? 0 : 1;

  /// The player reads the file inside the app's own process (D-226 item 4). A contact's circle then shows the OS
  /// thumbnail service's first frame and plays only on a tap, so no parser or codec runs on a contact's bytes beside
  /// the unlocked node without the person's action. The Mac: `true` (measured: AVPlayer's format reader and sound decoder
  /// run in the app, only the picture is decoded in `VTDecoderXPCService`). The iPhone: `false` (its MediaToolbox
  /// plays through `mediaplaybackd`; to be confirmed on a device, D-226 item 4), so a contact's circle plays by itself
  /// as D-213 asks. `true` for any host that does not say.
  static bool decodesInApp = true;

  /// The only files the player may open (`null`: any the caller passes). Android: the recorder's own takes, so the
  /// person watches the take before Send, while a contact's circle never reaches an in-app player there and plays full
  /// screen (D-226: Android has no out-of-process decoder yet).
  static bool Function(String path)? only;

  /// This device plays the circle at [path] in the app: it has a player, and the player may open that file. Anything
  /// else opens as its chat says (full screen).
  static bool plays(String path) => create != null && (only?.call(path) ?? true);

  /// Files inside [folder] only, by their path as given: a `.` or `..` step, or a sibling folder whose name starts the
  /// same, is outside.
  static bool Function(String path) inside(String folder) {
    final root = folder.endsWith('/') ? folder : '$folder/';
    return (path) =>
        path.startsWith(root) && !path.substring(root.length).split('/').any((s) => s.isEmpty || s == '.' || s == '..');
  }
}

/// [CirclePlayer] over `video_player`.
final class VideoPlayerCircle extends ChangeNotifier implements CirclePlayer {
  VideoPlayerCircle(String path)
      // Mixed with other apps' audio: a circle that plays by itself, muted, never stops the person's music
      : _c = VideoPlayerController.file(File(path), videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true)) {
    _c.addListener(notifyListeners);
  }

  final VideoPlayerController _c;
  bool _disposed = false;

  @override
  Future<void> open() async {
    await _c.initialize();
    await _c.setVolume(0);
  }

  @override
  bool get ready => _c.value.isInitialized;

  @override
  int get positionMs => _c.value.position.inMilliseconds;

  @override
  int get durationMs => _c.value.duration.inMilliseconds;

  @override
  bool get playing => _c.value.isPlaying;

  @override
  bool get completed => _c.value.isCompleted;

  @override
  Future<void> play() => _c.play();

  @override
  Future<void> pause() => _c.pause();

  @override
  Future<void> seek(int ms) => _c.seekTo(Duration(milliseconds: ms));

  @override
  Future<void> setVolume(double v) => _c.setVolume(CirclePlayers.muted ? 0 : v);

  @override
  Future<void> setLooping(bool on) => _c.setLooping(on);

  @override
  Widget view() => FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: _c.value.size.width > 0 ? _c.value.size.width : 1,
          height: _c.value.size.height > 0 ? _c.value.size.height : 1,
          child: VideoPlayer(_c),
        ),
      );

  @override
  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _c.removeListener(notifyListeners);
    dispose();
    await _c.dispose();
  }
}

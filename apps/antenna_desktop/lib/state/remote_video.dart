// SPDX-License-Identifier: AGPL-3.0-only
// When the contact's video has really started (CALLS.md §2.13). A video track alone is not a picture: an answer can
// carry a track that never sends a frame, and a voice call that took such a track for "video started" switched to the
// video screen and the loudspeaker, and was logged as a video call. The picture counts as started only once a frame
// was decoded: the renderer's first frame, or `framesDecoded` above zero in the receiver's statistics, read while a
// video track is there and nothing has been seen yet.

import 'dart:async';

import 'package:flutter/foundation.dart';

/// Decides, once, that the contact's video started.
class RemoteVideoWatch {
  RemoteVideoWatch({required this.framesDecoded, required this.onStarted, this.every = const Duration(seconds: 1)});

  /// The video frames decoded so far (`inbound-rtp`, kind `video`); 0 when none.
  final Future<int> Function() framesDecoded;

  /// Called once, on the first decoded frame.
  final void Function() onStarted;

  /// How often the statistics are read while a track waits for its first frame.
  final Duration every;

  /// A frame was decoded.
  bool get started => _started;

  bool _started = false;
  bool _closed = false;
  bool _busy = false;
  Timer? _poll;

  /// A remote video track arrived: its frames are waited for, the track itself starts nothing.
  void trackArrived() {
    if (_started || _closed || _poll != null) return;
    _poll = Timer.periodic(every, (_) => unawaited(_check()));
  }

  /// The renderer drew the first frame of the contact's video.
  void frameRendered() => _start();

  Future<void> _check() async {
    if (_busy || _started || _closed) return;
    _busy = true;
    try {
      if (await framesDecoded() > 0) _start();
    } on Object catch (e) {
      debugPrint('call: no video statistics: ${e.runtimeType}');
    } finally {
      _busy = false;
    }
  }

  void _start() {
    if (_started || _closed) return;
    _started = true;
    _poll?.cancel();
    _poll = null;
    onStarted();
  }

  void close() {
    _closed = true;
    _poll?.cancel();
    _poll = null;
  }
}

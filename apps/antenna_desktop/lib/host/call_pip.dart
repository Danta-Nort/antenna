// SPDX-License-Identifier: AGPL-3.0-only
// Picture in Picture for a video call and the camera in the background (CALLS.md §2.12), over the `antenna/pip`
// channel: once the contact's video arrives, the system can show it in a small window when the app goes to the
// background, and the call goes on.
// - The iPhone (the vendored plugin's AntennaPip.m) draws the window apart from the app. The camera keeps running
//   there where iOS allows it (an app with the `voip` background mode, built with the iOS 18 SDK or later); where it
//   stops, the channel says so and the contact is told "paused".
// - Android (AntennaCallPip.kt) shrinks the app's own screen into the window, as Meet and WhatsApp do: the channel says
//   when ([window]), the call screen then shows the contact's picture alone, and the window takes its shape from that
//   picture. The app stays visible there, so the camera keeps running.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/calls.dart';
import 'webrtc_call.dart';

/// Picture in Picture on the iPhone and Android; `null` elsewhere.
CallPip? platformCallPip() => !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android)
    ? ChannelCallPip()
    : null;

class ChannelCallPip implements CallPip {
  ChannelCallPip([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/pip');

  final MethodChannel _ch;
  VoidCallback? _waiting;
  WebRtcPeer? _peer;
  VoidCallback? _sizing;
  (int, int)? _shape;

  @override
  final ValueNotifier<bool> window = ValueNotifier(false);

  @override
  void listen({required void Function(bool paused) onCameraPaused}) {
    _ch.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case 'cameraPaused':
          onCameraPaused(args['paused'] == true);
        case 'window':
          window.value = args['shown'] == true;
      }
      return null;
    });
  }

  @override
  Future<void> start(CallPeer peer) async {
    if (peer is! WebRtcPeer) return;
    await stop();
    _peer = peer;
    _followShape(peer);
    final id = peer.remoteVideoTrackId;
    if (id != null) return _start(id);
    // The contact's video has not arrived yet: start once it does
    void ready() {
      final id = peer.remoteVideoTrackId;
      if (id == null || _peer != peer) return;
      peer.remoteVideo.removeListener(ready);
      _waiting = null;
      _start(id).ignore();
    }

    _waiting = ready;
    peer.remoteVideo.addListener(ready);
  }

  Future<void> _start(String track) async {
    try {
      final r = await _ch.invokeMapMethod<String, Object?>('start', {'track': track});
      debugPrint('call: picture in picture ${r?['pip'] == true ? 'ready' : 'unavailable'}, '
          'camera in the background ${r?['camera'] == true ? 'on' : 'off'}');
    } on PlatformException catch (e) {
      debugPrint('call: no picture in picture: ${e.code}');
    }
  }

  /// The window takes the shape of the contact's picture (Android; the iPhone sizes its own window), sent again
  /// whenever it changes (their phone turned).
  void _followShape(WebRtcPeer peer) {
    void sized() {
      final v = peer.remoteView.value;
      // As it stands upright: a frame turned a quarter is seen the other way round
      final side = v.rotation == 90 || v.rotation == 270;
      final shape = side ? (v.height.round(), v.width.round()) : (v.width.round(), v.height.round());
      if (shape.$1 <= 0 || shape.$2 <= 0 || shape == _shape || _peer != peer) return;
      _shape = shape;
      _ch.invokeMethod<void>('shape', {'width': shape.$1, 'height': shape.$2}).catchError((Object _) {});
    }

    _sizing = sized;
    peer.remoteView.addListener(sized);
  }

  @override
  Future<void> stop() async {
    final p = _peer;
    final w = _waiting;
    if (p != null && w != null) p.remoteVideo.removeListener(w);
    final s = _sizing;
    if (p != null && s != null) p.remoteView.removeListener(s);
    _sizing = null;
    _shape = null;
    _waiting = null;
    _peer = null;
    if (p != null) await _ch.invokeMethod<void>('stop');
  }
}

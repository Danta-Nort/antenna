// SPDX-License-Identifier: AGPL-3.0-only
// This device's recorder for a consented call recording (D-176, RECORDING §2) over the `antenna/recorder` channel of
// the vendored WebRTC plugin (third_party/flutter_webrtc, AntennaLocalRecorder.m): the local camera at capture quality
// (HEVC where the device encodes it) and the microphone after WebRTC's processing at 48 kHz, written into the folder
// the daemon names, with the capture timestamps next to them; and, for the composed video, the microphone as PCM,
// the side-by-side composition and the share sheet. On Android the same channel is served by the app's runner
// (android/…/AntennaRecorder.kt: HEVC on a hardware encoder, otherwise H.264 High, RECORDING R-3), fed by the call
// engine's capture path, so it is offered only where Android has calls. Elsewhere there is no recorder and an ask is
// answered "this device cannot record".

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/recording.dart';

/// The recorder where the platform has one: iOS and macOS, and Android when it has calls ([calls]: a call engine runs
/// there; the Android recorder records what the engine captures, so without one it could only fail). `null` elsewhere.
CallRecorder? platformCallRecorder({bool calls = true}) {
  if (kIsWeb) return null;
  return switch (defaultTargetPlatform) {
    TargetPlatform.iOS || TargetPlatform.macOS => ChannelCallRecorder(),
    TargetPlatform.android when calls => ChannelCallRecorder(),
    _ => null,
  };
}

class ChannelCallRecorder implements CallRecorder {
  ChannelCallRecorder([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/recorder') {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'screen' && call.arguments is Map) {
        _screen.add((call.arguments as Map)['captured'] == true);
      } else if (call.method == 'failed') {
        _failed.add(null);
      }
      return null;
    });
  }

  final MethodChannel _ch;
  final _screen = StreamController<bool>.broadcast();
  final _failed = StreamController<void>.broadcast();

  @override
  Future<int?> freeBytes(String dir) async {
    final v = await _ch.invokeMethod<Object?>('freeBytes', {'dir': dir});
    return v is num ? v.toInt() : null;
  }

  @override
  Future<void> start({required String dir, required bool video}) =>
      _ch.invokeMethod<void>('start', {'dir': dir, 'video': video});

  @override
  Future<void> stop({int? clockInMs}) => _ch.invokeMethod<void>('stop', {'clockInMs': clockInMs});

  @override
  Stream<bool> get screenCaptured async* {
    final now = await _ch.invokeMethod<bool>('screenCaptured');
    if (now == true) yield true;
    yield* _screen.stream;
  }

  @override
  Stream<void> get failed => _failed.stream;

  @override
  Future<String> compose({required String dir, required String left, required String right, required double deltaMs}) async =>
      await _ch.invokeMethod<String>('compose', {'dir': dir, 'left': left, 'right': right, 'deltaMs': deltaMs}) ?? '';

  @override
  Future<Float32List?> pcm(String path, {required int sampleRate, required int seconds}) =>
      _ch.invokeMethod<Float32List>('pcm', {'path': path, 'rate': sampleRate, 'seconds': seconds});

  @override
  Future<void> share(List<String> paths) => _ch.invokeMethod<void>('share', {'paths': paths});
}

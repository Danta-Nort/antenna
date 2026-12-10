// SPDX-License-Identifier: AGPL-3.0-only
// The in-app camera (#513, Signal's input bar): a photo or a video taken right from a chat, or from the camera capsule
// at the top of Chats. The iPhone answers on `antenna/camera` (ios/Runner/AntennaCamera.swift: the system's camera
// screen, full screen, photo and video).
//
// - `capture` → the path of what was taken, in the app's temporary folder, or `null` when the person cancelled. The
//   file is what any picked photo or video is: the composer stages it and Send shares it as media (D-165, originals).
// - Errors come back as [CameraException]: `unavailable` (no camera: a simulator, a device without one, the camera
//   restricted), `denied` (the person said no to the camera), anything else `failed`. A second capture while one is on
//   screen is `busy` and ends as nothing taken.
// - `openSettings`: the app's page in Settings, to allow the camera after a no.
//
// Separate from [PhonePlatform] so the many test fakes of that interface need nothing; a fake [CameraCapture] stands
// in for the camera in tests.

import 'package:flutter/services.dart';

/// Why the camera gave nothing.
enum CameraProblem {
  /// No camera this app can use here (a simulator, a device without one, the camera restricted by Screen Time).
  unavailable,

  /// The person said no to the camera: Settings › Antenna › Camera turns it on.
  denied,

  /// The camera screen could not open or the file could not be written.
  failed,
}

final class CameraException implements Exception {
  const CameraException(this.problem, [this.detail]);

  final CameraProblem problem;

  /// The platform's English detail, for the log only.
  final String? detail;

  @override
  String toString() => 'CameraException(${problem.name}${detail == null ? '' : ': $detail'})';
}

/// Takes a photo or a video with the device's camera.
abstract interface class CameraCapture {
  /// Where the platform has one (the iPhone); `null` elsewhere: the composer offers no camera.
  static CameraCapture? instance;

  /// Opens the camera; the path of the photo or video taken, or `null` when the person cancelled. Throws
  /// [CameraException].
  Future<String?> capture();

  /// Opens this app's page in the system's Settings (to allow the camera after a no).
  Future<void> openSettings();
}

/// [CameraCapture] over the `antenna/camera` channel.
final class ChannelCameraCapture implements CameraCapture {
  const ChannelCameraCapture();

  static const _channel = MethodChannel('antenna/camera');

  @override
  Future<String?> capture() async {
    try {
      return await _channel.invokeMethod<String>('capture');
    } on PlatformException catch (e) {
      // A capture already on screen: this tap joins nothing and takes nothing
      if (e.code == 'busy') return null;
      throw CameraException(
          switch (e.code) {
            'unavailable' => CameraProblem.unavailable,
            'denied' => CameraProblem.denied,
            _ => CameraProblem.failed,
          },
          e.message);
    } on MissingPluginException {
      // A build without the camera's channel
      throw const CameraException(CameraProblem.unavailable);
    }
  }

  @override
  Future<void> openSettings() => _channel.invokeMethod<void>('openSettings');
}

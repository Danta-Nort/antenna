// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's OS side: the app's folders, the camera's QR scanner for invites (D-152), the photo picker and the
// smaller copies of photos and videos (D-159), and parking the core while the app is in the background (D-164). iOS
// answers on `antenna/ios` (ios/Runner/AntennaPlatform.swift: Apple's VisionKit scanner, PHPicker), Android on
// `antenna/android` (android/…/AntennaPlatform.kt: ZXing, the system Photo Picker, Media3, D-142). Android's other calls
// (notifications, sharing, staying connected) are in lib/phone/android_phone.dart.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'smaller_media.dart';

/// The app's folders inside its container (made 0700; the whole Antenna folder excluded from backups and device
/// transfers).
final class PhonePaths {
  const PhonePaths({required this.core, required this.links, required this.touchId, this.deviceKey});

  /// The core's data (keystore, encrypted database).
  final String core;

  /// Received files (`<contact>/inbox`).
  final String links;

  /// The Face ID key blobs.
  final String touchId;

  /// The phone's device key (D-164, D-168) when the platform hands it to the Dart side (Android: the core is a shared
  /// library loaded by Dart). The iPhone's Runner gives it to the core itself, so it is `null` there.
  final Uint8List? deviceKey;
}

/// What the app asks of iOS.
abstract interface class PhonePlatform {
  Future<PhonePaths> paths();

  /// The camera can scan QR codes here (VisionKit on a supported iPhone, a camera on Android).
  Future<bool> canScanQr();

  /// Opens the scanner; the text of the first QR code it reads, or `null` when the person closed it. [prompt]: the
  /// line under the viewfinder where the platform's scanner shows one (Android).
  Future<String?> scanQr({String prompt = ''});

  /// Opens the system's photo picker for one photo or video; the path of an untouched copy of the original the person
  /// picked (the camera's HEIC or HEVC file, with its metadata, D-159), or `null` when they closed it.
  Future<String?> pickMedia();
}

/// Parking the core while the app is in the background (D-164): the core closes its node and gives the data folder up
/// to the Notification Service Extension, under a background task, and takes it back when the app returns.
abstract interface class ParkHost {
  /// 1 parked, 2 locked instead (the node could not open again by itself), 0 nothing was unlocked, < 0 no core.
  Future<int> park();

  /// 0, or < 0 (no core, or the data folder stayed busy).
  Future<int> resume();
}

/// The iPhone's side may give the core's files up by itself, when a background task expires before a park finished or
/// when the app was launched in the background and never parked (T-14). The app's next resume then takes them back.
abstract interface class ParkReleases {
  /// Whether the core was released that way since the last call (the flag is cleared).
  Future<bool> takeReleased();
}

final class ChannelPhonePlatform implements PhonePlatform, ParkHost, ParkReleases {
  const ChannelPhonePlatform();

  static final _channel = MethodChannel(Platform.isAndroid ? 'antenna/android' : 'antenna/ios');

  @override
  Future<PhonePaths> paths() async {
    final p = await _channel.invokeMapMethod<String, String>('paths') ?? const {};
    final core = p['core'], links = p['links'], touch = p['touchid'], key = p['deviceKey'];
    if (core == null || links == null || touch == null) throw StateError('${_channel.name}: no folders');
    Uint8List? deviceKey;
    if (key != null) {
      try {
        final k = base64.decode(key);
        if (k.length == 32) deviceKey = k;
      } on FormatException {
        // No device key: the app runs without background reads of a locked node.
      }
    }
    return PhonePaths(core: core, links: links, touchId: touch, deviceKey: deviceKey);
  }

  @override
  Future<bool> canScanQr() async {
    try {
      return await _channel.invokeMethod<bool>('canScanQr') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<String?> scanQr({String prompt = ''}) => _channel.invokeMethod<String>('scanQr', {'prompt': prompt});

  @override
  Future<String?> pickMedia() => _channel.invokeMethod<String>('pickMedia');

  /// Any file from the system's Files picker (the iPhone): the path of the app's copy, or `null` when the person closed
  /// it.
  Future<String?> pickFile() => _channel.invokeMethod<String>('pickFile');

  @override
  Future<int> park() async => await _channel.invokeMethod<int>('park') ?? -4;

  @override
  Future<int> resume() async => await _channel.invokeMethod<int>('resume') ?? -4;

  @override
  Future<bool> takeReleased() async {
    try {
      return await _channel.invokeMethod<bool>('takeReleased') ?? false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// The phone's smaller copies (`smallerMedia`), in the app's temporary folder: ImageIO and AVFoundation in the iOS
/// Runner, ImageDecoder and Media3 Transformer in the Android one.
final class ChannelSmallerMedia implements SmallerMedia {
  const ChannelSmallerMedia();

  static final _channel = MethodChannel(Platform.isAndroid ? 'antenna/android' : 'antenna/ios');

  @override
  Future<String> smallerCopy(String path) async {
    try {
      final out = await _channel.invokeMethod<String>('smallerMedia', {'path': path});
      if (out == null) throw const SmallerMediaException('no copy');
      return out;
    } on PlatformException catch (e) {
      throw SmallerMediaException(e.message ?? e.code);
    }
  }

  /// The copy and its folder (`antenna-smaller/<random>/<name>`); nothing outside that folder is touched.
  @override
  Future<void> discard(String copy) async {
    final dir = File(copy).parent;
    if (dir.parent.path.split('/').last != 'antenna-smaller') return;
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Already gone; the system clears the temporary folder too.
    }
  }
}

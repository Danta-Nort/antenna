// SPDX-License-Identifier: AGPL-3.0-only
// The OS side of adding people (CONTACTS §8, D-171): the camera's QR scanner and the system share sheet for a link.
// On the phone both come from the platform channel (iOS: VisionKit's DataScannerViewController and
// UIActivityViewController in ios/Runner/AntennaPlatform.swift; Android: ZXing and the share chooser in
// AntennaPlatform.kt); a computer has neither, so the screens hide "Scan QR code" and copy a link instead of sharing
// it. Tests put fakes here. Nothing here logs what was scanned or shared: an invite link is a secret until used.

import 'package:flutter/services.dart';

import 'phone_platform.dart';

/// The camera's QR scanner.
abstract interface class QrScanner {
  /// The camera can scan here.
  Future<bool> available();

  /// The text of the first QR code read, or `null` when the person closed the scanner. [prompt]: the line the
  /// platform's scanner shows under the viewfinder, where it has one.
  Future<String?> scan({String prompt = ''});

  /// Where the screens find it: `null` on a computer.
  static QrScanner? instance;
}

/// The system's share sheet for a piece of text.
abstract interface class TextSharer {
  /// `false` when there is no sheet to show it on (the screen then copies the text instead).
  Future<bool> share(String text);

  /// Where the screens find it: `null` on a computer.
  static TextSharer? instance;
}

/// The phone's scanner over [PhonePlatform].
final class PlatformQrScanner implements QrScanner {
  const PlatformQrScanner(this.platform);
  final PhonePlatform platform;

  @override
  Future<bool> available() => platform.canScanQr();

  @override
  Future<String?> scan({String prompt = ''}) => platform.scanQr(prompt: prompt);
}

/// The phone's share sheet (`shareText` on the platform channel).
final class ChannelTextSharer implements TextSharer {
  const ChannelTextSharer(this.channel);
  final MethodChannel channel;

  @override
  Future<bool> share(String text) async {
    try {
      return await channel.invokeMethod<bool>('shareText', {'text': text}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}

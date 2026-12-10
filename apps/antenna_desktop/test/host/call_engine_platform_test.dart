// SPDX-License-Identifier: AGPL-3.0-only
// Which platforms have calls: the vendored WebRTC plugin's (third_party/flutter_webrtc) Android, iOS and macOS. Android
// joined with its own libwebrtc (calls on Android, 2026-12-06), and a consented recording comes with it.

import 'package:antenna_desktop/host/call_recorder.dart';
import 'package:antenna_desktop/host/webrtc_call.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('Android, iOS and macOS have calls and with them recording; Linux and Windows have neither', () {
    for (final p in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = p;
      final calls = {TargetPlatform.android, TargetPlatform.iOS, TargetPlatform.macOS}.contains(p);
      expect(platformCallEngine() != null, calls, reason: '$p');
      expect(platformCallRecorder(calls: platformCallEngine() != null) != null, calls, reason: '$p');
    }
  });
}

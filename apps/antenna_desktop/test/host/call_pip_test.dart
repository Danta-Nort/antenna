// SPDX-License-Identifier: AGPL-3.0-only
// Picture in Picture's channel client (lib/host/call_pip.dart, CALLS.md §2.12): which platforms have it, and the
// `antenna/pip` messages from the platform: the camera paused in the background (the iPhone) and the app shown in the
// small window (Android), which the call screen follows.

import 'package:antenna_desktop/host/call_pip.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('the iPhone and Android have picture in picture; computers do not', () {
    for (final p in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = p;
      expect(platformCallPip() != null, p == TargetPlatform.iOS || p == TargetPlatform.android, reason: '$p');
    }
  });

  test('the platform says when the app is in the small window and when the camera pauses', () async {
    const ch = MethodChannel('antenna/pip-test');
    final pip = ChannelCallPip(ch);
    final paused = <bool>[];
    pip.listen(onCameraPaused: paused.add);
    Future<void> send(String method, Map<String, Object?> args) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
            ch.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
    expect(pip.window.value, isFalse);
    await send('window', {'shown': true});
    expect(pip.window.value, isTrue);
    await send('window', {'shown': false});
    expect(pip.window.value, isFalse);
    await send('cameraPaused', {'paused': true});
    expect(paused, [true]);
    expect(pip.window.value, isFalse, reason: 'one message does not stand for the other');
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// Group calls on Android (D-210 on the phones): the same WebRTC engine as the iPhone's, and the group call held outside
// the app by the 1:1 call's ongoing notification and service (`antenna/calls`, AntennaCalls.kt), whose End leaves the
// group call and is never taken for a 1:1 call to decline later.

import 'package:antenna_desktop/host/group_call_webrtc.dart';
import 'package:antenna_desktop/l10n/app_localizations.dart';
import 'package:antenna_desktop/phone/android_calls.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Locale;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('antenna/calls');

AppLocalizations _en() => phoneLocalizations(const Locale('en'), android: true);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    AndroidCallSystem.instance = null;
    debugDefaultTargetPlatformOverride = null;
  });

  test('group calls on the phones, the iPhone and Android; none on a computer', () {
    for (final (p, has) in [
      (TargetPlatform.iOS, true),
      (TargetPlatform.android, true),
      (TargetPlatform.macOS, false),
      (TargetPlatform.linux, false),
    ]) {
      debugDefaultTargetPlatformOverride = p;
      expect(platformGroupCallEngine() != null, has, reason: '$p');
    }
  });

  test("a group call's ongoing notification; its End leaves the group call, not a 1:1 call", () async {
    final sent = <MethodCall>[];
    messenger.setMockMethodCallHandler(_channel, (c) async {
      sent.add(c);
      return null;
    });
    final system = AndroidCallSystem(_en);
    final oneToOne = <String>[];
    final group = <String>[];
    system
      ..listen(onAnswer: (_) {}, onEnd: oneToOne.add, onMute: (_, _) {}, onReset: () {})
      ..listenGroupCall(group.add);
    final id = 'c0' * 16;
    await system.groupCallOngoing(id, 'Family', video: true);
    final a = sent.single.arguments as Map;
    expect([sent.single.method, a['id'], a['name'], a['video'], a['title'], a['end']],
        ['ongoing', id, 'Family', true, _en().callIncomingVideo, _en().callEnd]);

    Future<void> end(String id) => messenger.handlePlatformMessage(
        'antenna/calls', const StandardMethodCodec().encodeMethodCall(MethodCall('end', {'id': id})), (_) {});
    await end(id);
    expect(group, [id]);
    expect(oneToOne, isEmpty, reason: 'no 1:1 call is told, and none is declined when it rings later');
    sent.clear();
    expect(await system.incoming(id, 'Emily', video: false), isFalse);
    expect(sent.map((c) => c.method), ['incoming'], reason: 'a call with that id still rings');

    // Leaving from the app takes the notification away; a later End of that id is a 1:1 call's
    sent.clear();
    await system.groupCallOngoing('d0' * 16, 'Family', video: false);
    await system.groupCallEnded('d0' * 16);
    expect(sent.map((c) => c.method), ['ongoing', 'end']);
    await end('d0' * 16);
    expect(group, [id]);
    expect(oneToOne, ['d0' * 16]);
  });
}

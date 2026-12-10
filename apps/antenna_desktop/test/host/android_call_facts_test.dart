// SPDX-License-Identifier: AGPL-3.0-only
// A failed call's report on Android carries the phone's facts as the iPhone's does (CALLS.md §2.9): the Android side
// answers `facts` on `antenna/calls` (CallFacts.kt), and the report takes what it gives; nothing when it cannot say.

import 'package:antenna_desktop/l10n/app_localizations.dart';
import 'package:antenna_desktop/phone/android_calls.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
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
  });

  test("the phone's facts for a failed call's report come from the Android side", () async {
    messenger.setMockMethodCallHandler(_channel, (c) async {
      expect(c.method, 'facts');
      return {
        'build': '263520000',
        'os': 'Android 16',
        'device': 'Google Pixel 8',
        'network': 'wifi',
        'odd': 7,
      };
    });
    expect(await AndroidCallSystem(_en).facts(),
        {'build': '263520000', 'os': 'Android 16', 'device': 'Google Pixel 8', 'network': 'wifi'});
  });

  test('an Android side that cannot say gives nothing, and the report goes on', () async {
    messenger.setMockMethodCallHandler(_channel, (c) async => throw PlatformException(code: 'gone'));
    expect(await AndroidCallSystem(_en).facts(), isEmpty);
  });
}

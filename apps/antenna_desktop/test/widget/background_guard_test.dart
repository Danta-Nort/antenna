// SPDX-License-Identifier: AGPL-3.0-only
// The iPhone's guard over an open core in the background (T-14, T-32, docs/CHECKLIST.md "Suspend, resume, sleep"). iOS
// ends an app that is suspended while it holds a file lock in the App Group (`0xdead10cc`), and it suspends the app
// without running Dart's timers, so only a background task whose expiry releases the core can stand between the two.
// T-32 came back through a path added after T-14 (a call's VoIP push resumed the parked node in the background with no
// such task). This test reads the Runner's Swift and fails when a native path that opens the core, or reads the
// mailboxes under the data folder's lock, does so without the guard or without bounding its work by the background
// time left. The behaviour on the Dart side is in `park_test.dart`; the core's release in `antenna-mobile`.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The Swift of the app (not the extension, which iOS ends at its own deadline and which never keeps a core open).
Iterable<(String, String)> _runner() =>
    Directory('ios/Runner')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.swift'))
        .map((f) => (f.path, f.readAsStringSync()));

/// The function around [at] in [src]: from its `func` line up to [at].
String _funcBefore(String src, int at) {
  final start = src.lastIndexOf(RegExp(r'^\s*(?:[\w@]+\s+)*func ', multiLine: true), at);
  return src.substring(start < 0 ? 0 : start, at);
}

void main() {
  test('every native open of the core in the background stands under the guard', () {
    final opens = RegExp(r'antenna_mobile_resume\(|antenna_mobile_start\(');
    var seen = 0;
    for (final (path, src) in _runner()) {
      for (final m in opens.allMatches(src)) {
        seen++;
        expect(
          _funcBefore(src, m.start),
          contains('guardInBackground()'),
          reason: '$path: ${m[0]} without the background guard (T-32)',
        );
      }
    }
    expect(seen, greaterThan(0), reason: 'the resume is where it was: the test still looks at it');
  });

  test("a read of the mailboxes in the app's process is bounded by the background time left", () {
    final reads = RegExp(r'AntennaNotices\.run\(');
    var seen = 0;
    for (final (path, src) in _runner()) {
      for (final m in reads.allMatches(src)) {
        seen++;
        expect(
          _funcBefore(src, m.start),
          contains('backgroundTimeRemaining'),
          reason: '$path: a read under the data folder lock that may outlive the background time (T-32)',
        );
      }
    }
    expect(seen, greaterThan(0));
  });

  test("the guard is armed on leaving the front, at a launch in the background and at the end of a call's audio", () {
    final platform = File('ios/Runner/AntennaPlatform.swift').readAsStringSync();
    final calls = File('ios/Runner/AntennaCalls.swift').readAsStringSync();
    final leaving = platform.indexOf('didEnterBackgroundNotification');
    expect(leaving, greaterThan(0));
    expect(
      platform.substring(leaving, platform.indexOf('willEnterForegroundNotification')),
      contains('guardInBackground()'),
    );
    // The guard's expiry releases the core
    final guard = platform.indexOf('func guardInBackground()');
    expect(guard, greaterThan(0));
    expect(platform.substring(guard, platform.indexOf('\n  }\n', guard)), contains('releaseForSuspension()'));
    final deactivate = calls.indexOf('didDeactivate audioSession');
    expect(deactivate, greaterThan(0));
    expect(calls.substring(deactivate, calls.indexOf('\n  }\n', deactivate)), contains('guardInBackground()'));
    // CallKit's last call gone ends a VoIP push's hold (no Dart timer in the background)
    final forget = calls.indexOf('private func forget(');
    expect(calls.substring(forget, calls.indexOf('\n  }\n', forget)), contains('callsGone()'));
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// The `antenna/recorder` channel as the app speaks it (lib/host/call_recorder.dart): the iPhone's runner
// (AntennaLocalRecorder.m) and Android's (AntennaRecorder.kt) answer the same methods with the same arguments, and the
// recorder exists on Android only together with its calls (RECORDING R-3).

import 'package:antenna_desktop/host/call_recorder.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('antenna/recorder');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'freeBytes' => 12345678901,
        'screenCaptured' => true,
        'compose' => '/r/call.mov',
        'pcm' => Float32List.fromList([0.25, -0.5]),
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('every method carries the arguments both runners read', () async {
    final r = ChannelCallRecorder();
    expect(await r.freeBytes(''), 12345678901);
    await r.start(dir: '/r', video: true);
    await r.stop(clockInMs: 21);
    expect(await r.compose(dir: '/r', left: '/r/mine/video.mov', right: '/r/theirs/video.mov', deltaMs: -250.5),
        '/r/call.mov');
    expect(await r.pcm('/r/mine/video.mov', sampleRate: 8000, seconds: 600), [0.25, -0.5]);
    await r.share(['/r/call.mov']);
    expect([for (final c in calls) c.method], ['freeBytes', 'start', 'stop', 'compose', 'pcm', 'share']);
    expect(calls[0].arguments, {'dir': ''});
    expect(calls[1].arguments, {'dir': '/r', 'video': true});
    expect(calls[2].arguments, {'clockInMs': 21});
    expect(calls[3].arguments,
        {'dir': '/r', 'left': '/r/mine/video.mov', 'right': '/r/theirs/video.mov', 'deltaMs': -250.5});
    expect(calls[4].arguments, {'path': '/r/mine/video.mov', 'rate': 8000, 'seconds': 600});
    expect(calls[5].arguments, {
      'paths': ['/r/call.mov'],
    });
  });

  test('a start the runner refuses (no call capture on Android) is an error to the app', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'start', message: 'no call capture');
    });
    await expectLater(ChannelCallRecorder().start(dir: '/r', video: false), throwsA(isA<PlatformException>()));
  });

  test('the screen being recorded: the state now, then each change; a writer failure is an event', () async {
    final r = ChannelCallRecorder();
    final seen = <bool>[];
    final failures = <void>[];
    final sub = r.screenCaptured.listen(seen.add);
    final fsub = r.failed.listen(failures.add);
    await pumpEventQueue();
    Future<void> fromRunner(String method, [Object? args]) =>
        messenger.handlePlatformMessage(
            'antenna/recorder', const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
    await fromRunner('screen', {'captured': false});
    await fromRunner('failed');
    await pumpEventQueue();
    expect(seen, [true, false]);
    expect(failures, hasLength(1));
    await sub.cancel();
    await fsub.cancel();
  });

  test('Android has a recorder only with its calls; Linux and Windows never', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(platformCallRecorder(calls: false), isNull);
    expect(platformCallRecorder(calls: true), isA<ChannelCallRecorder>());
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(platformCallRecorder(), isA<ChannelCallRecorder>());
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(platformCallRecorder(), isNull);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(platformCallRecorder(calls: true), isNull);
  });
}

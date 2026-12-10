// SPDX-License-Identifier: AGPL-3.0-only
// "+" works every time (the owner, 2026-12-01: after a screenshot it did nothing): after the app went to the background
// and back, after a screenshot's inactive and resumed, after a cancelled pick, after a picker error, and after a pick
// that never answered (let go after a timeout). A second tap while a pick is open joins it instead of asking for
// another picker.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

/// The photo library: answers with [next] (a path, `null` for cancel, an error), or never when [hang].
final class _Platform implements PhonePlatform {
  Object? next;
  bool hang = false;
  int picks = 0;

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() {
    picks++;
    if (hang) return Completer<String?>().future;
    final n = next;
    if (n is Exception) return Future.error(n);
    return Future.value(n as String?);
  }
}

late Directory _dir;

String _photo(String name) => (File('${_dir.path}/$name')..writeAsBytesSync(const [0xff, 0xd8, 0xff, 0xe0, 0, 16])).path;

Future<(AppModel, _Platform)> _app(WidgetTester t) async {
  final platform = _Platform();
  final before = FileChooser.instance;
  FileChooser.instance = PhoneMediaChooser(platform);
  addTearDown(() => FileChooser.instance = before);
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: platform)));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await t.pumpAndSettle();
  return (m, platform);
}

/// "+" with real file work outside the fake clock.
Future<void> _plus(WidgetTester t) async {
  await t.runAsync(() async {
    await t.tap(find.byKey(const Key('attach')));
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await t.pump(const Duration(milliseconds: 300));
}

/// What the last "+" brought: the send review's files (T-29), which ✕ then closes; nothing waits in the composer.
Future<List<String>> _picked(WidgetTester t, AppModel m) async {
  await t.pumpAndSettle();
  expect(m.stagedOf(emily.linkId), isEmpty, reason: 'on the phone a pick goes to the send review');
  final review = find.byType(SendReviewPage);
  if (review.evaluate().isEmpty) return const [];
  final names = [for (final i in t.widget<SendReviewPage>(review).review.items) i.name];
  await t.tap(find.byKey(const Key('review-close')));
  await t.pumpAndSettle();
  return names;
}

Future<void> _life(WidgetTester t, List<AppLifecycleState> states) async {
  for (final s in states) {
    t.binding.handleAppLifecycleStateChanged(s);
    await t.pump();
  }
}

void main() {
  setUp(() => _dir = Directory.systemTemp.createTempSync('antenna-attach-'));
  tearDown(() {
    _dir.deleteSync(recursive: true);
    PhoneMediaChooser.pickTimeout = const Duration(minutes: 10);
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('after the background and after a screenshot "+" still picks and stages', (t) async {
    final (m, p) = await _app(t);
    p.next = _photo('one.jpg');
    await _plus(t);
    expect(await _picked(t, m), ['one.jpg']);
    // To the background and back
    await _life(t, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    p.next = _photo('two.jpg');
    await _plus(t);
    expect(await _picked(t, m), ['two.jpg']);
    // A screenshot: inactive and back
    await _life(t, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    p.next = _photo('three.jpg');
    await _plus(t);
    expect(await _picked(t, m), ['three.jpg']);
    expect(p.picks, 3);
  });

  testWidgets('after a cancelled pick and after a picker error "+" works again', (t) async {
    final (m, p) = await _app(t);
    p.next = null;
    await _plus(t);
    expect(await _picked(t, m), isEmpty);
    p.next = PlatformException(code: 'failed', message: 'no screen to show the photo picker on');
    await _plus(t);
    expect(await _picked(t, m), isEmpty);
    expect(t.takeException(), isNull, reason: 'the error ends the pick, it does not escape');
    p.next = _photo('after.jpg');
    await _plus(t);
    expect(await _picked(t, m), ['after.jpg']);
    expect(p.picks, 3);
  });

  /// Negative control (seen failing): `_pick` without the timeout (the third tap joins the hung pick forever).
  testWidgets('a pick that never answers is let go after the timeout; a tap meanwhile joins it', (t) async {
    PhoneMediaChooser.pickTimeout = const Duration(seconds: 30);
    final (m, p) = await _app(t);
    p.hang = true;
    // On the fake clock (the timeout's timer must be one the test can move)
    await t.tap(find.byKey(const Key('attach')));
    await t.pump();
    await t.tap(find.byKey(const Key('attach')));
    await t.pump();
    expect(p.picks, 1, reason: 'one picker at a time: the second tap joins the first');
    await t.pump(const Duration(seconds: 31));
    p
      ..hang = false
      ..next = _photo('later.jpg');
    await _plus(t);
    expect(p.picks, 2);
    expect(await _picked(t, m), ['later.jpg']);
  });
}

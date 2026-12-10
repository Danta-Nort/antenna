// SPDX-License-Identifier: AGPL-3.0-only
// Screenshots of the iPhone's "+" sheet with the recent photos on top (D-219) in a real iPhone simulator, light and
// dark: the system's compact picker as the app embeds it (ios/Runner/PhotoStrip.swift), All photos, Camera, File and
// Cancel under it. The app's own screens over the test's fake core; the photos are the simulator's own library, which
// the app never reads (the picker is drawn by a system process, so only `simctl io screenshot` sees it). The test asks
// for each shot by a file; `SHOTS_TEST=integration_test/plus_shots_test.dart ios/settings-shots.sh <folder>` takes
// them.
@Tags(['live'])
library;

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/photo_strip.dart';
import 'package:antenna_desktop/ui/widgets/dev_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/fake_daemon.dart';
import '../test/support/fixtures.dart';

const _shotsDir = String.fromEnvironment('SHOTS_DIR');

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

void _say(String what) => debugPrint('ANTENNA_SHOTS: $what');

Future<void> _wait(WidgetTester t, Duration d) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < d) {
    await Future<void>.delayed(const Duration(milliseconds: 16));
    await t.pump();
  }
}

Directory _requestDir() {
  try {
    final d = Directory(_shotsDir)..createSync(recursive: true);
    File('${d.path}/.probe').writeAsStringSync('probe');
    return d;
  } on FileSystemException {
    return Directory('${Directory.systemTemp.path}/shots')..createSync(recursive: true);
  }
}

Future<void> _shot(WidgetTester t, String name) async {
  final dir = _requestDir();
  final ok = File('${dir.path}/$name.ok');
  if (ok.existsSync()) ok.deleteSync();
  File('${dir.path}/$name.req').writeAsStringSync(name);
  final sw = Stopwatch()..start();
  while (!ok.existsSync()) {
    if (sw.elapsed > const Duration(seconds: 60)) fail('no screenshot for $name');
    await Future<void>.delayed(const Duration(milliseconds: 16));
    await t.pump();
  }
  _say('shot $name: ${ok.readAsStringSync().trim()}');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('"+" with the recent photos, light and dark', (t) async {
    releaseBuild = true;
    PhoneComposerExtras.photoStrip = const IosPhotoStrip();
    PhoneComposerExtras.camera = (context) async {};
    PhoneComposerExtras.file = (context) async {};
    for (final (theme, tag) in [(ThemeChoice.light, 'light'), (ThemeChoice.dark, 'dark')]) {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: DaemonState.unlocked);
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: DateTime.now)..phone = true;
      await m.connect();
      final look = Appearance(initial: theme, tourSeen: true, usernameOffered: true, profileName: 'Amelia Stone');
      // A new app each time (its own key), not the last one's open chat
      await t.pumpWidget(XApp(key: ValueKey(tag), model: m, appearance: look, home: PhoneHome(platform: _Platform())));
      await _wait(t, const Duration(seconds: 2));
      await t.tap(find.byKey(Key('contact-${emily.label}')).first);
      await _wait(t, const Duration(milliseconds: 1500));
      await t.tap(find.byKey(const Key('attach')));
      // The picker loads its photos (a new simulator's library takes a while the first time, and iOS may show its own
      // note on what the app can see): a shot early and one when it has settled
      await _wait(t, const Duration(seconds: 3));
      expect(find.byKey(const Key('composer-plus-strip')), findsOneWidget);
      await _shot(t, 'plus-sheet-$tag-early');
      await _wait(t, const Duration(seconds: 25));
      await _shot(t, 'plus-sheet-$tag');
      await t.tap(find.byKey(const Key('sheet-cancel')));
      await _wait(t, const Duration(milliseconds: 800));
      m.dispose();
    }
  }, skip: _shotsDir.isEmpty || !Platform.isIOS);
}

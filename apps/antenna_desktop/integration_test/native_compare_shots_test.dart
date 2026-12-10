// SPDX-License-Identifier: AGPL-3.0-only
// Screenshots of today's phone screens for the native prototype's comparison (apps/antenna_ios_native): the chat list,
// one chat with the keyboard up, Settings, and the profile in Settings with the keyboard up, in a real iPhone simulator. The
// app's own screens and theme over the test's fake core (test/support/fake_daemon.dart) with the demo contacts, so
// the prototype can show the same people and messages. The script `apps/antenna_ios_native/shots.sh` takes each shot
// with `simctl io screenshot` when the test writes `<name>.req` into SHOTS_DIR, as ios/onboarding-shots.sh does.
@Tags(['live'])
library;

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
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

Future<void> _settle(WidgetTester t, [Duration d = const Duration(milliseconds: 1500)]) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < d) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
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
  await _settle(t);
  final dir = _requestDir();
  final ok = File('${dir.path}/$name.ok');
  if (ok.existsSync()) ok.deleteSync();
  File('${dir.path}/$name.req').writeAsStringSync(name);
  final sw = Stopwatch()..start();
  while (!ok.existsSync()) {
    if (sw.elapsed > const Duration(seconds: 60)) fail('no screenshot for $name');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await t.pump();
  }
  _say('shot $name: ${ok.readAsStringSync().trim()}');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('today: chats, a chat with the keyboard, the profile with the keyboard', (t) async {
    releaseBuild = true;
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: DaemonState.unlocked)
      ..protoVersion = contactsVersion
      ..username = const UsernameInfo(name: 'amigo', state: 'shown')
      ..pictureList = [
        const PictureEntry(drawn: 'set1/fox'),
        PictureEntry(contact: emily.label, linkId: emily.linkId, drawn: 'set1/rabbit'),
        PictureEntry(contact: jordan.label, linkId: jordan.linkId, drawn: 'set1/bear'),
      ];
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: DateTime.now)..phone = true;
    await m.connect();
    final look = Appearance(tourSeen: true, usernameOffered: true, profileName: 'Amigo', profileUsername: 'amigo');
    await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
    await _settle(t, const Duration(seconds: 3));
    await _shot(t, 'chats-today');

    await t.tap(find.text(emily.label).first);
    await _settle(t);
    await t.tap(find.byType(TextField).last);
    await _settle(t, const Duration(seconds: 2));
    await _shot(t, 'chat-today');

    await t.state<NavigatorState>(find.byType(Navigator).first).maybePop();
    await _settle(t);
    FocusManager.instance.primaryFocus?.unfocus();
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await _settle(t);
    await _shot(t, 'settings-today');
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.tap(find.byKey(const Key('profile-name')));
    await _settle(t, const Duration(seconds: 2));
    await _shot(t, 'profile-today');
  }, skip: _shotsDir.isEmpty || !Platform.isIOS);
}

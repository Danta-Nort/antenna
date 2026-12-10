// SPDX-License-Identifier: AGPL-3.0-only
// Screenshots of the phone's Settings and My QR code in a real iPhone simulator, light and dark: Settings at the top,
// pulled down (the photo stretched), scrolled (the header folded), and the QR sheet just opened (its outline drawing)
// and a few seconds later (the glow breathing), and every category's page (T-34). The app's own screens over the
// test's fake core (test/support/fake_daemon.dart), whose invite here is a sample short link of 55 characters, the size
// the QR card is made for. The test asks for each shot by a file; ios/settings-shots.sh takes it with
// `simctl io screenshot`.
@Tags(['live'])
library;

import 'dart:io';

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/phone_settings.dart';
import 'package:antenna_desktop/ui/settings/settings_tree.dart';
import 'package:antenna_desktop/ui/widgets/dev_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/fake_daemon.dart';
import '../test/support/fixtures.dart';

const _shotsDir = String.fromEnvironment('SHOTS_DIR');

/// A sample short add link of 55 characters (the short links are being made elsewhere; this one only shows the size).
const sampleLink = 'https://antennachat.com/u/amigo#Xk3fQ9pL2vT8mN4bR7sW1zY';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => true;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

/// A camera that can scan, so My QR code shows its Scan button (nothing is scanned in the shots).
final class _Scanner implements QrScanner {
  @override
  Future<bool> available() async => true;
  @override
  Future<String?> scan({String prompt = ''}) async => null;
}

/// The fake core, with the sample link for My QR code and an expiry from the real clock.
class _Daemon extends FakeDaemon {
  _Daemon() : super(contacts: demoContacts(), history: demoHistory(), state: DaemonState.unlocked);

  @override
  Reply inviteOfKind(InviteRequest r) {
    contactRequests.add(r);
    final now = DateTime.now().millisecondsSinceEpoch;
    return InviteCreatedReply(InviteInfo(
      id: 'sample',
      link: sampleLink,
      trust: r.trust,
      netMode: 'relay_only',
      createdMs: now,
      expiresMs: now + r.ttlSecs * 1000,
      phase: 'waiting',
    ));
  }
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

/// One screenshot, taken now (no settling first: the QR sheet is shot while its outline draws).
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

Finder get _settingsList => find
    .descendant(of: find.byKey(const Key('phone-settings-pull')), matching: find.byType(Scrollable))
    .first;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Settings and My QR code, light and dark', (t) async {
    releaseBuild = true;
    QrScanner.instance = _Scanner();
    for (final (theme, tag) in [(ThemeChoice.light, 'light'), (ThemeChoice.dark, 'dark')]) {
      final d = _Daemon()
        ..protoVersion = contactsVersion
        ..username = const UsernameInfo(name: 'amigo', state: 'shown')
        ..pictureList = [const PictureEntry(drawn: 'set1/fox')];
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: DateTime.now)..phone = true;
      await m.connect();
      final look = Appearance(
          initial: theme, tourSeen: true, usernameOffered: true, profileName: 'Amelia Stone', profileUsername: 'amigo');
      await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
      await _wait(t, const Duration(seconds: 2));
      await t.tap(find.byKey(const Key('phone-tab-settings')));
      await _wait(t, const Duration(milliseconds: 1500));
      await _shot(t, 'settings-top-$tag');

      // Pulled down and held: the photo grows into the big picture
      final g = await t.startGesture(t.getCenter(_settingsList));
      for (var i = 0; i < 24; i++) {
        await g.moveBy(const Offset(0, 10));
        await _wait(t, const Duration(milliseconds: 16));
      }
      await _wait(t, const Duration(milliseconds: 300));
      await _shot(t, 'settings-pulled-$tag');
      await g.up();
      await _wait(t, const Duration(milliseconds: 1500));

      // Scrolled: the header folds into a bar
      await t.drag(_settingsList, const Offset(0, -420));
      await _wait(t, const Duration(milliseconds: 1200));
      await _shot(t, 'settings-scrolled-$tag');
      await t.drag(_settingsList, const Offset(0, 1200));
      await _wait(t, const Duration(milliseconds: 1200));

      // My QR code: the password once for this opening, then the card
      await t.tap(find.byKey(const Key('settings-my-qr')));
      await _wait(t, const Duration(milliseconds: 800));
      await t.enterText(find.byKey(const Key('owner-password')), d.password);
      await t.tap(find.byKey(const Key('password-ok')));
      FocusManager.instance.primaryFocus?.unfocus();
      await _wait(t, const Duration(milliseconds: 700));
      await _shot(t, 'qr-opened-$tag');
      await _wait(t, const Duration(milliseconds: 3000));
      await _shot(t, 'qr-glow-$tag');
      await t.state<NavigatorState>(find.byType(Navigator).first).maybePop();
      await _wait(t, const Duration(milliseconds: 800));

      // Every category's page (settings_tree.dart), then back
      final cats = settingsCategoriesFor(t.element(find.byType(PhoneSettings)), SettingsSurface.phone);
      for (final c in cats.where((c) => c.open == null)) {
        await t.ensureVisible(find.byKey(c.rowKey));
        await t.tap(find.byKey(c.rowKey));
        await _wait(t, const Duration(milliseconds: 900));
        await _shot(t, 'settings-${c.id}-$tag');
        await t.pageBack();
        await _wait(t, const Duration(milliseconds: 900));
      }
      m.dispose();
    }
  }, skip: _shotsDir.isEmpty || !Platform.isIOS);
}

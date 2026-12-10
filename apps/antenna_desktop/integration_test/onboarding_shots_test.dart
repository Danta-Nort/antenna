// SPDX-License-Identifier: AGPL-3.0-only
// Screenshots of the phone's first launch (D-170) in a real iPhone simulator, as the shipped app runs it: the test
// starts the app through its own entry point (`mainPhone`: the core linked into the app, the real platform channels,
// the app's own folders, the keychain's PIN secret) and taps through its screens in Russian. `ios/onboarding-shots.sh`
// runs it twice on one fresh simulator, so the second run is a real restart of the app over the first run's data:
//
//   SHOTS_PHASE=first   the first screen (the PIN) typed twice, Face ID offered (where the device can have it), the profile
//                       page as filled in, the chat list;
//   SHOTS_PHASE=again   the PIN pad after the restart, a wrong PIN, the right one, the chat list, Settings and the
//                       profile in Settings.
//
// The simulator's screen is captured by the script with `simctl io screenshot`, so a shot shows exactly what the device
// shows (status bar included): the test asks for a shot by writing `<name>.req` into SHOTS_DIR (a folder on the Mac,
// which a simulator app can write) and waits for the script's `<name>.ok`. Where SHOTS_DIR cannot be written, the
// request goes to the app's own temporary folder, which the script also watches.
//
// The language is set the way a person sets it (Settings → Language, kept in the app's window.json); release-build
// screens are shown (`releaseBuild`): no developer text, as in a TestFlight build.
@Tags(['live'])
library;

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/phone/main_phone.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/widgets/dev_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// `first` (a fresh install) or `again` (the same install, the app started anew).
const _phase = String.fromEnvironment('SHOTS_PHASE');

/// The folder on the Mac where shot requests go and the script answers.
const _shotsDir = String.fromEnvironment('SHOTS_DIR');

const _pin = '1234';
const _wrongPin = '0000';

Directory? _requests;

/// Where the requests go: SHOTS_DIR, or the app's temporary folder when the simulator does not let the app write there.
Directory _requestDir() {
  final known = _requests;
  if (known != null) return known;
  try {
    final d = Directory(_shotsDir)..createSync(recursive: true);
    File('${d.path}/.probe').writeAsStringSync('probe');
    return _requests = d;
  } on FileSystemException catch (e) {
    _say('SHOTS_DIR not writable ($e): requests go to the app\'s temporary folder');
    return _requests = Directory('${Directory.systemTemp.path}/shots')..createSync(recursive: true);
  }
}

/// The test's line in the run's log.
void _say(String what) => debugPrint('ANTENNA_SHOTS: $what');

/// Frames for [d]: animations finish, the pointer marks of the last tap fade.
Future<void> _settle(WidgetTester t, [Duration d = const Duration(milliseconds: 1500)]) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < d) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await t.pump();
  }
}

/// What the screen shows, for the log.
String _onScreen() => [
      for (final e in find.byType(Text).hitTestable().evaluate())
        if ((e.widget as Text).data case final d? when d.trim().isNotEmpty) d,
    ].join(' | ');

Future<void> _until(WidgetTester t, bool Function() cond, String what,
    {Duration timeout = const Duration(seconds: 90)}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) {
      _say('on screen: ${_onScreen()}');
      await _shot(t, 'zz-stuck-${what.replaceAll(RegExp('[^a-z0-9]+'), '-')}');
      fail('timeout: $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

bool _shown(Finder f) => f.hitTestable().evaluate().isNotEmpty;

Future<void> _tap(WidgetTester t, Finder f) async {
  await _until(t, () => _shown(f), 'a tappable ${f.describeMatch(Plurality.one)}', timeout: const Duration(seconds: 30));
  await t.tap(f);
  await t.pump();
}

Future<void> _typePin(WidgetTester t, String digits) async {
  for (final d in digits.split('')) {
    await _tap(t, find.byKey(Key('pin-key-$d')));
  }
}

/// A screenshot of the simulator's screen named [name], taken by the script.
Future<void> _shot(WidgetTester t, String name) async {
  await _settle(t);
  final dir = _requestDir();
  final ok = File('${dir.path}/$name.ok');
  if (ok.existsSync()) ok.deleteSync();
  File('${dir.path}/$name.req').writeAsStringSync(name);
  final sw = Stopwatch()..start();
  while (!ok.existsSync()) {
    if (sw.elapsed > const Duration(seconds: 60)) fail('no screenshot for $name (is the script watching ${dir.path}?)');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await t.pump();
  }
  final answer = ok.readAsStringSync().trim();
  _say('shot $name: $answer');
  if (answer != 'ok') fail('screenshot $name: $answer');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Every frame the app asks for is drawn, as in the app itself (the screenshots come from the screen).
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final skip = _shotsDir.isEmpty || (_phase != 'first' && _phase != 'again')
      ? 'run through ios/onboarding-shots.sh (needs SHOTS_DIR and SHOTS_PHASE=first|again)'
      : !Platform.isIOS
          ? 'the first launch with a PIN needs the iPhone\'s keychain secret'
          : null;
  final ru = phoneLocalizations(const Locale('ru'));

  testWidgets('the first launch with a PIN, then the PIN pad after a restart, in Russian', (t) async {
    releaseBuild = true;
    if (_phase == 'first') {
      // A fresh install: the language is chosen before the first screen, as Settings → Language keeps it.
      final paths = await const ChannelPhonePlatform().paths();
      final look = Appearance.load(AppearanceStore('${File(paths.core).parent.path}/window.json'));
      expect(look.profileName, isNull, reason: 'a fresh install has no profile yet');
      look.lang = LangChoice.ru;
    }
    await mainPhone();
    await t.pump();
    _say('started, phase $_phase');

    if (_phase == 'first') {
      await _until(t, () => _shown(find.byKey(const Key('pin-key-1'))) || _shown(find.byKey(const Key('password2'))),
          'the first screen', timeout: const Duration(minutes: 2));
      if (!_shown(find.byKey(const Key('pin-key-1')))) {
        await _shot(t, 'zz-password-gate');
        fail('the app offers a password, not the PIN: the core has no PIN secret');
      }
      // No welcome before the PIN: one line says what Antenna is, the password is a link (D-170)
      expect(find.text(ru.setupTagline), findsOneWidget);
      expect(find.text(ru.setupUsePassword), findsOneWidget);
      await _until(t, () => _shown(find.text(ru.pinCreateTitle)), 'the PIN pad');
      await _shot(t, '01-first-screen');
      await _typePin(t, _pin);
      await _tap(t, find.byKey(const Key('pin-next')));
      await _until(t, () => _shown(find.text(ru.pinRepeatTitle)), 'the repeat pad');
      await _typePin(t, _pin);
      await _shot(t, '03-pin-repeat');
      await _tap(t, find.byKey(const Key('pin-next')));

      // The node is made with the PIN (Argon2id first): Face ID where the device can have it, else the profile.
      await _until(
          t,
          () => _shown(find.byKey(const Key('setup-faceid-later'))) || _shown(find.byKey(const Key('profile-setup'))),
          'the step after the PIN',
          timeout: const Duration(minutes: 2));
      if (_shown(find.byKey(const Key('setup-faceid-later')))) {
        expect(find.text(ru.pinNotNow), findsOneWidget);
        await _shot(t, '04-faceid');
        await _tap(t, find.byKey(const Key('setup-faceid-later')));
        await _until(t, () => _shown(find.byKey(const Key('profile-setup'))), 'the profile page');
      } else {
        _say('no Face ID offer: the device cannot have Face ID for Antenna now');
      }
      await _settle(t, const Duration(seconds: 2));
      final name = t.widget<TextField>(find.byKey(const Key('profile-name'))).controller!.text;
      final username = t.widget<TextField>(find.byKey(const Key('profile-username'))).controller!.text;
      _say('profile filled in: "$name" @$username');
      expect(name, isNotEmpty);
      expect(username, isNotEmpty);
      await _shot(t, '05-profile');
      await _tap(t, find.byKey(const Key('profile-setup-done')));

      await _until(t, () => _shown(find.byKey(const Key('phone-tab-chats'))), 'the chat list',
          timeout: const Duration(minutes: 2));
      // A new node gets the first-run tour over the chat list: shot as it comes, then skipped.
      await _settle(t, const Duration(seconds: 2));
      if (_shown(find.byKey(const Key('tour-skip')))) {
        await _shot(t, '06-tour');
        await _tap(t, find.byKey(const Key('tour-skip')));
        await _until(t, () => !_shown(find.byKey(const Key('tour-skip'))), 'the tour closed');
      } else {
        _say('no first-run tour');
      }
      await _shot(t, '07-chats');
      _say('done: first');
      return;
    }

    // Started anew over the first run's node: the PIN pad.
    await _until(t, () => _shown(find.text(ru.pinUnlockTitle)), 'the PIN pad after the restart',
        timeout: const Duration(minutes: 2));
    await _shot(t, '08-unlock');
    await _typePin(t, _wrongPin);
    await _tap(t, find.byKey(const Key('pin-next')));
    await _until(t, () => _shown(find.byKey(const Key('pin-error'))), 'the wrong PIN said');
    _say('wrong PIN: ${_onScreen()}');
    await _shot(t, '09-unlock-wrong');
    await _typePin(t, _pin);
    await _tap(t, find.byKey(const Key('pin-next')));
    await _until(t, () => _shown(find.byKey(const Key('phone-tab-chats'))), 'the chat list after the PIN',
        timeout: const Duration(minutes: 2));
    await _settle(t, const Duration(seconds: 2));
    await _shot(t, '10-unlocked-chats');

    await _tap(t, find.byKey(const Key('phone-tab-settings')));
    await _until(t, () => _shown(find.byKey(const Key('phone-profile'))), 'Settings');
    await _shot(t, '11-settings');
    // How Antenna opens: Settings → Privacy, then back to the top
    await _tap(t, find.byKey(const Key('settings-privacy')));
    await _until(t, () => _shown(find.byKey(const Key('pin-switch-password'))), 'Settings → Privacy');
    await _shot(t, '11b-settings-opening');
    await t.pageBack();
    await _until(t, () => _shown(find.byKey(const Key('phone-profile'))), 'Settings again');
    await _tap(t, find.byKey(const Key('phone-profile')));
    await _until(t, () => _shown(find.byKey(const Key('profile-save'))), 'the profile in Settings');
    await _shot(t, '12-settings-profile');
    _say('done: again');
  }, skip: skip != null, timeout: const Timeout(Duration(minutes: 10)));
}

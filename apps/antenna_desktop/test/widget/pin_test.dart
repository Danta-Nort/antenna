// SPDX-License-Identifier: AGPL-3.0-only
// The phone's first launch and PIN (D-170): a welcome in plain words, a PIN of 4 to 6 digits typed twice ("Next" from
// the fourth digit, no seventh), Face ID offered once, the profile page already filled in ("Done" without touching
// anything), the PIN pad that opens the app with the core's wait in words, the PIN in place of the password in an
// owner prompt, and Settings (how Antenna opens, the profile). A computer and a phone whose core cannot have a PIN keep
// the password gate. Release builds of the phone show no developer text.

import 'dart:async';
import 'dart:math';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/pin.dart';
import 'package:antenna_desktop/state/profile.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/profile_edit.dart';
import 'package:antenna_desktop/ui/phone/profile_setup.dart';
import 'package:antenna_desktop/ui/widgets/dev_text.dart';
import 'package:antenna_desktop/ui/widgets/dialog_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_touch_id.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

const _pin = '482913';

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

/// A phone whose core has the device secret; [state] and [pinOn] as the test needs.
Future<(AppModel, FakeDaemon, FakeTouchId)> _phone({
  DaemonState state = DaemonState.uninitialized,
  bool pinOn = false,
  bool faceId = true,
  bool available = true,
}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: state)
    ..pinAvailable = available
    ..pinOn = pinOn;
  if (pinOn) d.password = _pin;
  if (state != DaemonState.unlocked) d.sessionToken = null;
  final h = FakeTouchId(available: faceId);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: h)
    ..phone = true;
  await m.connect();
  m.touchIdAtStart = false;
  return (m, d, h);
}

Future<Appearance> _app(WidgetTester t, AppModel m, {String lang = 'en'}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final look = Appearance(lang: LangChoice.values.byName(lang));
  await t.pumpWidget(XApp(
    model: m,
    appearance: look,
    home: PhoneHome(platform: _Platform()),
    localizationsDelegates: phoneLocalizationsDelegatesFor(),
  ));
  await _settle(t);
  return look;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _type(WidgetTester t, String digits) async {
  for (final d in digits.split('')) {
    await t.tap(find.byKey(Key('pin-key-$d')));
    await t.pump();
  }
}

bool _nextEnabled(WidgetTester t) => t.widget<FilledButton>(find.byKey(const Key('pin-next'))).onPressed != null;

int _dots(WidgetTester t) => t
    .widgetList<Container>(find.descendant(of: find.byKey(const Key('pin-dots')), matching: find.byType(Container)))
    .where((c) => (c.decoration! as BoxDecoration).color != Colors.transparent)
    .length;

void main() {
  final en = phoneLocalizations(const Locale('en'));
  final ru = phoneLocalizations(const Locale('ru'));

  setUp(() => profileRandom = Random(7));
  tearDown(() => releaseBuild = false);

  testWidgets('the first launch opens on the PIN: one line says what Antenna is, the password is a link on it', (t) async {
    final (m, _, _) = await _phone();
    releaseBuild = true;
    await _app(t, m);
    // One screen less than a welcome before the PIN (the owner, 2026-12-01): the keypad is the first thing
    expect(find.byKey(const Key('pin-key-1')), findsOneWidget);
    expect(find.text(en.pinCreateTitle), findsOneWidget);
    expect(find.byKey(const Key('setup-start')), findsNothing);
    expect(find.text(en.setupTagline), findsOneWidget);
    expect(en.setupTagline, contains('people and AI agents'));
    expect(find.text(en.setupUsePassword), findsOneWidget);
    for (final jargon in ['node', 'Node', 'Argon2', 'device key', 'trust', 'antennad', 'same as', 'protocol']) {
      expect(find.textContaining(jargon), findsNothing, reason: jargon);
    }
    await t.ensureVisible(find.byKey(const Key('setup-use-password')));
    await t.tap(find.byKey(const Key('setup-use-password')));
    await _settle(t);
    expect(find.text(en.pwCreateTitle), findsOneWidget);
    await t.tap(find.byKey(const Key('setup-use-pin')));
    await _settle(t);
    expect(find.text(en.pinCreateTitle), findsOneWidget);
  });

  // The first screen at the phone's sizes (Body 17, keys like the lock screen's): nothing overflows, and the keypad,
  // Next and the password link can all be reached. Sizes in logical pixels, with the status bar's inset.
  for (final (name, size, top) in [
    ('iPhone SE', const Size(375, 667), 20.0),
    ('iPhone', const Size(390, 844), 59.0),
    ('iPhone Duo outer screen', const Size(466, 678), 59.0),
    ('iPhone Duo inner screen', const Size(951, 669), 24.0),
  ]) {
    testWidgets('$name: the first screen fits the phone\'s sizes', (t) async {
      final (m, _, _) = await _phone();
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      t.view.padding = FakeViewPadding(top: top, bottom: 34);
      addTearDown(t.view.reset);
      await t.pumpWidget(XApp(
        model: m,
        appearance: Appearance(lang: LangChoice.ru),
        home: PhoneHome(platform: _Platform()),
        localizationsDelegates: phoneLocalizationsDelegatesFor(),
      ));
      await _settle(t);
      expect(t.takeException(), isNull, reason: 'nothing overflows');
      final short = size.height < 740;
      final key = t.getSize(find.byKey(const Key('pin-key-5')));
      expect(key.width, greaterThanOrEqualTo(short ? 68 : 78), reason: 'keys as large as the lock screen\'s');
      // A regular phone shows the whole first screen at once; a short one scrolls to the rest
      if (!short) {
        expect(t.getRect(find.byKey(const Key('setup-use-password'))).bottom, lessThanOrEqualTo(size.height - 34),
            reason: 'everything above the home indicator, no scrolling');
      }
      expect(t.getSize(find.byKey(const Key('pin-next'))).height, greaterThanOrEqualTo(56), reason: 'the primary button');
      final body = t.widget<Text>(find.text(ru.pinCreateBody));
      final scaled = MediaQuery.textScalerOf(t.element(find.text(ru.pinCreateBody))).scale(body.style!.fontSize!);
      expect(scaled, greaterThanOrEqualTo(15), reason: 'text from iOS Body size (17 for Body 14)');
      for (final k in ['pin-key-1', 'pin-key-0', 'pin-next', 'setup-use-password']) {
        await t.ensureVisible(find.byKey(Key(k)));
        await t.pump();
        expect(find.byKey(Key(k)).hitTestable(), findsOneWidget, reason: k);
      }
    });
  }

  testWidgets('Russian: the first screen and the PIN in natural words', (t) async {
    final (m, _, _) = await _phone();
    await _app(t, m, lang: 'ru');
    expect(find.text('\u0418\u0441\u043f\u043e\u043b\u044c\u0437\u043e\u0432\u0430\u0442\u044c \u043f\u0430\u0440\u043e\u043b\u044c \u0432\u043c\u0435\u0441\u0442\u043e PIN-\u043a\u043e\u0434\u0430'), findsOneWidget);
    expect(find.text(ru.setupTagline), findsOneWidget);
    expect(ru.setupTagline, contains('\u0418\u0418-\u0430\u0433\u0435\u043d\u0442\u043e\u0432'));
    expect(find.text(ru.pinCreateTitle), findsOneWidget);
    expect(find.text('\u0414\u0430\u043b\u0435\u0435'), findsOneWidget);
  });

  testWidgets('a PIN: Next from the fourth digit, no seventh, typed twice; a mismatch starts again', (t) async {
    final (m, d, _) = await _phone(faceId: false);
    await _app(t, m);
    expect(find.byKey(const Key('setup-use-password')), findsOneWidget, reason: 'the other way in, on the first screen');
    await _type(t, '123');
    expect(_nextEnabled(t), isFalse, reason: 'three digits are not a PIN');
    await _type(t, '4');
    expect(_nextEnabled(t), isTrue, reason: 'four are');
    expect(find.text(en.pinCreateTitle), findsOneWidget, reason: 'nothing moves on by itself');
    await _type(t, '567');
    expect(_dots(t), 6, reason: 'a seventh digit is not taken');
    await t.tap(find.byKey(const Key('pin-backspace')));
    await t.pump();
    expect(_dots(t), 5);
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.text(en.pinRepeatTitle), findsOneWidget);
    expect(find.byKey(const Key('setup-use-password')), findsNothing, reason: 'not in the middle of repeating the PIN');
    await _type(t, '12345');
    await _type(t, '9');
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.text(en.pinMismatch), findsOneWidget);
    expect(find.text(en.pinCreateTitle), findsOneWidget);
    expect(d.calls, isNot(contains('init')));
    await _type(t, _pin);
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    await _type(t, _pin);
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(d.passwords['init_pin'], _pin);
    // No Face ID on this phone: straight to the profile
    expect(m.setupStep, PhoneSetupStep.profile);
    expect(find.byKey(const Key('profile-setup')), findsOneWidget);
  });

  testWidgets('the welcome may close while the node is made: nothing touches its PIN pad after', (t) async {
    // Seen in a simulator: the next step replaced the welcome while the core was still answering, and clearing the
    // closed welcome's PIN pad threw once the answer came
    final (m, d, _) = await _phone(faceId: false);
    await _app(t, m);
    await _type(t, _pin);
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    await _type(t, _pin);
    d.pinStatusGate = Completer<void>();
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.byKey(const Key('profile-setup')), findsOneWidget, reason: 'the welcome is gone before the answer');
    d.pinStatusGate!.complete();
    await _settle(t);
    expect(t.takeException(), isNull);
    expect(m.setupStep, PhoneSetupStep.profile);
  });

  testWidgets('Face ID is offered once after the PIN: Turn on enrolls with the PIN; Not now goes on', (t) async {
    final (m, d, h) = await _phone();
    await _app(t, m);
    for (var i = 0; i < 2; i++) {
      await _type(t, _pin);
      await t.tap(find.byKey(const Key('pin-next')));
      await _settle(t);
    }
    expect(find.text(en.pinFaceIdTitle), findsOneWidget);
    expect(find.text('Turn on Face ID'), findsOneWidget);
    expect(find.text('Not now'), findsOneWidget);
    await t.tap(find.byKey(const Key('setup-faceid-on')));
    await _settle(t);
    expect(h.calls, contains('create'));
    expect(d.ownerKeys.keys, isNotEmpty, reason: 'owner_key_add took the PIN where the password goes');
    expect(m.setupStep, PhoneSetupStep.profile);
    expect(m.setupSecret, isNull, reason: 'the PIN is dropped once the step is over');
  });

  testWidgets('Touch ID phones say Touch ID', (t) async {
    final l = phoneLocalizations(const Locale('en'), touchId: true);
    expect(l.pinFaceIdOn, 'Turn on Touch ID');
    expect(phoneLocalizations(const Locale('ru'), touchId: true).pinFaceIdOn, '\u0412\u043a\u043b\u044e\u0447\u0438\u0442\u044c Touch ID');
    expect(ru.pinFaceIdOn, '\u0412\u043a\u043b\u044e\u0447\u0438\u0442\u044c Face ID');
    expect(ru.pinNotNow, '\u041d\u0435 \u0441\u0435\u0439\u0447\u0430\u0441');
  });

  testWidgets('the profile opens filled in, Done works untouched, the picture is set and the names kept', (t) async {
    final (m, d, _) = await _phone(state: DaemonState.unlocked);
    m.startPhoneSetup(_pin, faceIdOffered: false);
    final look = await _app(t, m);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await _settle(t);
    final name = t.widget<TextField>(find.byKey(const Key('profile-name'))).controller!.text;
    final username = t.widget<TextField>(find.byKey(const Key('profile-username'))).controller!.text;
    expect(name, isNotEmpty, reason: 'the animal of the random picture');
    expect(username, matches(RegExp(r'^[a-z]+[0-9]{4}$')));
    expect(usernameValid(username), isTrue);
    expect(find.text(en.profileSetupLater), findsOneWidget);
    await t.tap(find.byKey(const Key('profile-setup-done')));
    await _settle(t);
    expect(d.pictureSetCalls.single.drawn, matches(RegExp(r'^set[123]/')));
    expect(look.profileName, name);
    expect(look.profileUsername, username);
    expect(m.setupStep, isNull);
    expect(find.byType(PhoneHome), findsOneWidget);
  });

  testWidgets('the picture opens the drawn sets only; a new animal brings its name until the person types one',
      (t) async {
    final (m, _, _) = await _phone(state: DaemonState.unlocked);
    m.startPhoneSetup(_pin, faceIdOffered: false);
    await _app(t, m);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await _settle(t);
    await t.tap(find.byKey(const Key('profile-setup-picture')));
    await _settle(t);
    expect(find.byKey(const Key('picture-picker')), findsOneWidget);
    expect(find.byKey(const Key('picture-photo')), findsNothing, reason: 'no own photo in the first setup');
    await t.tap(find.byKey(const Key('picture-set-set1')));
    await t.pump();
    await t.ensureVisible(find.byKey(const Key('picture-cell-set1/owl')));
    await t.tap(find.byKey(const Key('picture-cell-set1/owl')));
    await _settle(t);
    expect(find.byKey(const Key('picture-picker')), findsNothing);
    expect(t.widget<TextField>(find.byKey(const Key('profile-name'))).controller!.text, 'Owl');
    expect(t.widget<TextField>(find.byKey(const Key('profile-username'))).controller!.text, startsWith('owl'));
  });

  testWidgets('the PIN pad opens the app; a wrong PIN and the wait are said in words', (t) async {
    final (m, d, _) = await _phone(state: DaemonState.locked, pinOn: true);
    await _app(t, m);
    expect(find.text(en.pinUnlockTitle), findsOneWidget);
    await _type(t, '0000');
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.text(en.pinWrong), findsOneWidget);
    d.pinRetryAfterMs = 60000;
    await _type(t, '1111');
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.text('Wrong PIN. Too many wrong tries. Try again in 1 minute.'), findsOneWidget);
    // The core makes the next one wait: the pad does not take digits, and the wait is said
    d
      ..pinWaiting = true
      ..pinRetryAfterMs = 15 * 60000;
    await m.refreshPin();
    await t.pumpWidget(const SizedBox());
    await _app(t, m);
    expect(find.text('Too many wrong tries. Try again in 15 minutes.'), findsOneWidget);
    await _type(t, _pin);
    expect(_dots(t), 0);
    d.pinWaiting = false;
    await t.tap(find.byKey(const Key('pin-recheck')));
    await _settle(t);
    await _type(t, _pin);
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(m.phase, Phase.unlocked);
    expect(find.byType(PhoneHome), findsOneWidget);
  });

  testWidgets('the PIN pad may close while the app opens: nothing touches its fields after', (t) async {
    final (m, d, _) = await _phone(state: DaemonState.locked, pinOn: true);
    await _app(t, m);
    await _type(t, _pin);
    d.contactsGate = Completer<void>();
    await t.tap(find.byKey(const Key('pin-next')));
    await _settle(t);
    expect(find.text(en.pinUnlockTitle), findsNothing, reason: 'the gate is gone before the app has loaded');
    d.contactsGate!.complete();
    await _settle(t);
    expect(t.takeException(), isNull);
    expect(m.phase, Phase.unlocked);
  });

  testWidgets('Russian waits are in natural words', (t) async {
    expect(ru.pinWaitMinutes(1), '\u0421\u043b\u0438\u0448\u043a\u043e\u043c \u043c\u043d\u043e\u0433\u043e \u043d\u0435\u0432\u0435\u0440\u043d\u044b\u0445 \u043f\u043e\u043f\u044b\u0442\u043e\u043a. \u041f\u043e\u043f\u0440\u043e\u0431\u0443\u0439\u0442\u0435 \u0441\u043d\u043e\u0432\u0430 \u0447\u0435\u0440\u0435\u0437 1 \u043c\u0438\u043d\u0443\u0442\u0443.');
    expect(ru.pinWaitMinutes(15), '\u0421\u043b\u0438\u0448\u043a\u043e\u043c \u043c\u043d\u043e\u0433\u043e \u043d\u0435\u0432\u0435\u0440\u043d\u044b\u0445 \u043f\u043e\u043f\u044b\u0442\u043e\u043a. \u041f\u043e\u043f\u0440\u043e\u0431\u0443\u0439\u0442\u0435 \u0441\u043d\u043e\u0432\u0430 \u0447\u0435\u0440\u0435\u0437 15 \u043c\u0438\u043d\u0443\u0442.');
    expect(ru.pinWaitHours(24), '\u0421\u043b\u0438\u0448\u043a\u043e\u043c \u043c\u043d\u043e\u0433\u043e \u043d\u0435\u0432\u0435\u0440\u043d\u044b\u0445 \u043f\u043e\u043f\u044b\u0442\u043e\u043a. \u041f\u043e\u043f\u0440\u043e\u0431\u0443\u0439\u0442\u0435 \u0441\u043d\u043e\u0432\u0430 \u0447\u0435\u0440\u0435\u0437 24 \u0447\u0430\u0441\u0430.');
  });

  testWidgets('with a PIN, the owner prompt asks for the PIN where it asked for the password', (t) async {
    final (m, _, _) = await _phone(state: DaemonState.unlocked, pinOn: true);
    await _app(t, m);
    final ctx = t.element(find.byType(PhoneHome));
    final answer = askOwnerPassword(ctx, action: 'Revoke the link with Emily');
    await _settle(t);
    expect(find.text(en.pinConfirmTitle), findsOneWidget);
    expect(find.text(en.pinField), findsOneWidget);
    await t.enterText(find.byKey(const Key('owner-password')), '12ab3456789');
    await t.pump();
    expect(t.widget<TextField>(find.byKey(const Key('owner-password'))).controller!.text, '123456');
    await t.tap(find.byKey(const Key('password-ok')));
    await _settle(t);
    expect(await answer, '123456');
  });

  testWidgets('Settings: change the PIN, add a password, switch to a password; the profile', (t) async {
    final (m, d, _) = await _phone(state: DaemonState.unlocked, pinOn: true);
    await _app(t, m);
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await _settle(t);
    expect(find.byKey(const Key('phone-profile')), findsOneWidget);
    await openSettingsCategory(t, 'privacy');
    expect(find.byKey(const Key('pin-change')), findsOneWidget);
    expect(find.text(en.pinSettingsAddPassword), findsOneWidget);
    expect(find.byKey(const Key('pin-switch-password')), findsOneWidget);

    await t.tap(find.byKey(const Key('pin-change')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('pin-current')), _pin);
    await t.enterText(find.byKey(const Key('pin-new')), '2468');
    await t.enterText(find.byKey(const Key('pin-again')), '2469');
    await t.tap(find.byKey(const Key('pin-change-ok')));
    await _settle(t);
    expect(find.text(en.pinMismatch), findsOneWidget);
    await t.enterText(find.byKey(const Key('pin-again')), '2468');
    await t.tap(find.byKey(const Key('pin-change-ok')));
    await _settle(t);
    expect(d.passwords['pin_set'], '2468');
    expect(find.text(en.pinChanged), findsOneWidget);

    await t.tap(find.byKey(const Key('pin-password')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('pin-current')), '2468');
    await t.enterText(find.byKey(const Key('pin-new')), 'a long password');
    await t.enterText(find.byKey(const Key('pin-again')), 'a long password');
    await t.tap(find.byKey(const Key('pin-change-ok')));
    await _settle(t);
    expect(d.addedPassword, 'a long password');
    expect(find.text(en.pinSettingsChangePassword), findsOneWidget);

    await t.tap(find.byKey(const Key('pin-switch-password')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('pin-current')), '2468');
    await t.enterText(find.byKey(const Key('pin-new')), 'the only password');
    await t.enterText(find.byKey(const Key('pin-again')), 'the only password');
    await t.tap(find.byKey(const Key('pin-change-ok')));
    await _settle(t);
    expect(d.pinOn, isFalse);
    expect(m.pinOn, isFalse);
    expect(find.byKey(const Key('pin-use')), findsOneWidget, reason: 'and back to a PIN from here');

    await t.tap(find.byType(BackButton));
    await _settle(t);
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    expect(find.byType(ProfileEditPage), findsOneWidget);
    expect(find.byKey(const Key('profile-change-picture')), findsOneWidget);
    await t.enterText(find.byKey(const Key('profile-name')), 'Emma');
    await t.enterText(find.byKey(const Key('profile-username')), 'emma_k');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    final look = AppearanceScope.read(t.element(find.byType(PhoneHome)))!;
    expect((look.profileName, look.profileUsername), ('Emma', 'emma_k'));
  });

  testWidgets('a phone whose core cannot have a PIN keeps the password gate', (t) async {
    final (m, _, _) = await _phone(available: false);
    await _app(t, m);
    expect(find.byKey(const Key('pin-welcome')), findsNothing);
    expect(find.byKey(const Key('password2')), findsOneWidget);
  });

  test('an @name has the shape of the directory names', () {
    expect(usernameValid(''), isTrue, reason: 'optional');
    for (final ok in ['fox4821', 'snowleopard0375', 'emma_k', 'a1234']) {
      expect(usernameValid(ok), isTrue, reason: ok);
    }
    for (final bad in ['fox', '4fox12', 'fox__12', 'fox12_', 'Fox123', 'fox-123', 'a' * 33]) {
      expect(usernameValid(bad), isFalse, reason: bad);
    }
    expect(suggestUsername('snow-leopard', Random(1)), matches(RegExp(r'^snowleopard[0-9]{4}$')));
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// The phone's lock screen with Face ID (D-131, D-170), as banking apps and messengers open: Face ID starts by itself
// when the app opens and once on each return from the background, with the keypad hidden while it is on its way or
// up; a cancel shows the keypad. A Face ID sheet makes the app `inactive` and back `resumed`, which is not a return:
// no second prompt. A gate built before the app was in front waits for `resumed`; a tap on the Face ID key while an
// attempt is under way joins it (seen on an iPhone, 2026-12-01: two attempts at once asked three times in a row).

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/touch_id.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_touch_id.dart';
import '../support/fixtures.dart';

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

/// iOS's side: in the background the core locks instead of parking (no device slot), so the app shows the lock screen
/// when it is back.
final class _Park implements ParkHost {
  _Park(this.d);
  final FakeDaemon d;

  @override
  Future<int> park() async {
    d.state = DaemonState.locked;
    d.sessionToken = null;
    return 2;
  }

  @override
  Future<int> resume() async => 0;
}

/// A PIN phone with Face ID on, locked, as when the app opens. [pin] false: a phone with a password only, whose lock
/// screen is the password card (gate_screen.dart).
Future<(AppModel, FakeDaemon, FakeTouchId)> _phone({DaemonState state = DaemonState.locked, bool pin = true}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: state)
    ..pinAvailable = pin
    ..pinOn = pin
    ..password = _pin;
  if (state != DaemonState.unlocked) d.sessionToken = null;
  final h = FakeTouchId();
  h.preset(h.dirFor(d.socketPath), d.ownerKeys);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: h)
    ..phone = true;
  await m.connect();
  return (m, d, h);
}

Future<void> _app(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(),
    home: PhoneHome(platform: _Platform()),
    localizationsDelegates: phoneLocalizationsDelegatesFor(),
  ));
  await _settle(t);
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _life(WidgetTester t, AppLifecycleState s) async {
  t.binding.handleAppLifecycleStateChanged(s);
  await _settle(t);
}

int _looks(FakeTouchId h) => h.calls.where((c) => c == 'openSlot').length;

Finder _key(String k) => find.byKey(Key(k));

void main() {
  final en = phoneLocalizations(const Locale('en'));

  tearDown(() => TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

  testWidgets('on open Face ID starts by itself with the keypad hidden; its own sheet starts no second one',
      (t) async {
    final (m, _, h) = await _phone();
    h.sheet = Completer<void>();
    await _app(t, m);
    expect(_looks(h), 1, reason: 'Face ID by itself, no tap');
    expect(h.up, 1);
    expect(_key('pin-face-first'), findsOneWidget);
    expect(_key('pin-key-1'), findsNothing, reason: 'no keypad under the Face ID sheet');
    // The sheet makes the app inactive and back: not a return
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1);
    h.sheet!.complete();
    await _settle(t);
    expect(m.phase, Phase.unlocked);
    expect(h.shown, 1, reason: 'one look opened the slot and signed the sign-in');
    expect(find.byType(PhoneHome), findsOneWidget);
    // Inside, Face ID's own inactive/resumed again: nothing
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    expect(h.shown, 1);
  });

  /// Negative control (seen failing): `_faceAuto` without the `touchIdGateBusy` check and `unlockWithTouchId` without
  /// `_oneGateTouch` (three looks).
  testWidgets('a gate built before the app is in front waits for resumed; a tap meanwhile joins the attempt',
      (t) async {
    final (m, _, h) = await _phone();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    h.sheet = Completer<void>();
    await _app(t, m);
    expect(_looks(h), 0, reason: 'not in front yet');
    expect(_key('pin-face-first'), findsOneWidget, reason: 'the keypad waits for Face ID');
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1, reason: 'in front: Face ID by itself');
    // A tap on the Face ID sign while the sheet is up does not open another
    await t.tap(_key('pin-show-pad'));
    await _settle(t);
    await t.tap(_key('pin-faceid'));
    await _settle(t);
    expect(_looks(h), 1);
    h.sheet!.complete();
    await _settle(t);
    expect(m.phase, Phase.unlocked);
    expect(h.shown, 1, reason: 'one look for the slot and the sign-in');
  });

  /// The owner's count on the iPhone (2026-12-01): no Face ID by itself, then three looks, two of them inside the app.
  /// What asked inside the app: a second attempt next to the first (the second test), and the home screen's one more
  /// touch for the mailbox's default (mailbox_switch_test.dart).
  testWidgets('from a cold start to a settled home, ten seconds on: exactly one Face ID', (t) async {
    final (m, d, h) = await _phone();
    // Everything the app does once it is in: the mailbox's default (never set here), the @name offer, the sheets'
    // own inactive/resumed
    m.mailboxOnByDefault = true;
    d.mailboxServers = [];
    await _app(t, m);
    expect(h.shown, 1, reason: 'Face ID by itself, one look for the slot and the sign-in');
    expect(m.phase, Phase.unlocked);
    expect(find.byType(PhoneHome), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      await _life(t, AppLifecycleState.inactive);
      await _life(t, AppLifecycleState.resumed);
    }
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    await m.refreshOwnerKeys();
    await _settle(t);
    expect(h.shown, 1, reason: 'nothing inside the app asks again');
  });

  testWidgets('a cancelled Face ID shows the keypad, without an error; the PIN opens', (t) async {
    final (m, d, h) = await _phone();
    h.nextFailure = TouchIdFailure.cancelled;
    await _app(t, m);
    expect(_looks(h), 1);
    expect(_key('pin-face-first'), findsNothing);
    expect(_key('pin-key-1'), findsOneWidget);
    expect(_key('pin-error'), findsNothing);
    // Inactive and back (the sheet closing) asks nothing more
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1);
    for (final c in d.password.split('')) {
      await t.tap(_key('pin-key-$c'));
      await t.pump();
    }
    await t.tap(_key('pin-next'));
    await _settle(t);
    expect(m.phase, Phase.unlocked);
  });

  testWidgets('"Enter PIN" under the Face ID sign shows the keypad', (t) async {
    final (m, _, h) = await _phone();
    h.sheet = Completer<void>();
    await _app(t, m);
    expect(find.text(en.pinEnterInstead), findsOneWidget);
    await t.tap(_key('pin-show-pad'));
    await _settle(t);
    expect(_key('pin-key-1'), findsOneWidget);
    h.sheet!.complete();
    await _settle(t);
  });

  testWidgets('on each return from the background Face ID starts once; after the owner\'s own lock it waits', (t) async {
    final (m, d, h) = await _phone(state: DaemonState.unlocked);
    m.attachPark(_Park(d));
    m.touchIdAtStart = false;
    await _app(t, m);
    expect(m.phase, Phase.unlocked);
    expect(h.calls, isNot(contains('openSlot')));
    // Leaves, the core locks; back in front: the lock screen opens Face ID by itself
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.hidden);
    await _life(t, AppLifecycleState.paused);
    await _life(t, AppLifecycleState.hidden);
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    await _settle(t);
    expect(_looks(h), 1);
    expect(h.shown, 1, reason: 'one look per return: the slot and the sign-in');
    expect(m.phase, Phase.unlocked);
    // The Face ID sheet's inactive/resumed: no more
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1);
    // The owner's own Lock: the gate waits for a tap
    await m.lock();
    await _settle(t);
    expect(m.phase, Phase.locked);
    expect(_looks(h), 1);
    expect(_key('pin-key-1'), findsOneWidget);
  });

  /// Negative control (seen failing): without the card's `AppLifecycleListener` (gate_screen.dart) the sheet never
  /// comes after the resume (the night run's cold start on the simulator: 0 looks).
  testWidgets('a password lock screen built before the app is in front starts Face ID once it is', (t) async {
    final (m, _, h) = await _phone(pin: false);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await _app(t, m);
    expect(m.phase, Phase.locked);
    expect(_looks(h), 0, reason: 'not in front yet');
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1, reason: 'in front: Face ID by itself');
    expect(m.phase, Phase.unlocked);
    // Its own sheet's inactive/resumed: no second one
    await _life(t, AppLifecycleState.inactive);
    await _life(t, AppLifecycleState.resumed);
    expect(_looks(h), 1);
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// Back from the background with the core locked (the live test, 2026-12-01): the lock screen covers a pushed chat at
// once, nothing under it takes a touch, so no send fails; Face ID starts by itself; unlocked, the person is back in
// the same chat.

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/gate/gate_screen.dart';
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

/// iOS's side: in the background the core locks instead of parking.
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

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _life(WidgetTester t, List<AppLifecycleState> states) async {
  for (final s in states) {
    t.binding.handleAppLifecycleStateChanged(s);
    await t.pump();
  }
  await _settle(t);
}

void main() {
  tearDown(() => TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

  /// Negative control (seen failing): `_PhoneLock` returning its child alone (the gate under the chat's route).
  testWidgets('locked on return: the gate covers the open chat at once; unlocked, the same chat', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: DaemonState.unlocked)
      ..pinAvailable = true
      ..pinOn = true
      ..password = _pin;
    final h = FakeTouchId();
    h.preset(h.dirFor(d.socketPath), d.ownerKeys);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: h)
      ..phone = true;
    await m.connect();
    m
      ..attachPark(_Park(d))
      ..touchIdAtStart = false;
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
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsOneWidget);

    // The Face ID sheet stays up while the test looks at the screen
    h.sheet = Completer<void>();
    await _life(t, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(m.phase, isNot(Phase.unlocked));
    // The gate is on top of the chat's route: what a tap in the middle of the screen hits
    final gate = find.byType(GateScreen);
    expect(gate, findsOneWidget);
    expect(t.getRect(gate), const Rect.fromLTWH(0, 0, 390, 844), reason: 'the whole screen');
    expect(find.byType(PhoneChatPage, skipOffstage: false), findsOneWidget, reason: 'the chat waits under it');
    final gateBox = t.renderObject(gate);
    final hit = t.hitTestOnBinding(const Offset(195, 780));
    expect(hit.path.any((e) => e.target == gateBox), isTrue, reason: 'a touch lands on the gate');
    await t.tap(find.byKey(const Key('composer'), skipOffstage: false), warnIfMissed: false);
    await t.pump();
    expect(d.calls, isNot(contains('send')), reason: 'nothing under the gate takes a touch');
    expect(h.calls.where((c) => c == 'openSlot'), hasLength(1), reason: 'Face ID by itself');

    // Unlocked: back in the same chat
    h.sheet!.complete();
    await _settle(t);
    expect(m.phase, Phase.unlocked);
    expect(find.byType(GateScreen), findsNothing);
    expect(find.byType(PhoneChatPage), findsOneWidget);
    expect(m.selectedLinkId, emily.linkId);
  });
}

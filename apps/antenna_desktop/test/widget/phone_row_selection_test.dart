// SPDX-License-Identifier: AGPL-3.0-only
// On a narrow phone screen the chat covers the list, so coming back from it leaves no row lit (the owner,
// 2026-12-02: "why is it highlighted in blue?"); where the chat sits beside the list, its row shows it is open.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/theme/tokens.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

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

Future<AppModel> _app(WidgetTester t, Size size) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    XApp(
      model: m,
      home: PhoneHome(platform: _Platform()),
    ),
  );
  await _settle(t);
  return m;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// The row's own background: the first decorated box under the row's tap target.
Color? _rowColor(WidgetTester t, String label) {
  final box = t.widget<AnimatedContainer>(
    find.descendant(of: find.byKey(Key('contact-$label')), matching: find.byType(AnimatedContainer)).first,
  );
  return (box.decoration as BoxDecoration?)?.color;
}

void main() {
  testWidgets('narrow phone: after Back no chat row stays lit', (t) async {
    final m = await _app(t, const Size(390, 844));
    final label = m.contacts.first.label;
    await t.tap(find.byKey(Key('contact-$label')));
    await _settle(t);
    expect(find.byType(BackButton), findsOneWidget, reason: 'the chat is open over the list');
    await t.tap(find.byType(BackButton));
    await _settle(t);
    expect(find.byType(BackButton), findsNothing, reason: 'back on the list');
    expect(_rowColor(t, label), isNull, reason: 'no row is lit on a narrow screen');
  });

  testWidgets('wide phone: the open chat is lit beside it', (t) async {
    final m = await _app(t, const Size(1000, 800));
    final label = m.contacts.first.label;
    await t.tap(find.byKey(Key('contact-$label')));
    await _settle(t);
    expect(_rowColor(t, label), XColors.accentSoft, reason: 'the chat beside the list is the lit row');
  });
}

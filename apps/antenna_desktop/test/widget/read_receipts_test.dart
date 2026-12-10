// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Privacy → "Read receipts": one switch for chats and groups, kept by the core (mutual: off, none sent and
// none shown, the core does both). The phone's Settings shows it when the core has it and hides it for an older core;
// turning it goes to the core; the core's event from another window moves it; a refusal puts it back and says so;
// Russian at 1.5× and 2× fits.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_settings.dart';
import 'package:antenna_desktop/ui/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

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

Finder _switch() => find.byKey(const Key('read-receipts'));

Future<(FakeDaemon, AppModel)> _settings(WidgetTester t,
    {bool? on = true, String lang = 'en', double scale = 1}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..protoVersion = 9
    ..readReceiptsOn = on;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await m.refreshReadReceipts();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(lang: LangChoice.values.byName(lang)),
    home: Scaffold(body: PhoneSettings(platform: _Platform())),
  ));
  await t.pump(const Duration(milliseconds: 300));
  return (d, m);
}

Future<void> _show(WidgetTester t) async {
  await openSettingsCategory(t, 'privacy');
  await t.scrollUntilVisible(_switch(), 200, scrollable: find.byType(Scrollable).first);
  await t.pump();
}

void main() {
  testWidgets('the core has the switch: Privacy shows it with the line under it; a turn goes to the core', (t) async {
    final (d, m) = await _settings(t);
    await _show(t);
    expect(find.text(en.settingsReadReceipts), findsOneWidget);
    expect(find.text(en.settingsReadReceiptsHint), findsOneWidget);
    expect(t.widget<Switch>(_switch()).value, isTrue);
    await t.tap(_switch());
    await t.pump();
    await t.pump();
    expect(d.contactRequests.whereType<ReadReceiptsSetRequest>().single.enabled, isFalse);
    expect(d.readReceiptsOn, isFalse);
    expect((m.readReceipts, t.widget<Switch>(_switch()).value), (false, false));
  });

  testWidgets('an older core answers unknown_command: no switch', (t) async {
    final (d, m) = await _settings(t, on: null);
    await openSettingsCategory(t, 'privacy');
    expect(m.readReceipts, isNull);
    expect(_switch(), findsNothing);
    expect(find.byKey(const Key('phone-privacy')), findsNothing);
    expect(d.calls, contains('read_receipts'));
  });

  testWidgets('another window turned it off: the event moves the switch', (t) async {
    final (_, m) = await _settings(t);
    await _show(t);
    m.handleEvent(const ReadReceiptsEvent(false));
    await t.pump();
    expect(t.widget<Switch>(_switch()).value, isFalse);
    expect(XEvent.fromJson({'kind': 'read_receipts', 'enabled': true}), isA<ReadReceiptsEvent>());
  });

  testWidgets('the core refuses: the switch goes back and the reason is said', (t) async {
    final (d, m) = await _settings(t);
    d.readReceiptsRefusal = const XControlException(XErrorCode.locked, 'locked');
    await _show(t);
    await t.tap(_switch());
    await t.pump();
    await t.pump();
    expect(m.readReceipts, isTrue);
    expect(t.widget<Switch>(_switch()).value, isTrue);
    expect(find.byKey(const Key('read-receipts-failed')), findsOneWidget);
  });

  // The core's switch is the computer's too (T-34): Settings → Privacy, the same key, a turn goes to the core
  testWidgets('the computer: Settings → Privacy has the same switch; a turn goes to the core', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
      ..protoVersion = 9
      ..readReceiptsOn = true;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    await m.refreshReadReceipts();
    t.view.physicalSize = const Size(1440, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, appearance: Appearance(), home: const Scaffold(body: SettingsPage())));
    await t.pump();
    await t.tap(find.byKey(const Key('settings-privacy')));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text(en.settingsReadReceipts), findsOneWidget);
    expect(t.widget<Switch>(_switch()).value, isTrue);
    await t.tap(_switch());
    await t.pump();
    await t.pump();
    expect(d.readReceiptsOn, isFalse);
    expect(t.widget<Switch>(_switch()).value, isFalse);
  });

  for (final scale in [1.5, 2.0]) {
    testWidgets('Russian at ${scale}x: the row and its line fit', (t) async {
      await _settings(t, lang: 'ru', scale: scale);
      await _show(t);
      expect(find.text(ru.settingsReadReceipts), findsOneWidget);
      expect(find.text(ru.settingsReadReceiptsHint), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}

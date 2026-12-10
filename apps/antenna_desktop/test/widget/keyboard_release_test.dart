// SPDX-License-Identifier: AGPL-3.0-only
// The keyboard on the phone goes away like in every iOS app: when the dialog or page that had the field closes, on a
// tap outside any field and on a drag of a list; a pushed page goes back with the swipe from the left edge. 2026-12-01:
// after the Profile dialog closed, the keyboard stayed up over Settings with no field focused and could not be closed.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');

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

/// A phone in use, unlocked, whose core has the @name [name] (confirmed by the directory unless [pending]).
Future<(AppModel, FakeDaemon, Appearance)> _phone(WidgetTester t,
    {String name = 'amigo1',
    bool pending = false,
    List<ContactInfo> contacts = const [],
    void Function(Appearance look)? before}) async {
  final d = FakeDaemon(contacts: [...contacts], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..pinAvailable = true
    ..username = UsernameInfo(name: name, state: 'shown', pending: pending);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  final look = Appearance()..markTourSeen();
  before?.call(look);
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
  await _settle(t);
  return (m, d, look);
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _tap(WidgetTester t, String key) async {
  await t.tap(find.byKey(Key(key)).first);
  await _settle(t);
}

Future<void> _settings(WidgetTester t) async {
  await t.tap(find.byKey(const Key('phone-tab-settings')));
  await _settle(t);
}

bool _fieldFocused() => FocusManager.instance.primaryFocus?.context?.widget is EditableText;

/// What the owner saw: the keyboard up with no field focused (the system keyboard left behind).
Future<void> _strandedKeyboard(WidgetTester t) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await t.pump();
  await SystemChannels.textInput.invokeMethod<void>('TextInput.show');
  await t.pump();
  expect(t.testTextInput.isVisible, isTrue);
  expect(_fieldFocused(), isFalse);
}

void main() {
  testWidgets('closing the Profile dialog takes the keyboard with it', (t) async {
    await _phone(t);
    await _settings(t);
    await _tap(t, 'phone-profile');
    await t.tap(find.byKey(const Key('profile-name')));
    await t.pump();
    expect(t.testTextInput.isVisible, isTrue, reason: 'typing the name');
    await _strandedKeyboard(t);
    await t.tap(find.text(en.commonCancel));
    await _settle(t);
    expect(find.byKey(const Key('profile-edit')), findsNothing);
    expect(_fieldFocused(), isFalse);
    expect(t.testTextInput.isVisible, isFalse, reason: 'no keyboard left over Settings');
    // ...and the same after Save
    await _tap(t, 'phone-profile');
    await t.enterText(find.byKey(const Key('profile-name')), 'Valda');
    await t.pump();
    await _tap(t, 'profile-save');
    expect(t.testTextInput.isVisible, isFalse);
    // Settings still answers: the Username page opens
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    expect(find.byKey(const Key('username-page')), findsOneWidget);
  });

  testWidgets('a tap outside the field and a drag of the page close the keyboard', (t) async {
    await _phone(t);
    await _settings(t);
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    await t.tap(find.byKey(const Key('username-field')));
    await t.pump();
    expect(t.testTextInput.isVisible, isTrue);
    await _strandedKeyboard(t);
    await t.tapAt(const Offset(200, 780));
    await t.pump();
    expect(t.testTextInput.isVisible, isFalse, reason: 'a tap on nothing');
    expect(_fieldFocused(), isFalse);

    await t.tap(find.byType(BackButton));
    await _settle(t);
    await closeSettingsCategory(t);
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.tap(find.byKey(const Key('profile-name')));
    await t.pump();
    expect(t.testTextInput.isVisible, isTrue);
    await t.tap(find.text(en.commonCancel));
    await _settle(t);
    await _strandedKeyboard(t);
    await t.drag(find.byType(Scrollable).first, const Offset(0, -200));
    await _settle(t);
    expect(t.testTextInput.isVisible, isFalse);
  });

  testWidgets('a pushed page goes back with the swipe from the left edge on iOS', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await _phone(t);
      await _settings(t);
      await openSettingsCategory(t, 'profile');
      await _tap(t, 'settings-username');
      expect(find.byKey(const Key('username-page')), findsOneWidget);
      final g = await t.startGesture(const Offset(4, 400));
      for (var x = 20.0; x <= 360; x += 20) {
        await g.moveTo(Offset(x, 400));
        await t.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await _settle(t);
      expect(find.byKey(const Key('username-page')), findsNothing, reason: 'the edge swipe went back');
      expect(find.byKey(const Key('settings-username')), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

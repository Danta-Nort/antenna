// SPDX-License-Identifier: AGPL-3.0-only
// The @name from the phone's first launch reaches the directory (D-170's profile page, D-171's `username_set`): Done
// registers it once the core is up and the one-time username offer does not ask again; a directory that does not
// answer is tried again by itself (30 s, then doubling) while Settings says the name will be saved; a refusal is said
// in words and not retried; Settings → Profile and Settings → Username show and change the same @name; a @name kept by
// an earlier build is registered when the window comes up; an x-control/8 daemon keeps it on the phone only.

import 'dart:io';
import 'dart:math';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/username_sync.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/profile_edit.dart';
import 'package:antenna_desktop/ui/phone/profile_setup.dart';
import 'package:flutter/material.dart';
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

/// A phone whose node was just made (unlocked, no contacts) on a daemon of [proto].
Future<(AppModel, FakeDaemon)> _phone({int proto = contactsVersion}) async {
  final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = proto
    ..pinAvailable = true;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

/// A settings file in a temporary folder (the one-time offer is remembered only with one), the tour already seen.
Appearance _look() {
  final dir = Directory.systemTemp.createTempSync('antenna-username-sync-');
  addTearDown(() => dir.deleteSync(recursive: true));
  return Appearance.load(AppearanceStore('${dir.path}/window.json'))..markTourSeen();
}

Future<void> _app(WidgetTester t, AppModel m, Appearance look) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
  await _settle(t);
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// The first launch's profile page, filled in; [username] typed over the suggestion when given; then Done.
Future<String> _firstLaunch(WidgetTester t, AppModel m, Appearance look, {String? username}) async {
  m.startPhoneSetup('482913', faceIdOffered: false);
  await _app(t, m, look);
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await _settle(t);
  expect(find.byType(ProfileSetup), findsOneWidget);
  if (username != null) await t.enterText(find.byKey(const Key('profile-username')), username);
  final typed = t.widget<TextField>(find.byKey(const Key('profile-username'))).controller!.text;
  await t.tap(find.byKey(const Key('profile-setup-done')));
  await _settle(t);
  expect(find.byType(PhoneHome), findsOneWidget);
  return typed;
}

Future<void> _settings(WidgetTester t) async {
  await t.tap(find.byKey(const Key('phone-tab-settings')));
  await _settle(t);
}

List<String> _sets(FakeDaemon d) => [for (final r in d.contactRequests.whereType<UsernameSetRequest>()) r.name];

void main() {
  setUp(() => profileRandom = Random(7));

  testWidgets('Done registers the first launch\'s @name in the directory, and the username offer does not ask again',
      (t) async {
    final (m, d) = await _phone();
    final look = _look();
    final username = await _firstLaunch(t, m, look);
    await t.pumpAndSettle();
    expect(_sets(d), [username], reason: 'username_set once the core is up');
    expect(d.username.name, username);
    expect(look.profileUsernameRegistered, username);
    expect(find.byKey(const Key('username-sheet')), findsNothing, reason: 'the profile page was the @name step');
    expect(look.usernameOfferDue, isFalse);

    await _settings(t);
    expect(find.descendant(of: find.byKey(const Key('phone-profile')), matching: find.textContaining('@$username')),
        findsOneWidget);
    await expectInSettings(t, 'profile',
        find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@$username')),
        findsOneWidget, reason: 'Settings → Username shows the same @name');
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsNothing);
  });

  testWidgets('no answer from the directory: kept, said in Settings, tried again after 30 s, 60 s, then registered',
      (t) async {
    final (m, d) = await _phone();
    d.directoryDown = true;
    final look = _look();
    final username = await _firstLaunch(t, m, look);
    expect(_sets(d), [username]);
    expect(find.byKey(const Key('username-sheet')), findsNothing,
        reason: 'asked once, even before the directory took it');
    expect(m.usernameWaiting, isTrue);
    expect(look.profileUsername, username, reason: 'kept on the phone meanwhile');
    expect((look.profileUsernameRegistered, d.username.name, d.username.pending), (username, username, true),
        reason: 'the core keeps the new name, not published yet');

    await _settings(t);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'my page');
    await openSettingsCategory(t, 'profile');
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'the Username row');
    expect(find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@$username')),
        findsOneWidget, reason: 'the chosen name, with the line under it');
    await closeSettingsCategory(t);
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsOneWidget);

    await t.pump(usernameRetryFirst);
    expect(_sets(d), [username, username], reason: 'the first retry after 30 s');
    await t.pump(usernameRetryFirst);
    expect(_sets(d), hasLength(2), reason: 'the next wait is twice as long');
    d.directoryDown = false;
    await t.pump(usernameRetryFirst);
    await _settle(t);
    expect(_sets(d), hasLength(3));
    expect(d.username.name, username);
    expect(look.profileUsernameRegistered, username);
    expect(m.usernameWaiting, isFalse);
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsNothing);
    await expectInSettings(t, 'profile',
        find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@$username')),
        findsOneWidget);
    await t.pump(usernameRetryMax);
    expect(_sets(d), hasLength(3), reason: 'nothing more to send');
  });

  testWidgets('a taken @name is said in words and not retried; Settings → Profile takes another one', (t) async {
    final (m, d) = await _phone();
    d.takenNames.add('mia_chen');
    final look = _look();
    await _firstLaunch(t, m, look, username: 'mia_chen');
    expect(_sets(d), ['mia_chen']);
    expect(find.byKey(const Key('username-sheet')), findsNothing,
        reason: 'the refusal is said in Settings, not by asking again');
    await _settings(t);
    expect(find.byKey(const Key('phone-profile-username-refused')), findsOneWidget);
    expect(find.text(en.usernameTaken('@mia_chen')), findsOneWidget);
    await expectInSettings(t, 'profile',
        find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text(en.usernameNotSet)),
        findsOneWidget, reason: 'the directory has no name for this node');
    await t.pump(usernameRetryMax * 2);
    expect(_sets(d), hasLength(1), reason: 'a refusal is final for that name');

    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('profile-username')), 'mia_chen7');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.byType(ProfileEditPage), findsNothing);
    expect(d.username.name, 'mia_chen7');
    expect((look.profileUsername, look.profileUsernameRegistered), ('mia_chen7', 'mia_chen7'));
    expect(find.byKey(const Key('phone-profile-username-refused')), findsNothing);
    await expectInSettings(t, 'profile',
        find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@mia_chen7')),
        findsOneWidget);
  });

  testWidgets('Settings → Profile: a refusal stays in the dialog and changes nothing; no answer closes and waits',
      (t) async {
    final (m, d) = await _phone();
    final look = _look();
    await _firstLaunch(t, m, look, username: 'emma_k');
    expect(look.profileUsernameRegistered, 'emma_k');
    await _settings(t);

    d.takenNames.add('leo_park');
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('profile-username')), 'leo_park');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.byType(ProfileEditPage), findsOneWidget, reason: 'the person sees why and chooses again');
    expect(find.text(en.usernameTaken('@leo_park')), findsOneWidget);
    expect((look.profileUsername, d.username.name), ('emma_k', 'emma_k'));
    await t.enterText(find.byKey(const Key('profile-username')), 'support');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.text(en.usernameReserved), findsOneWidget, reason: 'a reserved name is said before anything is sent');
    expect(_sets(d), ['emma_k', 'leo_park']);

    d.directoryDown = true;
    await t.enterText(find.byKey(const Key('profile-username')), 'emma_kay');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.byType(ProfileEditPage), findsNothing);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'my page');
    await openSettingsCategory(t, 'profile');
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'the Username row');
    expect(find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@emma_kay')),
        findsOneWidget);
    await closeSettingsCategory(t);
    d.directoryDown = false;
    await t.pump(usernameRetryFirst);
    await _settle(t);
    expect((look.profileUsername, look.profileUsernameRegistered, d.username.name),
        ('emma_kay', 'emma_kay', 'emma_kay'));

    // Cleared: the name leaves the directory
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('profile-username')), '');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(d.contactRequests.whereType<UsernameRemoveRequest>(), hasLength(1));
    expect((look.profileUsername, look.profileUsernameRegistered, d.username.name), (null, null, null));
  });

  testWidgets('Settings → Username changes the same @name the profile shows', (t) async {
    final (m, d) = await _phone();
    final look = _look();
    await _firstLaunch(t, m, look, username: 'emma_k');
    await _settings(t);
    await openSettingsCategory(t, 'profile');
    await t.tap(find.byKey(const Key('settings-username')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('username-field')), 'Emma_Kay');
    await t.pump();
    await t.tap(find.byKey(const Key('username-save')));
    await t.pumpAndSettle();
    expect(d.username.name, 'Emma_Kay');
    expect((look.profileUsername, look.profileUsernameRegistered), ('Emma_Kay', 'Emma_Kay'));
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await closeSettingsCategory(t);
    expect(find.descendant(of: find.byKey(const Key('phone-profile')), matching: find.textContaining('@Emma_Kay')),
        findsOneWidget);
    expect(_sets(d), ['emma_k', 'Emma_Kay'], reason: 'nothing sent again: the profile follows the directory');
  });

  testWidgets('a @name an earlier build kept on the phone is registered when the window comes up', (t) async {
    final (m, d) = await _phone();
    final look = _look()..setProfile(name: 'Emma', username: 'fox4821');
    expect(look.profileUsernameRegistered, isNull);
    await _app(t, m, look);
    await t.pumpAndSettle();
    expect(_sets(d), ['fox4821']);
    expect(look.profileUsernameRegistered, 'fox4821');
  });

  testWidgets('an x-control/8 daemon: the @name stays on the phone, nothing is sent and nothing waits', (t) async {
    final (m, d) = await _phone(proto: 8);
    final look = _look();
    final username = await _firstLaunch(t, m, look);
    expect(d.contactRequests, isEmpty);
    expect(look.profileUsername, username);
    expect(m.usernameWaiting, isFalse);
    await _settings(t);
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsNothing);
  });
}

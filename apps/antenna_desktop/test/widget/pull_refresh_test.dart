// SPDX-License-Identifier: AGPL-3.0-only
// Pull to refresh on the phone and the true state of the @name: pulling Chats, Settings or a contact reads everything
// again from the core (a name changed elsewhere, a new contact), also on iOS's bouncing lists and on a list shorter
// than the screen; a name the core keeps unconfirmed (`pending`) says "Not published yet" on every screen that shows it,
// and a pull asks the core to publish it again with the same name; a name changed in Settings → Username shows at once
// on every screen without a pull.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/contacts/username_page.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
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

/// The pull: a drag down from the top of [list], then the spinner's run to its end.
Future<void> _pull(WidgetTester t, Finder list) async {
  await t.fling(list, const Offset(0, 400), 1000);
  await t.pump();
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(seconds: 1));
  }
  await _settle(t);
}

Future<void> _tap(WidgetTester t, String key) async {
  await t.tap(find.byKey(Key(key)).first);
  await _settle(t);
}

Future<void> _settings(WidgetTester t) async {
  await t.tap(find.byKey(const Key('phone-tab-settings')));
  await _settle(t);
}

int _count(FakeDaemon d, String cmd) => d.calls.where((c) => c == cmd).length;

List<String> _sets(FakeDaemon d) => [for (final r in d.contactRequests.whereType<UsernameSetRequest>()) r.name];

Finder _inRow(String key, String text) => find.descendant(of: find.byKey(Key(key)), matching: find.text(text));

Finder _inRowContaining(String key, String text) =>
    find.descendant(of: find.byKey(Key(key)), matching: find.textContaining(text));

void main() {
  testWidgets('pulling Chats reads the chats, contacts and @name again, even with nothing in the list', (t) async {
    final (_, d, _) = await _phone(t);
    expect(find.byKey(const Key('chats-pull')), findsOneWidget);
    final contactsBefore = _count(d, 'contacts');
    final namesBefore = _count(d, 'username_get');
    // Changed elsewhere meanwhile (another device, the CLI): a new contact and a new name
    d.contactList = [contact('Leo Park', 3)];
    d.username = const UsernameInfo(name: 'amigo2', state: 'shown');

    await _pull(t, find.byKey(const Key('chats-pull')));
    expect(_count(d, 'contacts'), greaterThan(contactsBefore));
    expect(_count(d, 'username_get'), greaterThan(namesBefore));
    expect(_count(d, 'mailbox_status'), greaterThan(0));
    expect(find.text('Leo Park'), findsOneWidget, reason: 'the new contact is in the list after the pull');
    expect(find.byType(RefreshProgressIndicator), findsNothing, reason: 'the spinner ended');

    await _settings(t);
    expect(_inRowContaining('phone-profile', '@amigo2'), findsOneWidget);
    await expectInSettings(t, 'profile', _inRow('settings-username', '@amigo2'), findsOneWidget);
  });

  testWidgets('pulling Settings on an iPhone shows a name changed elsewhere', (t) async {
    final (_, d, _) = await _phone(t);
    await _settings(t);
    await expectInSettings(t, 'profile', _inRow('settings-username', '@amigo1'), findsOneWidget);
    d.username = const UsernameInfo(name: 'amigo2', state: 'shown');
    final before = _count(d, 'username_get');

    await _pull(t, find.byKey(const Key('phone-settings-pull')));
    expect(_count(d, 'username_get'), greaterThan(before));
    expect(_inRowContaining('phone-profile', '@amigo2'), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsNothing);
    await expectInSettings(t, 'profile', _inRow('settings-username', '@amigo2'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a pending name says "Not published yet"; a pull publishes it again with the same name', (t) async {
    final (m, d, _) = await _phone(t, pending: true);
    expect(m.usernameNotPublished, isTrue);
    await _settings(t);
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'my page');
    await openSettingsCategory(t, 'profile');
    expect(_inRow('settings-username', '@amigo1'), findsOneWidget);
    expect(find.byKey(const Key('settings-username-not-published')), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'the Username row');
    await closeSettingsCategory(t);

    // Still no directory: the pull asks again, and the name stays honestly unpublished
    d.directoryPending = true;
    await _pull(t, find.byKey(const Key('phone-settings-pull')));
    expect(_sets(d), ['amigo1'], reason: 'username_set with the same name');
    expect(find.text(en.usernameNotPublished), findsOneWidget);
    await expectInSettings(t, 'profile', find.text(en.usernameNotPublished), findsOneWidget);

    // The directory is back: the next pull publishes it, and the line goes
    d.directoryPending = false;
    await _pull(t, find.byKey(const Key('phone-settings-pull')));
    expect(_sets(d), ['amigo1', 'amigo1']);
    expect(d.username.pending, isFalse);
    expect(find.text(en.usernameNotPublished), findsNothing);
    expect(_inRowContaining('phone-profile', '@amigo1'), findsOneWidget);
    await openSettingsCategory(t, 'profile');
    expect(_inRow('settings-username', '@amigo1'), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsNothing);
  });

  testWidgets('a confirmed name is not published again by a pull', (t) async {
    final (_, d, _) = await _phone(t);
    await _settings(t);
    await _pull(t, find.byKey(const Key('phone-settings-pull')));
    expect(_sets(d), isEmpty);
  });

  testWidgets('the Username page and My QR code say "Not published yet" for a pending name', (t) async {
    final (_, d, _) = await _phone(t, pending: true);
    await _settings(t);
    await openSettingsCategory(t, 'profile');
    await t.tap(find.byKey(const Key('settings-username')));
    await _settle(t);
    expect(find.byType(UsernamePage), findsOneWidget);
    expect(find.byKey(const Key('username-page-not-published')), findsOneWidget);
    // Save is offered for the same name: it publishes now
    await t.tap(find.byKey(const Key('username-save')));
    await _settle(t);
    expect(_sets(d), ['amigo1']);
    expect(find.byKey(const Key('username-page-not-published')), findsNothing);
  });

  testWidgets('a name changed in Settings → Username shows at once on every screen, without a pull', (t) async {
    final (m, d, look) = await _phone(t);
    await _settings(t);
    final reads = _count(d, 'username_get');
    await openSettingsCategory(t, 'profile');
    await t.tap(find.byKey(const Key('settings-username')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('username-field')), 'amigo_new');
    await t.pump();
    await t.tap(find.byKey(const Key('username-save')));
    await _settle(t);
    expect(_sets(d), ['amigo_new']);
    expect((m.myUsername, look.profileUsername), ('amigo_new', 'amigo_new'));
    await t.pageBack();
    await _settle(t);
    expect(_count(d, 'username_get'), reads, reason: 'no refresh was needed');
    expect(_inRow('settings-username', '@amigo_new'), findsOneWidget);
    expect(find.textContaining('amigo1'), findsNothing, reason: 'the old name is nowhere');
    await closeSettingsCategory(t);
    expect(_inRowContaining('phone-profile', '@amigo_new'), findsOneWidget);
    expect(find.textContaining('amigo1'), findsNothing, reason: 'the old name is nowhere');
    expect(find.text(en.usernameNotPublished), findsNothing);
  });

  // 2026-12-01, build 263490000: @amigo1 renamed to @amigo while the directory was unreachable; every screen kept
  // showing @amigo1 and a pull changed nothing.
  testWidgets('a rename the directory did not answer shows the new name, not published yet, everywhere at once',
      (t) async {
    final (m, d, look) = await _phone(t);
    d.directoryDown = true;
    await _settings(t);
    await openSettingsCategory(t, 'profile');
    await t.tap(find.byKey(const Key('settings-username')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('username-field')), 'amigo');
    await t.pump();
    await t.tap(find.byKey(const Key('username-save')));
    await _settle(t);
    expect(_sets(d), ['amigo']);
    expect((d.username.name, d.username.pending), ('amigo', true), reason: 'the core keeps the new name');
    expect(look.profileUsername, 'amigo', reason: 'the chosen name, kept until the core confirms it');
    expect(find.byKey(const Key('username-error')), findsNothing, reason: 'kept, not an error');
    expect(find.byKey(const Key('username-page-not-published')), findsOneWidget);
    await t.pageBack();
    await _settle(t);
    expect(_inRow('settings-username', '@amigo'), findsOneWidget);
    expect(find.byKey(const Key('settings-username-not-published')), findsOneWidget);
    expect(find.textContaining('amigo1'), findsNothing, reason: 'never silently the old name');
    await closeSettingsCategory(t);
    expect(_inRowContaining('phone-profile', '@amigo'), findsOneWidget);
    expect(find.byKey(const Key('phone-profile-username-waiting')), findsOneWidget);
    expect(find.textContaining('amigo1'), findsNothing, reason: 'never silently the old name');
    expect(m.myUsername, 'amigo');

    // My QR code shows the same name, with the same line
    await t.tap(find.byKey(const Key('settings-my-qr')));
    await _settle(t);
    expect(t.widget<Text>(find.byKey(const Key('my-qr-username'))).data, '@amigo');
    expect(find.byKey(const Key('my-qr-not-published')), findsOneWidget);
    // Back to Settings, past the password prompt the new code asks for
    Navigator.of(t.element(find.byKey(const Key('my-qr-sheet'), skipOffstage: false))).popUntil((r) => r.isFirst);
    await _settle(t);

    // The directory is back: a pull publishes it
    d.directoryDown = false;
    await _pull(t, find.byKey(const Key('phone-settings-pull')));
    expect(_sets(d).last, 'amigo');
    expect((d.username.name, d.username.pending), ('amigo', false));
    expect(find.text(en.usernameNotPublished), findsNothing);
    expect(_inRowContaining('phone-profile', '@amigo'), findsOneWidget);
    await expectInSettings(t, 'profile', _inRow('settings-username', '@amigo'), findsOneWidget);
    await t.pump(const Duration(minutes: 30));
    expect(_sets(d).where((n) => n == 'amigo').length, _sets(d).length, reason: 'nothing else sent');
  });

  testWidgets('the same rename through Settings → Profile: kept, and published by the retry', (t) async {
    final (_, d, look) = await _phone(t);
    d.directoryDown = true;
    await _settings(t);
    await t.tap(find.byKey(const Key('phone-profile')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('profile-username')), 'amigo');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'my page');
    await openSettingsCategory(t, 'profile');
    expect(_inRow('settings-username', '@amigo'), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsOneWidget, reason: 'the Username row');
    d.directoryDown = false;
    await t.pump(const Duration(seconds: 31));
    await _settle(t);
    expect((d.username.name, d.username.pending), ('amigo', false));
    expect(look.profileUsernameRegistered, 'amigo');
    expect(find.text(en.usernameNotPublished), findsNothing);
    await closeSettingsCategory(t);
    expect(find.text(en.usernameNotPublished), findsNothing);
    final sent = _sets(d).length;
    await t.pump(const Duration(minutes: 30));
    expect(_sets(d), hasLength(sent), reason: 'done: no loop');
  });

  testWidgets('a refused rename keeps the old name everywhere and says why', (t) async {
    final (_, d, look) = await _phone(t);
    d.takenNames.add('amigo');
    await _settings(t);
    await openSettingsCategory(t, 'profile');
    await t.tap(find.byKey(const Key('settings-username')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('username-field')), 'amigo');
    await t.pump();
    await t.tap(find.byKey(const Key('username-save')));
    await _settle(t);
    expect(find.text(en.usernameTaken('@amigo')), findsOneWidget);
    expect(look.profileUsername, 'amigo1');
    await t.pageBack();
    await _settle(t);
    expect(_inRow('settings-username', '@amigo1'), findsOneWidget);
    await closeSettingsCategory(t);
    expect(_inRowContaining('phone-profile', '@amigo1'), findsOneWidget);
    expect(find.text(en.usernameNotPublished), findsNothing);
  });

  testWidgets('the core still has the old name while the chosen one is new: the app sends the chosen one', (t) async {
    // An update after a save that never reached the core: the phone chose @amigo, the core still has @amigo1
    final (m, d, look) = await _phone(t, before: (look) {
      look
        ..setUsernameRegistered('amigo1')
        ..setProfile(name: 'Amigo', username: 'amigo');
    });
    expect(_sets(d), ['amigo']);
    expect((d.username.name, d.username.pending), ('amigo', false));
    expect((look.profileUsername, look.profileUsernameRegistered, m.myUsername), ('amigo', 'amigo', 'amigo'));
  });

  testWidgets('pulling a contact\'s card reads the contacts again', (t) async {
    final (_, d, _) = await _phone(t, contacts: [contact('Leo Park', 3)]);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'chat-header-name');
    expect(find.byKey(const Key('phone-card')), findsOneWidget);
    final before = _count(d, 'contacts');
    await _pull(t, find.byKey(const Key('phone-card-pull')));
    expect(_count(d, 'contacts'), greaterThan(before));
    expect(find.byKey(const Key('phone-card')), findsOneWidget);
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// The directory profile (D-207) on the phone: someone found by @name who is not a contact yet shows the name and
// picture their profile gives and the Agent mark it claims, in the row under the field and in the profile sheet, as
// Telegram shows a public profile; only the daemon's JPEG or a drawn picture the catalog has is drawn, anything else
// keeps the initials. The Username page has the switch "Show my photo and name …" (on by default); an older daemon
// has none.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/pictures.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/contacts/add_contact.dart' show lookupDelay;
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/sheet_close.dart';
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

FakeDaemon _daemon() => FakeDaemon(contacts: [emily], history: demoHistory())..protoVersion = contactsVersion;

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  // The drawn pictures as the bundle has them (the test asset channel is not used here)
  m.pictureCatalog = PictureCatalog.fromJson(jsonDecode(File(PictureCatalog.manifest).readAsStringSync()));
  await m.connect();
  return m;
}

Future<void> _phone(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

/// "Add contact", [name] typed, the lookup's answer shown.
Future<void> _find(WidgetTester t, AppModel m, String name) async {
  await _phone(t, m);
  await _tap(t, 'phone-add-contact');
  await t.enterText(find.byKey(const Key('add-username-field')), name);
  await t.pump(lookupDelay);
  await t.pumpAndSettle();
}

final _photo = base64Encode(File('test/goldens/assets/photo_square.jpg').readAsBytesSync());

void main() {
  testWidgets('someone not here yet shows the name and photo their profile gives, in the row and in the sheet',
      (t) async {
    final d = _daemon()
      ..directory['leo_park'] = 'Leo Park'
      ..directoryProfiles['leo_park'] = (display: 'Leo Park', kind: 'person', drawn: null, pictureBase64: _photo);
    final m = await _model(d);
    await _find(t, m, 'leo_park');
    final card = find.byKey(const Key('add-found-card'));
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('Leo Park')), findsOneWidget, reason: 'their own name');
    expect(find.descendant(of: card, matching: find.text('@leo_park')), findsOneWidget, reason: 'the @name under it');
    expect(find.descendant(of: card, matching: find.byKey(const Key('picture-photo-found-leo_park'))), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byKey(const Key('found-agent'))), findsNothing);

    await _tap(t, 'add-found-card');
    final sheet = find.byKey(const Key('found-profile'));
    expect(find.descendant(of: sheet, matching: find.byKey(const Key('found-profile-name'))), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('Leo Park')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.byKey(const Key('picture-photo-found-leo_park'))), findsOneWidget);
    expect(find.text(en.foundNameLater), findsNothing, reason: 'their name and photo are here already');
    expect(t.takeException(), isNull);
  });

  testWidgets('an agent\'s profile is marked Agent; only a drawn picture the catalog has is drawn', (t) async {
    final d = _daemon()
      ..directory['helper_bot'] = 'Helper'
      ..directoryProfiles['helper_bot'] = (display: 'Helper', kind: 'agent', drawn: 'set1/fox', pictureBase64: null);
    final m = await _model(d);
    await _find(t, m, 'helper_bot');
    final card = find.byKey(const Key('add-found-card'));
    expect(find.descendant(of: card, matching: find.byKey(const Key('found-agent'))), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byKey(const Key('picture-drawn-set1/fox'))), findsOneWidget);
    await _tap(t, 'add-found-card');
    final sheet = find.byKey(const Key('found-profile'));
    expect(find.descendant(of: sheet, matching: find.byKey(const Key('found-agent'))), findsOneWidget);
  });

  testWidgets('an unknown drawn id or a photo that is not the daemon\'s JPEG keeps the initials', (t) async {
    final d = _daemon()
      ..directory['nora_vale'] = 'Nora'
      ..directoryProfiles['nora_vale'] = (display: null, kind: 'person', drawn: 'set9/dragon', pictureBase64: null)
      ..directory['omar_reed'] = 'Omar'
      ..directoryProfiles['omar_reed'] =
          (display: 'Omar Reed', kind: 'person', drawn: null, pictureBase64: base64Encode(utf8.encode('<svg/>')));
    final m = await _model(d);
    await _find(t, m, 'nora_vale');
    var card = find.byKey(const Key('add-found-card'));
    expect(find.descendant(of: card, matching: find.byType(Image)), findsNothing);
    expect(find.descendant(of: card, matching: find.text('NV')), findsOneWidget, reason: 'the initials of the @name');
    await _tap(t, 'add-found-card');
    expect(find.text(en.foundNameLater), findsOneWidget, reason: 'nothing of the profile to show');
    await t.tap(find.byType(SheetCloseButton));
    await t.pumpAndSettle();

    await t.enterText(find.byKey(const Key('add-username-field')), 'omar_reed');
    await t.pump(lookupDelay);
    await t.pumpAndSettle();
    card = find.byKey(const Key('add-found-card'));
    expect(find.descendant(of: card, matching: find.text('Omar Reed')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byType(Image)), findsNothing, reason: 'not a JPEG: no picture');
    expect(find.descendant(of: card, matching: find.text('OR')), findsOneWidget, reason: 'the initials of the name');
  });

  testWidgets('the Username page switch turns the profile off and on; an older daemon offers none', (t) async {
    final d = _daemon()..username = const UsernameInfo(name: 'Mia_Chen', state: 'shown', profileShared: true);
    final m = await _model(d);
    await _phone(t, m);
    await _tap(t, 'phone-tab-settings');
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    final sw = find.byKey(const Key('username-profile-switch'));
    expect(sw, findsOneWidget);
    expect(find.text(en.usernameProfileShare), findsOneWidget);
    expect(t.widget<SwitchListTile>(sw).value, isTrue, reason: 'on by default');
    await _tap(t, 'username-profile-switch');
    expect(d.contactRequests.whereType<UsernameProfileRequest>().single.shared, isFalse);
    expect(d.profileShared, isFalse);
    expect(t.widget<SwitchListTile>(sw).value, isFalse);
    // The directory cannot be reached: the choice is kept, and the page says what happened in words
    d.profileDirectoryDown = true;
    await _tap(t, 'username-profile-switch');
    expect(t.widget<SwitchListTile>(sw).value, isTrue);
    expect(find.text(en.contactsDirectoryUnreachable), findsOneWidget);
    expect(find.textContaining('directory_unreachable'), findsNothing);
  });

  testWidgets('an older daemon has no profile choice: the Username page offers no switch', (t) async {
    final d = _daemon()
      ..profileShared = null
      ..username = const UsernameInfo(name: 'Mia_Chen', state: 'shown');
    final m = await _model(d);
    await _phone(t, m);
    await _tap(t, 'phone-tab-settings');
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    expect(find.byKey(const Key('username-page')), findsOneWidget);
    expect(find.byKey(const Key('username-hide')), findsOneWidget);
    expect(find.byKey(const Key('username-profile-switch')), findsNothing);
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// Every phone screen that is not the chat list has its back control top left, the same one, and it returns where the
// owner came from (the owner, 2026-12-01: Settings had none). Settings is a tab, and its back goes to Chats; every
// pushed page has the app bar's own back; a tall sheet has ✕ top right and a menu sheet ends with Cancel.

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/contact/contact_panel.dart';
import 'package:antenna_desktop/ui/contacts/add_contact.dart';
import 'package:antenna_desktop/ui/contacts/my_qr.dart';
import 'package:antenna_desktop/ui/contacts/requests.dart';
import 'package:antenna_desktop/ui/contacts/username_page.dart';
import 'package:antenna_desktop/ui/contacts/verify_page.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/group_info.dart';
import 'package:antenna_desktop/ui/groups/group_media.dart';
import 'package:antenna_desktop/ui/groups/group_photo.dart';
import 'package:antenna_desktop/ui/groups/new_group.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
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

Future<AppModel> _app(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily(admin: true));
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  return m;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// The back control is the app bar's leading one, top left.
void _backTopLeft(WidgetTester t, Finder back, String where) {
  expect(back, findsOneWidget, reason: '$where has a back control');
  final r = t.getRect(back);
  expect(r.left, lessThan(64), reason: '$where: back at the left');
  expect(r.top, lessThan(120), reason: '$where: back at the top');
}

BuildContext _home(WidgetTester t) => t.element(find.byKey(const Key('phone-add-contact')));

void main() {
  testWidgets('Settings has the back top left, and it returns to Chats', (t) async {
    await _app(t);
    expect(find.byType(BackButton), findsNothing, reason: 'the chat list is the root');
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await _settle(t);
    _backTopLeft(t, find.byKey(const Key('phone-settings-back')), 'Settings');
    await t.tap(find.byKey(const Key('phone-settings-back')));
    await _settle(t);
    expect(find.byKey(const Key('phone-add-contact')), findsOneWidget, reason: 'back on Chats');
  });

  /// Negative control (seen failing): Settings' app bar without its `leading`.
  testWidgets('every pushed phone page has the same back top left and it returns', (t) async {
    final m = await _app(t);
    final group = demoGroupId(1);
    final pages = <String, Future<void> Function(BuildContext)>{
      'chat': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const PhoneChatPage())),
      'add contact': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const AddContactPage())),
      'my QR': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const MyQrPage())),
      'username': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const UsernamePage())),
      'requests': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const RequestsPage())),
      'a request': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const RequestPage('gone'))),
      'verify': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => VerifyPage(emily.linkId))),
      'new group': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const NewGroupPage())),
      'group chat': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => GroupChatPage(group))),
      'group info': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => GroupInfoPage(group))),
      'group media': (c) => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => GroupMediaPage(group))),
    };
    await m.select(emily.linkId);
    await _settle(t);
    for (final MapEntry(key: name, value: open) in pages.entries) {
      final ctx = _home(t);
      unawaited(open(ctx));
      await _settle(t);
      // My QR asks for the PIN or password as it opens: that prompt is a dialog with its own ✕; closed first
      if (find.byType(Dialog).evaluate().isNotEmpty) {
        await t.tap(find.descendant(of: find.byType(Dialog), matching: find.byIcon(Icons.close)).first);
        await _settle(t);
      }
      _backTopLeft(t, find.byType(BackButton), name);
      await t.tap(find.byType(BackButton));
      await _settle(t);
      expect(find.byType(BackButton), findsNothing, reason: '$name: back returned to the list');
      expect(find.byKey(const Key('phone-add-contact')), findsOneWidget, reason: '$name: back on Chats');
    }
    expect(t.takeException(), isNull);
  });

  testWidgets('the contact page is a sheet with ✕ top left', (t) async {
    final m = await _app(t);
    await m.select(emily.linkId);
    unawaited(openContactCardPage(_home(t)));
    await _settle(t);
    final close = find.byKey(const Key('card-close'));
    expect(close, findsOneWidget);
    expect(t.getRect(close).left, lessThan(64));
    await t.tap(close);
    await _settle(t);
    expect(find.byKey(const Key('contact-card-page')), findsNothing);
  });

  testWidgets('sheets: the menus end with Cancel; the username sheet has ✕ top right', (t) async {
    await _app(t);
    unawaited(showAddContactSheet(_home(t), _Platform()));
    await _settle(t);
    expect(find.byKey(const Key('sheet-cancel')), findsOneWidget);
    await t.tap(find.byKey(const Key('sheet-cancel')));
    await _settle(t);
    expect(find.byKey(const Key('phone-scan-qr')), findsNothing);
    unawaited(showGroupPhotoSheet(_home(t), demoFamily(admin: true)));
    await _settle(t);
    await t.tap(find.byKey(const Key('sheet-cancel')));
    await _settle(t);
    expect(find.byKey(const Key('group-photo-choose')), findsNothing);
    unawaited(showUsernameOffer(_home(t), onShown: () {}));
    await _settle(t);
    final close = find.byKey(const Key('sheet-close'));
    expect(close, findsOneWidget);
    expect(t.getRect(close).right, greaterThan(300), reason: '✕ at the right');
    await t.tap(close);
    await _settle(t);
    expect(find.byKey(const Key('username-sheet')), findsNothing);
  });
}

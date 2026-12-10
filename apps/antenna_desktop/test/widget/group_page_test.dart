// SPDX-License-Identifier: AGPL-3.0-only
// The phone's group page, as Signal's (the owner, 2026-12-01): a sheet from the group's header with ✕ top left and,
// for the admin, Edit top right; the picture and the name; cards for the photos and videos, the members (Add members
// for the admin, each member with the role on the right), the link and Mute, and a red card with Leave and Block. No
// round buttons: groups have no calls or search in the core yet.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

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

Future<AppModel> _open(WidgetTester t, {required bool admin}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily(admin: admin));
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(Key('group-${demoFamily().name}')));
  await t.pumpAndSettle();
  await t.tap(find.byKey(const Key('group-header')));
  await t.pumpAndSettle();
  return m;
}

Finder _key(String k) => find.byKey(Key(k));

void main() {
  testWidgets('the admin: a sheet with ✕ and Edit, the cards in order, roles on the right, a red Leave', (t) async {
    await _open(t, admin: true);
    expect(_key('group-info-sheet'), findsOneWidget);
    expect(t.getRect(_key('group-info-close')).left, lessThan(64));
    expect(t.getRect(_key('group-info-edit')).right, greaterThan(390 - 64));
    var y = -1.0;
    for (final k in ['group-info-media', 'group-info-members', 'group-info-danger']) {
      final top = t.getTopLeft(_key(k)).dy;
      expect(top, greaterThan(y), reason: k);
      y = top;
    }
    // The count under the name, as Signal's, and over the list of members
    expect(t.widget<Text>(_key('group-info-subtitle')).data, en.groupMembersCount(3));
    expect(find.descendant(of: _key('group-info-sheet'), matching: find.text(en.groupMembersCount(3))), findsNWidgets(2));
    expect(find.descendant(of: _key('group-info-members'), matching: _key('group-add-members')), findsOneWidget);
    expect(find.descendant(of: _key('group-info-members'), matching: _key('group-member-creator')), findsOneWidget);
    expect(find.descendant(of: _key('group-info-danger'), matching: _key('group-leave')), findsOneWidget);
    await t.tap(_key('group-info-close'));
    await t.pumpAndSettle();
    expect(_key('group-info-sheet'), findsNothing);
  });

  testWidgets('a member: no Edit, no Add members', (t) async {
    await _open(t, admin: false);
    expect(_key('group-info-close'), findsOneWidget);
    expect(_key('group-info-edit'), findsNothing);
    expect(_key('group-add-members'), findsNothing);
  });
}

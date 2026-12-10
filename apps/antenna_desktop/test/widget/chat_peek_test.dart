// SPDX-License-Identifier: AGPL-3.0-only
// A long press on a phone chat row (the owner, 2026-12-01): a preview of the conversation over a blurred list and the
// row's menu (the swipes' actions; Leave for a group only). A tap on the preview opens the chat. A peek marks nothing
// read and sends no receipt: the count stays until the chat is opened.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/chat_rows.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/chat_row_actions.dart';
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
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

Future<(AppModel, FakeDaemon)> _app(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  return (m, d);
}

Finder _key(String k) => find.byKey(Key(k));

void main() {
  testWidgets('long press: the preview and the menu; dismissed, nothing is read', (t) async {
    final (m, d) = await _app(t);
    final c = m.contacts.firstWhere((c) => ChatRowTarget.person(c).count(m) > 0 && !c.blocked);
    final before = ChatRowTarget.person(c).count(m);
    d.calls.clear();
    await t.longPress(_key('contact-${c.label}'));
    await t.pumpAndSettle();
    expect(_key('peek-preview'), findsOneWidget);
    expect(_key('peek-messages'), findsOneWidget);
    for (final k in ['peek-read', 'peek-mute', 'peek-pin', 'peek-archive', 'peek-delete']) {
      expect(_key(k), findsOneWidget, reason: k);
    }
    expect(_key('peek-leave'), findsNothing, reason: 'Leave is for groups');
    await t.tapAt(const Offset(20, 20));
    await t.pumpAndSettle();
    expect(_key('peek-preview'), findsNothing);
    expect(d.calls, isNot(contains('mark_read')), reason: 'a peek reads nothing');
    expect(ChatRowTarget.person(m.contactById(c.linkId)!).count(m), before, reason: 'the count stays');
    // Opening the chat reads it
    await t.tap(_key('contact-${c.label}'));
    await t.pumpAndSettle();
    expect(d.calls, contains('mark_read'));
  });

  testWidgets('a tap on the preview opens the chat', (t) async {
    final (m, _) = await _app(t);
    await t.longPress(_key('contact-${emily.label}'));
    await t.pumpAndSettle();
    await t.tap(_key('peek-preview'));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsOneWidget);
    expect(m.selectedLinkId, emily.linkId);
  });

  testWidgets('a group\'s menu has Leave; a menu action does what the swipe does', (t) async {
    final (m, _) = await _app(t);
    await t.longPress(_key('group-${demoFamily().name}'));
    await t.pumpAndSettle();
    expect(_key('peek-leave'), findsOneWidget);
    expect(_key('peek-mute'), findsNothing, reason: 'the core has no mute for groups');
    await t.tap(_key('peek-pin'));
    await t.pumpAndSettle();
    expect(m.isRowPinned(groupRowId(demoFamily().groupId)), isTrue);
    expect(_key('peek-preview'), findsNothing);
  });
}

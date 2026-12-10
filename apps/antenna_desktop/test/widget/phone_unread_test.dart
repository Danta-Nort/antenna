// SPDX-License-Identifier: AGPL-3.0-only
// New messages show as new on the phone's Chats list (the owner, 2026-12-02, T-19: "nothing marks the chat that has new
// messages"). Back from a chat used to leave it selected, and a message of the selected chat was marked read as it came,
// so the last opened chat never got its count. Now a message is read at once only while its chat is on screen: its page
// is open (or it sits beside the list on a wide screen) and the app is in front. One that comes otherwise is counted on
// its row, and read once the person sees the chat. The same for a group open behind another app.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart';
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

Future<AppModel> _app(WidgetTester t, {Size size = const Size(390, 844), bool groups = false}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
  if (groups) {
    d.groupList.add(demoFamily());
    d.groupLinesMap[demoGroupId(1)] = [
      demoText(3, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
      demoText(4, 'Yes!', own: true, minutesAgo: 20),
    ];
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await _settle(t);
  return m;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// Emily writes a new message (the daemon's `message` event).
void _incoming(AppModel m, int seq) {
  final c = m.contactById(emily.linkId)!;
  m.handleEvent(MessageEvent(
    contact: c.label,
    linkId: c.linkId,
    message: HistoryItem.fromJson({
      'seq': seq,
      'id': hex(9000 + seq),
      'direction': 'in',
      'kind': 'text',
      'text': 'new $seq',
      'ts': fixedNow.millisecondsSinceEpoch,
      'local_ms': fixedNow.millisecondsSinceEpoch,
      'lamport': seq,
      'status': 'received',
      'unread': true,
    }),
  ));
}

/// The count bubble on Emily's row, if any.
String? _rowCount(WidgetTester t) {
  final f = find.descendant(of: find.byKey(Key('contact-${emily.label}')), matching: find.byType(CountBubble));
  if (f.evaluate().isEmpty) return null;
  return t.widget<CountBubble>(f).count.toString();
}

Future<void> _openEmily(WidgetTester t) async {
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await _settle(t);
  expect(find.byType(BackButton), findsOneWidget, reason: 'the chat is open over the list');
}

/// The app goes behind another (the app switcher, a call, the lock screen) and comes back.
void _life(WidgetTester t, AppLifecycleState s) => t.binding.handleAppLifecycleStateChanged(s);

void main() {
  testWidgets('after Back, a new message of the chat just read is counted on its row', (t) async {
    final m = await _app(t);
    expect(_rowCount(t), isNull, reason: 'nothing new yet');
    await _openEmily(t);
    await t.tap(find.byType(BackButton));
    await _settle(t);
    _incoming(m, 500);
    _incoming(m, 501);
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 2);
    expect(_rowCount(t), '2', reason: 'the row says how many are new, as every messenger does');
    // Opened again: read, and the count goes
    await _openEmily(t);
    await t.tap(find.byType(BackButton));
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 0);
    expect(_rowCount(t), isNull);
  });

  testWidgets('a message that comes while the chat is open is read at once', (t) async {
    final m = await _app(t);
    await _openEmily(t);
    _incoming(m, 500);
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 0);
    await t.tap(find.byType(BackButton));
    await _settle(t);
    expect(_rowCount(t), isNull);
  });

  testWidgets('a wide screen: the chat beside the list reads what comes', (t) async {
    final m = await _app(t, size: const Size(1000, 800));
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await _settle(t);
    _incoming(m, 500);
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 0);
  });

  testWidgets('the chat open behind another app: a message is new until the person is back', (t) async {
    final m = await _app(t);
    addTearDown(() => _life(t, AppLifecycleState.resumed));
    await _openEmily(t);
    _life(t, AppLifecycleState.inactive);
    _incoming(m, 500);
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 1, reason: 'nobody saw it');
    _life(t, AppLifecycleState.resumed);
    await _settle(t);
    expect(m.unreadOf(m.contactById(emily.linkId)!), 0, reason: 'the open chat is seen again');
  });

  testWidgets('a group open behind another app: a message is new until the person is back', (t) async {
    final m = await _app(t, groups: true);
    addTearDown(() => _life(t, AppLifecycleState.resumed));
    final id = demoGroupId(1);
    await t.tap(find.byKey(const Key('group-Family')));
    await t.pumpAndSettle();
    expect(find.byType(GroupChatPage), findsOneWidget);
    _life(t, AppLifecycleState.inactive);
    m.handleEvent(GroupEvent(groupId: id, change: 'message', message: demoText(6, 'Here!', contact: 'alice', linkId: 'a1' * 16)));
    await _settle(t);
    expect(m.groupUnread(id), 1, reason: 'nobody saw it');
    _life(t, AppLifecycleState.resumed);
    await _settle(t);
    expect(m.groupUnread(id), 0, reason: 'the open group is seen again');
    // Back on the list, the next one is counted on the group's row
    await t.tap(find.byKey(const Key('group-back')));
    await t.pumpAndSettle();
    m.handleEvent(GroupEvent(groupId: id, change: 'message', message: demoText(7, 'Anyone?', contact: 'alice', linkId: 'a1' * 16)));
    await _settle(t);
    expect(m.groupUnread(id), 1);
    expect(find.descendant(of: find.byKey(const Key('group-Family')), matching: find.byType(CountBubble)), findsOneWidget);
  });
}

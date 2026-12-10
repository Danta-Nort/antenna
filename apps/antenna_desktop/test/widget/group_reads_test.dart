// SPDX-License-Identifier: AGPL-3.0-only
// Who read my group message (D-198), on the phone and the fake daemon:
// - under my own message "Read by 1 of 2" once someone read it, "Read by everyone" when all did; the `group` event
//   `delivery` moves it in place;
// - Message info: a member who read it says "Read" with the time (and when it was delivered under it);
// - the opened group chat tells the daemon what it shows (`group_read`), once per new message from others; the chat
//   list and the unread mark tell nothing; a daemon before D-198 is not asked again;
// - Russian at 1.5× and 2× fits.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/format.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/group_delivery.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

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

GroupMessage _mine(int n, String text, {int readBy = 1, int minutesAgo = 20}) {
  final m = demoText(n, text, own: true, minutesAgo: minutesAgo);
  return m.withDelivery(GroupDelivery(id: m.id, deliveredTo: 2, recipients: 2, readBy: readBy));
}

List<GroupMessage> _lines() => [
      demoText(1, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
      _mine(3, 'I will bring the bread'),
    ];

FakeDaemon _daemon({List<GroupMessage>? lines}) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily());
  d.groupLinesMap[demoGroupId(1)] = lines ?? _lines();
  return d;
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

Future<void> _home(WidgetTester t, AppModel m, {String lang = 'en', double scale = 1}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(lang: LangChoice.values.byName(lang)),
    home: PhoneHome(platform: _Platform()),
  ));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _openFamily(WidgetTester t) async {
  await t.tap(find.byKey(const Key('group-Family')));
  await t.pumpAndSettle();
  expect(find.byType(GroupChatPage), findsOneWidget);
}

Finder _line(int n) => find.byKey(Key('group-delivery-${demoTextId(n)}'));

void main() {
  testWidgets('read by 1 of 2 under my message; the event makes it everyone', (t) async {
    final m = await _model(_daemon());
    await _home(t, m);
    await _openFamily(t);
    final at = hhmm(DateTime.fromMillisecondsSinceEpoch(groupNow - 20 * 60000));
    expect(find.text('$at · ${en.groupReadOf(1, 2)}'), findsOneWidget);
    m.handleEvent(GroupEvent(
        groupId: demoGroupId(1),
        change: 'delivery',
        delivery: GroupDelivery(id: demoTextId(3), deliveredTo: 2, recipients: 2, readBy: 2)));
    await t.pump();
    expect(find.text('$at · ${en.groupReadAll}'), findsOneWidget);
    expect(groupDeliveryWords(en, const GroupDelivery(id: 'x', deliveredTo: 2, recipients: 3)), en.groupDeliveredOf(2, 3),
        reason: 'nobody read it: the delivery words stay');
  });

  testWidgets('Message info: who read it and when, delivered under it; the count says read', (t) async {
    final d = _daemon();
    d.groupStatusMap[demoTextId(3)] = GroupMessageStatusReply(
      groupId: demoGroupId(1),
      id: demoTextId(3),
      deliveredTo: 2,
      recipients: 2,
      readBy: 1,
      members: [
        GroupRecipient(
            memberId: demoMember(1),
            contact: 'alice',
            linkId: 'a1' * 16,
            state: GroupMark.read,
            at: groupNow - 9 * 60000,
            readAt: groupNow - 5 * 60000,
            sequencer: true),
        GroupRecipient(memberId: demoMember(2), state: GroupMark.delivered, at: groupNow - 8 * 60000),
      ],
    );
    final m = await _model(d);
    await _home(t, m);
    await _openFamily(t);
    await t.tap(_line(3));
    await t.pumpAndSettle();
    expect(find.byType(GroupMessageInfoPage), findsOneWidget);
    expect(find.text(en.groupReadOf(1, 2)), findsOneWidget);
    String when(int min) => hhmm(DateTime.fromMillisecondsSinceEpoch(groupNow - min * 60000));
    expect(find.text(en.groupMarkReadAt(when(5))), findsOneWidget);
    expect(find.text(en.groupMarkDeliveredAt(when(9))), findsOneWidget, reason: 'delivered stays under read');
    expect(find.text(en.groupMarkDeliveredAt(when(8))), findsOneWidget);
    expect(find.byKey(const Key('group-mark-read')), findsOneWidget);
  });

  testWidgets('the opened chat tells what it shows once; a new message from others is told; my own is not', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _home(t, m);
    expect(d.groupReads, isEmpty, reason: 'the chat list tells nothing');
    m.markGroupRead(demoGroupId(1));
    await t.pump();
    expect(d.groupReads, isEmpty, reason: 'the unread mark tells nothing');
    await _openFamily(t);
    expect(d.groupReads.map((r) => (r.group, r.id)), [(demoGroupId(1), demoTextId(1))]);
    await t.pump(const Duration(milliseconds: 100));
    expect(d.groupReads, hasLength(1), reason: 'the same message is told once');

    m.handleEvent(GroupEvent(
        groupId: demoGroupId(1), change: 'message', message: demoText(9, 'The cake is here', minutesAgo: 0)));
    await t.pump();
    await t.pump();
    expect(d.groupReads.last.id, demoTextId(9));
    final told = d.groupReads.length;
    m.handleEvent(GroupEvent(groupId: demoGroupId(1), change: 'message', message: _mine(10, 'Great', minutesAgo: 0)));
    await t.pump();
    await t.pump();
    expect(d.groupReads, hasLength(told), reason: 'my own message is not mine to tell');
  });

  testWidgets('a daemon before D-198 refuses group_read once, and is not asked again', (t) async {
    final d = _daemon()..groupInfoEnabled = false;
    final m = await _model(d);
    await _home(t, m);
    await _openFamily(t);
    expect(d.calls.where((c) => c == 'group_read'), hasLength(1));
    m.handleEvent(GroupEvent(groupId: demoGroupId(1), change: 'message', message: demoText(9, 'More', minutesAgo: 0)));
    await t.pump();
    await t.pump();
    expect(d.calls.where((c) => c == 'group_read'), hasLength(1));
  });

  for (final scale in [1.5, 2.0]) {
    testWidgets('large text ×$scale in Russian: read words and Message info fit', (t) async {
      final d = _daemon(lines: [..._lines(), _mine(5, 'Shall I bring the big table from the garage as well?', readBy: 2)]);
      d.groupStatusMap[demoTextId(5)] = GroupMessageStatusReply(
        groupId: demoGroupId(1),
        id: demoTextId(5),
        deliveredTo: 2,
        recipients: 2,
        readBy: 2,
        members: [
          GroupRecipient(memberId: demoMember(1), contact: 'alice', state: GroupMark.read, readAt: groupNow, at: groupNow),
          GroupRecipient(memberId: demoMember(2), state: GroupMark.read, readAt: groupNow, at: groupNow),
        ],
      );
      final m = await _model(d);
      await _home(t, m, lang: 'ru', scale: scale);
      await _openFamily(t);
      expect(t.takeException(), isNull);
      expect(find.textContaining(ru.groupReadAll), findsOneWidget);
      await t.tap(_line(5));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text(ru.groupMarkReadAt(hhmm(fixedNow))), findsNWidgets(2));
    });
  }
}

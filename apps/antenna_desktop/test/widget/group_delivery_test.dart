// SPDX-License-Identifier: AGPL-3.0-only
// Who has my group message (D-191), on the phone and the fake daemon:
// - under my own message "Delivered 1 of 2", "Delivered to everyone" or "Sent"; nothing under someone else's message,
//   and nothing from a daemon that gives no count;
// - the `group` event `delivery` moves the count in place;
// - a tap opens Message info: each member delivered (with the time), sent through the admin (a member this phone has
//   no link with), or not delivered yet; a failure is said in words;
// - Russian and large text (1.5× and 2×) lay out without overflow, the line and the page alike.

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

const _phone = Size(390, 844);

/// Alice (the admin, a contact) wrote; then two of mine: an older one with both, the latest with Alice only; then a
/// member this phone has no link with.
List<GroupMessage> _lines({(int, int)? latest = (1, 2)}) => [
      demoText(1, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
      demoText(2, 'Yes!', own: true, minutesAgo: 21, delivered: (2, 2)),
      demoText(3, 'I will bring the bread', own: true, minutesAgo: 20, delivered: latest),
      demoText(4, 'And I the cake', minutesAgo: 10),
    ];

FakeDaemon _daemon({List<GroupMessage>? lines}) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily());
  d.groupLinesMap[demoGroupId(1)] = lines ?? _lines();
  return d;
}

/// What the daemon says of message 3: Alice has it since 5 minutes ago, the other member is with the admin.
GroupMessageStatusReply _status() => GroupMessageStatusReply(
      groupId: demoGroupId(1),
      id: demoTextId(3),
      deliveredTo: 1,
      recipients: 2,
      members: [
        GroupRecipient(
            memberId: demoMember(1),
            contact: 'alice',
            linkId: 'a1' * 16,
            state: GroupMark.delivered,
            at: groupNow - 5 * 60000,
            sequencer: true),
        GroupRecipient(memberId: demoMember(2), state: GroupMark.withAdmin),
      ],
    );

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

Future<void> _app(WidgetTester t, AppModel m, {String lang = 'en', double scale = 1}) async {
  t.view.physicalSize = _phone;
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
  await t.tap(find.byKey(const Key('group-Family')));
  await t.pumpAndSettle();
  expect(find.byType(GroupChatPage), findsOneWidget);
}

Finder _line(int n) => find.byKey(Key('group-delivery-${demoTextId(n)}'));

void main() {
  testWidgets('my messages say how many have them; the event moves the count; others\' messages say nothing',
      (t) async {
    final m = await _model(_daemon());
    await _app(t, m);
    // The latest of my run with its time; the older one has everyone and needs no line of its own
    final at = hhmm(DateTime.fromMillisecondsSinceEpoch(groupNow - 20 * 60000));
    expect(find.text('$at · ${en.groupDeliveredOf(1, 2)}'), findsOneWidget);
    expect(_line(3), findsOneWidget);
    expect(_line(2), findsNothing);
    expect(_line(1), findsNothing, reason: 'someone else\'s message');
    expect(_line(4), findsNothing);
    expect(t.getSize(_line(3)).height, greaterThanOrEqualTo(44), reason: 'a thumb finds it');

    m.handleEvent(GroupEvent(
        groupId: demoGroupId(1),
        change: 'delivery',
        delivery: GroupDelivery(id: demoTextId(3), deliveredTo: 2, recipients: 2)));
    await t.pump();
    expect(find.text('$at · ${en.groupDeliveredAll}'), findsOneWidget);
    expect(find.text('$at · ${en.groupDeliveredOf(1, 2)}'), findsNothing);
  });

  testWidgets('nobody has it yet: Sent', (t) async {
    final m = await _model(_daemon(lines: _lines(latest: (0, 2))));
    await _app(t, m);
    expect(find.textContaining(en.groupDeliverySent), findsOneWidget);
  });

  testWidgets('an older daemon gives no count: the time alone, no line to tap', (t) async {
    final old = await _model(_daemon(lines: _lines(latest: null)));
    await _app(t, old);
    expect(_line(3), findsNothing);
    expect(find.text(hhmm(DateTime.fromMillisecondsSinceEpoch(groupNow - 20 * 60000))), findsOneWidget);
  });

  testWidgets('a tap opens Message info: delivered with the time, sent through the admin; the count follows',
      (t) async {
    final d = _daemon();
    d.groupStatusMap[demoTextId(3)] = _status();
    final m = await _model(d);
    await _app(t, m);
    await t.tap(_line(3));
    await t.pumpAndSettle();
    expect(find.byType(GroupMessageInfoPage), findsOneWidget);
    expect(find.text(en.groupMessageInfoTitle), findsOneWidget);
    expect(find.text('I will bring the bread'), findsOneWidget);
    expect(find.byKey(const Key('group-info-count')), findsOneWidget);
    expect(find.text(en.groupDeliveredOf(1, 2)), findsOneWidget);
    final at = hhmm(DateTime.fromMillisecondsSinceEpoch(groupNow - 5 * 60000));
    expect(find.text('alice'), findsOneWidget);
    expect(find.text(en.groupAdmin), findsOneWidget);
    expect(find.text(en.groupMarkDeliveredAt(at)), findsOneWidget);
    expect(find.text(en.groupSomeone), findsOneWidget, reason: 'no name is guessed for a member with no link here');
    expect(find.text(en.groupMarkWithAdmin('alice')), findsOneWidget);
    expect(d.calls.where((c) => c == 'group_message_status'), hasLength(1));
  });

  testWidgets('the details could not be read: said in words', (t) async {
    final m = await _model(_daemon());
    await _app(t, m);
    await t.tap(_line(3));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-info-failed')), findsOneWidget);
    expect(find.text(en.groupMessageInfoFailed), findsOneWidget);
  });

  for (final scale in [1.5, 2.0]) {
    testWidgets('large text ×$scale in Russian: the line and Message info fit', (t) async {
      final d = _daemon(lines: [
        ..._lines(),
        demoText(5, 'Shall I bring the big table from the garage as well?', own: true, delivered: (3, 4)),
      ]);
      d.groupStatusMap[demoTextId(5)] = _status();
      final m = await _model(d);
      await _app(t, m, lang: 'ru', scale: scale);
      expect(t.takeException(), isNull);
      expect(find.textContaining(ru.groupDeliveredOf(3, 4)), findsOneWidget);
      expect(find.textContaining(ru.groupDeliveredOf(1, 2)), findsOneWidget, reason: 'an older one still on its way');
      await t.tap(_line(5));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text(ru.groupMessageInfoTitle), findsOneWidget);
      expect(find.text(ru.groupMarkWithAdmin('alice')), findsOneWidget);
    });
  }
}

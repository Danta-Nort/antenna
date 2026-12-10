// SPDX-License-Identifier: AGPL-3.0-only
// "Join group X?" (D-197 as amended 2026-12-07): an invitation that came as the group of a link the owner opened is
// asked about at once, with the name, who invites and the member count; Join and Decline answer it, closing it leaves
// it in the list, and an ordinary invitation is never asked about. At the text sizes people set (1.0, 1.5, 2.0).

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/groups/join_group_ask.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

GroupInfo _invitation({bool byLink = true, int members = 3}) => GroupInfo(
      groupId: demoGroupId(1),
      name: 'Family',
      status: GroupStatus.invited,
      invitedBy: 'alice',
      byLink: byLink,
      invitedMembers: members,
    );

FakeDaemon _daemon(GroupInfo g) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
  d.groupList.add(g);
  d.groupLinesMap[g.groupId] = [];
  return d;
}

Future<AppModel> _open(WidgetTester t, FakeDaemon d, {double scale = 1, String lang = 'en'}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(lang: LangChoice.values.byName(lang)),
    home: const JoinGroupAsk(child: Scaffold(body: SizedBox.expand())),
  ));
  await t.pumpAndSettle();
  return m;
}

Finder _key(String k) => find.byKey(Key(k));

void main() {
  for (final scale in [1.0, 1.5, 2.0]) {
    testWidgets('at ${scale}x the question shows the name, the inviter, the member count, Join and Decline', (t) async {
      await _open(t, _daemon(_invitation()), scale: scale, lang: 'ru');
      expect(_key('join-group-ask'), findsOneWidget);
      expect(find.text(ru.groupJoinAskTitle('Family')), findsOneWidget);
      expect(find.text(ru.groupMembersCount(3)), findsOneWidget);
      expect(find.text(ru.groupInvitedBy('alice')), findsOneWidget);
      for (final k in ['join-group-ask-join', 'join-group-ask-decline']) {
        await t.ensureVisible(_key(k));
        expect(_key(k), findsOneWidget);
      }
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('Join accepts the invitation and closes the question', (t) async {
    final d = _daemon(_invitation());
    final m = await _open(t, d);
    expect(find.text(en.groupJoinAskTitle('Family')), findsOneWidget);
    await t.tap(_key('join-group-ask-join'));
    await t.pumpAndSettle();
    expect(_key('join-group-ask'), findsNothing);
    expect(m.groupById(demoGroupId(1))!.status, GroupStatus.joining);
    // Not asked again
    m.safeNotify();
    await t.pumpAndSettle();
    expect(_key('join-group-ask'), findsNothing);
  });

  testWidgets('Decline declines it; closing it leaves the invitation in the list, not asked again in this run',
      (t) async {
    final d = _daemon(_invitation());
    final m = await _open(t, d);
    await t.tap(_key('join-group-ask-decline'));
    await t.pumpAndSettle();
    expect(_key('join-group-ask'), findsNothing);
    expect(m.groupById(demoGroupId(1)), isNull);

    final d2 = _daemon(_invitation(members: 0));
    final m2 = await _open(t, d2);
    expect(_key('join-group-ask-members'), findsNothing, reason: 'no count from the daemon, none shown');
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(_key('join-group-ask'), findsNothing);
    expect(m2.groupById(demoGroupId(1))!.status, GroupStatus.invited);
    m2.safeNotify();
    await t.pumpAndSettle();
    expect(_key('join-group-ask'), findsNothing);
  });

  testWidgets('an ordinary invitation, and one from a daemon before the addition, is not asked about', (t) async {
    await _open(t, _daemon(_invitation(byLink: false)));
    expect(_key('join-group-ask'), findsNothing);
    final g = GroupInfo.fromJson({'group_id': demoGroupId(1), 'name': 'Family', 'status': 'invited'});
    expect((g.byLink, g.invitedMembers), (false, 0));
    final j = GroupInfo.fromJson(
        {'group_id': demoGroupId(1), 'name': 'Family', 'status': 'invited', 'by_link': true, 'invited_members': 4});
    expect((j.byLink, j.invitedMembers), (true, 4));
  });
}

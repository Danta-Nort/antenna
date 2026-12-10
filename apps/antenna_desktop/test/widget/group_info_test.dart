// SPDX-License-Identifier: AGPL-3.0-only
// A group's info with several admins, a link to join, Mute and Block (D-197), on the phone's sheet (Signal's: the
// member count, the round Mute, All media with thumbnails, the requests to join) and the computer's page, at the text
// sizes people set (1.0, 1.5, 2.0): the creator, an admin who is not the creator, a member, and a blocked group; and a
// message request that came through a group's link.

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/contacts/requests.dart';
import 'package:antenna_desktop/ui/groups/group_info.dart';
import 'package:antenna_desktop/ui/groups/group_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

final class _Sharer implements TextSharer {
  final shared = <String>[];
  @override
  Future<bool> share(String text) async {
    shared.add(text);
    return true;
  }
}

String _short(int n) => demoMember(n).substring(0, 8);
Finder _key(String k) => find.byKey(Key(k));

FakeDaemon _daemon(GroupInfo g) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
  d.groupList.add(g);
  d.groupLinesMap[g.groupId] = [];
  return d;
}

Future<AppModel> _open(WidgetTester t, FakeDaemon d,
    {bool sheet = false, double scale = 1, String lang = 'en', Size size = const Size(390, 844)}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  final page = GroupInfoPage(demoGroupId(1), sheet: sheet);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(lang: LangChoice.values.byName(lang)),
    home: sheet ? Scaffold(body: page) : page,
  ));
  await t.pumpAndSettle();
  return m;
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = _key(key);
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  tearDown(() => TextSharer.instance = null);

  for (final sheet in [false, true]) {
    final where = sheet ? 'sheet' : 'page';
    for (final scale in [1.0, 1.5, 2.0]) {
      testWidgets('$where at ${scale}x: the creator, an admin and a blocked group fit, every row reachable', (t) async {
        for (final g in [demoFamily(admin: true), demoFamily(coAdmin: true), demoFamily(blocked: true, status: GroupStatus.left)]) {
          await _open(t, _daemon(g), sheet: sheet, scale: scale, lang: 'ru');
          for (final k in [
            if (g.isMember) 'group-info-members',
            if (g.sequencer) 'group-invite-link',
            if (g.isMember) 'group-mute',
            g.blocked ? 'group-unblock' : 'group-block',
          ]) {
            await t.ensureVisible(_key(k));
            await t.pumpAndSettle();
            expect(_key(k), findsOneWidget, reason: '$k of ${g.status}');
          }
          expect(t.takeException(), isNull);
        }
      });
    }
  }

  testWidgets('the creator: Creator on its own row, Add members, the link; makes a member an admin and back', (t) async {
    final d = _daemon(demoFamily(admin: true));
    final m = await _open(t, d);
    expect(find.descendant(of: _key('group-member-${_short(0)}'), matching: find.text(en.groupCreator)), findsOneWidget);
    expect(_key('group-add-members'), findsOneWidget);
    expect(_key('group-invite-link'), findsOneWidget);
    expect(_key('group-info-who-adds'), findsNothing);

    await _tap(t, 'group-member-${_short(1)}');
    await _tap(t, 'group-member-make-admin');
    expect(d.groupInfoCalls.single, isA<GroupAdminRequest>().having((r) => r.admin, 'admin', isTrue));
    expect(m.groupById(demoGroupId(1))!.members.firstWhere((x) => x.memberId == demoMember(1)).admin, isTrue);
    expect(find.descendant(of: _key('group-member-${_short(1)}'), matching: find.text(en.groupAdmin)), findsOneWidget);
    final line = m.linesOf(demoGroupId(1)).last.line!;
    expect(groupLineText(en, line), en.groupLineAdminAddedByYou('alice'));

    await _tap(t, 'group-member-${_short(1)}');
    await _tap(t, 'group-member-dismiss-admin');
    expect((d.groupInfoCalls.last as GroupAdminRequest).admin, isFalse);
    expect(find.descendant(of: _key('group-member-${_short(1)}'), matching: find.text(en.groupAdmin)), findsNothing);
  });

  testWidgets('an admin who is not the creator: no Add members or link, a note who adds; no actions on the creator',
      (t) async {
    final d = _daemon(demoFamily(coAdmin: true));
    await _open(t, d);
    expect(_key('group-add-members'), findsNothing);
    expect(_key('group-invite-link'), findsNothing);
    expect(find.text(en.groupOnlyCreatorAdds('alice')), findsOneWidget);
    expect(find.descendant(of: _key('group-member-${_short(1)}'), matching: find.text(en.groupCreator)), findsOneWidget);
    // Alice made the group: nobody takes her rights or removes her
    await _tap(t, 'group-member-${_short(1)}');
    expect(_key('group-member-make-admin'), findsNothing);
    expect(_key('group-member-dismiss-admin'), findsNothing);
    // The member with no link here: an admin removes them
    await _tap(t, 'group-member-${_short(2)}');
    expect(_key('group-member-make-admin'), findsOneWidget);
    await _tap(t, 'group-remove-${_short(2)}');
    await _tap(t, 'group-confirm');
    expect(d.calls, contains('group_remove'));
  });

  testWidgets('a member: no actions on anyone, no link, Mute and Block there', (t) async {
    final d = _daemon(demoFamily());
    await _open(t, d);
    await _tap(t, 'group-member-${_short(2)}');
    expect(_key('group-member-make-admin'), findsNothing);
    expect(_key('group-invite-link'), findsNothing);
    expect(_key('group-mute'), findsOneWidget);
    expect(_key('group-block'), findsOneWidget);
  });

  testWidgets('Mute is kept by the daemon; Block says what it does, leaves, and offers Unblock', (t) async {
    final d = _daemon(demoFamily());
    final m = await _open(t, d);
    await _tap(t, 'group-mute');
    expect(d.groupInfoCalls.single, isA<GroupSetRequest>().having((r) => r.muted, 'muted', isTrue));
    expect(m.groupById(demoGroupId(1))!.muted, isTrue);

    await _tap(t, 'group-block');
    expect(find.text(en.groupBlockConfirm('Family')), findsOneWidget);
    await _tap(t, 'group-confirm');
    final set = d.groupInfoCalls.last as GroupSetRequest;
    expect((set.blocked, set.muted), (true, null));
    final g = m.groupById(demoGroupId(1))!;
    expect((g.blocked, g.hasLeft), (true, true));
    expect(_key('group-info-blocked'), findsOneWidget);
    expect(_key('group-leave'), findsNothing);
    await _tap(t, 'group-unblock');
    expect((d.groupInfoCalls.last as GroupSetRequest).blocked, isFalse);
    expect(m.groupById(demoGroupId(1))!.blocked, isFalse);
  });

  testWidgets('Cancel on Block changes nothing', (t) async {
    final d = _daemon(demoFamily());
    await _open(t, d);
    await _tap(t, 'group-block');
    await t.tap(find.text(en.commonCancel));
    await t.pumpAndSettle();
    expect(d.groupInfoCalls, isEmpty);
  });

  testWidgets('the link to join: the password first, then the link with its QR, Share and Copy', (t) async {
    final sharer = TextSharer.instance = _Sharer();
    final d = _daemon(demoFamily(admin: true));
    await _open(t, d);
    await _tap(t, 'group-invite-link');
    await t.enterText(_key('owner-password'), d.password);
    await t.tap(_key('password-ok'));
    // The QR card breathes: frames, not settling
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    final sent = d.contactRequests.whereType<InviteRequest>().single;
    expect((sent.kind, sent.group, sent.follow), (InviteKind.link, demoGroupId(1), false));
    expect(_key('group-link-view'), findsOneWidget);
    expect(find.text(en.groupLinkTitle('Family')), findsOneWidget);
    expect(_key('my-qr-code'), findsOneWidget);
    final link = (t.widget(_key('group-link-text')) as SelectableText).data!;
    expect(link, startsWith('https://antenna.contact/#'));
    await t.ensureVisible(_key('group-link-share'));
    await t.tap(_key('group-link-share'));
    await t.pump(const Duration(milliseconds: 100));
    expect(sharer.shared.single, en.groupLinkShareText('Family', link));
  });

  testWidgets('the admin lines read as WhatsApp says them', (t) async {
    final by = demoMember(1);
    String? say(GroupLine e) => groupLineText(en, e);
    expect(say(GroupLine(change: 'admin_added', member: demoMember(2), contact: 'bob', by: by, byContact: 'alice')),
        en.groupLineAdminAdded('alice', 'bob'));
    expect(say(GroupLine(change: 'admin_added', member: demoMember(0), you: true, by: by, byContact: 'alice')),
        en.groupLineAdminAddedYou('alice'));
    expect(say(GroupLine(change: 'admin_removed', member: demoMember(2), contact: 'bob', by: demoMember(0), byYou: true)),
        en.groupLineAdminRemovedByYou('bob'));
    expect(say(GroupLine(change: 'admin_removed', member: demoMember(0), you: true, by: by, byContact: 'alice')),
        en.groupLineAdminRemovedYou('alice'));
  });

  testWidgets('a request through a group link says which group, on its row and its page', (t) async {
    const g = RequestGroup(groupId: 'f0aa', name: 'Family');
    final r = RequestInfo(
        id: 'r1', name: 'Mia', via: ContactVia.link, createdMs: fixedNow.millisecondsSinceEpoch, group: g);
    expect(requestHowLine(en, r), en.requestWantsJoin('Family'));
    expect(requestWhoLine(ru, r), ru.requestWhoGroup('Family'));
    final plain = RequestInfo(id: 'r2', name: 'Bo', via: ContactVia.link, createdMs: 0);
    expect(requestHowLine(en, plain), en.requestViaLink);
    final parsed = RequestInfo.fromJson(
        {'id': 'r3', 'name': 'Mia', 'via': 'link', 'created_ms': 1, 'group': {'group_id': 'f0aa', 'name': 'Family'}});
    expect(parsed.group?.name, 'Family');
  });

  testWidgets('the sheet: the member count under the name, the round Mute, Notifications in the card', (t) async {
    final d = _daemon(demoFamily());
    final m = await _open(t, d, sheet: true);
    final g = m.groupById(demoGroupId(1))!;
    expect(t.widget<Text>(_key('group-info-subtitle')).data, en.groupMembersCount(g.members.length));
    // The round button sits between the name and the cards
    expect(t.getTopLeft(_key('group-mute')).dy, greaterThan(t.getTopLeft(_key('group-info-subtitle')).dy));
    expect(t.getTopLeft(_key('group-mute')).dy, lessThan(t.getTopLeft(_key('group-info-media')).dy));
    expect(find.descendant(of: _key('group-mute'), matching: find.text(en.chatActionMute)), findsOneWidget);
    await _tap(t, 'group-mute');
    expect(d.groupInfoCalls.single, isA<GroupSetRequest>().having((r) => r.muted, 'muted', isTrue));
    expect(find.descendant(of: _key('group-mute'), matching: find.text(en.chatActionUnmute)), findsOneWidget);
    expect(find.descendant(of: _key('group-notifications'), matching: find.text(en.chatNotifyOff)), findsOneWidget);
    // Notifications → All messages unmutes
    await _tap(t, 'group-notifications');
    await t.tap(_key('group-notify-all'));
    await t.pumpAndSettle();
    expect((d.groupInfoCalls.last as GroupSetRequest).muted, isFalse);
    expect(m.groupById(demoGroupId(1))!.muted, isFalse);
  });

  testWidgets('the sheet: All media with the four newest photos; See all opens them', (t) async {
    final d = _daemon(demoFamily());
    for (var i = 0; i < 5; i++) {
      final id = 'f9${'$i'.padLeft(30, '0')}';
      d.fileMap[id] = FileInfo(
          id: id,
          contact: 'alice',
          linkId: 'a1' * 16,
          direction: 'in',
          name: 'IMG_000$i.png',
          size: 100,
          blake3: '00' * 32,
          state: 'offered',
          createdMs: fixedNow.millisecondsSinceEpoch,
          senderMime: 'image/png');
      d.groupLinesMap[demoGroupId(1)]!.add(demoFileMessage(20 + i, id, name: 'IMG_000$i.png', mime: 'image/png'));
    }
    final m = await _open(t, d, sheet: true);
    await m.refreshFiles();
    await m.loadGroupMessages(demoGroupId(1));
    await t.pumpAndSettle();
    final squares = find.descendant(
        of: _key('group-media-thumbs'),
        matching: find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('group-media-f9')));
    expect(squares, findsNWidgets(4));
    expect(find.descendant(of: _key('group-info-media'), matching: find.text(en.cardSeeAll)), findsOneWidget);
    await _tap(t, 'group-info-media');
    expect(_key('group-media-grid'), findsOneWidget);
  });

  testWidgets('the creator sees the requests to join through the link, and opens only those', (t) async {
    final d = _daemon(demoFamily(admin: true));
    final m = await _open(t, d, sheet: true);
    expect(_key('group-join-requests'), findsNothing, reason: 'none waits');
    m.requests = [
      RequestInfo(
          id: 'r1',
          name: 'Mia',
          via: ContactVia.link,
          createdMs: fixedNow.millisecondsSinceEpoch,
          group: RequestGroup(groupId: demoGroupId(1), name: 'Family')),
      RequestInfo(id: 'r2', name: 'Bo', via: ContactVia.link, createdMs: fixedNow.millisecondsSinceEpoch),
    ];
    m.safeNotify();
    await t.pumpAndSettle();
    expect(find.descendant(of: _key('group-join-requests'), matching: find.text('1')), findsOneWidget);
    await _tap(t, 'group-join-requests');
    expect(_key('requests-page'), findsOneWidget);
    expect(find.text(en.groupJoinRequests), findsOneWidget);
    expect(_key('request-r1'), findsOneWidget);
    expect(_key('request-r2'), findsNothing, reason: 'a request not through this group');
  });

  testWidgets('a member sees no requests to join, even when some wait', (t) async {
    final d = _daemon(demoFamily());
    final m = await _open(t, d, sheet: true);
    m.requests = [
      RequestInfo(
          id: 'r1',
          name: 'Mia',
          via: ContactVia.link,
          createdMs: fixedNow.millisecondsSinceEpoch,
          group: RequestGroup(groupId: demoGroupId(1), name: 'Family')),
    ];
    m.safeNotify();
    await t.pumpAndSettle();
    expect(_key('group-join-requests'), findsNothing);
  });

  testWidgets('a group from a daemon before D-197 reads the sequencer as the only admin and creator', (t) async {
    final g = GroupInfo.fromJson({
      'group_id': 'f0',
      'name': 'Family',
      'status': 'member',
      'sequencer': false,
      'members': [
        {'member_id': 'aa', 'you': true},
        {'member_id': 'bb', 'sequencer': true},
      ],
    });
    expect((g.admin, g.muted, g.blocked), (false, false, false));
    expect((g.members[1].admin, g.members[1].creator, g.members[0].admin), (true, true, false));
    final next = GroupInfo.fromJson({
      'group_id': 'f0',
      'name': 'Family',
      'status': 'member',
      'admin': true,
      'muted': true,
      'members': [
        {'member_id': 'aa', 'you': true, 'admin': true},
        {'member_id': 'bb', 'sequencer': true, 'admin': true, 'creator': true},
      ],
    });
    expect((next.admin, next.muted, next.members[0].admin, next.members[0].creator), (true, true, true, false));
  });
}

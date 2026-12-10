// SPDX-License-Identifier: AGPL-3.0-only
// Group conversations in the window against three real antennad (CONTROL §40, D-172): the window on Alice's node makes
// a family group of her two contacts, who share no link with each other; they accept; the window sees the members with
// their links, the system lines its own node wrote, Bob's text with his name and link; it sends a photo as the
// original (nothing says otherwise), and Carol's node gets it as a file of the group, the same file ID, `original`;
// the window removes Carol and Carol's node is out.
// Run: ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_groups_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/fake_pictures.dart' show fakeRebuiltJpeg;
import '../support/xd_harness.dart';

// ignore_for_file: avoid_print

Future<void> until(FutureOr<bool> Function() cond,
    {Duration timeout = const Duration(seconds: 60), String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// Alice's window invites, [other] joins with the code; [label] is what Alice calls the contact.
Future<void> pair(XControlClient a, String aPass, XControlClient other, String otherPass, String label) async {
  final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: label, password: aPass)));
  final created = await inv.next<InviteCreated>();
  final join = Events(other.open(JoinRequest(
    link: created.link,
    trust: 3,
    label: 'alice',
    connectTimeoutMs: 5000,
    password: otherPass,
  )));
  final sas = await inv.next<SasEvent>();
  await join.next<NeedInput>((e) => e.isSasCode);
  join.dialog.input(SasCodeInput(sas.code));
  await inv.next<NeedInput>((e) => e.isConfirm);
  inv.dialog.input(ConfirmInput(true, code: sas.code));
  await join.dialog.result;
  await inv.close();
  await join.close();
}

void main() {
  final antennad = findXd();

  test('a family group of three: create, join, lines, a text, a photo as the original, a removal', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!);
    final bob = XdNode('bob', root, antennad);
    final carol = XdNode('carol', root, antennad);
    await Future.wait([alice.start(), bob.start(), carol.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    final c = XControlClient(carol.socket);
    final m = AppModel(connector: XControlClient.new, socketPath: alice.socket, factsEvery: const Duration(seconds: 1));
    final sessions = <XDialog>[];
    try {
      await Future.wait([a.init(alice.password), b.init(bob.password), c.init(carol.password)]);
      sessions
        ..add(await openOwnerSession(b, bob.password))
        ..add(await openOwnerSession(c, carol.password));
      await m.connect();
      expect(await m.login(alice.password), isNull);
      a.sessionToken = m.daemon.sessionToken;
      await pair(a, alice.password, b, bob.password, 'bob');
      await pair(a, alice.password, c, carol.password, 'carol');
      await until(() => m.contacts.length == 2 && m.subscribed, what: 'two contacts in the window');
      final bobLink = m.contacts.firstWhere((x) => x.label == 'bob').linkId;
      final carolLink = m.contacts.firstWhere((x) => x.label == 'carol').linkId;

      await m.refreshGroups();
      expect(m.groupsSupported, isTrue);

      // 1. The window makes the group; an invitation waits until the contact's node has said it takes groups
      var (g, failed) = await m.createGroup('Family', [bobLink, carolLink]);
      final gid = g.groupId;
      await until(() async {
        if (failed.isEmpty) return true;
        print('GROUPS: not invited yet: ${failed.map((k, v) => MapEntry(k.substring(0, 6), v.code))}');
        failed = await m.inviteToGroup(gid, failed.keys.toList());
        return failed.isEmpty;
      }, what: 'both invited');
      expect(m.groupById(gid)!.sequencer, isTrue, reason: 'the creator is the admin');

      // 2. Both accept; the window sees three members, the contacts with their links
      for (final n in [b, c]) {
        await until(() async => (await n.groupList()).any((x) => x.groupId == gid && x.isInvited), what: 'invited');
        await n.groupAccept(gid);
      }
      await until(() => m.groupById(gid)?.members.length == 3, what: 'three members in the window');
      final members = m.groupById(gid)!.members;
      expect({for (final x in members) if (!x.you) x.contact: x.linkId}, {'bob': bobLink, 'carol': carolLink});

      // 3. The window's lines: its node created the group and added both
      await m.loadGroupMessages(gid);
      final lines = [for (final x in m.linesOf(gid)) if (x.line != null) '${x.line!.change}:${x.line!.contact ?? 'you'}'];
      expect(lines.first, 'created:you');
      expect(lines.skip(1).toSet(), {'added:bob', 'added:carol'});

      // 4. Bob writes; the window gets it as an event, with his name and his link for the picture
      await b.groupSend(gid, 'hello from bob');
      await until(() => m.linesOf(gid).any((x) => x.text == 'hello from bob'), what: "Bob's text in the window");
      final fromBob = m.linesOf(gid).firstWhere((x) => x.text == 'hello from bob');
      expect((fromBob.contact, fromBob.linkId, fromBob.own), ('bob', bobLink, false));
      expect(m.groupUnread(gid), 1);

      // 4b. Alice's own text (D-191), sent over another connection so the window reads no page: it comes with the
      // `message` event and its count at that moment, and only the `delivery` event moves the count to both
      await a.groupSend(gid, 'dinner at 8');
      GroupDelivery? count() => m.linesOf(gid).where((x) => x.text == 'dinner at 8').firstOrNull?.delivery;
      await until(() => count() != null, what: 'the text in the window');
      print('GROUPS: the count the message came with: ${count()!.deliveredTo} of ${count()!.recipients}');
      await until(() => count()!.all, what: 'the text with both members in the window');
      expect(count()?.recipients, 2);

      // 5. A photo as the original: Carol's node gets the same file, marked original, as a file of the group
      final photo = File('${root.path}/IMG_0001.jpg')..writeAsBytesSync(fakeRebuiltJpeg);
      await m.sendGroupMedia(gid, [photo.path]);
      expect(m.groupSending[gid], isNull, reason: 'it went: ${m.groupSending[gid]?.map((i) => i.error)}');
      final mine = m.linesOf(gid).lastWhere((x) => x.kind == 'file');
      expect(mine.own, isTrue);
      expect(mine.file!.original, isTrue);
      await until(() async => (await c.groupMessages(gid)).any((x) => x.file?.id == mine.file!.id),
          what: "the photo's message on Carol's node");
      final onCarol = (await c.groupMessages(gid)).firstWhere((x) => x.file?.id == mine.file!.id);
      expect(onCarol.file!.original, isTrue);
      expect(onCarol.contact, 'alice');
      await until(() async => (await c.filesPending(all: true)).any((f) => f.id == mine.file!.id),
          what: "the photo's file record on Carol's node");
      final rec = (await c.filesPending(all: true)).firstWhere((f) => f.id == mine.file!.id);
      print('GROUPS: the photo on Carol: state ${rec.state}, mime ${rec.mime ?? rec.senderMime}');
      expect(rec.messageId, onCarol.id, reason: "the file record names the group's message");

      // 5b. Who has it (D-191): each member's node answered; the window's count follows the `delivery` event
      bool both() => m.linesOf(gid).lastWhere((x) => x.kind == 'file').delivery?.all ?? false;
      await until(both, what: 'the photo with both members in the window');
      final st = await m.groupMessageStatus(gid, mine.id);
      expect((st.deliveredTo, st.recipients), (2, 2));
      expect({for (final r in st.members) r.contact: r.state}, {'bob': GroupMark.delivered, 'carol': GroupMark.delivered});

      // 6. The window removes Carol: her node is out, the window's line says so
      final carolMember = members.firstWhere((x) => x.contact == 'carol').memberId;
      await m.removeFromGroup(gid, carolMember);
      await until(() async => (await c.groupList()).any((x) => x.groupId == gid && x.hasLeft), what: 'Carol is out');
      expect(m.groupById(gid)!.members, hasLength(2));
      expect(m.linesOf(gid).last.line?.change, 'removed');
      expect(m.linesOf(gid).last.line?.contact, 'carol');
      // A removed member is no longer counted
      final after = m.linesOf(gid).lastWhere((x) => x.kind == 'file').delivery;
      expect((after?.deliveredTo, after?.recipients), (1, 1));
    } finally {
      for (final s in sessions) {
        await s.cancel();
      }
      m.dispose();
      await Future.wait([alice.stop(), bob.stop(), carol.stop()]);
      if (Platform.environment['KEEP'] == null) await root.delete(recursive: true);
      print('ALICE LOG:\n${alice.log.toString().split('\n').where((l) => l.contains('group')).take(40).join('\n')}');
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}

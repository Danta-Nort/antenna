// SPDX-License-Identifier: AGPL-3.0-only
// Message actions (x-control/9 additions, CONTROL §49, D-215) against REAL `antennad`, through the window's client
// and one window's state: Bob answers Alice's message with `reply_to` and Alice's history shows the quote; Alice edits
// her text and Bob's window changes it on the `message_changed` event; Alice deletes it for everyone and Bob sees the
// deleted line; Bob forwards a text to Alice and it comes marked forwarded; Alice deletes one for herself and Bob still
// has it.
// Run: ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_message_actions_test.dart
@Tags(['live'])
library;

import 'dart:async';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

Future<void> until(FutureOr<bool> Function() cond, {Duration timeout = const Duration(seconds: 30), String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Future<HistoryItem?> item(XControlClient c, String contact, String id) async =>
    (await c.history(contact)).messages.where((m) => m.id == id).firstOrNull;

void main() {
  final antennad = findXd();

  test('reply, edit, delete for everyone and for me, forward between two real daemons', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    AppModel? mb;
    try {
      await a.init(alice.password);
      await b.init(bob.password);
      await openOwnerSession(a, alice.password);
      await openOwnerSession(b, bob.password);
      final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'bob', password: alice.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(b.open(JoinRequest(
          link: created.link, trust: 3, label: 'alice', connectTimeoutMs: 5000, password: bob.password)));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;

      // Bob's window, to see the event
      mb = AppModel(connector: XControlClient.new, socketPath: bob.socket, factsEvery: const Duration(seconds: 1));
      await mb.connect();
      expect(await mb.login(bob.password), isNull);
      await until(() => mb!.subscribed, what: 'subscription');

      final first = await a.send('bob', 'Dinner at eight?', wait: const Duration(seconds: 15));
      await until(() async => await item(b, 'alice', first.id) != null, what: 'the message at Bob');

      // A reply carries the quote to the other side
      final reply = await b.send('alice', 'Yes, see you', wait: const Duration(seconds: 15), replyTo: first.id);
      await until(() async => (await item(a, 'bob', reply.id))?.reply != null, what: 'the quote at Alice');
      final quoted = (await item(a, 'bob', reply.id))!.reply!;
      expect(quoted.id, first.id);
      expect(quoted.own, isTrue, reason: "Alice's own message is quoted");
      expect(quoted.snippet, startsWith('Dinner'));

      // An edit: Bob's window changes on the event
      await mb.select(mb.contacts.single.linkId);
      await until(() => mb!.chats[mb.contacts.single.linkId]?.byId(first.id) != null, what: "Bob's window has it");
      final changed = await a.messageEdit((contact: 'bob', group: null), first.id, 'Dinner at nine?');
      expect(changed.text, 'Dinner at nine?');
      await until(() => mb!.chats[mb.contacts.single.linkId]?.byId(first.id)?.text == 'Dinner at nine?',
          what: "the edit in Bob's window");
      expect(mb.chats[mb.contacts.single.linkId]!.byId(first.id)!.editedMs, isNotNull);
      expect((await item(b, 'alice', first.id))!.editedMs, isNotNull);

      // Alice cannot edit Bob's message
      await expectLater(a.messageEdit((contact: 'bob', group: null), reply.id, 'not mine'),
          throwsA(isA<XControlException>()));

      // Forward: Bob forwards Alice's (edited) text back to her; it comes marked forwarded
      final fwd = await b.forwardMessage((contact: 'alice', group: null), first.id, (contact: 'alice', group: null));
      await until(() async => (await item(a, 'bob', fwd.id))?.forwarded ?? false, what: 'the forwarded mark at Alice');
      expect((await item(a, 'bob', fwd.id))!.text, 'Dinner at nine?');

      // Delete for everyone
      await a.messageDelete((contact: 'bob', group: null), first.id, everyone: true);
      await until(() async => (await item(b, 'alice', first.id))?.deleted ?? false, what: 'deleted at Bob');
      expect((await item(b, 'alice', first.id))!.text, isEmpty);
      await until(() => mb!.chats[mb.contacts.single.linkId]?.byId(first.id)?.deleted ?? false,
          what: "deleted in Bob's window");

      // Delete for me: gone at Alice, still at Bob
      await a.messageDelete((contact: 'bob', group: null), reply.id, everyone: false);
      expect(await item(a, 'bob', reply.id), isNull);
      expect(await item(b, 'alice', reply.id), isNotNull);
    } finally {
      mb?.dispose();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}

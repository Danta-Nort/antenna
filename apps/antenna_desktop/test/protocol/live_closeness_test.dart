// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake signal (x-control/9, CONTROL §42, PROTOCOL §30, D-174) through the window's state against two
// REAL daemons paired with the code at level 3 (direct, no relay needed): Alice keeps Bob as Family, and Bob's window learns that he may wake her
// (`may_ring`) without asking; Bob's wake rings on Alice's side (the `ring` event, the ring screen's list); Alice
// answers "I'm OK" and Bob's chat shows that answer as a wake row; the wake button's state (`ring_state`) counts
// Bob's send. Then Alice lowers Bob to Close, Bob's window loses the button, and his next wake is refused on his own
// side (`forbidden`), so nothing rings.
// Run: cargo build -p antennad -p antenna-cli, then
//   ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_closeness_test.dart
@Tags(['live'])
library;

import 'dart:async';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

// ignore_for_file: avoid_print

const _timeout = Duration(seconds: 30);

Future<void> _until(bool Function() cond, {Duration timeout = _timeout, String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// A window over an initialized [node], unlocked, its subscription running.
Future<AppModel> _window(XdNode node) async {
  final m = AppModel(connector: XControlClient.new, socketPath: node.socket, factsEvery: const Duration(seconds: 1));
  await m.connect();
  if (m.phase != Phase.unlocked) expect(await m.unlock(node.password), isNull);
  if (m.phase == Phase.loginRequired) expect(await m.login(node.password), isNull);
  await _until(() => m.subscribed, what: 'subscription');
  return m;
}

void main() {
  final antennad = findXd();
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Family lets the contact wake; the wake rings, "I\'m OK" goes back; Close stops it', () async {
    if (antennad == null) {
      markTestSkipped(noXdReason);
      return;
    }
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final ca = XControlClient(alice.socket);
    final cb = XControlClient(bob.socket);
    AppModel? a;
    AppModel? b;
    try {
      await ca.init(alice.password);
      await cb.init(bob.password);
      await openOwnerSession(ca, alice.password);
      await openOwnerSession(cb, bob.password);
      final inv = Events(ca.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'Bob', password: alice.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(cb.open(JoinRequest(
        link: created.link,
        trust: 3,
        label: 'Alice',
        connectTimeoutMs: 5000,
        password: bob.password,
      )));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;

      a = await _window(alice);
      b = await _window(bob);
      await _until(() => a!.contacts.isNotEmpty && b!.contacts.isNotEmpty, what: 'contacts');
      final bobOnA = a.contacts.single;
      final aliceOnB = b.contacts.single;
      if (bobOnA.closeness == null) {
        markTestSkipped('needs antennad with closeness (CONTROL §42): contacts carry no `closeness`');
        return;
      }
      expect((bobOnA.closeness, aliceOnB.closeness), (Closeness.normal, Closeness.normal), reason: 'the default');
      expect(aliceOnB.mayRing, isFalse);
      expect(b.canRing(aliceOnB), isFalse, reason: 'no Wake button before Alice allows it');

      // Alice keeps Bob as Family: one owner command, no password, the trust level untouched.
      expect(await a.setCloseness(bobOnA.linkId, Closeness.family), isNull);
      expect(a.contactById(bobOnA.linkId)!.closeness, Closeness.family);
      expect(a.contactById(bobOnA.linkId)!.trust, 3);

      // Bob's window learns it from the subscription (the `contact` event and `contacts`), not by asking.
      await _until(() => b!.contactById(aliceOnB.linkId)?.mayRing ?? false, what: "may_ring on Bob's side");
      expect(b.canRing(b.contactById(aliceOnB.linkId)!), isTrue);
      expect(b.contactById(aliceOnB.linkId)!.closeness, Closeness.normal, reason: "Bob's own level stays his");

      // Bob wakes Alice: it rings there.
      await b.select(aliceOnB.linkId);
      expect(await b.sendRing(aliceOnB.linkId, RingKind.wake), isNull);
      final sent = b.ringStates[aliceOnB.linkId]!;
      print('ring_state after send: next wake ${sent.nextWakeMs}, next sos ${sent.nextSosMs}');
      await _until(() => a!.ringing.isNotEmpty, what: "the ring on Alice's side");
      final ring = a.ringing.single;
      expect((ring.kind, ring.linkId), (RingKind.wake, bobOnA.linkId));

      // Alice: "I'm OK"; Bob's chat shows it.
      expect(await a.answerRing(ring, RingAnswer.ok), isNull);
      expect(a.ringing, isEmpty);
      await _until(() => b!.chatOf(aliceOnB.linkId).any((e) => !e.outgoing && (e.wake?.isOk ?? false)),
          what: "Alice's I'm OK in Bob's chat");
      final ok = b.chatOf(aliceOnB.linkId).firstWhere((e) => !e.outgoing && (e.wake?.isOk ?? false));
      expect(ok.wake!.ref, ring.id, reason: 'the answer names the wake');
      expect(b.chatOf(aliceOnB.linkId).any((e) => e.outgoing && e.wake?.kind == RingKind.wake), isTrue,
          reason: "Bob's own wake is a row of his chat");

      // Alice lowers Bob to Close: his button goes, and his app's next wake is refused on his side.
      expect(await a.setCloseness(bobOnA.linkId, Closeness.close), isNull);
      await _until(() => !(b!.contactById(aliceOnB.linkId)?.mayRing ?? true), what: 'may_ring false again');
      final err = await b.sendRing(aliceOnB.linkId, RingKind.wake);
      expect(err, isA<XControlException>().having((e) => e.code, 'code', XErrorCode.forbidden));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(a.ringing, isEmpty, reason: 'nothing rings at Close');
    } finally {
      a?.dispose();
      b?.dispose();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

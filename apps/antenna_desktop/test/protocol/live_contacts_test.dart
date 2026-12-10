// SPDX-License-Identifier: AGPL-3.0-only
// Adding people (x-control/9, CONTROL §41, D-171, D-206) through the window's state against two REAL daemons over a
// local relay (a `link` invite needs one: the joiner waits relay only until it hears it was added): Alice makes a
// 7-day link, Bob joins it with his name; Alice shared the link, so both sides have an ordinary contact at once, no
// message request, and the chat goes both ways. Then a "My QR code" invite joined as an in-person scan: both sides
// verified at once, and no request. Then an inviter that is down: Bob's join leaves a pending contact he writes to at
// once; the inviter comes back, adds him at once, and each message shows once on each side. And a pending contact
// stopped: it is gone, nothing reaches anyone. (A message request comes only from an `@name`: the daemon's live tests,
// `antenna-cli --test contacts` and `--test first_message`.)
// Run: cargo build -p antennad -p antenna-server, then
//   ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_contacts_test.dart
// (the relay is `antenna-server --relay`, looked for next to antennad, or at ANTENNA_SERVER_BIN.)
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/owner_auth.dart';
import 'package:antenna_desktop/state/pairing.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:flutter_test/flutter_test.dart';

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

String? _findServer(String? antennad) {
  final env = Platform.environment['ANTENNA_SERVER_BIN'];
  if (env != null && env.isNotEmpty) return File(env).existsSync() ? env : null;
  if (antennad == null) return null;
  final p = '${File(antennad).parent.path}/antenna-server';
  return File(p).existsSync() ? p : null;
}

/// A local relay (`antenna-server --relay`) and its URL.
Future<(Process, String)> _startRelay(String bin) async {
  final p = await Process.start(bin, ['--listen', '127.0.0.1:0', '--relay', '127.0.0.1:0']);
  unawaited(p.stderr.drain<void>());
  final line = await p.stdout.transform(utf8.decoder).transform(const LineSplitter()).first.timeout(_timeout);
  final ready = jsonDecode(line) as Map<String, Object?>;
  return (p, ready['relay']! as String);
}

/// A window over [node]: the keys made (unless [fresh] is false: a restarted node), unlocked with the password, the
/// subscription running.
Future<AppModel> _window(XdNode node, {bool fresh = true}) async {
  if (fresh) await XControlClient(node.socket).init(node.password);
  final m = AppModel(connector: XControlClient.new, socketPath: node.socket, factsEvery: const Duration(seconds: 1));
  await m.connect();
  if (m.phase != Phase.unlocked) expect(await m.unlock(node.password), isNull);
  if (m.phase == Phase.loginRequired) expect(await m.login(node.password), isNull);
  await _until(() => m.subscribed, what: 'subscription');
  return m;
}

void main() {
  final antennad = findXd();
  final server = _findServer(antennad);
  final skip = antennad == null
      ? noXdReason
      : (server == null ? 'needs antenna-server next to antennad (cargo build -p antenna-server)' : false);

  late Directory root;
  late Process relay;
  late String relayUrl;
  late XdNode alice;
  late XdNode bob;
  late AppModel a;
  late AppModel b;

  setUpAll(() async {
    if (skip != false) return;
    root = await tempRoot();
    final (p, url) = await _startRelay(server!);
    relay = p;
    alice = XdNode('alice', root, antennad!, relay: url);
    // Bob retries a pending contact every half second (a debug-only switch; the default starts at 30 s).
    bob = XdNode('bob', root, antennad, relay: url, extraArgs: const ['--test-contacts-retry-ms', '500']);
    relayUrl = url;
    await Future.wait([alice.start(), bob.start()]);
    a = await _window(alice);
    b = await _window(bob);
    expect((a.contactsSupported, b.contactsSupported), (true, true), reason: 'the daemon under test speaks x-control/9');
  });

  tearDownAll(() async {
    if (skip != false) return;
    a.dispose();
    b.dispose();
    await Future.wait([alice.stop(), bob.stop()]);
    relay.kill();
    await root.delete(recursive: true);
  });

  test('a link: join with a name, added at once on both sides, no request, the chat both ways', () async {
    final (invite, err) = await a.createInvite(InviteKind.link, auth: PasswordAuth(alice.password));
    expect(err, isNull);
    expect(invite!.link, startsWith('https://antenna.contact/#'));
    final before = a.contacts.length;

    final join = b.startJoin(link: invite.link, trust: 3, label: 'Alice', auth: PasswordAuth(bob.password), myName: 'Bob');
    addTearDown(join.dispose);
    await _until(() => join.finished, what: 'join');
    expect(join.phase, JoinPhase.linked, reason: '${join.error}');
    final linked = join.linked!;
    // The join answers once Alice's node said it added Bob (D-206): active, not verified.
    expect((linked.state, linked.verified, linked.via), (ContactState.active, false, ContactVia.link));
    await _until(() => b.contactById(linked.linkId)?.state == ContactState.active, what: 'Bob\'s contact');
    expect(b.contactById(linked.linkId)!.awaitingAcceptance, isFalse);

    // Alice: an ordinary contact at the invite's level, no request.
    await _until(() => a.contacts.length == before + 1, what: 'Alice\'s new contact');
    final contact = a.contacts.firstWhere((c) => c.via == ContactVia.link);
    expect((contact.state, contact.isVerified), (ContactState.active, false));
    expect(a.requests, isEmpty, reason: 'a link Alice shared makes no request');

    // Bob writes at once and every text is delivered, none waits for anyone.
    await b.select(linked.linkId);
    for (final t in ['Hi Alice, it is Bob from the climbing club', 'second', 'third', 'fourth']) {
      await b.send(t);
    }
    await a.select(contact.linkId);
    await _until(() => a.chatOf(contact.linkId).any((e) => e.text == 'fourth'), what: 'Bob\'s texts at Alice');
    expect(a.chatOf(contact.linkId).where((e) => e.text == 'Hi Alice, it is Bob from the climbing club'), hasLength(1));
    await _until(() => b.chatOf(linked.linkId).every((e) => e.delivery != Delivery.waiting),
        what: 'nothing waits at Bob');

    await a.send('Hi Bob!');
    await _until(() => b.chatOf(linked.linkId).any((e) => e.text == 'Hi Bob!'), what: 'Alice\'s reply at Bob');
    expect(a.requests, isEmpty);
    print('LINK: join → active on both sides at once, no request → chat both ways');
  }, skip: skip);

  test('a QR code scanned in person: added at once on both sides, verified, no request', () async {
    final (invite, err) = await a.createInvite(InviteKind.qr, auth: PasswordAuth(alice.password));
    expect(err, isNull);
    final before = a.contacts.length;

    final join = b.startJoin(
        link: invite!.link, trust: 3, label: 'Alice (QR)', auth: PasswordAuth(bob.password), scanned: true);
    addTearDown(join.dispose);
    await _until(() => join.finished, what: 'join');
    expect(join.phase, JoinPhase.linked, reason: '${join.error}');
    final linked = join.linked!;
    // Verified at once; the joiner is told a moment later that the inviter added it (no request on either side).
    expect((linked.verified, linked.via), (true, ContactVia.qr));

    await _until(() => a.contacts.length == before + 1, what: 'Alice\'s new contact');
    final mine = a.contacts.firstWhere((c) => c.via == ContactVia.qr);
    expect((mine.state, mine.isVerified), (ContactState.active, true));
    expect(a.requests, isEmpty, reason: 'a QR in person makes no request');
    await _until(() => b.contactById(linked.linkId)?.state == ContactState.active, what: 'Bob\'s side told it was added');
    expect(b.contactById(linked.linkId)!.isVerified, isTrue);
    print('QR: scanned → active and verified on both sides, no request');
  }, skip: skip);

  test('an inviter that is down: a pending chat at once, four messages, then added at once, once each side',
      () async {
    final carol = XdNode('carol', root, antennad!, relay: relayUrl);
    await carol.start();
    var c = await _window(carol);
    final (invite, err) = await c.createInvite(InviteKind.link, auth: PasswordAuth(carol.password));
    expect(err, isNull);
    c.dispose();
    await carol.stop();

    final join = b.startJoin(link: invite!.link, trust: 2, label: 'Carol', auth: PasswordAuth(bob.password), myName: 'Bob');
    addTearDown(join.dispose);
    await _until(() => join.finished, timeout: const Duration(seconds: 60), what: 'join gives up for now');
    expect(join.pending, isNotNull, reason: '${join.phase} ${join.error}');
    final p = join.pending!;
    await _until(() => b.pendingContacts.any((x) => x.id == p.id), what: 'the pending row');
    const all = ['Carol, it is Bob', 'call me when you see this', 'third', 'fourth: waits for Accept'];

    // Bob writes at once, to the pending contact's ID; it all waits on his node.
    expect(await b.sendToPending(p.id, 'Carol, it is Bob'), isNull);
    expect(await b.sendToPending(p.id, 'call me when you see this'), isNull);
    expect(await b.sendToPending(p.id, 'third'), isNull);
    expect(await b.sendToPending(p.id, 'fourth: waits for Accept'), isNull);
    expect(b.pendingChats[p.id]!.map((m) => (m.status, m.id.startsWith('waiting-'))), List.filled(4, ('waiting', true)));

    // Carol's node comes back with its invite; Bob's node pairs by itself, and Carol adds him at once (D-206).
    await carol.start();
    c = await _window(carol, fresh: false);
    addTearDown(c.dispose);
    await _until(() => !b.pendingContacts.any((x) => x.id == p.id),
        timeout: const Duration(seconds: 60), what: 'Bob\'s pending contact paired');
    final link = b.contacts.firstWhere((x) => x.label == 'Carol');
    await _until(() => c.contacts.any((x) => x.via == ContactVia.link && x.state == ContactState.active),
        what: 'Bob at Carol, active');
    final accepted = c.contacts.firstWhere((x) => x.via == ContactVia.link).linkId;
    expect(c.requests, isEmpty, reason: 'a link Carol shared makes no request');
    await c.select(accepted);
    await b.select(link.linkId);
    int count(AppModel m, String id, String text) => m.chatOf(id).where((e) => e.text == text).length;
    for (final text in all) {
      await _until(() => count(c, accepted, text) == 1, what: 'Carol has "$text"');
    }
    await _until(() => b.contactById(link.linkId)?.state == ContactState.active, what: 'Bob\'s side told it was added');
    await b.loadChatPage(link.linkId, ThreadKey.person, reset: true);
    await _until(() => b.chatOf(link.linkId).every((e) => e.delivery != Delivery.waiting), what: 'nothing waits at Bob');
    for (final text in all) {
      expect(count(b, link.linkId, text), 1, reason: 'Bob: "$text" once');
      expect(count(c, accepted, text), 1, reason: 'Carol: "$text" once');
    }
    expect(b.chatOf(link.linkId).where((e) => e.id.startsWith('waiting-') || e.id.startsWith('local-')), isEmpty);
    await carol.stop();
    print('PENDING: down inviter → pending chat (4 waiting) → back → added at once → all once on each side');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a pending contact stopped: gone from the list, its messages with it', () async {
    final dave = XdNode('dave', root, antennad!, relay: relayUrl);
    await dave.start();
    final d = await _window(dave);
    final (invite, _) = await d.createInvite(InviteKind.link, auth: PasswordAuth(dave.password));
    d.dispose();
    await dave.stop();

    final join = b.startJoin(link: invite!.link, trust: 2, label: 'Dave', auth: PasswordAuth(bob.password));
    addTearDown(join.dispose);
    await _until(() => join.finished, timeout: const Duration(seconds: 60), what: 'pending');
    final p = join.pending!;
    expect(await b.sendToPending(p.id, 'will be deleted'), isNull);
    expect(await b.cancelPending(p.id), isNull);
    expect(b.pendingContacts.where((x) => x.id == p.id), isEmpty);
    expect(b.contacts.where((x) => x.label == 'Dave'), isEmpty);
    expect(await b.cancelPending(p.id), isA<XControlException>().having((e) => e.code, 'code', XErrorCode.notFound));
    print('CANCEL: pending_cancel → gone; again → not_found');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}

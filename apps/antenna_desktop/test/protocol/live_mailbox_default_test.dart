// SPDX-License-Identifier: AGPL-3.0-only
// Offline delivery on by default on a phone (D-162), end to end with real binaries: the phone's model (the window's,
// made as the phone app makes it) creates its node and turns the mailbox on by itself with the password the owner
// typed, through `mailbox_set`; a computer's owner turns its own on; the two pair, and the phone goes to sleep (its
// node stops) the moment the pairing answers, before any message. The computer writes: the message is `in_mailbox`
// at once. The computer goes offline too, the phone comes back: the message reaches it from the mailbox server alone,
// and once the computer is back it reads `delivered`. The server is a local `antenna-server` with a self-signed
// certificate, reached through its pin (D-148). Negative controls (seen failing): the phone's model made without
// `mailboxOnByDefault`; the daemon without the announcement after pairing.
// Run: cargo build -p antennad -p antenna-server, then
// ANTENNAD_BIN=<antennad> nice -n 10 flutter test --tags live test/protocol/live_mailbox_default_test.dart
// (antenna-server is looked for next to antennad, or at ANTENNA_SERVER_BIN.)
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

const _timeout = Duration(seconds: 60);

Future<void> _until(FutureOr<bool> Function() cond, {String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > _timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

String? _findServer(String? antennad) {
  final env = Platform.environment['ANTENNA_SERVER_BIN'];
  if (env != null && env.isNotEmpty) return File(env).existsSync() ? env : null;
  if (antennad == null) return null;
  final p = '${File(antennad).parent.path}/antenna-server';
  return File(p).existsSync() ? p : null;
}

/// The local mailbox server and the address the daemons are given: its name, not its IP (a contact's server at a local
/// address is never written to, MAILBOX §4.10), with its pin.
Future<(Process, String)> _startServer(String bin) async {
  final p = await Process.start(bin, ['--listen', '127.0.0.1:0']);
  unawaited(p.stderr.drain<void>());
  final line = await p.stdout.transform(utf8.decoder).transform(const LineSplitter()).first.timeout(_timeout);
  final ready = jsonDecode(line) as Map<String, Object?>;
  final spec = (ready['server']! as String).replaceFirst('127.0.0.1', 'localhost');
  return (p, spec);
}

Future<void> _pair(XControlClient a, XdNode an, XControlClient b, XdNode bn, int trust) async {
  final inv = Events(a.open(InviteRequest(trust: trust, ttlSecs: 120, label: bn.name, password: an.password)));
  final created = await inv.next<InviteCreated>();
  final join = Events(b.open(JoinRequest(
    link: created.link,
    trust: trust,
    label: an.name,
    connectTimeoutMs: 5000,
    password: bn.password,
  )));
  final sas = await inv.next<SasEvent>();
  await join.next<NeedInput>((e) => e.isSasCode);
  join.dialog.input(SasCodeInput(sas.code));
  await inv.next<NeedInput>((e) => e.isConfirm);
  inv.dialog.input(ConfirmInput(true, code: sas.code));
  // Both sides' answers: each comes once that side's link is up and its mailbox announced
  await Future.wait([inv.dialog.result, join.dialog.result]);
}

Future<HistoryItem?> _find(XDaemon c, String contact, String text) async =>
    (await c.history(contact, limit: 100)).messages.where((m) => m.text == text).firstOrNull;

MailboxLink? _link(MailboxReply r, String contact) => r.links.where((l) => l.contact == contact).firstOrNull;

void main() {
  final antennad = findXd();
  final serverBin = _findServer(antennad);
  final skip = antennad == null || serverBin == null
      ? 'needs antennad and antenna-server (cargo build -p antennad -p antenna-server)'
      : null;

  test('a phone turns its mailbox on by itself; a message to it while it sleeps waits there and arrives', () async {
    final root = await tempRoot();
    final (server, spec) = await _startServer(serverBin!);
    final phone = XdNode('phone', root, antennad!);
    final mac = XdNode('mac', root, antennad);
    await phone.start();
    await mac.start();
    AppModel? m;
    try {
      // The phone: the app's model creates the node; nothing else is asked of the owner.
      m = AppModel(connector: XControlClient.new, socketPath: phone.socket, live: false)
        ..mailboxOnByDefault = true
        ..mailboxServer = spec;
      await m.connect();
      expect(await m.init(phone.password), isNull);
      await _until(() => m!.mailbox?.enabled ?? false, what: "the phone's mailbox to turn on by itself");
      expect(m.mailbox!.servers, [spec]);
      final p = XControlClient(phone.socket);
      await openOwnerSession(p, phone.password);
      expect((await p.mailboxStatus()).enabled, isTrue, reason: 'the daemon holds it, not the window');

      // The computer: off until its owner turns it on (the switch in Settings does this call).
      final c = XControlClient(mac.socket);
      await c.init(mac.password);
      await openOwnerSession(c, mac.password);
      expect((await c.mailboxStatus()).enabled, isFalse);
      await c.mailboxSet(enabled: true, servers: [spec], password: mac.password);

      // Paired, and the phone goes to sleep the moment both sides answer: no message, no other connection. The
      // announcements went out before the pairing answered (D-162).
      await _pair(p, phone, c, mac, 3);
      m.dispose();
      m = null;
      await phone.stop();
      expect(_link(await c.mailboxStatus(), 'phone')?.writes, 'mailbox', reason: "the computer knows the phone's mailbox");

      // The computer writes; the copy waits on the server.
      await c.send('phone', 'while you were asleep', wait: Duration.zero);
      await _until(() async => (await _find(c, 'phone', 'while you were asleep'))?.status == 'in_mailbox',
          what: 'in_mailbox at the sender');

      // The computer goes offline too; the phone wakes and can get it only from the server.
      await mac.stop();
      await phone.start();
      final p2 = XControlClient(phone.socket);
      await p2.unlock(phone.password);
      await openOwnerSession(p2, phone.password);
      await _until(() async => (await _find(p2, 'mac', 'while you were asleep'))?.direction == 'in',
          what: 'the message to reach the phone from the mailbox');

      // Both online again: the sender learns it was delivered.
      await mac.start();
      final c2 = XControlClient(mac.socket);
      await c2.unlock(mac.password);
      await openOwnerSession(c2, mac.password);
      await _until(() async => (await _find(c2, 'phone', 'while you were asleep'))?.status == 'delivered',
          what: 'delivered at the sender');
      expect([for (final x in (await p2.history('mac', limit: 100)).messages) if (x.direction == 'in') x.text],
          ['while you were asleep'],
          reason: 'exactly once');
    } finally {
      m?.dispose();
      await phone.stop();
      await mac.stop();
      server.kill();
      await server.exitCode;
      await root.delete(recursive: true);
    }
  }, skip: skip, timeout: const Timeout(Duration(minutes: 4)));
}

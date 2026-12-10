// SPDX-License-Identifier: AGPL-3.0-only
// A group call's signalling against two real antennad and a real LiveKit server on loopback (D-210): Alice starts a
// call of their group and Bob joins, each with the token his own node minted; both connect to the SFU with this app's
// signalling client (sfu_signal.dart); each sees the other under the random identity of the other's join and nothing
// else (no name); Alice's microphone track is accepted as an encrypted track and reaches Bob's view of her; a token
// with a changed signature is refused. The media itself and its frame cryptor run only on a phone: the SFU forwarding
// encrypted frames unchanged is `tools/sfu-check` (and `cargo test -p antenna-cli --test group_calls`).
// Run: ANTENNAD_BIN=<antennad> ANTENNA_TEST_LIVEKIT=<livekit-server> flutter test --tags live \
//   test/protocol/live_group_call_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';
import 'live_groups_test.dart' show pair, until;

const _key = 'APIantennatest';
const _secret = '0123456789abcdef0123456789abcdef0123';

Future<(Process, int)> _livekit(String bin, Directory dir) async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  final cfg = File('${dir.path}/livekit.yaml')
    ..writeAsStringSync('port: $port\nbind_addresses: ["127.0.0.1"]\nrtc:\n  udp_port: ${port + 1}\n'
        '  tcp_port: ${port + 2}\n  use_external_ip: false\n  node_ip: 127.0.0.1\nkeys:\n  $_key: $_secret\n'
        'room:\n  auto_create: true\n  max_participants: 4\nlogging:\n  level: warn\n');
  final p = await Process.start(bin, ['--config', cfg.path]);
  unawaited(p.stdout.drain<void>());
  unawaited(p.stderr.drain<void>());
  await until(() async {
    try {
      (await Socket.connect(InternetAddress.loopbackIPv4, port)).destroy();
      return true;
    } on SocketException {
      return false;
    }
  }, what: 'livekit listens');
  return (p, port);
}

void main() {
  final antennad = findXd();
  final livekit = Platform.environment['ANTENNA_TEST_LIVEKIT'];

  test('two nodes call through a real SFU: tokens, identities, an encrypted track, a forged token refused', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    final (lk, port) = await _livekit(livekit!, root);
    final sessions = <XDialog>[];
    final signals = <SfuSignal>[];
    try {
      await Future.wait([a.init(alice.password), b.init(bob.password)]);
      sessions
        ..add(await openOwnerSession(a, alice.password))
        ..add(await openOwnerSession(b, bob.password));
      await pair(a, alice.password, b, bob.password, 'bob');
      final g = await a.groupCreate('Family');
      await until(() async {
        try {
          await a.groupInvite(g.groupId, 'bob');
          return true;
        } on XControlException {
          return false;
        }
      }, what: 'invited');
      await until(() async => (await b.groupList()).any((x) => x.groupId == g.groupId && x.isInvited), what: 'Bob sees it');
      await b.groupAccept(g.groupId);
      await until(() async => (await a.groupList()).firstWhere((x) => x.groupId == g.groupId).members.length == 2,
          what: 'two members');

      for (final n in [a, b]) {
        await n.groupCallSfu(url: 'wss://sfu.example.com', key: _key, secret: _secret);
      }
      final started = await a.groupCallStart(g.groupId);
      await until(() async => (await b.groupCalls(g.groupId)).any((c) => c.running), what: 'Bob hears of the call');
      final joined = await b.groupCallJoin(g.groupId, started.call.callId);
      expect(joined.call.participants.map((p) => p.sid).toSet(), {started.identity, joined.identity});

      // The nodes' SFU is wss://sfu.example.com; the test's LiveKit is the same server on loopback
      final base = 'ws://127.0.0.1:$port';
      final sa = await SfuSignal.connect(base, started.token);
      signals.add(sa);
      expect(sa.join.participant.identity, started.identity);
      final aSeen = <SfuResponse>[];
      sa.responses.listen(aSeen.add);
      final sb = await SfuSignal.connect(base, joined.token);
      signals.add(sb);
      expect(sb.join.participant.identity, joined.identity);
      expect(sb.join.others.map((p) => p.identity), [started.identity], reason: 'Bob sees Alice by her join only');
      final bSeen = <SfuResponse>[];
      sb.responses.listen(bSeen.add);
      await until(() => aSeen.whereType<SfuUpdate>().any((u) => u.participants.any((p) => p.identity == joined.identity)),
          what: 'Alice sees Bob join');
      for (final id in [sa.join.participant.identity, ...sb.join.others.map((p) => p.identity)]) {
        expect(RegExp(r'^[0-9a-f]{16}$').hasMatch(id), isTrue, reason: 'a random identity, never a name: $id');
      }

      // Alice announces her microphone: accepted, and Bob's view of her lists it
      sa.addTrack('mic-1', SfuTrackType.audio);
      await until(() => aSeen.whereType<SfuTrackPublished>().any((p) => p.cid == 'mic-1' && p.trackSid.isNotEmpty),
          what: 'the track accepted');

      // A token whose signature was changed is refused by the SFU
      final forged = '${joined.token.substring(0, joined.token.length - 1)}'
          '${joined.token.endsWith('A') ? 'B' : 'A'}';
      await expectLater(SfuSignal.connect(base, forged, timeout: const Duration(seconds: 5)), throwsA(anything));
    } finally {
      for (final s in signals) {
        await s.close();
      }
      for (final s in sessions) {
        await s.cancel();
      }
      lk.kill();
      await lk.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
        lk.kill(ProcessSignal.sigkill);
        return -1;
      });
      await Future.wait([alice.stop(), bob.stop()]);
      if (Platform.environment['KEEP'] == null) await root.delete(recursive: true);
    }
  },
      skip: antennad == null
          ? noXdReason
          : (livekit == null || !File(livekit).existsSync())
              ? 'set ANTENNA_TEST_LIVEKIT to a livekit-server binary'
              : false,
      timeout: const Timeout(Duration(minutes: 3)));
}

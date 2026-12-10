// SPDX-License-Identifier: AGPL-3.0-only
// The window checks who answers on the daemon's control socket before it sends anything there (D-UI-1 as amended
// 2026-12-07): a peer of another user, or one the system does not name, gets no byte, not even the hello.
@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/control_peer.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

/// A listener on a unix socket in a fresh folder, recording what each connection sends.
final class _Listener {
  _Listener._(this.dir, this.server);

  static Future<_Listener> start() async {
    final dir = Directory.systemTemp.createTempSync('control_peer_');
    final server = await ServerSocket.bind(InternetAddress('${dir.path}/d.sock', type: InternetAddressType.unix), 0);
    final l = _Listener._(dir, server);
    server.listen((c) {
      l.connections++;
      l._open.add(c);
      c.listen(l.received.addAll, onError: (Object _) {}, cancelOnError: true);
    });
    return l;
  }

  final Directory dir;
  final ServerSocket server;
  final List<int> received = [];
  final List<Socket> _open = [];
  int connections = 0;

  String get path => '${dir.path}/d.sock';

  Future<void> close() async {
    for (final c in _open) {
      c.destroy();
    }
    await server.close();
    dir.deleteSync(recursive: true);
  }
}

void main() {
  test('the system names the process at the other end of the socket: this user, this process', () async {
    final l = await _Listener.start();
    addTearDown(l.close);
    final s = await Socket.connect(InternetAddress(l.path, type: InternetAddressType.unix), 0);
    addTearDown(s.destroy);
    final p = socketPeer(s);
    expect(p, isNotNull);
    expect(p!.uid, ownUid());
    expect(p.pid, pid, reason: 'the listener is this test process');
    expect(checkControlPeer(s), isNull);
  });

  test('a peer of another user, or one the system does not name, is refused', () async {
    final l = await _Listener.start();
    addTearDown(l.close);
    final s = await Socket.connect(InternetAddress(l.path, type: InternetAddressType.unix), 0);
    addTearDown(s.destroy);
    expect(checkControlPeer(s, uid: () => ownUid() + 1), contains('another user'));
    expect(checkControlPeer(s, peer: (_) => null), isNotNull);
    expect(checkControlPeer(s, peer: (_) => SocketPeer(uid: ownUid() + 7, pid: 42)), contains('process 42'));
  });

  test('a refused daemon gets no byte from the window, not even the hello', () async {
    final l = await _Listener.start();
    addTearDown(l.close);
    final client = XControlClient(l.path, peerCheck: (s) => checkControlPeer(s, uid: () => ownUid() + 1));
    await expectLater(client.status(), throwsA(isA<XDaemonUntrusted>()));
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(l.connections, 1, reason: 'it connected, then checked');
    expect(l.received, isEmpty, reason: 'nothing was sent before the check');
  });

  test('an accepted daemon gets the hello as before', () async {
    final l = await _Listener.start();
    addTearDown(l.close);
    final client = XControlClient(l.path, peerCheck: checkControlPeer, connectTimeout: const Duration(seconds: 1));
    // The listener never answers: the call fails on its own, after the hello went out
    unawaited(client.status().then((_) {}, onError: (Object _) {}));
    for (var i = 0; i < 50 && l.received.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(String.fromCharCodes(l.received), contains('"hello"'));
  });
}

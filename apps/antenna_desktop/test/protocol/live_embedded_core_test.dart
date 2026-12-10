// SPDX-License-Identifier: AGPL-3.0-only
// The phone's path end to end, on Linux (D-152): the core built as a shared library (crates/antenna-mobile) runs in
// this test's process and is reached over its C ABI, exactly as the iOS app reaches it; the window's own client and
// model run on top. It pairs with a real `antennad` the way a phone joins a computer's invite (the QR code carries the
// link), and messages go both ways.
// Run: cargo build -p antenna-mobile -p antennad, then
// ANTENNAD_BIN=<antennad> ANTENNA_MOBILE_LIB=<libantenna_mobile.so> nice -n 10 flutter test --tags live \
//   test/protocol/live_embedded_core_test.dart
// (ANTENNA_MOBILE_LIB defaults to target/debug/libantenna_mobile.so next to ANTENNAD_BIN's target.)
@Tags(['live'])
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

Future<void> _until(FutureOr<bool> Function() cond, {Duration timeout = const Duration(seconds: 40), String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// The core as a shared library: `ANTENNA_MOBILE_LIB`, or next to `antennad` in the same cargo target folder.
String? _findLib(String? antennad) {
  final env = Platform.environment['ANTENNA_MOBILE_LIB'];
  if (env != null && env.isNotEmpty) return File(env).existsSync() ? env : null;
  if (antennad == null) return null;
  final p = '${File(antennad).parent.path}/libantenna_mobile.so';
  return File(p).existsSync() ? p : null;
}

void main() {
  final antennad = findXd();
  final lib = _findLib(antennad);
  final skip = antennad == null || lib == null
      ? 'needs antennad and libantenna_mobile.so (cargo build -p antennad -p antenna-mobile)'
      : null;

  test('the embedded core answers over its C ABI, and a connection the app closes ends', () async {
    final root = await tempRoot();
    final core = EmbeddedCore.bind(DynamicLibrary.open(lib!));
    core.start(dataDir: '${root.path}/phone', linksDir: '${root.path}/phone-links', relay: 'disabled', bindIp: '127.0.0.1');
    try {
      final c = XControlClient('in-process', embedded: core);
      final st = await c.status();
      expect(st.state, DaemonState.uninitialized);
      expect(st.daemon, startsWith('antennad '));
      // A connection the app closes ends; the core keeps serving new ones.
      final conn = core.open();
      final ended = conn.input.drain<void>();
      await conn.close();
      await ended.timeout(const Duration(seconds: 10));
      expect((await c.status()).state, DaemonState.uninitialized);
      expect(() => conn.add([1]), throwsA(isA<EmbeddedCoreException>()));
    } finally {
      core.stop();
      await root.delete(recursive: true);
    }
    // Stopped: a new connection is refused as an unreachable daemon, not a crash.
    expect(() => XControlClient('in-process', embedded: core).status(), throwsA(isA<XDaemonUnreachable>()));
  }, skip: skip);

  test('a phone joins a computer\'s invite and messages go both ways', () async {
    final root = await tempRoot();
    final core = EmbeddedCore.bind(DynamicLibrary.open(lib!));
    core.start(dataDir: '${root.path}/phone', linksDir: '${root.path}/phone-links', relay: 'disabled', bindIp: '127.0.0.1');
    final mac = XdNode('mac', root, antennad!);
    await mac.start();
    const phonePassword = 'password-of-the-phone-123';
    final b = XControlClient(mac.socket);
    final phone = XControlClient('in-process', embedded: core);
    final m = AppModel(connector: (p) => XControlClient(p, embedded: core), socketPath: 'in-process');
    XDialog? macSession;
    try {
      await phone.init(phonePassword);
      await b.init(mac.password);
      macSession = await openOwnerSession(b, mac.password);
      await m.connect();
      expect(await m.login(phonePassword), isNull);
      phone.sessionToken = m.daemon.sessionToken;
      // The computer shows the invite (its window draws the link as a QR code); the phone joins it.
      final inv = Events(b.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'phone', password: mac.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(phone.open(JoinRequest(
          link: created.link, trust: 3, label: 'mac', connectTimeoutMs: 5000, password: phonePassword)));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;
      await _until(() => m.contacts.isNotEmpty && m.subscribed, what: 'the computer in the phone\'s list');
      final link = m.contacts.single.linkId;
      await m.select(link);

      await m.send('Hello from the phone');
      final macLink = (await b.contacts()).single.linkId;
      await _until(() async => (await b.history(macLink)).messages.any((h) => h.text == 'Hello from the phone'),
          what: 'the computer received the phone\'s message');

      await b.send(macLink, 'Hello from the computer');
      await _until(() => m.chats[link]?.entries.any((e) => e.text == 'Hello from the computer') ?? false,
          what: 'the phone\'s model shows the computer\'s message');
    } finally {
      await macSession?.cancel();
      m.dispose();
      core.stop();
      await mac.stop();
      await root.delete(recursive: true);
    }
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
}

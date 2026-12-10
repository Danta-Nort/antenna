// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's "daemon host" (D-152): the core runs in the app's own process (crates/antenna-mobile, linked into
// the app), so starting it is a call, and it lives exactly as long as the app.

import '../protocol/x_control.dart';
import 'daemon_host.dart';

final class EmbeddedHost implements DaemonHost {
  EmbeddedHost(this.core, {required this.dataDir, required this.linksDir, this.relay = 'n0', this.bindIp});

  final EmbeddedCore core;
  final String dataDir;
  final String linksDir;
  final String relay;

  /// The address the core's endpoint binds to; `null` is every interface (a phone). The live test on one computer
  /// binds loopback, as the daemons of the window's live tests do.
  final String? bindIp;

  @override
  String get kind => 'embedded';

  @override
  bool get outlivesWindow => false;

  @override
  String get xdPath => 'in-process';

  @override
  String get logPath => '';

  @override
  Future<void> start() async {
    try {
      core.start(dataDir: dataDir, linksDir: linksDir, relay: relay, bindIp: bindIp);
    } on EmbeddedCoreException catch (e) {
      throw DaemonStartException(DaemonStartFailure.spawn, detail: e.message);
    }
  }

  @override
  Future<void> stop() async => core.stop();

  @override
  Future<void> onWindowExit() => stop();
}

// SPDX-License-Identifier: AGPL-3.0-only
// The loud side of a wake that rang here (CONTROL §42, docs/proposals/CIRCLES.md §4–§5; experimental): a looping ring
// while the ring screen is up, and, on the iPhone, what reaches the person when the app is not in front.
// - iPhone: the `antenna/ring` channel (ios/Runner/AntennaRing.swift). In front: a looping system alert sound. In the
//   background (while the core still runs): a time-sensitive notification (breaks Focus) and, on iOS 26 and later, an
//   AlarmKit alarm (rings through silent mode) until the ring is answered or the app comes back.
// - macOS: `afplay` with a system sound, every two seconds. Linux: `paplay` (or `canberra-gtk-play`) with the
//   freedesktop alarm sound when the desktop has one. Elsewhere, nothing: the screen still shows the ring.
// Tests never make sound: `STILLBYTE_TEST_MUTED=1` (and `-UITestsMuted YES` on the iPhone) mutes every ring, and the
// widget tests use [NoRingAlerts] or a fake.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What [RingAlerts.prepare] found: whether the phone may ring through silent mode.
enum RingPermission {
  /// AlarmKit may ring (iOS 26 and later, the person allowed it).
  allowed,

  /// The person said no; rings are time-sensitive notifications only.
  denied,

  /// No such mechanism here (an older iPhone, a computer).
  unavailable,
}

/// Starts and stops the sound and the system's alerts of a ring. Never throws.
abstract interface class RingAlerts {
  /// Ring for the wake [id]: [title] says who and why ("Anna is calling you"), [body] what to do, [stop] is the stop
  /// button's word (AlarmKit's alert).
  Future<void> start(
      {required String id, required String title, required String body, required String stop, bool sos});

  /// The ring [id] was answered, dismissed or expired.
  Future<void> stop(String id);

  /// Ask once for what rings through silent mode (AlarmKit on iOS 26+): when the owner makes someone Family, and on
  /// the first ring.
  Future<RingPermission> prepare();
}

/// No sound and no alerts (tests, platforms without a way).
final class NoRingAlerts implements RingAlerts {
  const NoRingAlerts();
  @override
  Future<void> start(
          {required String id, required String title, required String body, required String stop, bool sos = false}) =>
      Future.value();
  @override
  Future<void> stop(String id) async {}
  @override
  Future<RingPermission> prepare() async => RingPermission.unavailable;
}

/// Tests and UI tests are silent (`STILLBYTE_TEST_MUTED=1`).
bool ringsMuted(Map<String, String> env) => env['STILLBYTE_TEST_MUTED'] == '1';

/// The ring for this platform.
RingAlerts platformRingAlerts(Map<String, String> env) {
  if (kIsWeb) return const NoRingAlerts();
  if (Platform.isIOS) return ChannelRingAlerts();
  if (ringsMuted(env)) return const NoRingAlerts();
  if (Platform.isMacOS) return ProcessRingAlerts(const ['/usr/bin/afplay', '/System/Library/Sounds/Glass.aiff']);
  if (Platform.isLinux) {
    const alarm = '/usr/share/sounds/freedesktop/stereo/alarm-clock-elapsed.oga';
    if (File(alarm).existsSync() && File('/usr/bin/paplay').existsSync()) {
      return ProcessRingAlerts(const ['/usr/bin/paplay', alarm]);
    }
    if (File('/usr/bin/canberra-gtk-play').existsSync()) {
      return ProcessRingAlerts(const ['/usr/bin/canberra-gtk-play', '-i', 'alarm-clock-elapsed']);
    }
  }
  return const NoRingAlerts();
}

/// The iPhone's side (ios/Runner/AntennaRing.swift).
final class ChannelRingAlerts implements RingAlerts {
  ChannelRingAlerts([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/ring');
  final MethodChannel _ch;

  @override
  Future<void> start(
      {required String id, required String title, required String body, required String stop, bool sos = false}) async {
    try {
      await _ch.invokeMethod<void>('start', {'id': id, 'title': title, 'body': body, 'stop': stop, 'sos': sos});
    } on PlatformException catch (e) {
      debugPrint('ring: ${e.code}');
    } on MissingPluginException {
      // An app without the channel (an older build): the screen still shows the ring.
    }
  }

  @override
  Future<void> stop(String id) async {
    try {
      await _ch.invokeMethod<void>('stop', {'id': id});
    } on PlatformException catch (e) {
      debugPrint('ring stop: ${e.code}');
    } on MissingPluginException {
      // Nothing was started.
    }
  }

  @override
  Future<RingPermission> prepare() async {
    try {
      return switch (await _ch.invokeMethod<String>('prepare')) {
        'authorized' => RingPermission.allowed,
        'denied' => RingPermission.denied,
        _ => RingPermission.unavailable,
      };
    } on PlatformException {
      return RingPermission.unavailable;
    } on MissingPluginException {
      return RingPermission.unavailable;
    }
  }
}

/// A computer: a short system sound played again every [every] while a ring is up. The command is fixed (no text of a
/// contact reaches it).
final class ProcessRingAlerts implements RingAlerts {
  ProcessRingAlerts(this.command, {this.every = const Duration(seconds: 2)});
  final List<String> command;
  final Duration every;
  final _rings = <String>{};
  Timer? _timer;
  Process? _playing;

  @override
  Future<void> start(
      {required String id, required String title, required String body, required String stop, bool sos = false}) async {
    _rings.add(id);
    if (_timer != null) return;
    _play();
    _timer = Timer.periodic(every, (_) => _play());
  }

  void _play() {
    if (_playing != null) return;
    unawaited(Process.start(command.first, command.sublist(1)).then((p) {
      _playing = p;
      unawaited(p.exitCode.then((_) => _playing = null));
    }, onError: (Object e) {
      // No player after all: stop trying.
      _timer?.cancel();
      _timer = null;
    }));
  }

  @override
  Future<void> stop(String id) async {
    _rings.remove(id);
    if (_rings.isNotEmpty) return;
    _timer?.cancel();
    _timer = null;
    _playing?.kill();
    _playing = null;
  }

  @override
  Future<RingPermission> prepare() async => RingPermission.unavailable;
}

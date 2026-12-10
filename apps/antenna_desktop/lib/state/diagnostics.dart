// SPDX-License-Identifier: AGPL-3.0-only
// Error reports to Antenna Support (D-183; the maintainer: every drop and every error should come to us, without
// personal data; we keep no data, and encryption comes first even in testing). When a call fails or drops, a
// message waits more than 10 s, a file does not go, Face ID or the PIN fails, or the app or its core crashes, the app
// sends a content-free report over the Support link's end-to-end path (`support_diag`): the build, the system, the
// device model, the kind of network, step timings, error codes and counters. Never a message's text, a name, an
// @name, an address, a key, a contact or link ID, or an error's message (only its type); each report has its own
// random ID. The core checks the shape again and refuses anything else whole.
//
// The app's uncaught errors are reported at once (they do not end the process). A crash cannot send while it happens:
// the core's panics (antenna-mobile `diag-panic.json`, location only) and the system's crash diagnostics of earlier
// runs (iOS MetricKit, AntennaDiag.swift) are sent on the next start. Reports wait in memory while Support has not
// accepted yet (at most 20) and are dropped when the switch is off. One report per error signature in 10 minutes, at
// most 50 a day.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../protocol/x_control.dart';
import '../version.dart';
import 'support_contact.dart';

/// What a host tells a report about the device: `device`, `os`, `net`.
typedef DiagFacts = Future<Map<String, String>> Function();

/// The system's crash diagnostics of earlier runs, each `{code, build?, frames}` (iOS MetricKit).
typedef DiagCrashes = Future<List<Map<String, Object?>>> Function();

/// The file where the phone's core leaves its panics (antenna-mobile `PANIC_FILE`).
const diagPanicFile = 'diag-panic.json';

/// Report kinds (antenna_proto::contact::DIAG_KINDS).
abstract final class DiagKind {
  static const crash = 'crash';
  static const appError = 'app_error';
  static const callFailed = 'call_failed';
  static const callDropped = 'call_dropped';
  static const messageStuck = 'message_stuck';
  static const uploadFailed = 'upload_failed';
  static const unlockFailed = 'unlock_failed';
  static const pushFailed = 'push_failed';
}

final _random = Random.secure();

String _id() => List.generate(12, (_) => '0123456789abcdefghijklmnopqrstuvwxyz'[_random.nextInt(36)]).join();

/// [s] in the alphabet a field allows (`[A-Za-z0-9]` and [extra]); anything else becomes `_`, cut to [max].
String diagWord(String s, {int max = 64, String extra = '_.:-'}) {
  final out = StringBuffer();
  for (final r in s.runes) {
    final c = String.fromCharCode(r);
    final ok = (r >= 0x30 && r <= 0x39) || (r >= 0x41 && r <= 0x5a) || (r >= 0x61 && r <= 0x7a) || extra.contains(c);
    out.write(ok ? c : '_');
    if (out.length >= max) break;
  }
  final v = out.toString();
  return v.isEmpty ? 'unknown' : v;
}

/// A fact (the build, the system, the device): kept only when every character is allowed, else `unknown`, so a
/// device someone named after themselves says nothing, not even its name's length.
String diagFact(String s) {
  final w = diagWord(s, extra: ' ._,()+-');
  return w == s && s.length <= 64 ? s : 'unknown';
}

/// A step or counter name: `[a-z0-9_]`.
String _key(String s) => diagWord(s.toLowerCase(), max: 32, extra: '_');

/// The code of an error: a control error's code, else its type, never its message.
String diagCode(Object error) => switch (error) {
      XControlException(:final code) => diagWord(code),
      // The platform side's own code (`failed`, `photos_denied`), never its message
      PlatformException(:final code) => diagWord('PlatformException.$code'),
      _ => diagWord(error.runtimeType.toString()),
    };

/// A stack location a report may carry: printable ASCII, at most 160 bytes, no home folder and no `@`.
bool diagFrameOk(String f) =>
    f.isNotEmpty &&
    f.length <= 160 &&
    !f.codeUnits.any((u) => u < 0x20 || u > 0x7e) &&
    !f.contains('/Users/') &&
    !f.contains('/home/') &&
    !f.contains('@');

/// Stack locations of [stack], at most 24: `package:…/file.dart 12:5 Class.method` or a release build's
/// `abs …` lines; frames with a home folder, an `@` or anything outside printable ASCII are left out.
List<String> diagFrames(StackTrace? stack) {
  if (stack == null) return const [];
  final out = <String>[];
  for (var line in stack.toString().split('\n')) {
    line = line.trim();
    if (line.isEmpty) continue;
    // `#3      Foo.bar (package:x/y.dart:12:5)` → `package:x/y.dart 12:5 Foo.bar`
    final m = RegExp(r'^#\d+\s+(.+?) \((.+?):(\d+)(?::(\d+))?\)$').firstMatch(line);
    if (m != null) line = '${m[2]} ${m[3]}${m[4] != null ? ':${m[4]}' : ''} ${m[1]}';
    if (line.length > 160) line = line.substring(0, 160);
    if (!diagFrameOk(line)) continue;
    out.add(line);
    if (out.length == 24) break;
  }
  return out;
}

/// A report as the core takes it (`antenna_proto::contact::DiagReport`).
Map<String, Object?> diagReport({
  required String kind,
  required String code,
  required Map<String, String> facts,
  Map<String, int> steps = const {},
  Map<String, int> counters = const {},
  List<String> frames = const [],
  String? build,
  DateTime? at,
}) {
  final when = (at ?? DateTime.now()).millisecondsSinceEpoch ~/ 60000 * 60;
  const nets = {'wifi', 'cellular', 'ethernet', 'none', 'unknown'};
  final commit = appCommit.length > 12 ? appCommit.substring(0, 12) : appCommit;
  return {
    'id': _id(),
    'kind': kind,
    'code': diagWord(code),
    'at': when,
    // The build number the phone knows (`0.1.3 (263540000)`), else the version and the commit given at build time
    'build': diagFact(build ?? facts['build'] ?? '$appVersion ($commit)'),
    'os': diagFact(facts['os'] ?? Platform.operatingSystem),
    'device': diagFact(facts['device'] ?? Platform.operatingSystem),
    'net': nets.contains(facts['net']) ? facts['net'] : 'unknown',
    if (steps.isNotEmpty) 'steps': {for (final e in steps.entries.take(24)) _key(e.key): max(0, e.value)},
    if (counters.isNotEmpty) 'counters': {for (final e in counters.entries.take(24)) _key(e.key): max(0, e.value)},
    if (frames.isNotEmpty) 'frames': frames.take(24).toList(),
  };
}

mixin DiagnosticsMixin on SupportContactMixin {
  /// Settings → Support → "Send error reports" (D-183): the app sets it from its settings, where it is on unless the
  /// person turned it off; off in a model nobody configured (tests, tools).
  bool errorReportsOn = false;

  /// The host's facts and the system's crashes of earlier runs (the phone's iOS channel); `null`: the defaults.
  DiagFacts? diagFacts;
  DiagCrashes? diagCrashes;

  /// The folder of the crash files (the phone's core folder); `null` on a computer.
  String? diagDir;

  final List<Map<String, Object?>> _diagWaiting = [];
  final Map<String, DateTime> _diagLast = {};
  final List<DateTime> _diagToday = [];
  bool _diagStartTaken = false;

  /// Something went wrong: a report to Support, quietly; never an error of its own.
  void reportProblem(String kind, Object error,
      {StackTrace? stack, Map<String, int> steps = const {}, Map<String, int> counters = const {}}) {
    if (!errorReportsOn) return;
    final code = error is String ? diagWord(error) : diagCode(error);
    final frames = diagFrames(stack);
    final sig = '$kind|$code|${frames.isEmpty ? '' : frames.first}';
    final now = DateTime.now();
    final last = _diagLast[sig];
    if (last != null && now.difference(last) < const Duration(minutes: 10)) return;
    _diagToday.removeWhere((t) => now.difference(t) > const Duration(days: 1));
    if (_diagToday.length >= 50) return;
    _diagLast[sig] = now;
    _diagToday.add(now);
    unawaited(_diagSend(kind, code, steps: steps, counters: counters, frames: frames));
  }

  Future<void> _diagSend(String kind, String code,
      {Map<String, int> steps = const {}, Map<String, int> counters = const {}, List<String> frames = const [],
      String? build}) async {
    final facts = await _facts();
    final r = diagReport(
        kind: kind, code: code, facts: facts, steps: steps, counters: counters, frames: frames, build: build);
    _diagWaiting.add(r);
    if (_diagWaiting.length > 20) _diagWaiting.removeAt(0);
    await flushDiagnostics();
  }

  Future<Map<String, String>> _facts() async {
    try {
      return await (diagFacts?.call() ?? Future.value(const <String, String>{}));
    } on Object catch (_) {
      return const {};
    }
  }

  @override
  Future<void> supportReady() async {
    await super.supportReady();
    await flushDiagnostics();
  }

  /// Send what waits (after an unlock, once Support has accepted); the first time also what earlier runs left.
  Future<void> flushDiagnostics() async {
    if (!errorReportsOn) {
      _diagWaiting.clear();
      return;
    }
    if (supportContact?.state != ContactState.active) return;
    if (!_diagStartTaken) {
      _diagStartTaken = true;
      await _takeEarlierCrashes();
    }
    while (_diagWaiting.isNotEmpty) {
      final r = _diagWaiting.first;
      try {
        await daemon.supportDiag(r);
        _diagWaiting.removeAt(0);
      } on XControlException catch (e) {
        // A report the core refuses is dropped; anything else waits for the next try
        if (e.code == XErrorCode.badRequest) {
          _diagWaiting.removeAt(0);
          continue;
        }
        return;
      } on XClientException catch (_) {
        return;
      }
    }
  }

  /// The core's panics and the system's crash diagnostics of earlier runs.
  Future<void> _takeEarlierCrashes() async {
    final facts = await _facts();
    final dir = diagDir;
    if (dir != null) {
      for (final (name, kind) in [(diagPanicFile, DiagKind.crash)]) {
        final f = File('$dir/$name');
        try {
          if (!f.existsSync()) continue;
          final all = jsonDecode(f.readAsStringSync());
          f.deleteSync();
          if (all is! List) continue;
          for (final c in all.whereType<Map<Object?, Object?>>().take(20)) {
            _diagWaiting.add(diagReport(
                kind: kind,
                code: '${c['code'] ?? 'crash'}',
                facts: facts,
                frames: [
                  for (final x in (c['frames'] as List<Object?>? ?? const []))
                    if (x is String && diagFrameOk(x)) x
                ].take(24).toList()));
          }
        } on Object catch (_) {
          try {
            f.deleteSync();
          } on Object catch (_) {}
        }
      }
    }
    try {
      for (final c in await (diagCrashes?.call() ?? Future.value(const <Map<String, Object?>>[]))) {
        _diagWaiting.add(diagReport(
            kind: DiagKind.crash,
            code: '${c['code'] ?? 'crash'}',
            facts: facts,
            build: c['build'] is String ? '${c['build']}' : null,
            frames: [
              for (final x in (c['frames'] as List<Object?>? ?? const []))
                if (x is String && diagFrameOk(x)) x
            ].take(24).toList()));
      }
    } on Object catch (_) {
      // No crashes to take
    }
  }
}

/// The app's uncaught errors become reports (Flutter's own, and those of zones and isolates' futures); the previous
/// handlers still run, so nothing is shown or logged differently.
void installErrorReports(DiagnosticsMixin m) {
  final flutter = FlutterError.onError;
  FlutterError.onError = (details) {
    m.reportProblem(DiagKind.appError, details.exception, stack: details.stack);
    flutter?.call(details);
  };
  final platform = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    m.reportProblem(DiagKind.appError, error, stack: stack);
    return platform?.call(error, stack) ?? false;
  };
}

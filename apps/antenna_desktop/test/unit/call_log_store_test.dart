// SPDX-License-Identifier: AGPL-3.0-only
// The phone's call history on disk (D-164 as amended 2026-12-07): in a folder the iPhone closes while it is locked,
// moved there once from an earlier build's place, and never written over by a run that could not read it (a start
// with the phone locked), which keeps its calls in memory until it can.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/state/call_log.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Log extends ChangeNotifier with CallLogMixin {
  @override
  void safeNotify() => notifyListeners();
}

CallLogEntry _call(String id, int atMs, {bool answered = true}) => CallLogEntry(
    id: id, linkId: 'a1b2c3d4' * 8, outgoing: false, video: false, atMs: atMs, answered: answered, reason: 'ended');

List<String> _idsIn(File f) => [
      for (final e in json.decode(f.readAsStringSync()) as List<Object?>) (e! as Map<String, Object?>)['id']! as String,
    ];

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('call_log_store_'));
  tearDown(() {
    Process.runSync('chmod', ['-R', 'u+rwx', dir.path]);
    dir.deleteSync(recursive: true);
  });

  test('a call history the phone cannot read yet is never written over; the calls of that time join it later', () {
    final path = phoneCallLogPath(dir.path);
    final file = File(path)..parent.createSync(recursive: true);
    file.writeAsStringSync(json.encode([_call('c2', 2000).toJson(), _call('c1', 1000).toJson()]));
    // A locked iPhone: the file is there and cannot be opened (class B data protection), as a file without read rights
    Process.runSync('chmod', ['000', path]);
    if (_readable(file)) {
      markTestSkipped('this user reads a file without read rights (root): nothing to check here');
      return;
    }
    final log = _Log()..callLogPath = path;
    expect(log.callLog, isEmpty, reason: 'nothing to show yet, and no crash');
    log.recordCall(_call('c3', 3000, answered: false));
    expect(log.callLog.map((e) => e.id), ['c3'], reason: 'the new call shows at once');
    Process.runSync('chmod', ['600', path]);
    expect(_idsIn(file), ['c2', 'c1'], reason: 'the closed file was not replaced by the one new call');
    // Unlocked: the next look reads the file, adds the call of the locked run and writes both
    expect(log.callLog.map((e) => e.id), ['c3', 'c2', 'c1']);
    expect(_idsIn(file), ['c3', 'c2', 'c1']);
  });

  test("an earlier build's history moves into the closed folder once", () {
    final former = File('${dir.path}/call_log.json')
      ..writeAsStringSync(json.encode([_call('old', 500).toJson()]));
    final path = phoneCallLogPath(dir.path);
    final log = _Log()
      ..callLogPath = path
      ..callLogFormerPath = former.path;
    expect(log.callLog.map((e) => e.id), ['old']);
    expect(_idsIn(File(path)), ['old']);
    expect(former.existsSync(), isFalse, reason: 'the plain copy outside the closed folder is gone');
    log.recordCall(_call('new', 900));
    expect(_idsIn(File(path)), ['new', 'old']);
  });

  test('no file and a broken file start empty, and a missing folder is made', () {
    final path = phoneCallLogPath(dir.path);
    final log = _Log()..callLogPath = path;
    expect(log.callLog, isEmpty);
    log.recordCall(_call('c1', 1000));
    expect(_idsIn(File(path)), ['c1']);
    File(path).writeAsStringSync('{not json');
    final again = _Log()..callLogPath = path;
    expect(again.callLog, isEmpty);
  });

  test('the iPhone closes the folder of the call history while it is locked', () {
    expect(phoneCallLogPath('/group'), '/group/$callLogFolder/call_log.json');
    final swift = File('ios/Runner/AntennaPlatform.swift').readAsStringSync();
    final protected = RegExp(r'for name in \[([^\]]*)\] \{\s*AntennaKeychain\.protect\(shared\.')
        .allMatches(swift)
        .map((m) => m.group(1)!)
        .join(',');
    expect(protected, contains('"$callLogFolder"'), reason: 'AntennaPlatform.paths() protects the folder');
  });
}

bool _readable(File f) {
  try {
    f.readAsStringSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

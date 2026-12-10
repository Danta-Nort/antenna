// SPDX-License-Identifier: AGPL-3.0-only
// On the iPhone Dart finds the core's C functions by name in the app's own binary (DynamicLibrary.process()). Nothing
// native calls most of them, so the release link keeps only the ones named as roots (ios/Runner/Core.xcconfig,
// ANTENNA_CORE_ABI, `-u`), and ios/archive.sh checks every archive exports them. A function Dart looks up that is
// missing from either list builds and runs in debug, and is gone from the phone's release build: the group call
// keys were (2026-12-07), and the call then had no keys at all.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Set<String> _lookedUp() {
  final names = <String>{};
  final files = Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'));
  for (final f in files) {
    names.addAll(RegExp(r"'(antenna_mobile_[a-z_]+)'").allMatches(f.readAsStringSync()).map((m) => m[1]!));
  }
  return names;
}

Set<String> _linkRoots() {
  final line = File('ios/Runner/Core.xcconfig')
      .readAsLinesSync()
      .firstWhere((l) => l.startsWith('ANTENNA_CORE_ABI'), orElse: () => '');
  return RegExp(r'-Wl,-u,_(antenna_mobile_[a-z_]+)').allMatches(line).map((m) => m[1]!).toSet();
}

Set<String> _archiveChecks() {
  final s = File('ios/archive.sh').readAsStringSync();
  final m = RegExp(r'core_abi\(\) \{.*?for s in (.*?); do', dotAll: true).firstMatch(s);
  return m == null ? <String>{} : RegExp(r'antenna_mobile_[a-z_]+').allMatches(m[1]!).map((x) => x[0]!).toSet();
}

void main() {
  test('every core function Dart looks up is kept by the iPhone release link and checked in every archive', () {
    final names = _lookedUp();
    expect(names, contains('antenna_mobile_start'), reason: 'the lookups were found');
    expect(names.difference(_linkRoots()), isEmpty, reason: 'missing from ANTENNA_CORE_ABI in ios/Runner/Core.xcconfig');
    expect(names.difference(_archiveChecks()), isEmpty, reason: "missing from ios/archive.sh's core_abi check");
  });
}

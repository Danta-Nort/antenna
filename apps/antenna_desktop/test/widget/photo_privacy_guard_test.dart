// SPDX-License-Identifier: AGPL-3.0-only
// What the iPhone app takes from the person's photos (D-159, D-170 item 9, D-219), checked in its native sources:
// - one copy of a picked item for every picker of the app (`ios/Runner/MediaCopy.swift`), which removes where it was
//   taken. The several-at-once picker loaded its items itself and so sent the place along while the one-photo picker
//   removed it: the same photo kept or lost its location depending on how it was picked. No other file of the app
//   loads a picker's item.
// - the app never asks for the photo library: no reading permission in Info.plist, no read-write authorization, no
//   PhotoKit fetch. It sees only what the person picks (the system's picker, full screen or embedded in "+"); saving a
//   photo to the library is the add-only permission.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _runner = 'ios/Runner';
const _copy = 'MediaCopy.swift';

/// A picker's item read by the app: the file, the data, or the object of an item provider.
final _loads = RegExp(r'\.(loadFileRepresentation|loadDataRepresentation|loadInPlaceFileRepresentation|loadObject|'
    r'loadTransferable)\(');

/// Library access beyond adding: read-write authorization, a fetch of the person's assets or collections.
final _library = RegExp(r'requestAuthorization\(\s*for:\s*\.readWrite|PHAsset\.fetch|PHAssetCollection\.fetch|'
    r'PHPhotoLibrary\.authorizationStatus\(\s*for:\s*\.readWrite');

Iterable<File> _swift(String dir) =>
    Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.swift'));

void main() {
  test('every picked photo or video is copied by MediaCopy, which removes its place', () {
    final hits = <String>[];
    for (final f in _swift(_runner)) {
      if (f.path.endsWith('/$_copy')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (_loads.hasMatch(lines[i])) hits.add('${f.path}:${i + 1}: ${lines[i].trim()}');
      }
    }
    expect(hits, isEmpty, reason: 'copy a picked item with MediaCopy.original(s):\n${hits.join('\n')}');
    final copy = File('$_runner/$_copy').readAsStringSync();
    expect(copy, contains('MediaPrivacy.removeLocation'), reason: 'the one copy removes where it was taken');
    // Every picker of the app goes through it: the one-photo, the several-at-once and the strip in "+"
    final platform = File('$_runner/AntennaPlatform.swift').readAsStringSync();
    expect(RegExp(r'MediaCopy\.original\(').hasMatch(platform), isTrue, reason: 'pickMedia');
    expect(RegExp(r'MediaCopy\.originals\(').hasMatch(platform), isTrue, reason: 'pickMediaMany');
  });

  test('the app never asks to read the photo library', () {
    final plist = File('$_runner/Info.plist').readAsStringSync();
    expect(plist, isNot(contains('<key>NSPhotoLibraryUsageDescription</key>')),
        reason: 'reading the library needs this key; the system picker does not');
    final hits = <String>[];
    for (final f in _swift('ios')) {
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (_library.hasMatch(lines[i])) hits.add('${f.path}:${i + 1}: ${lines[i].trim()}');
      }
    }
    expect(hits, isEmpty, reason: 'the app sees only what the person picks (D-219):\n${hits.join('\n')}');
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// One media classifier (T-27, docs/CHECKLIST.md "Media"): whether a file is a photo or a video is decided only in
// `lib/state/media.dart`, by content. The same photo was a picture in one place and a file row in another because the
// type was decided in several (a name regex for the composer, a MIME prefix for the bubble, another for groups and
// notes). This test fails when a type check by MIME prefix or by an alternation of image extensions appears anywhere
// else in `lib/`, as `l10n_guard_test.dart` does for Cyrillic. And one photo thumbnail (T-33): a HEIC was a file row in
// the composer because the composer did use the classifier but then took only its `MediaClass.picture` (one renderer
// deciding its own subset of "photos"); so no code outside the classifier and the one thumbnail
// (`lib/ui/files/photo_thumb.dart`) checks `MediaClass.picture` or an `isImage`, or switches on image extensions. It
// also keeps two phone traps closed: a phone app may not create folders at its container's root, and iOS starts no
// processes.

import 'dart:io';

import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/media.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/png.dart';

/// The classifier itself.
const _classifier = 'lib/state/media.dart';

/// The one photo thumbnail: the only place that decides how a photo of either kind is decoded.
const _thumbnail = 'lib/ui/files/photo_thumb.dart';

/// A photo's look decided by one kind of photo: `MediaClass.picture`, `a.isImage` (any photo is `isPhoto`).
final _photoSubset = RegExp(r'MediaClass\.picture\b|\.isImage\b|\bbool get isImage\b');

/// A type decided by a switch or a chain over image extensions: `'png' || 'jpg' => …`.
final _extCase = RegExp(r'''['"](png|jpe?g|jpg|heic|heif|avif|webp|gif|jfif|bmp)['"]\s*(\|\||=>)''');

/// A type decided by a MIME prefix: `startsWith('image/')`, `startsWith("video/")`.
final _mimePrefix = RegExp(r'''startsWith\(\s*['"](image|video)/['"]\s*\)''');

/// A type decided by an alternation of image or camera extensions: `(png|jpe?g|…)`, `(heic|heif|…)`.
final _extAlternation = RegExp(r'\((?:[\w?]+\|)*(png|jpe\?g|jpg|heic|heif|avif|webp|gif|jfif)(?:\|[\w?]+)+\)');

/// A process started: never on a phone's code paths (iOS refuses, "Starting new processes is not supported").
final _process = RegExp(r'Process\.(run|runSync|start)\(');

Iterable<File> _dart(String dir) => Directory(dir)
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart') && !f.path.contains('/l10n/'));

void main() {
  test('no media type check outside the one classifier', () {
    final hits = <String>[];
    for (final f in _dart('lib')) {
      if (f.path.endsWith(_classifier)) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (_mimePrefix.hasMatch(l) || _extAlternation.hasMatch(l)) hits.add('${f.path}:${i + 1}: ${l.trim()}');
      }
    }
    expect(hits, isEmpty, reason: 'route these through lib/state/media.dart (mediaClassOf and friends):\n${hits.join('\n')}');
  });

  test('no photo look decided by one kind of photo outside the classifier and the one thumbnail (T-33)', () {
    final hits = <String>[];
    for (final f in _dart('lib')) {
      if (f.path.endsWith(_classifier) || f.path.endsWith(_thumbnail)) continue;
      for (final (i, l) in f.readAsLinesSync().indexed) {
        final code = l.trimLeft();
        if (code.startsWith('//')) continue;
        if (_photoSubset.hasMatch(code) || _extCase.hasMatch(code)) hits.add('${f.path}:${i + 1}: ${code.trim()}');
      }
    }
    expect(hits, isEmpty,
        reason: 'a photo of either kind is drawn by PhotoThumb (lib/ui/files/photo_thumb.dart); use MediaClass.isPhoto:\n'
            '${hits.join('\n')}');
    expect(File(_thumbnail).readAsStringSync(), contains('class PhotoThumb'), reason: 'the one thumbnail is where it was');
  });

  test('the guard itself catches what it is for (negative control)', () {
    expect(_mimePrefix.hasMatch("if ((f.mime ?? '').startsWith('image/')) {"), isTrue);
    expect(_extAlternation.hasMatch(r"RegExp(r'\.(png|jpe?g|gif|webp|bmp)$')"), isTrue);
    expect(_extAlternation.hasMatch(r"RegExp(r'\.(heic|heif|hif|avif)$')"), isTrue);
    expect(_extAlternation.hasMatch(r"RegExp(r'^screenshot-\d{8}\.png$')"), isFalse, reason: 'an own file name is fine');
    // The composer's chip before T-33: one kind of photo, and a switch over extensions
    expect(_photoSubset.hasMatch('    a.isImage && (a.size ?? _thumbLimit + 1) <= _thumbLimit && a.error == null'), isTrue);
    expect(_photoSubset.hasMatch('  bool get isImage => media == MediaClass.picture;'), isTrue);
    expect(_photoSubset.hasMatch('    if (c.isPhoto || c == MediaClass.video) out.add(f);'), isFalse);
    expect(_extCase.hasMatch("      'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'bmp' || 'heic' => Icons.image_outlined,"), isTrue);
    expect(_extCase.hasMatch("extensions: const ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'heic'],"), isFalse,
        reason: "a picker's filter is no type decision");
  });

  test('phone code starts no process', () {
    final hits = <String>[
      for (final dir in ['lib/phone', 'lib/ui/phone'])
        for (final f in _dart(dir))
          for (final (i, l) in f.readAsLinesSync().indexed)
            if (_process.hasMatch(l)) '${f.path}:${i + 1}: ${l.trim()}',
    ];
    expect(hits, isEmpty, reason: hits.join('\n'));
  });

  test('a phone keeps sent photos\' previews inside its own folders, never at the container\'s root (T-27)', () {
    const home = '/var/mobile/Containers/Data/Application/0000';
    final phone = SentPreviews.forEnv(const {'HOME': home}, macos: false, phone: true)!;
    expect(phone.root, startsWith('$home/Library/'), reason: 'Library is one of the folders an iPhone app may write');
    expect(phone.root, isNot(contains('/.cache')));
    final computer = SentPreviews.forEnv(const {'HOME': '/home/a'}, macos: false, phone: false)!;
    expect(computer.root, '/home/a/.cache/antenna/sent-previews', reason: 'Linux keeps its cache folder');
    // The phone's start sets the app's own folder, as it does for the composer's copies
    final start = File('lib/phone/main_phone.dart').readAsStringSync();
    expect(start, contains('SentPreviews.instance = SentPreviews.forPhone('));
  });

  test('the classifier types every kind of photo by its bytes; a name never makes a photo', () {
    final dir = Directory.systemTemp.createTempSync('antenna-classifier-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final heic = [0, 0, 0, 24, ...'ftypheic'.codeUnits, 0, 0, 0, 0, ...'mif1heic'.codeUnits];
    final avif = [0, 0, 0, 20, ...'ftypavif'.codeUnits, 0, 0, 0, 0, ...'mif1'.codeUnits];
    final jpeg = File('test/goldens/assets/photo_square.jpg').readAsBytesSync();
    final webp = [...'RIFF'.codeUnits, 30, 0, 0, 0, ...'WEBPVP8L'.codeUnits, 0, 0, 0, 0];
    final gif = [...'GIF89a'.codeUnits, 4, 0, 3, 0, 0, 0, 0, 0, 0, 0];
    expect(sniffMedia(plainPng(4, 3)), MediaClass.picture);
    expect(sniffMedia(jpeg), MediaClass.picture);
    expect(sniffMedia(webp), MediaClass.picture);
    expect(sniffMedia(gif), MediaClass.picture);
    expect(sniffMedia(heic), MediaClass.cameraPhoto);
    expect(sniffMedia(avif), MediaClass.cameraPhoto);
    expect(sniffMedia([0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 0, 0, ...'qt  '.codeUnits]), MediaClass.video,
        reason: 'a QuickTime movie is no photo, though it has an ftyp box too');
    expect(sniffMedia([0, 0, 0, 20, ...'ftypM4A '.codeUnits, 0, 0, 0, 0, ...'M4A '.codeUnits]), MediaClass.audio);
    expect(sniffMedia('%PDF-1.7'.codeUnits), isNull);
    final doc = File('${dir.path}/report.png')..writeAsStringSync('%PDF-1.7 not a picture');
    expect(mediaClassOfPath(doc.path), MediaClass.other, reason: 'a document named .png is no photo');
    final odd = File('${dir.path}/IMG_9.JFIF')..writeAsBytesSync(jpeg);
    expect(mediaClassOfPath(odd.path), MediaClass.picture, reason: '.jfif, in capitals');
    final none = File('${dir.path}/IMG_10')..writeAsBytesSync(heic);
    expect(mediaClassOfPath(none.path), MediaClass.cameraPhoto, reason: 'no extension at all');
    // A chat's file: this device's check, else the sender's, else (nobody typed it) its name; SVG is text
    FileInfo file({String? mime, String sender = '', String name = 'x', String? verdict}) => FileInfo(
        id: '0' * 32, contact: 'c', linkId: '1' * 32, direction: 'in', name: name, size: 1, blake3: '', state: 'accepted',
        createdMs: 0, mime: mime, senderMime: sender, verdict: verdict);
    expect(mediaClassOf(file(mime: 'image/heic')), MediaClass.cameraPhoto);
    expect(mediaClassOf(file(mime: 'application/octet-stream', sender: 'image/jpeg')), MediaClass.picture);
    expect(mediaClassOf(file(mime: 'application/pdf', sender: 'image/jpeg')), MediaClass.other,
        reason: 'the check\'s own type wins over the sender\'s word');
    expect(mediaClassOf(file(name: 'IMG_1.JPG')), MediaClass.picture, reason: 'an old line nobody typed');
    expect(mediaClassOf(file(mime: 'image/svg+xml')), MediaClass.text);
  });
}

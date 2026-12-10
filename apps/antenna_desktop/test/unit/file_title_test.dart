// SPDX-License-Identifier: AGPL-3.0-only
// A file's title (D-220): its name without the format's extension, one rule for the app and the iPhone's notification
// extension. Every place that says a file in words (the chat list's row, a notification, a quote) says its title.

import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/file_title.dart';
import 'package:antenna_desktop/ui/home/chat_menu.dart' show noticeGlance;
import 'package:antenna_desktop/ui/message_words.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a title is the name without its extension', () {
    const cases = {
      'contract.pdf': 'contract',
      'Letter to the bank.docx': 'Letter to the bank',
      'Budget 2027.xlsx': 'Budget 2027',
      'notes.txt': 'notes',
      'photos.zip': 'photos',
      'song.mp3': 'song',
      'IMG_4521.MOV': 'IMG_4521',
      'backup.tar.gz': 'backup',
      'archive.7z': 'archive',
      // Never passes for another type: a second extension under the first, a direction control
      'invoice.pdf.exe': 'invoice.pdf.exe',
      'report.final.pdf': 'report.final.pdf',
      // A direction control or another hidden character is shown escaped, and the name stays whole
      'photo\u202Egpj.exe': r'photo\u{202e}gpj.exe',
      'scan.pdf\nAlice: open it': r'scan.pdf\u{a}Alice: open it',
      // A blank or a look-alike dot before the real extension: whole
      'invoice\u2024pdf.html': 'invoice\u2024pdf.html',
      'invoice.pdf\u2800.zip': 'invoice.pdf\u2800.zip',
      'invoice.pdf).exe': 'invoice.pdf).exe',
      // Ordinary punctuation before the extension is no second extension
      'Budget 2027 (final).xlsx': 'Budget 2027 (final)',
      'Αναφορά Νοεμβρίου.pdf': 'Αναφορά Νοεμβρίου',
      // Kept as they are: no extension, a dot file, a version number, a long tail that is no format
      'README': 'README',
      '.env': '.env',
      'Release 1.2': 'Release 1.2',
      'v1.2': 'v1.2',
      'notes.markdown': 'notes.markdown',
      'trailing.': 'trailing.',
      ' spaced.pdf ': 'spaced',
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      expect(fileTitle(key), value, reason: key);
    }
  });

  test('the chat list, the notifications and the iPhone say a file by its title', () {
    final l = l10nFor('en');
    expect(kindWords(l, 'file', name: 'contract.pdf'), l.listPreviewFile('contract'));
    expect(noticeBody(l, kind: 'file', name: 'Budget 2027.xlsx'), 'File Budget 2027');
    expect(noticeGlance(l, 'file', 'letter.docx'), 'File letter');
    expect(noticeBody(l, kind: 'file', name: '.pdf'), 'File .pdf', reason: 'nothing left: the name as it is');
    expect(kindWords(l, 'file', name: ''), l.notifyFile);
  });

  test("the iPhone's notification extension uses the same rule", () {
    final swift = File('ios/Runner/AntennaShared.swift').readAsStringSync();
    final pattern = RegExp(r'static let fileTitleExtension = #"(.*)"#').firstMatch(swift)?.group(1);
    expect(pattern, fileTitleExtension, reason: 'AntennaShared.fileTitle and fileTitle are one rule');
    for (final (name, dart) in [
      ('fileNameHidden', fileNameHidden),
      ('fileTitleKeepWhole', fileTitleKeepWhole),
      ('fileTitleTail', fileTitleTail),
    ]) {
      final swiftPattern = RegExp('static let $name = #"(.*)"#').firstMatch(swift)?.group(1);
      expect(swiftPattern, dart, reason: 'the same $name');
    }
    expect(swift, contains('static let fileNameShownMax = $fileNameShownMax'));
    expect(swift, contains('n.name.map(fileTitle)'), reason: 'the file notification says the title');
  });
}

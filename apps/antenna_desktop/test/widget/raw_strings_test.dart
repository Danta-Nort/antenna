// SPDX-License-Identifier: AGPL-3.0-only
// Raw codes never reach a person's screen (D-165, as built 2026-12-01): a photo from a contact showed
// `sandbox_unavailable`, `application/octet-stream` and "--force and the password" on the phone. Here:
// (a) every language's file and error strings carry no error code, command-line flag, CLI or command hint, and the
//     English file strings no password hint, apart from two strings only a computer shows;
// (b) the mapping from the daemon's codes to words (the check's findings, refusals, errors) never returns the code or
//     the daemon's English detail;
// (c) on a phone, the card of the very file from the report shows none of it: no code, no flag, no octet-stream, no
//     stage strip, no "check isolation" line. A computer keeps the code under the words.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/messages.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/files/file_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

/// The strings a phone shows about files and errors.
final _phoneKeys = RegExp(r'^(files|err|media|camera|photo|video|image|album)');

/// Shown only on a computer, each with the reason: the phone shows `filesPhoneDecideNote` instead.
const _computerOnly = {
  'filesHeldKeepNote': 'a computer asks for the password to keep a held file',
  'filesForceOnly': 'a computer asks for the password to accept an unchecked file',
};

/// What a person must never read: a code (`sandbox_unavailable`), a flag (`--force`), the CLI or a command.
final _code = RegExp(r'\b[a-z0-9]+_[a-z0-9_]+\b');
final _flag = RegExp(r'(?<![\w-])--[a-z]');
final _cli = RegExp(r'\bCLI\b|\bantenna [a-z]+');
final _password = RegExp(r'\bpassword\b', caseSensitive: false);

/// The offending tokens in [text] (placeholders `{name}` removed first), or an empty list.
List<String> rawTokens(String text, {bool password = false}) {
  final s = text.replaceAll(RegExp(r'\{[^{}]*\}'), '');
  return [
    for (final re in [_code, _flag, _cli, if (password) _password]) ...re.allMatches(s).map((m) => m.group(0)!),
  ];
}

const _wife = FileFinding(
  code: 'sandbox_unavailable',
  severity: 'threat',
  detail: 'this device cannot start an isolated check, so the file was NOT checked: files are checked here only from '
      'contacts at trust level 3 and above; the owner may accept it only with --force and the password',
);

void main() {
  test('the scan itself catches every kind of raw token (its negative control)', () {
    expect(rawTokens('sandbox_unavailable'), isNotEmpty);
    expect(rawTokens('accept it only with --force'), isNotEmpty);
    expect(rawTokens('via the antenna CLI'), isNotEmpty);
    expect(rawTokens('run antenna files accept'), isNotEmpty);
    expect(rawTokens('with the password', password: true), isNotEmpty);
    expect(rawTokens('The check noted something about this file — {name}.', password: true), isEmpty);
  });

  test('every language: file and error strings carry no codes, flags or commands', () {
    final arbs = Directory('lib/l10n').listSync().whereType<File>().where((f) => f.path.endsWith('.arb')).toList();
    expect(arbs.length, 14, reason: 'all 14 languages');
    for (final f in arbs) {
      final english = f.path.endsWith('app_en.arb');
      final arb = json.decode(f.readAsStringSync()) as Map<String, Object?>;
      var scanned = 0;
      for (final MapEntry(:key, :value) in arb.entries) {
        if (key.startsWith('@') || value is! String || !_phoneKeys.hasMatch(key)) continue;
        if (_computerOnly.containsKey(key)) continue;
        scanned++;
        expect(
          rawTokens(value, password: english && key.startsWith('files')),
          isEmpty,
          reason: '${f.path} $key: "$value"',
        );
      }
      expect(scanned, greaterThan(200), reason: f.path);
    }
  });

  test('what a phone shows about a file it keeps or a program says "device", never "computer"', () {
    final en = json.decode(File('lib/l10n/app_en.arb').readAsStringSync()) as Map<String, Object?>;
    for (final k in ['filesPreviewNone', 'filesHeldExecutable', 'filesHeldExecutableNoMime', 'filesFindingUnchecked']) {
      expect(en[k]! as String, isNot(contains('computer')), reason: k);
    }
  });

  test('the codes-to-words mappings never return a code or the daemon\'s detail', () {
    for (final code in ['en', 'ru', 'de', 'ja']) {
      final l = l10nFor(code);
      final findings = [
        _wife,
        for (final c in [
          'worker_crashed',
          'check_input',
          'timeout',
          'corrupt',
          'hash_mismatch',
          'malformed_media',
          'media_unverified',
          'disguised_executable',
          'secret:private_key',
          'some_future_code',
        ])
          for (final sev in ['threat', 'warn', 'info']) FileFinding(code: c, severity: sev, detail: 'use --force'),
      ];
      final words = <String>[
        for (final x in findings) findingText(l, x),
        for (final r in ['level_forbids_files', 'file_quota_exceeded', 'bad_manifest', 'sandbox_unavailable', null])
          refusedLabel(l, r),
        describeError(l, XControlException('sandbox_unavailable', _wife.detail)),
        describeError(l, XControlException('some_future_code', 'run antenna files accept --force')),
        describeFileError(l, XControlException('sandbox_unavailable', _wife.detail)),
        describeFileError(l, null),
      ];
      for (final w in words) {
        expect(rawTokens(w, password: code == 'en'), isEmpty, reason: '$code: "$w"');
        expect(w, isNot(contains('NOT checked')), reason: 'never the daemon\'s English detail');
      }
    }
    // The finding that stopped that photo, in words
    expect(findingText(l10nFor('en'), _wife), "This device couldn't check this file, so it wasn't opened.");
  });

  Future<AppModel> model(FakeDaemon d, {required bool phone}) async {
    final m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher(),
    )..phone = phone;
    await m.connect();
    return m;
  }

  // The record of the photo in the report, as the phone had it: checked, the check refused, octet-stream.
  final report = FileInfo(
    id: 'ab' * 16,
    contact: ryan.label,
    linkId: ryan.linkId,
    direction: 'in',
    name: 'IMG_3379.heic',
    size: 1363148,
    blake3: 'cd' * 32,
    state: 'checked',
    createdMs: fixedNow.millisecondsSinceEpoch,
    senderMime: 'image/heic',
    verdict: 'failed',
    mime: 'application/octet-stream',
    findings: const [_wife],
    sandbox: 'in-process (phone): pictures, photos and videos only, no process isolation',
  );

  Future<List<String>> shownTexts(WidgetTester t, AppModel m) async {
    t.view.physicalSize = const Size(430, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      AppScope(
        model: m,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SingleChildScrollView(child: FileCard(report, compact: true))),
        ),
      ),
    );
    await t.pump();
    return [for (final w in t.widgetList<RichText>(find.byType(RichText))) w.text.toPlainText()];
  }

  testWidgets('on a phone, the card of the photo from the report shows no code, flag, type or password', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await model(d, phone: true);
    final texts = await shownTexts(t, m);
    final all = texts.join('\n');
    expect(all, contains("This device couldn't check this file, so it wasn't opened."));
    for (final s in texts) {
      // The file's own name is the contact's data, shown as it is
      final shown = s.replaceAll(report.name, '');
      expect(rawTokens(shown, password: true), isEmpty, reason: '"$s"');
    }
    expect(all, isNot(contains('octet-stream')), reason: 'a check that did not run names no type');
    expect(all, isNot(contains('isolation')), reason: 'no "check isolation" line');
    expect(all, isNot(contains('Download')), reason: 'no stage strip');
  });

  testWidgets('on a computer the same card keeps the code and the detail under the words', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await model(d, phone: false);
    final all = (await shownTexts(t, m)).join('\n');
    expect(all, contains("This device couldn't check this file, so it wasn't opened."));
    expect(all, contains('sandbox_unavailable'));
  });
}

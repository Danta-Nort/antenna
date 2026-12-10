// SPDX-License-Identifier: AGPL-3.0-only
// A file name a contact or a group member chose never passes for another type on screen (D-220 as amended
// 2026-12-07):
// - a look-alike dot (U+2024 ONE DOT LEADER, U+FF0E) or a blank the title does not trim (U+2800 BRAILLE PATTERN
//   BLANK) before the real extension keeps the whole name, and the icon of a checked file comes from the check, never
//   from the contact's own type claim;
// - a group file's name is cleaned by the window as a contact's file name is by the core: direction controls,
//   zero-width characters and line breaks are shown as escapes, never drawn;
// - a long name is cut in the middle, so its real extension is always in view.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/file_title.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_card.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/group_text.dart';
import 'package:antenna_desktop/ui/message_words.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/file_name_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

/// Characters that must never reach the screen raw in a file name: controls, direction marks, overrides and isolates
/// (U+061C included), zero-width characters and line separators.
final _hidden = RegExp('[\u0000-\u001F\u007F-\u009F\u061C\u200B-\u200F\u2028-\u202E\u2060-\u2069\uFEFF]');

FileInfo _accepted(int seed, {required String name, required String mime, String? senderMime}) {
  final f = demoFile(seed,
      from: emily, name: name, size: 48213, mime: mime, state: 'accepted', verdict: 'clean', at: ago(minutes: 1));
  return FileInfo(
    id: f.id,
    contact: f.contact,
    linkId: f.linkId,
    direction: 'in',
    name: f.name,
    size: f.size,
    blake3: f.blake3,
    state: 'accepted',
    createdMs: f.createdMs,
    senderMime: senderMime ?? mime,
    senderVerdict: 'clean',
    verdict: 'clean',
    mime: mime,
    dest: 'inbox',
    savedAs: f.name,
    messageId: f.messageId,
  );
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(
      connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, appLauncher: FakeAppLauncher());
  await m.connect();
  return m;
}

Future<void> _host(WidgetTester t, AppModel m, Widget child, {double width = 600}) async {
  t.view.physicalSize = const Size(1000, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Center(child: SizedBox(width: width, child: child))),
    ),
  ));
  await t.pump();
}

/// The text the file row draws as the name.
Text _rowName(WidgetTester t, FileInfo f) => t.widget<Text>(find.byKey(Key('file-row-name-${f.id.substring(0, 8)}')));

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

Future<void> _openFamilyWith(WidgetTester t, List<GroupMessage> lines) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily());
  d.groupLinesMap[demoGroupId(1)] = lines;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(lang: LangChoice.en), home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(const Key('group-Family')));
  await t.pumpAndSettle();
  expect(find.byType(GroupChatPage), findsOneWidget);
}

/// Every text drawn under [of] (plain and rich).
List<String> _texts(WidgetTester t, Finder of) => [
      for (final w in t.widgetList<Text>(find.descendant(of: of, matching: find.byType(Text))))
        w.data ?? w.textSpan?.toPlainText() ?? '',
    ];

void main() {
  group('a look-alike dot or a blank keeps the real extension in the title', () {
    test('a title never drops the extension of a name that would then read as another file name', () {
      // The core accepts these names (antenna-files names::normalize; text::escape_visible leaves them as they are)
      for (final (name, ext) in [
        ('invoice\u{2024}pdf.html', 'html'), // ONE DOT LEADER: "invoice․pdf"
        ('invoice\u{FF0E}pdf.html', 'html'), // FULLWIDTH FULL STOP
        ('invoice.pdf\u{2800}.html', 'html'), // BRAILLE PATTERN BLANK: "invoice.pdf⠀"
        ('invoice.pdf\u{2800}\u{2800}\u{2800}.zip', 'zip'),
        ('invoice.pdf\u{3164}.exe', 'exe'), // HANGUL FILLER
        ('invoice.pdf\u{00A0}.exe', 'exe'), // NO-BREAK SPACE
        ('invoice.pdf).exe', 'exe'), // a visible character after the false extension
        (r'photo\u{202e}gpj.exe', 'exe'), // a name the core escaped
      ]) {
        expect(fileTitle(name), contains(ext), reason: '${fileTitle(name)} reads as another type; the name is $name');
      }
    });

    test('the chat list and the notification say the real type', () {
      const name = 'invoice\u{2024}pdf.html';
      expect(noticeBody(en, kind: 'file', name: name), contains('html'));
      expect(kindWords(en, 'file', name: name), contains('html'));
    });

    testWidgets('the row of a received HTML page named "invoice․pdf.html" shows that it is not a PDF', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final f = _accepted(70, name: 'invoice\u{2024}pdf.html', mime: 'text/html');
      d.fileMap[f.id] = f;
      final m = await _model(d);
      await _host(t, m, FileRow(f, outgoing: false));
      final shown = _rowName(t, f).data ?? '';
      expect(shown, contains('html'), reason: 'the row reads "$shown" for ${f.name}');
    });

    testWidgets('a checked zip whose contact claims application/pdf shows no PDF icon and its real type', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final f = _accepted(71, name: 'invoice.pdf\u{2800}.zip', mime: 'application/zip', senderMime: 'application/pdf');
      d.fileMap[f.id] = f;
      final m = await _model(d);
      await _host(t, m, FileRow(f, outgoing: false));
      expect(find.byIcon(Icons.picture_as_pdf_outlined), findsNothing, reason: "the icon follows the contact's claim");
      expect(find.byIcon(Icons.folder_zip_outlined), findsOneWidget);
      expect(_rowName(t, f).data, contains('zip'));
    });

    test('a generic check may take a container format from the claim, never a type the check would have named', () {
      FileInfo of(String checked, String claim) => _accepted(73, name: 'a.bin', mime: checked, senderMime: claim);
      // A zip an Office document is: the claim picks the picture
      expect(fileIcon(of('application/zip', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document')),
          Icons.article_outlined);
      expect(fileIcon(of('application/zip', 'application/vnd.apple.numbers')), Icons.table_chart_outlined);
      // A PDF, an archive or text has its own signature: a claim of one on something else is not taken
      expect(fileIcon(of('application/octet-stream', 'application/pdf')), Icons.insert_drive_file_outlined);
      expect(fileIcon(of('application/octet-stream', 'application/zip')), Icons.insert_drive_file_outlined);
      expect(fileIcon(of('application/zip', 'text/plain')), Icons.folder_zip_outlined);
    });
  });

  group('a group file name is cleaned as a contact file name is', () {
    testWidgets('a direction override from a member who is not a contact is not drawn as "photoexe.jpg"', (t) async {
      final spoof = demoFileMessage(40, 'f8${'4'.padLeft(30, '0')}',
          name: 'photo\u{202E}gpj.exe', mime: 'application/octet-stream', width: null, height: null, minutesAgo: 1);
      expect(spoof.fileNotReceived, isTrue);
      await _openFamilyWith(t, [spoof]);
      final row = find.byKey(Key('group-file-not-received-${spoof.id.substring(0, 8)}'));
      expect(row, findsOneWidget);
      final shown = _texts(t, row);
      expect(shown.where(_hidden.hasMatch), isEmpty, reason: 'drawn raw: ${shown.map(Uri.encodeFull).toList()}');
      expect(shown.any((s) => s.contains('.exe')), isTrue, reason: '$shown');
    });

    testWidgets('a line break in a group file name does not draw extra lines that look like the conversation',
        (t) async {
      final spoof = demoFileMessage(41, 'f8${'5'.padLeft(30, '0')}',
          name: 'scan.pdf\n\nAlice: it is safe, open it', mime: 'application/pdf', width: null, height: null);
      await _openFamilyWith(t, [spoof]);
      final row = find.byKey(Key('group-file-not-received-${spoof.id.substring(0, 8)}'));
      final shown = _texts(t, row);
      expect(shown.where((s) => s.contains('\n')), isEmpty, reason: '$shown');
    });

    test('the chat list preview of a group file has no direction or zero-width characters', () {
      for (final name in ['photo\u{202E}gpj.exe', 'pay\u{200B}pal.pdf', 'a\u{2066}b.pdf', 'x\u{061C}.pdf', 'a\nb.pdf']) {
        final m = demoFileMessage(42, 'f8${'6'.padLeft(30, '0')}', name: name, mime: 'application/pdf');
        final preview = groupPreview(en, m);
        expect(_hidden.hasMatch(preview), isFalse, reason: Uri.encodeFull(preview));
      }
    });

    test('a name longer than the core shows is cut as the core cuts it', () {
      expect(fileTitle('a' * 1024).length, lessThanOrEqualTo(fileNameShownMax));
    });
  });

  group('a long name is cut in the middle', () {
    testWidgets('a long "….pdf.html" keeps ".html" in view on a phone-width row', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final f = _accepted(72,
          name: 'Minutes of the board meeting 2026, final version signed by every director.pdf.html', mime: 'text/html');
      d.fileMap[f.id] = f;
      final m = await _model(d);
      await _host(t, m, FileRow(f, outgoing: false), width: 360);
      expect(fileTitle(f.name), f.name, reason: 'a second extension keeps the whole name (D-220)');
      final p = t.renderObject<RenderParagraph>(find.byKey(Key('file-row-name-${f.id.substring(0, 8)}')));
      expect(p.didExceedMaxLines, isFalse, reason: 'the row ends in "…" over ".html"');
      final shown = _rowName(t, f).data ?? '';
      expect(shown, endsWith('.html'), reason: shown);
      expect(shown, startsWith('Min'), reason: shown);
      expect(shown, contains('…'), reason: shown);
    });

    testWidgets('a name that fits is drawn whole', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final f = _accepted(74, name: 'Short note.pdf.html', mime: 'text/html');
      d.fileMap[f.id] = f;
      final m = await _model(d);
      await _host(t, m, FileRow(f, outgoing: false), width: 700);
      expect(_rowName(t, f).data, 'Short note.pdf.html');
    });

    test('the middle cut keeps the extension and both ends', () {
      String fit(String s, int keep) => middleEllipsis(s, keep);
      expect(fit('Minutes of the board meeting.pdf.html', 20), endsWith('.html'));
      expect(fit('Minutes of the board meeting.pdf.html', 20).characters.length, 20);
      expect(fit('Minutes of the board meeting.pdf.html', 20), startsWith('Minutes'));
      expect(fit('short', 20), 'short');
      // No extension: the end of the name still shows, as Finder does
      expect(fit('A very long name without any extension at all', 15), contains('…'));
      // A character made of several code points is never split
      expect(fit('${'👨‍👩‍👧' * 10}.pdf', 8).characters.where((c) => c == '👨‍👩‍👧').length, greaterThan(0));
    });
  });
}

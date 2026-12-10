// SPDX-License-Identifier: AGPL-3.0-only
// A person's file on a phone (D-165 as built, 2026-12-02): the node saves it without an accept even though the phone
// cannot check it, and the app never opens it. Its bubble is a plain file (name, size, type icon) with no "not
// checked" verdict or check findings, and a tap opens the saved file in Quick Look (the OS's own sandboxed viewer), or
// the share sheet where Quick Look cannot show the type; never in the app.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import 'camera_media_test.dart' show FakeMediaShow;

final en = l10nFor('en');

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('antenna-phone-files-'));
  tearDown(() {
    MediaShow.instance = null;
    dir.deleteSync(recursive: true);
  });

  testWidgets('a person\'s saved PDF: a plain file, no "not checked", a tap opens Quick Look', (t) async {
    final path = '${dir.path}/contract.pdf';
    File(path).writeAsStringSync('%PDF-1.7');
    final from = ryan.copyWith(closeness: 'normal');
    final f = FileInfo(
      id: hex(0xF11E, 32),
      contact: from.label,
      linkId: from.linkId,
      direction: 'in',
      name: 'contract.pdf',
      size: 48213,
      blake3: hex(0xB3B3),
      senderMime: 'application/pdf',
      state: 'accepted',
      createdMs: ms(ago(minutes: 2)),
      verdict: 'failed',
      mime: 'application/octet-stream',
      findings: const [FileFinding(code: 'sandbox_unavailable', severity: 'threat', detail: 'not checked here')],
      dest: 'inbox',
      savedPath: path,
      messageId: hex(0xF11E + 7),
    );
    final d = FakeDaemon(
        contacts: [for (final c in demoContacts()) c.linkId == ryan.linkId ? from : c], history: demoHistory());
    d.fileMap[f.id] = f;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = true;
    await m.connect();
    final os = FakeMediaShow(phone: true)..dir = dir;
    MediaShow.instance = os;
    t.view.physicalSize = const Size(430, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: FileRow(f, outgoing: false)),
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
    final texts = [for (final w in t.widgetList<RichText>(find.byType(RichText))) w.text.toPlainText()].join('\n');
    // Its title, not its format (D-220)
    expect(texts, contains('contract'));
    expect(texts, isNot(contains('contract.pdf')));
    expect(texts, isNot(contains(en.filesVerdictFailed)), reason: 'no "not checked" noise');
    expect(texts, isNot(contains('sandbox_unavailable')));
    expect(texts, isNot(contains('octet-stream')));
    expect(find.text(en.filesReject), findsNothing, reason: 'nothing to decide');
    await t.tap(find.textContaining('contract').first);
    await t.pump(const Duration(milliseconds: 300));
    expect(os.previewed, [path], reason: 'Quick Look, the system\'s own viewer, never the app, opens it');
    expect(os.shared, isEmpty);
    // A type Quick Look cannot show: the share sheet's "Open in…"
    os.canPreview = false;
    await t.tap(find.textContaining('contract').first);
    await t.pump(const Duration(milliseconds: 300));
    expect(os.shared, [path]);
  });
}

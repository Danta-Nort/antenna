// SPDX-License-Identifier: AGPL-3.0-only
// A file from a contact kept at Limited waits for the owner's tap (D-174, CONTROL §42, fake daemon): its row says it is
// not downloaded and offers Download, which sends `file_fetch`, after which the usual download state takes over; a file
// that downloads by itself has no Download; an error is said once; on the phone Download is a primary button at the
// phone's primary height.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/theme/phone_scale.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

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

/// [f] as the daemon reports a file that waits for the owner's tap.
FileInfo _waiting(FileInfo f) => FileInfo.fromJson({
      'id': f.id,
      'contact': f.contact,
      'link_id': f.linkId,
      'direction': 'in',
      'name': f.name,
      'size': f.size,
      'blake3': f.blake3,
      'sender_mime': f.senderMime,
      'sender_verdict': f.senderVerdict,
      'state': 'offered',
      'message_id': f.messageId,
      'created_ms': f.createdMs,
      'fetch_on_tap': true,
    });

final _lake =
    _waiting(demoFile(80, from: jordan, name: 'lake.pdf', size: 245760, mime: 'application/pdf', state: 'offered',
        at: ago(minutes: 2)));

FakeDaemon _demo() {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  addDemoFiles(d);
  d.fileMap[_lake.id] = _lake;
  d.historyMap[jordan.linkId] = [...d.historyMap[jordan.linkId]!, fileMsg(90, _lake, ago(minutes: 2))];
  return d;
}

Future<AppModel> _model(FakeDaemon d, {bool phone = false}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  if (!phone) await m.select(jordan.linkId);
  return m;
}

Future<void> _app(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(1440, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 400));
}

String _k(FileInfo f) => f.id.substring(0, 8);

void main() {
  test('fetch_on_tap parses, is false when absent, and survives a state copy', () {
    expect(_lake.fetchOnTap, isTrue);
    expect(_lake.waitsForTap, isTrue);
    expect(downloadingLog.fetchOnTap, isFalse);
    expect(downloadingLog.waitsForTap, isFalse);
    expect(_lake.withState('withdrawn').waitsForTap, isFalse, reason: 'only an offered file waits');
    expect(_lake.withState('offered').fetchOnTap, isTrue);
  });

  testWidgets('a waiting file shows Not downloaded and Download; the tap sends file_fetch and the download follows',
      (t) async {
    final d = _demo();
    final m = await _model(d);
    await _app(t, m);
    final fetch = find.byKey(Key('file-fetch-${_k(_lake)}'));
    expect(fetch, findsOneWidget);
    expect(find.byKey(Key('file-row-${_k(_lake)}')), findsOneWidget, reason: 'a row, not a picture or a placeholder');
    expect(find.text(en.filesRowNotDownloaded), findsOneWidget);
    expect(find.descendant(of: fetch, matching: find.text(en.filesDownload)), findsOneWidget);
    expect(t.widget(fetch), isA<FilledButton>(), reason: 'the primary action');
    // The file that downloads by itself has no Download
    expect(find.byKey(Key('file-fetch-${_k(downloadingLog)}')), findsNothing);

    await t.tap(fetch);
    await t.pump(const Duration(milliseconds: 300));
    expect(d.calls.where((c) => c == 'file_fetch'), hasLength(1));
    expect(m.files[_lake.id]!.fetchOnTap, isFalse);
    expect(m.files[_lake.id]!.state, 'offered');
    expect(fetch, findsNothing, reason: 'the button goes with the tap');
    expect(find.text(en.filesRowNotDownloaded), findsNothing);
    expect(find.byKey(Key('file-row-state-${_k(_lake)}')), findsOneWidget);
    expect(
        (t.widget(find.byKey(Key('file-row-state-${_k(_lake)}'))) as Text).data, en.filesRowDownloading);
  });

  testWidgets('a daemon error is said once and the file keeps waiting', (t) async {
    final d = _demo()..fetchSupported = false;
    final m = await _model(d);
    await _app(t, m);
    await t.tap(find.byKey(Key('file-fetch-${_k(_lake)}')));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.textContaining(en.filesNotDownloaded('').trim()), findsOneWidget);
    expect(m.files[_lake.id]!.waitsForTap, isTrue);
    expect(find.byKey(Key('file-fetch-${_k(_lake)}')), findsOneWidget);
  });

  testWidgets('on the phone Download is a primary button at the phone primary height', (t) async {
    final d = _demo();
    final m = await _model(d, phone: true);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(Key('contact-${jordan.label}')));
    await t.pumpAndSettle();
    final fetch = find.byKey(Key('file-fetch-${_k(_lake)}'));
    await t.ensureVisible(fetch);
    await t.pumpAndSettle();
    expect(t.getSize(fetch).height, phonePrimaryHeight);
    expect(t.widget(fetch), isA<FilledButton>());
    await t.tap(fetch);
    await t.pumpAndSettle();
    expect(d.calls, contains('file_fetch'));
  });
}

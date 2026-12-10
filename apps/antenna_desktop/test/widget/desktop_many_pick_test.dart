// SPDX-License-Identifier: AGPL-3.0-only
// A computer's paperclip takes several files in one pick of its file dialog (D-228): they wait in the composer in the
// order picked, one album's worth at most (`albumMax`, 100), and a larger pick says what was left out, as the phone's
// send review does. A chooser that takes one file at a time still attaches one.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// The computer's file dialog with several picked.
final class _Dialog implements ManyFileChooser {
  _Dialog(this.paths);
  final List<String> paths;
  @override
  Future<String?> pick(String confirm) async => paths.firstOrNull;
  @override
  Future<List<String>> pickMany(String confirm) async => paths;
}

final en = l10nFor('en');

void main() {
  late Directory dir;
  final stagingBefore = OutgoingStaging.instance;
  final chooserBefore = FileChooser.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-many-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    MediaManyPicker.instance = null;
  });
  tearDown(() {
    OutgoingStaging.instance = stagingBefore;
    FileChooser.instance = chooserBefore;
    dir.deleteSync(recursive: true);
  });

  List<String> files(int n) => [
        for (var i = 0; i < n; i++)
          (File('${dir.path}/picked/IMG_${3000 + i}.png')
                ..createSync(recursive: true)
                ..writeAsBytesSync(plainPng(40, 30)))
              .path,
      ];

  Future<AppModel> composer(WidgetTester t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    await m.select(emily.linkId);
    t.view.physicalSize = const Size(1200, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: ChatView(header: false))));
    await t.pump(const Duration(milliseconds: 300));
    return m;
  }

  Future<void> attach(WidgetTester t) async {
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('attach')));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    });
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  String nameOf(String p) => p.split('/').last;

  testWidgets('a computer: one pick of 45 files waits in the composer, in the order picked', (t) async {
    final picked = files(45);
    FileChooser.instance = _Dialog(picked);
    final m = await composer(t);
    await attach(t);
    expect(m.stagedOf(emily.linkId).map((a) => nameOf(a.file.path)), [for (final p in picked) nameOf(p)]);
    expect(find.text(en.reviewLimit(100)), findsNothing);
  });

  testWidgets('a computer: a pick of 101 keeps one album of 100 and says the rest was left out', (t) async {
    final picked = files(101);
    FileChooser.instance = _Dialog(picked);
    final m = await composer(t);
    await attach(t);
    expect(m.stagedOf(emily.linkId).map((a) => nameOf(a.file.path)), [for (final p in picked.take(100)) nameOf(p)]);
    expect(find.text(en.reviewLimit(100)), findsOneWidget);
  });
}

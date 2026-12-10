// SPDX-License-Identifier: AGPL-3.0-only
// "Your picture" on the phone (the owner, 2026-12-01: the dialog "looks like a browser version"): a tall sheet with
// Done top right, the three sets as one row of icon-only segments switching in place, the animals centred and large
// enough to tap, the line about a photo saying phone (and short), "Use my photo" opening the system's photo library;
// the first launch's choice uses the same sheet. The computer keeps its dialog (pictures_test.dart).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/pictures/picture_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final class _Platform implements PhonePlatform {
  _Platform([this.photo]);
  final String? photo;
  int picks = 0;
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async {
    picks++;
    return photo;
  }
}

/// A file browser that must not open on the phone.
final class _NoFiles implements PhotoChooser {
  int asked = 0;
  @override
  Future<String?> pick({required String label, required String confirm}) async {
    asked++;
    return null;
  }
}

Future<AppModel> _app(WidgetTester t, {_Platform? platform}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..pictureList = [const PictureEntry(drawn: 'set1/fox')];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(),
    home: PhoneHome(platform: platform ?? _Platform()),
    localizationsDelegates: phoneLocalizationsDelegatesFor(),
  ));
  await _settle(t);
  return m;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Finder _key(String k) => find.byKey(Key(k));

Finder _cells(String set) => find.byWidgetPredicate(
    (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('picture-cell-$set/'));

Future<void> _open(WidgetTester t) async {
  final ctx = t.element(_key('phone-add-contact'));
  unawaited(showPicturePicker(ctx));
  await _settle(t);
}

void main() {
  final en = phoneLocalizations(const Locale('en'));

  testWidgets('a sheet: Done top right, the sets one row of icons, the animals centred, phone words', (t) async {
    final m = await _app(t);
    await _open(t);
    expect(_key('picture-picker'), findsOneWidget);
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'a sheet, not a dialog');
    expect(find.byType(Dialog), findsNothing);
    // Done at the top right of the sheet
    final sheet = t.getRect(find.byType(BottomSheet));
    final done = t.getRect(_key('picture-done'));
    expect(done.right, greaterThan(sheet.right - 40));
    expect(done.top, lessThan(sheet.top + 40));
    expect(done.height, greaterThanOrEqualTo(44));
    // The text says phone, and is the short one
    expect(find.text(en.pictureAboutMine), findsOneWidget);
    expect(en.pictureAboutMine, isNot(contains('computer')));
    expect(en.pictureAboutMine, contains('phone'));
    // One row of three segments, icons only (the names are their tooltips and labels)
    final ys = {for (final s in ['set1', 'set2', 'set3']) t.getCenter(_key('picture-set-$s')).dy.round()};
    expect(ys, hasLength(1), reason: 'one row');
    for (final name in ['Soft', 'Modern', 'Playful']) {
      expect(find.text(name), findsNothing, reason: 'no words on the segments');
    }
    expect(t.getSize(_key('picture-sets')).height, greaterThanOrEqualTo(44));
    // The grid centred: the same room left and right of its rows, and every animal large enough to tap
    final grid = t.getRect(_key('picture-grid'));
    final cells = _cells('set1').evaluate().map((e) => t.getRect(find.byWidget(e.widget))).toList();
    final firstRow = cells.where((r) => (r.top - cells.first.top).abs() < 1);
    final left = firstRow.map((r) => r.left).reduce((a, b) => a < b ? a : b) - grid.left;
    final right = grid.right - firstRow.map((r) => r.right).reduce((a, b) => a > b ? a : b);
    expect((left - right).abs(), lessThan(1.5), reason: 'centred, no empty column on the right');
    final sheetMid = (sheet.left + sheet.right) / 2;
    expect(((grid.left + grid.right) / 2 - sheetMid).abs(), lessThan(1.5));
    expect(cells.first.width, greaterThanOrEqualTo(64));
    // A segment switches the set in place
    await t.tap(_key('picture-set-set2'));
    await _settle(t);
    expect(_cells('set2'), findsWidgets);
    expect(_cells('set1'), findsNothing);
    expect(_key('picture-picker'), findsOneWidget, reason: 'still the same sheet');
    // A tap applies at once; Done closes
    final d = (m.daemon as CoreGate).inner as FakeDaemon;
    await t.tap(_cells('set2').first);
    await _settle(t);
    expect(d.pictureSetCalls.single.drawn, startsWith('set2/'));
    await t.tap(_key('picture-done'));
    await _settle(t);
    expect(_key('picture-picker'), findsNothing);
  });

  /// Negative control (seen failing): `_choosePhoto` asking `PhotoChooser` on the phone (a file browser).
  testWidgets('"Use my photo" opens the system photo library, never a file browser; the crop has Back and Use photo',
      (t) async {
    final tmp = Directory.systemTemp.createTempSync('picture_phone_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final staging = OutgoingStaging.instance;
    OutgoingStaging.instance = OutgoingStaging('${tmp.path}/outgoing');
    addTearDown(() => OutgoingStaging.instance = staging);
    final src = File('${tmp.path}/IMG_0001.png');
    await t.runAsync(() async {
      final rec = ui.PictureRecorder();
      Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 600, 400), Paint()..color = Colors.teal);
      final img = await rec.endRecording().toImage(600, 400);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      src.writeAsBytesSync(Uint8List.sublistView(data!));
    });
    final platform = _Platform(src.path);
    final files = _NoFiles();
    final oldFiles = PhotoChooser.instance;
    final oldMedia = FileChooser.instance;
    PhotoChooser.instance = files;
    FileChooser.instance = PhoneMediaChooser(platform);
    addTearDown(() {
      PhotoChooser.instance = oldFiles;
      FileChooser.instance = oldMedia;
    });
    await _app(t, platform: platform);
    await _open(t);
    await t.ensureVisible(_key('picture-photo'));
    await t.runAsync(() async => t.tap(_key('picture-photo')));
    await t.runAsync(() async {
      for (var i = 0; i < 200 && _key('picture-crop-viewport').evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await t.pump();
      }
    });
    expect(platform.picks, 1, reason: 'the photo library');
    expect(files.asked, 0, reason: 'no file browser on the phone');
    expect(_key('picture-crop-viewport'), findsOneWidget);
    final sheet = t.getRect(find.byType(BottomSheet));
    expect(t.getRect(_key('picture-crop-back')).left, lessThan(sheet.left + 40), reason: 'Back top left');
    expect(t.getRect(_key('picture-crop-use')).right, greaterThan(sheet.right - 40), reason: 'Use photo top right');
    await t.tap(_key('picture-crop-back'));
    await _settle(t);
    expect(_key('picture-done'), findsOneWidget);
  });
}

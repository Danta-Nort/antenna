// SPDX-License-Identifier: AGPL-3.0-only
// The phone's send review (T-29): three photos picked for Emily, the first one shown large, the strip with the trash
// on it, crop and drawing, Add more, and a caption typed; light and dark (the review itself is dark in both, as the
// photo screens of every messenger are), and in Russian with the caption's hint.

part of 'scenarios.dart';

/// The pick: a square photo, a wide one and a document page, in that order (synthetic: no person in the demo data).
List<String> _reviewPick() => [
      File('test/goldens/assets/photo_square.jpg').absolute.path,
      File('test/goldens/assets/photo_wide.jpg').absolute.path,
      File('test/goldens/assets/preview_page.png').absolute.path,
    ];

final class _ShotPicker implements MediaManyPicker {
  _ShotPicker(this.paths);
  final List<String> paths;
  @override
  Future<List<String>> pickMany() async => paths;
}

Future<void> _reviewFrame(WidgetTester t, {bool dark = false}) async {
  final d = _demo();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await m.select(emily.linkId);
  MediaManyPicker.instance = _ShotPicker(_reviewPick());
  addTearDown(() => MediaManyPicker.instance = null);
  XColors.palette = XPalette.light;
  t.view.physicalSize = _phoneSize * shotDpr;
  t.view.devicePixelRatio = shotDpr;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
    model: m,
    appearance: dark ? Appearance(initial: ThemeChoice.dark) : null,
    home: const PhoneHome(platform: _phoneOf),
  ));
  await t.pump(const Duration(milliseconds: 400));
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await t.pumpAndSettle();
  await t.tap(find.byKey(const Key('attach')));
  await t.pump();
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
  await t.pumpAndSettle();
  expect(find.byKey(const Key('review')), findsOneWidget);
  // The large photo is read from its file and every picture decodes: started by frames on the fake clock, their file
  // and engine work goes on in real time, one step per turn (a `precacheImage` inside `runAsync` would wait forever
  // for a load a frame started)
  for (var i = 0; i < 16; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await t.pump(const Duration(milliseconds: 50));
  }
  // The English frames with a caption typed; the Russian one with the field's hint
  if (demoLang != 'ru') {
    await t.enterText(find.byKey(const Key('review-caption')), 'Our trip to the lake');
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
  }
}

void _defineSendScenarios() {
  _s('103_send_review', (t) async {
    const name = '103_send_review';
    await _reviewFrame(t);
    await _snap(t, name);
  });

  _s('103_send_review_dark', (t) async {
    const name = '103_send_review_dark';
    await _reviewFrame(t, dark: true);
    await _snap(t, name);
  });
}

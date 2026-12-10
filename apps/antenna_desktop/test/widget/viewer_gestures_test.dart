// SPDX-License-Identifier: AGPL-3.0-only
// The viewer's gestures as a phone's Photos does them (T-31): a quick flick sideways pages, a quick flick up or down
// closes, a slow drag past half the page pages and past the threshold closes, a slow short drag springs back, a second
// flick during the first one's animation pages again, a zoomed photo pans instead of paging, and the neighbours are
// decoded at screen size before a swipe brings them in. Each test drives real pointer events through the framework's
// recognizers (a PageView, a vertical drag, an InteractiveViewer), as a finger would.

import 'dart:typed_data';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/files/image_viewer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

/// A phone's screen, in physical pixels at a device pixel ratio of 1.
const _screen = Size(768, 1280);

void main() {
  late AppModel m;
  late List<Uint8List> bytes;
  late List<ViewerImage> images;

  setUp(() async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher(),
    )..phone = true;
    await m.connect();
    bytes = [for (var i = 0; i < 4; i++) plainPng(300, 200, rgb: 0x203040 + i * 0x101010)];
    images = [
      for (var i = 0; i < 4; i++)
        ViewerImage(id: 'photo-$i', name: 'IMG_400$i.png', load: (_) async => bytes[i]),
    ];
  });

  /// The viewer open on photo [index] of four, on a phone.
  Future<void> open(WidgetTester t, {int index = 0}) async {
    t.view.physicalSize = _screen;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              key: const Key('open'),
              onPressed: () => showImageViewer(context, images, initialIndex: index),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.byKey(const Key('open')));
    await frames(t);
    await decode(t);
    expect(find.byType(ImageViewer), findsOneWidget);
  }

  Finder viewer() => find.byKey(const Key('image-viewer-background'));
  bool showing(int page) => find.text(en.filesImageOf(page, 4)).evaluate().isNotEmpty;
  bool closed() => find.byType(ImageViewer).evaluate().isEmpty;

  /// A finger moving [by] slowly (ten steps, 100 ms apart), resting before it lets go: no fling velocity.
  Future<void> slowDrag(WidgetTester t, Offset by) async {
    var at = Duration.zero;
    final g = await t.startGesture(t.getCenter(viewer()));
    for (var i = 0; i < 10; i++) {
      at += const Duration(milliseconds: 100);
      await g.moveBy(by / 10, timeStamp: at);
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pump(const Duration(milliseconds: 200));
    await g.up(timeStamp: at + const Duration(milliseconds: 200));
  }

  /// A short fast flick: about 100 px at 1500 px/s, as a thumb does it.
  Future<void> flick(WidgetTester t, Offset by) => t.fling(viewer(), by, 1500);

  testWidgets('a short fast flick left pages to the next photo, right to the previous one', (t) async {
    await open(t, index: 1);
    expect(showing(2), isTrue);
    await flick(t, const Offset(-100, 0));
    await frames(t);
    expect(showing(3), isTrue, reason: 'a flick left: the next photo');
    await flick(t, const Offset(100, 0));
    await frames(t);
    expect(showing(2), isTrue, reason: 'a flick right: the previous photo');
    expect(closed(), isFalse);
  });

  // A thumb never moves straight: each pull drifts a few pixels sideways, as a real one does
  testWidgets('a short fast flick down closes the viewer', (t) async {
    await open(t, index: 1);
    await flick(t, const Offset(-6, 100));
    await frames(t);
    expect(closed(), isTrue, reason: 'a flick down closes, however short');
  });

  testWidgets('a short fast flick up closes the viewer', (t) async {
    await open(t, index: 1);
    await flick(t, const Offset(6, -100));
    await frames(t);
    expect(closed(), isTrue, reason: 'a flick up closes, however short');
  });

  testWidgets('a slow drag past half the page pages; a slow short drag springs back', (t) async {
    await open(t);
    await slowDrag(t, const Offset(-80, 0));
    await frames(t);
    expect(showing(1), isTrue, reason: 'a slow short drag springs back');
    await slowDrag(t, Offset(-_screen.width * 0.6, 0));
    await frames(t);
    expect(showing(2), isTrue, reason: 'a slow drag past half the page pages');
    await slowDrag(t, Offset(_screen.width * 0.6, 0));
    await frames(t);
    expect(showing(1), isTrue, reason: 'and back');
  });

  testWidgets('a slow drag down past the threshold closes; a slow short one springs back', (t) async {
    await open(t, index: 1);
    await slowDrag(t, const Offset(4, 60));
    await frames(t);
    expect(closed(), isFalse, reason: 'a slow short pull springs back');
    expect(t.widget<Transform>(find.byKey(const Key('image-viewer-drag'))).transform.getTranslation().y, 0,
        reason: 'all the way back');
    await slowDrag(t, const Offset(-8, -200));
    await frames(t);
    expect(closed(), isTrue, reason: 'a slow pull up past the threshold closes');
  });

  testWidgets('a second flick during the first one\'s animation pages again: two flicks, two pages', (t) async {
    await open(t);
    await flick(t, const Offset(-100, 0));
    // The first page animation is still running
    await t.pump(const Duration(milliseconds: 60));
    await flick(t, const Offset(-100, 0));
    await frames(t);
    expect(showing(3), isTrue, reason: 'the second flick is taken at once, never dropped');
  });

  testWidgets('a swipe down during the spring back is taken at once', (t) async {
    await open(t);
    await slowDrag(t, const Offset(0, 60));
    // Springing back now
    await t.pump(const Duration(milliseconds: 30));
    await flick(t, const Offset(0, 100));
    await frames(t);
    expect(closed(), isTrue);
  });

  testWidgets('zoomed in, a sideways drag pans and does not page; zoomed out, it pages again', (t) async {
    await open(t);
    final zoom = find.byKey(const Key('image-viewer-zoom'));
    Matrix4 matrix() => t.widget<InteractiveViewer>(zoom).transformationController!.value;
    final at = t.getCenter(viewer());
    Future<void> doubleTap() async {
      await t.tapAt(at);
      await t.pump(const Duration(milliseconds: 50));
      await t.tapAt(at);
      await frames(t);
    }

    await doubleTap();
    expect(matrix().getMaxScaleOnAxis(), greaterThan(1.5));
    final before = matrix().getTranslation().x;
    await slowDrag(t, const Offset(-200, 0));
    await frames(t);
    expect(showing(1), isTrue, reason: 'zoomed in: no paging');
    expect(matrix().getTranslation().x, lessThan(before - 50), reason: 'zoomed in: the photo pans');
    await flick(t, const Offset(0, 100));
    await frames(t);
    expect(closed(), isFalse, reason: 'zoomed in: a flick pans, it does not close');

    await doubleTap();
    expect(matrix().getMaxScaleOnAxis(), closeTo(1, 0.01));
    await flick(t, const Offset(-100, 0));
    await frames(t);
    expect(showing(2), isTrue, reason: 'back at the resting size: paging again');
  });

  testWidgets('a tap shows or hides the bars, as in Photos; it never closes the viewer on a phone', (t) async {
    await open(t);
    double bars() => t.widget<AnimatedOpacity>(
        find.ancestor(of: find.byKey(const Key('image-viewer-name')), matching: find.byType(AnimatedOpacity))).opacity;
    expect(bars(), 1);
    await t.tapAt(t.getCenter(viewer()));
    await frames(t);
    expect(bars(), 0, reason: 'a tap on the picture hides the bars');
    expect(closed(), isFalse);
    await t.tapAt(t.getBottomLeft(viewer()) + const Offset(8, -8));
    await frames(t);
    expect(bars(), 1, reason: 'a tap beside it shows them again');
    expect(closed(), isFalse);
  });

  testWidgets('opening photo i decodes i - 1 and i + 1 at screen size, never at full size', (t) async {
    await open(t, index: 1);
    ImageProvider fit(Uint8List b) => ResizeImage(MemoryImage(b),
        width: _screen.width.round(), height: _screen.height.round(), policy: ResizeImagePolicy.fit);
    // The image cache holds a provider under its key
    Future<bool> cached(ImageProvider p) async =>
        PaintingBinding.instance.imageCache.containsKey(await p.obtainKey(ImageConfiguration.empty));
    for (final i in [0, 1, 2]) {
      expect(await cached(fit(bytes[i])), isTrue, reason: 'photo $i is decoded at screen size, before any swipe');
      expect(await cached(MemoryImage(bytes[i])), isFalse, reason: 'photo $i is not decoded at full size');
    }
    expect(await cached(fit(bytes[3])), isFalse, reason: 'only the neighbours, not the whole album');
    // A page later the next neighbour is ready too
    await flick(t, const Offset(-100, 0));
    await frames(t);
    expect(await cached(fit(bytes[3])), isTrue);
  });
}

/// Pictures decode outside FakeAsync: a picture not decoded yet has no size to put a finger on.
Future<void> decode(WidgetTester t) async {
  for (var i = 0; i < 2; i++) {
    await t.pump();
    final shown = t.widgetList<Image>(find.byType(Image)).toList();
    await t.runAsync(() async {
      for (final img in shown) {
        await precacheImage(img.image, t.element(find.byWidget(img)));
      }
    });
  }
  await t.pump();
}

/// One second of frames: the route, a page's spring, a close, a spring back all finish well within it.
Future<void> frames(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

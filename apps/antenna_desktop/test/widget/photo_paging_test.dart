// SPDX-License-Identifier: AGPL-3.0-only
// Paging between photos never lets two photos meet or overlap (owner's report, 2026-12-04: swiping between photos,
// "they run into each other"). The class: every full-screen pager of photos (the viewer on a phone and a computer, the
// send review) shows, in the middle of a swipe, two pages whose painted pictures do not intersect and stand at least
// the gap of Photos and Telegram apart; a zoomed photo paints only inside its own page. What a picture paints is its
// box cut by every clip above it (the page's, the zoom's, the pager's viewport), as the engine paints it.

import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/send_review.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/files/image_viewer.dart';
import 'package:antenna_desktop/ui/files/photo_pager.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

/// A phone's screen at a device pixel ratio of 1, and a computer's window.
const _phone = Size(390, 844);
const _computer = Size(1200, 800);

/// The part of [e]'s box the engine paints: the box in global coordinates, cut by every clipping ancestor.
Rect painted(Element e) {
  final box = e.renderObject! as RenderBox;
  Rect global(RenderBox b) => MatrixUtils.transformRect(b.getTransformTo(null), Offset.zero & b.size);
  var r = global(box);
  for (var o = box.parent; o != null; o = o.parent) {
    final clips = o is RenderClipRect ||
        o is RenderClipRRect ||
        o is RenderClipPath ||
        (o is RenderViewportBase && o.clipBehavior != Clip.none);
    if (clips && o is RenderBox) r = r.intersect(global(o));
  }
  return r;
}

/// The painted rects of the pictures on screen whose keys start with [prefix], left to right.
List<Rect> shown(WidgetTester t, String prefix) {
  final screen = Offset.zero & (t.view.physicalSize / t.view.devicePixelRatio);
  return [
    for (final e in find.byWidgetPredicate((w) => w is Image && '${w.key}'.contains("'$prefix")).evaluate())
      painted(e).intersect(screen),
  ].where((r) => r.width > 0.5 && r.height > 0.5).toList()
    ..sort((a, b) => a.left.compareTo(b.left));
}

/// Two neighbours mid-swipe: both partly on screen, apart by the gap, never intersecting.
void apart(List<Rect> rects, String where) {
  expect(rects, hasLength(2), reason: '$where: mid-swipe two photos are on screen');
  final (a, b) = (rects[0], rects[1]);
  expect(a.overlaps(b), isFalse, reason: '$where: the two pages\' pictures never draw over each other');
  expect(b.left - a.right, greaterThanOrEqualTo(photoPageGap - 0.5),
      reason: '$where: a gap runs between two photos while paging, as in Photos (it was ${b.left - a.right})');
}

/// Decode the large photos on screen outside the fake clock (only those: a strip thumbnail loads on the fake clock).
Future<void> decode(WidgetTester t) async {
  for (var i = 0; i < 3; i++) {
    await t.pump();
    final images = t
        .widgetList<Image>(find.byWidgetPredicate((w) =>
            w is Image && (('${w.key}').contains("'image-viewer-image-") || ('${w.key}').contains("'review-photo-"))))
        .toList();
    await t.runAsync(() async {
      for (final img in images) {
        await precacheImage(img.image, t.element(find.byWidget(img)));
      }
    });
  }
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  late AppModel m;

  setUp(() async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher(),
    );
    await m.connect();
  });

  Future<void> host(WidgetTester t, Size screen, Widget Function(BuildContext) open) async {
    t.view.physicalSize = screen;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Builder(builder: open)),
      ),
    ));
    await t.tap(find.byKey(const Key('open')));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    await decode(t);
  }

  /// Photos as wide as the screen (a screenshot, a portrait photo on a phone): the case where two neighbours met.
  List<ViewerImage> wide(int n, Size screen) => [
        for (var i = 0; i < n; i++)
          ViewerImage(
              id: 'photo-$i',
              name: 'IMG_50$i.png',
              load: (_) async => plainPng(screen.width.round(), screen.height.round() ~/ 3, rgb: 0x305080 + i * 0x200000)),
      ];

  /// A finger dragging [dx] slowly and holding there.
  Future<TestGesture> drag(WidgetTester t, Offset from, double dx) async {
    final g = await t.startGesture(from);
    for (var i = 0; i < 10; i++) {
      await g.moveBy(Offset(dx / 10, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pump();
    return g;
  }

  for (final (where, screen, phone) in [('the viewer on a phone', _phone, true), ('the viewer on a computer', _computer, false)]) {
    testWidgets('$where: mid-swipe two photos stand apart by the gap and never overlap', (t) async {
      m.phone = phone;
      final images = wide(3, screen);
      await host(t, screen, (context) => TextButton(
            key: const Key('open'),
            onPressed: () => showImageViewer(context, images, initialIndex: 1),
            child: const Text('open'),
          ));
      expect(shown(t, 'image-viewer-image-'), hasLength(1), reason: 'at rest one photo, filling the width');
      for (final dx in [-screen.width / 2, screen.width / 2, -screen.width * 0.3]) {
        final g = await drag(t, screen.center(Offset.zero), dx);
        await decode(t);
        apart(shown(t, 'image-viewer-image-'), '$where, dragged $dx');
        await g.up();
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 50));
        }
      }
    });
  }

  // The owner's report on the viewer: the photos "ran into each other" over the chat. The background was 92 % black,
  // so the conversation showed through it and through the gap while paging. Solid at rest and mid-swipe; it fades
  // only while a pull closes the viewer.
  testWidgets('the viewer: the background is solid black at rest and while paging, and fades only on a pull',
      (t) async {
    m.phone = true;
    final images = wide(3, _phone);
    await host(t, _phone, (context) => TextButton(
          key: const Key('open'),
          onPressed: () => showImageViewer(context, images, initialIndex: 1),
          child: const Text('open'),
        ));
    double alpha() => t.widget<ColoredBox>(find.byKey(const Key('image-viewer-backdrop'))).color.a;
    expect(alpha(), 1.0, reason: 'at rest');
    final g = await drag(t, _phone.center(Offset.zero), -_phone.width / 2);
    expect(alpha(), 1.0, reason: 'mid-swipe');
    await g.up();
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    final pull = await t.startGesture(_phone.center(Offset.zero));
    for (var i = 0; i < 10; i++) {
      await pull.moveBy(const Offset(0, 12));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(alpha(), lessThan(1.0), reason: 'pulled down to close');
    await pull.up();
    await t.pumpAndSettle();
  });

  testWidgets('the viewer: a zoomed photo paints only inside its own page, and a drag pans it without paging',
      (t) async {
    m.phone = true;
    final images = wide(3, _phone);
    await host(t, _phone, (context) => TextButton(
          key: const Key('open'),
          onPressed: () => showImageViewer(context, images, initialIndex: 1),
          child: const Text('open'),
        ));
    final page = shown(t, 'image-viewer-image-').single;
    final at = _phone.center(Offset.zero);
    await t.tapAt(at);
    await t.pump(const Duration(milliseconds: 60));
    await t.tapAt(at);
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    await decode(t);
    expect(find.byKey(const Key('image-viewer-scale')), findsOneWidget, reason: 'zoomed in by the double tap');
    final g = await drag(t, at, -_phone.width * 0.6);
    await decode(t);
    final rects = shown(t, 'image-viewer-image-');
    expect(rects, hasLength(1), reason: 'zoomed in, a drag pans: no neighbour comes in');
    final r = rects.single;
    expect(r.left >= -0.5 && r.right <= _phone.width + 0.5, isTrue, reason: 'the zoomed photo stays inside its page');
    expect(page.width, greaterThan(0));
    await g.up();
    await t.pump(const Duration(milliseconds: 500));
  });

  testWidgets('the send review: mid-swipe two photos stand apart by the gap and never overlap', (t) async {
    m.phone = true;
    final dir = Directory.systemTemp.createTempSync('antenna-paging-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final paths = [
      for (var i = 0; i < 3; i++)
        (File('${dir.path}/IMG_00$i.png')..writeAsBytesSync(plainPng(390, 240, rgb: 0x305080 + i * 0x200000))).path,
    ];
    final review = SendReview(const NotesReview(), paths);
    await host(t, _phone, (context) => TextButton(
          key: const Key('open'),
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<bool>(builder: (_) => SendReviewPage(review))),
          child: const Text('open'),
        ));
    for (var i = 0; i < 5; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await decode(t);
    }
    final pages = t.getRect(find.byKey(const Key('review-pages')));
    for (final dx in [-_phone.width / 2, -_phone.width * 0.3]) {
      final g = await drag(t, pages.center, dx);
      // The neighbour is read from its file once it comes in: real time for the read, then its decode
      for (var i = 0; i < 20 && shown(t, 'review-photo-').length < 2; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await decode(t);
      }
      apart(shown(t, 'review-photo-'), 'the send review, dragged $dx');
      await g.up();
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
    }
  });
}

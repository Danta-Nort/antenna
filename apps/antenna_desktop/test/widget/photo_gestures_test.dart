// SPDX-License-Identifier: AGPL-3.0-only
// A conversation's photos as in Photos, Telegram and Signal (D-165, as built 2026-12-01), one test per gesture: a tap
// on the bubble opens the picture full screen (it flies from the bubble: both carry its hero tag); a drag down closes
// it back into the bubble, a short one springs back; a swipe sideways shows the conversation's next photo; a double tap
// zooms in and out; Forward has the daemon send the original file, as it is, to another chat (D-216). A long press
// outside a chat's row opens the photo's own menu; inside one it is the message's one menu (long_press_menu_test.dart).

import 'dart:io';

import 'package:antenna_desktop/host/image_actions.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/theme/tokens.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_menu.dart';
import 'package:antenna_desktop/ui/files/image_thumbnail.dart';
import 'package:antenna_desktop/ui/files/photo_thumb.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';
import 'chat_media_test.dart' show FakeImageActions;

final en = l10nFor('en');

/// Pictures decode outside FakeAsync; then let the route and the hero finish.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 3; i++) {
    await t.pump();
    final images = t.widgetList<Image>(find.byType(Image)).toList();
    await t.runAsync(() async {
      for (final img in images) {
        await precacheImage(img.image, t.element(find.byWidget(img)));
      }
    });
  }
  await t.pump(const Duration(milliseconds: 400));
  await t.pump(const Duration(milliseconds: 400));
}

void main() {
  late FakeDaemon d;
  late AppModel m;
  late FileInfo first;
  late FileInfo second;
  late Directory dir;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('antenna-gestures-');
    d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    FileInfo photo(int seed, String name) {
      final path = '${dir.path}/$name';
      File(path).writeAsBytesSync(plainPng(300, 200, rgb: 0x203040 + seed));
      final f = demoFile(
        seed,
        from: buildBot,
        name: name,
        size: 4096,
        mime: 'image/png',
        state: 'accepted',
        verdict: 'clean',
        dest: 'shared',
        savedPath: path,
        at: ago(minutes: 10 - seed),
      );
      d.fileMap[f.id] = f;
      d.previewMap[f.id] = FilePreview(
        kind: 'image',
        imagesPng: [plainPng(300, 200, rgb: 0x203040 + seed)],
      );
      return f;
    }

    first = photo(1, 'beach.png');
    second = photo(2, 'sunset.png');
    m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher(),
    )..phone = true;
    await m.connect();
  });
  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  /// The conversation on a phone-sized screen with its two photos.
  Future<void> chat(WidgetTester t) async {
    t.view.physicalSize = const Size(430, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final before = ImageActions.instance;
    ImageActions.instance = FakeImageActions();
    addTearDown(() => ImageActions.instance = before);
    final gallery = [first, second];
    await t.pumpWidget(
      AppScope(
        model: m,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ListView(
              children: [
                FileRow(first, outgoing: false, imageGallery: gallery),
                FileRow(second, outgoing: false, imageGallery: gallery),
              ],
            ),
          ),
        ),
      ),
    );
    await _settle(t);
  }

  Future<void> openFirst(WidgetTester t) async {
    await t.tap(find.byKey(Key('chat-picture-${first.id.substring(0, 8)}')));
    await _settle(t);
    expect(find.byType(ImageViewer), findsOneWidget);
  }

  Finder heroOf(FileInfo f) => find.byWidgetPredicate((w) => w is Hero && w.tag == pictureHeroTag(f.id));

  testWidgets('first open: the photo flies from its bubble to the whole page, not into a point (T-40)', (t) async {
    await chat(t);
    final bubble = t.getRect(heroOf(first));
    // The viewer's screen-size copy is not decoded yet (decodes finish only in runAsync): the first open on a phone
    await t.tap(find.byKey(Key('chat-picture-${first.id.substring(0, 8)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 1));
    final target = t.getSize(find.descendant(of: find.byType(ImageViewer), matching: heroOf(first)));
    expect(target.width, greaterThanOrEqualTo(400), reason: 'the flight lands on the page box, not on a 0x0 point');
    expect(target.height, greaterThanOrEqualTo(800));
    await t.pump(XMotion.fast * 0.5);
    final flight = find.byKey(const Key('image-viewer-flight'));
    expect(flight, findsOneWidget);
    expect(t.getSize(flight).width, greaterThan(bubble.width), reason: 'mid-flight the picture grows, never shrinks');
    expect(find.descendant(of: flight, matching: find.byType(PhotoThumb)), findsOneWidget,
        reason: "the bubble's picture, already decoded, flies while the viewer's copy decodes");
    await _settle(t);
    expect(find.byType(ImageViewer), findsOneWidget);
  });

  testWidgets('tap: the photo opens full screen, flying from its bubble', (t) async {
    await chat(t);
    expect(heroOf(first), findsOneWidget, reason: 'the bubble carries the hero');
    await openFirst(t);
    expect(find.byKey(Key('image-viewer-image-${first.id}')), findsOneWidget);
    expect(
      find.descendant(of: find.byType(ImageViewer), matching: heroOf(first)),
      findsOneWidget,
      reason: 'the viewer carries the same hero: the picture flies',
    );
  });

  testWidgets('drag down: the photo follows the finger and closes back into the bubble', (t) async {
    await chat(t);
    await openFirst(t);
    // A short pull springs back
    await t.drag(find.byKey(const Key('image-viewer-zoom')), const Offset(0, 60));
    await _settle(t);
    expect(find.byType(ImageViewer), findsOneWidget, reason: 'a short pull does not close');
    // Following the finger: halfway through a long pull the picture has moved with it
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('image-viewer-zoom'))));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(0, 25));
      await t.pump();
    }
    expect(
      t.widget<Transform>(find.byKey(const Key('image-viewer-drag'))).transform.getTranslation().y,
      greaterThan(150),
      reason: 'the photo follows the finger',
    );
    await g.up();
    await _settle(t);
    expect(find.byType(ImageViewer), findsNothing, reason: 'let go far enough: back into the bubble');
    expect(heroOf(first), findsOneWidget);
  });

  testWidgets('swipe sideways: the conversation\'s next photo', (t) async {
    await chat(t);
    await openFirst(t);
    await t.drag(find.byKey(const Key('image-viewer-zoom')), const Offset(-300, 0));
    await _settle(t);
    expect(find.byKey(Key('image-viewer-image-${second.id}')), findsOneWidget, reason: 'the next photo');
    expect(find.text(en.filesImageOf(2, 2)), findsOneWidget);
    // Past the last one nothing moves
    await t.drag(find.byKey(const Key('image-viewer-zoom')), const Offset(-300, 0));
    await _settle(t);
    expect(find.byKey(Key('image-viewer-image-${second.id}')), findsOneWidget);
    // And back
    await t.drag(find.byKey(const Key('image-viewer-zoom')), const Offset(300, 0));
    await _settle(t);
    expect(find.byKey(Key('image-viewer-image-${first.id}')), findsOneWidget);
  });

  testWidgets('double tap: zooms in where it lands, again: back to the whole photo', (t) async {
    await chat(t);
    await openFirst(t);
    double scale() => t
        .widget<InteractiveViewer>(find.byKey(const Key('image-viewer-zoom')))
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    final at = t.getCenter(find.byKey(const Key('image-viewer-zoom')));
    await t.tapAt(at);
    await t.pump(const Duration(milliseconds: 50));
    await t.tapAt(at);
    await _settle(t);
    expect(scale(), closeTo(2.5, 0.01));
    expect(find.byType(ImageViewer), findsOneWidget);
    await t.tapAt(at);
    await t.pump(const Duration(milliseconds: 50));
    await t.tapAt(at);
    await _settle(t);
    expect(scale(), closeTo(1, 0.01));
  });

  testWidgets('Forward sends the original file as it is to the chosen chat', (t) async {
    await chat(t);
    await openFirst(t);
    await t.tap(find.byKey(const Key('image-viewer-forward')));
    await _settle(t);
    expect(find.text(en.filesForwardTo), findsOneWidget);
    await t.tap(find.byKey(Key('forward-to-${emily.linkId.substring(0, 8)}')));
    await _settle(t);
    // The one Forward of every message (T-30, D-216): the daemon sends the original from its own copy, as it is
    final r = d.messageActionRequests.single as ForwardRequest;
    expect((r.contact, r.id, r.toContact), (buildBot.linkId, first.messageId, emily.linkId));
    expect(d.forwardedFiles.values.single.id, first.id, reason: 'the original file, never a re-encoded copy');
    expect(d.shared, isEmpty, reason: 'no copy of the picture from this window');
    expect(find.text(en.msgForwardedTo(emily.label)), findsWidgets);
  });

  testWidgets("a long press outside a chat's row opens the photo's own menu", (t) async {
    await chat(t);
    await t.longPress(find.byKey(Key('chat-picture-${first.id.substring(0, 8)}')));
    await _settle(t);
    expect(find.byType(PopupMenuItem<FileAction>), findsWidgets);
    expect(find.byKey(const Key('reaction-bar')), findsNothing, reason: 'no message here to react to');
    expect(fileActionsOf(m, first), contains(FileAction.forward));
  });
}

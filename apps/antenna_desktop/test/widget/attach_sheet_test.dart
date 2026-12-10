// SPDX-License-Identifier: AGPL-3.0-only
// The iPhone's "+" with the recent photos on top (D-219): the system's picker embedded in one line, which needs no
// photo library permission. The sheet shows the strip only where the phone has it (the iPhone app sets it at start),
// above All photos, Camera, File and Cancel; without it the sheet is as before. A tap on the strip closes the sheet and
// opens the chat's send review with that photo, like every pick (T-29); a tap whose copy failed says so. The iPhone's
// strip is a platform view (`antenna/photo_strip`) whose pick arrives over its channel, possibly after the sheet is
// gone. The way in for every chat type is a row of send_review_test.dart.

import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/photo_strip_picks.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:antenna_desktop/ui/phone/photo_strip.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

Finder _key(String k) => find.byKey(Key(k));

/// The recent photos: one button per photo, whose tap hands over what [arrives] says for it.
final class FakeStrip implements PhotoStrip {
  FakeStrip(this.photos, {this.arrives});

  final List<String> photos;

  /// What a tap on photo i hands over; the photo itself by default.
  final Future<List<String>> Function(int i)? arrives;

  @override
  Widget build(BuildContext context, {required void Function(Future<List<String>> paths) onPicking}) => Row(children: [
        for (final (i, p) in photos.indexed)
          TextButton(
            key: Key('strip-photo-$i'),
            onPressed: () => onPicking(arrives?.call(i) ?? Future.value([p])),
            child: Text('photo $i'),
          ),
      ]);
}

/// The system's full-screen picker.
final class _Picker implements MediaManyPicker {
  _Picker(this.paths);
  final List<String> paths;
  int picks = 0;
  @override
  Future<List<String>> pickMany() async {
    picks++;
    return paths;
  }
}

void main() {
  late Directory dir;
  late List<String> photos;
  late _Picker picker;
  final stagingBefore = OutgoingStaging.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-plus-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    photos = [
      for (final (i, (w, h)) in [(120, 90), (90, 120), (100, 100)].indexed)
        (File('${dir.path}/picked/IMG_00${i + 1}.png')..createSync(recursive: true)..writeAsBytesSync(plainPng(w, h)))
            .path,
    ];
    picker = _Picker(photos);
    MediaManyPicker.instance = picker;
    PhoneComposerExtras.camera = (context) async {};
    PhoneComposerExtras.file = (context) async {};
  });
  tearDown(() {
    MediaManyPicker.instance = null;
    OutgoingStaging.instance = stagingBefore;
    PhoneComposerExtras.camera = null;
    PhoneComposerExtras.file = null;
    PhoneComposerExtras.photoStrip = null;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> chat(WidgetTester t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..shareAsNode = true;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    await m.select(emily.linkId, chat: ThreadKey.person);
    m.showThread(emily.linkId, ThreadKey.person);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: ChatView(header: false))));
    await t.pump(const Duration(milliseconds: 300));
    return (m, d);
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pumpAndSettle();
  }

  Future<void> openPlus(WidgetTester t) async {
    await t.tap(_key('attach'));
    await t.pumpAndSettle();
  }

  List<String> reviewed(WidgetTester t) =>
      [for (final i in t.widget<SendReviewPage>(find.byType(SendReviewPage)).review.items) i.source];

  testWidgets('the recent photos sit at the top of "+", above All photos, Camera, File and Cancel', (t) async {
    PhoneComposerExtras.photoStrip = FakeStrip(photos);
    await chat(t);
    await openPlus(t);
    expect(_key('composer-plus-strip'), findsOneWidget);
    expect(find.descendant(of: _key('composer-plus-strip'), matching: _key('strip-photo-2')), findsOneWidget);
    expect(find.text(en.composerAllPhotos), findsOneWidget, reason: 'the whole library under the strip');
    expect(find.text(en.composerPhotos), findsNothing);
    final order = [
      for (final k in ['composer-plus-strip', 'composer-plus-photos', 'composer-plus-camera', 'composer-plus-file',
        'sheet-cancel'])
        t.getTopLeft(_key(k)).dy,
    ];
    expect(order, orderedEquals([...order]..sort()), reason: 'the strip first, Cancel last');
    expect(t.getSize(_key('composer-plus-strip')).height, greaterThanOrEqualTo(88), reason: 'thumbnails a thumb hits');
  });

  testWidgets('without the strip, "+" is the sheet it was', (t) async {
    await chat(t);
    await openPlus(t);
    expect(_key('composer-plus-strip'), findsNothing);
    expect(find.text(en.composerPhotos), findsOneWidget);
    expect(_key('composer-plus-camera'), findsOneWidget);
    expect(_key('composer-plus-file'), findsOneWidget);
  });

  testWidgets('a tap on a recent photo closes the sheet and opens the send review with it', (t) async {
    PhoneComposerExtras.photoStrip = FakeStrip(photos);
    final (m, d) = await chat(t);
    await openPlus(t);
    await t.tap(_key('strip-photo-1'));
    await settle(t);
    expect(_key('composer-plus-strip'), findsNothing, reason: 'the sheet closed');
    expect(reviewed(t), [photos[1]]);
    expect(picker.picks, 0, reason: 'the full-screen picker did not open');
    expect(d.shared, isEmpty, reason: 'nothing goes before Send');
    expect(m.stagedOf(emily.linkId), isEmpty);
  });

  testWidgets('All photos under the strip still opens the full-screen picker, several at once', (t) async {
    PhoneComposerExtras.photoStrip = FakeStrip(photos);
    await chat(t);
    await openPlus(t);
    await t.tap(_key('composer-plus-photos'));
    await settle(t);
    expect(picker.picks, 1);
    expect(reviewed(t), photos);
  });

  testWidgets('a tapped photo that could not be copied says so and opens nothing', (t) async {
    PhoneComposerExtras.photoStrip = FakeStrip(photos, arrives: (_) async => const []);
    await chat(t);
    await openPlus(t);
    await t.tap(_key('strip-photo-0'));
    await settle(t);
    expect(find.byType(SendReviewPage), findsNothing);
    expect(find.text(en.composerPhotoNotAdded), findsOneWidget);
  });

  group('the iPhone\'s strip', () {
    late List<Map<Object?, Object?>> created;

    setUp(() {
      created = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform_views, (c) async {
        if (c.method == 'create') created.add(c.arguments as Map<Object?, Object?>);
        return null;
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform_views, null));

    Future<void> fromNative(String method, Map<String, Object?> args) =>
        PhotoStripPicks.instance.handle(MethodCall(method, args));

    testWidgets('is the system picker\'s platform view, owning every touch on it, in the sheet\'s look', (t) async {
      PhoneComposerExtras.photoStrip = const IosPhotoStrip();
      await chat(t);
      await openPlus(t);
      final view = t.widget<UiKitView>(find.byType(UiKitView));
      expect(view.viewType, 'antenna/photo_strip');
      expect(view.gestureRecognizers!.single.constructor(), isA<EagerGestureRecognizer>(),
          reason: 'a sideways swipe is the picker\'s, not the sheet\'s');
      expect(created, hasLength(1));
      final params = const StandardMessageCodec()
          .decodeMessage(ByteData.sublistView(created.single['params']! as Uint8List)) as Map<Object?, Object?>;
      expect(params['dark'], isFalse, reason: 'the light theme');
    });

    testWidgets('its pick, announced at the tap and copied after, reaches the send review', (t) async {
      PhoneComposerExtras.photoStrip = const IosPhotoStrip();
      await chat(t);
      await openPlus(t);
      final id = created.single['id']! as int;
      await fromNative('picking', {'view': id});
      await t.pumpAndSettle();
      expect(find.byType(UiKitView), findsNothing, reason: 'the sheet closes at the tap');
      expect(find.byType(SendReviewPage), findsNothing, reason: 'the copy is still on its way');
      await fromNative('picked', {
        'view': id,
        'paths': [photos[2]],
      });
      await settle(t);
      expect(reviewed(t), [photos[2]]);
    });
  });

  group('PhotoStripPicks', () {
    test('a pick completes after its strip is gone, and only once', () async {
      final heard = <Future<List<String>>>[];
      PhotoStripPicks.instance.listen(901, heard.add);
      await PhotoStripPicks.instance.handle(const MethodCall('picking', {'view': 901}));
      PhotoStripPicks.instance.forget(901);
      await PhotoStripPicks.instance.handle(const MethodCall('picked', {
        'view': 901,
        'paths': ['/tmp/antenna-photos/a/IMG_0001.heic'],
      }));
      await PhotoStripPicks.instance.handle(const MethodCall('picked', {
        'view': 901,
        'paths': ['/tmp/antenna-photos/b/IMG_0002.heic'],
      }));
      expect(heard, hasLength(1));
      expect(await heard.single, ['/tmp/antenna-photos/a/IMG_0001.heic']);
    });

    test('a copy that never arrives frees the pick as nothing', () async {
      final before = PhotoStripPicks.timeout;
      PhotoStripPicks.timeout = const Duration(milliseconds: 20);
      addTearDown(() => PhotoStripPicks.timeout = before);
      final heard = <Future<List<String>>>[];
      PhotoStripPicks.instance.listen(902, heard.add);
      await PhotoStripPicks.instance.handle(const MethodCall('picking', {'view': 902}));
      PhotoStripPicks.instance.forget(902);
      expect(await heard.single, isEmpty);
    });
  });
}

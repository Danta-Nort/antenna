// SPDX-License-Identifier: AGPL-3.0-only
// A contact's camera photos and videos are first decoded out of the app's process (D-226): where the OS has a
// thumbnail service that runs in a process of its own (`OsThumbnails`: Quick Look's on the iPhone and the Mac), the
// bubble, the viewer, the gallery and a video's poster show only its pixels, and the original never reaches the
// in-process decoders (`MediaShow.photo` / `video`) by itself. The owner's own photos keep the in-process path; a
// failed thumbnail shows no picture rather than falling back to it. The OS here is a fake that records every call.

import 'dart:io';
import 'dart:typed_data';

import 'package:antenna_desktop/host/image_actions.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/circle_bubble.dart';
import 'package:antenna_desktop/ui/files/image_thumbnail.dart' show cameraPhotoInline;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';
import 'camera_media_test.dart' show FakeMediaShow;
import 'chat_media_test.dart' show FakeImageActions;

final en = l10nFor('en');

/// The thumbnail service as the test sets it up: records every file handed to it.
final class FakeThumbnails implements OsThumbnails {
  final asked = <(String, int)>[];
  bool fail = false;

  /// Refuses any size above this one, as an iPhone's thumbnail extension refused a 12-megapixel HEIC at 4096.
  int? refuseAbove;

  @override
  Future<MediaRender> thumbnail(String path, {required int maxPixels}) async {
    asked.add((path, maxPixels));
    if (fail || maxPixels > (refuseAbove ?? maxPixels)) {
      throw const MediaShowException(MediaShowFailure.unreadable, 'test');
    }
    final video = path.toLowerCase().endsWith('.mov') || path.toLowerCase().endsWith('.mp4');
    return video
        ? MediaRender(bytes: plainPng(160, 90), width: 160, height: 90)
        : MediaRender(bytes: plainPng(160, 120), width: 160, height: 120);
  }
}

late Directory _tmp;

String _k(FileInfo f) => f.id.substring(0, 8);

/// A received camera file from [from], saved and checked clean, with what the contact described ([media]).
FileInfo _received(FakeDaemon d, int seed, ContactInfo from,
    {String name = 'IMG_0001.HEIC', String mime = 'image/heic', FileMediaInfo? media}) {
  final path = '${_tmp.path}/$seed-$name';
  File(path).writeAsStringSync('original $seed');
  final f = demoFile(seed,
      from: from,
      name: name,
      size: 76301,
      mime: mime,
      state: 'accepted',
      verdict: 'clean',
      dest: 'shared',
      savedPath: path,
      at: ago(minutes: 3));
  final g = FileInfo(
    id: f.id,
    contact: f.contact,
    linkId: f.linkId,
    direction: 'in',
    name: f.name,
    size: f.size,
    blake3: f.blake3,
    state: f.state,
    createdMs: f.createdMs,
    senderMime: f.senderMime,
    verdict: f.verdict,
    mime: f.mime,
    dest: f.dest,
    savedPath: f.savedPath,
    messageId: f.messageId,
    media: media,
  );
  d.fileMap[g.id] = g;
  return g;
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher());
  await m.connect();
  final before = ImageActions.instance;
  ImageActions.instance = FakeImageActions();
  addTearDown(() => ImageActions.instance = before);
  return m;
}

(FakeMediaShow, FakeThumbnails) _os({bool phone = true}) {
  final show = FakeMediaShow(phone: phone)..dir = _tmp;
  final thumbs = FakeThumbnails();
  MediaShow.instance = show;
  OsThumbnails.instance = thumbs;
  addTearDown(() {
    MediaShow.instance = null;
    OsThumbnails.instance = null;
  });
  return (show, thumbs);
}

Future<void> _host(WidgetTester t, AppModel m, Widget child) async {
  t.view.physicalSize = const Size(1000, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Center(child: SizedBox(width: 600, child: child))),
    ),
  ));
}

/// Pictures decode outside FakeAsync.
Future<void> _decode(WidgetTester t) async {
  for (var i = 0; i < 3; i++) {
    await t.pump();
    final images = t.widgetList<Image>(find.byType(Image)).toList();
    await t.runAsync(() async {
      for (final img in images) {
        await precacheImage(img.image, t.element(find.byWidget(img)));
      }
    });
  }
  await t.pump();
}

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('received-media-');
    clearVideoRendersForTest();
    clearCircleFramesForTest();
  });
  tearDown(() => _tmp.deleteSync(recursive: true));

  testWidgets('a received HEIC is drawn from the out-of-process thumbnail, inline and in the viewer', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    final f = _received(d, 31, jordan);
    await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
    await _decode(t);

    expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsOneWidget, reason: 'the photo, inline');
    expect(thumbs.asked, [(f.savedPath!, 1280)], reason: 'the bubble from the thumbnail service');
    expect(os.photos, isEmpty, reason: 'the original never reaches the in-process decoder by itself');

    await t.tap(find.byKey(Key('chat-picture-${_k(f)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await _decode(t);
    expect(find.byKey(Key('image-viewer-image-${f.id}')), findsOneWidget, reason: 'tap: the full-screen viewer');
    expect(thumbs.asked.last, (f.savedPath!, 4096), reason: 'the viewer\'s larger copy, out of process too');
    expect(os.photos, isEmpty);
  });

  /// A person kept as Family: their camera photos show (D-165) although the level is below 3.
  ContactInfo family() => contact('Ana Lima', 61, trust: 2, closeness: 'family');

  /// Opens the viewer from the bubble of [f].
  Future<void> openViewer(WidgetTester t, FileInfo f) async {
    await t.tap(find.byKey(Key('chat-picture-${_k(f)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await _decode(t);
    await t.pump(const Duration(milliseconds: 300));
    await _decode(t);
  }

  for (final (seed, refuse, steps) in [
    (35, 2048, [4096, 2048]),
    (37, 1280, [4096, 2048]),
  ]) {
    testWidgets('a Family contact\'s HEIC opens full screen when the thumbnail service refuses sizes above $refuse',
        (t) async {
      final wife = family();
      final d = FakeDaemon(contacts: [...demoContacts(), wife], history: demoHistory());
      final m = await _model(d);
      final (os, thumbs) = _os();
      thumbs.refuseAbove = refuse;
      final f = _received(d, seed, wife);
      await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
      await _decode(t);
      expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsOneWidget, reason: 'the photo, inline');

      await openViewer(t, f);
      expect(find.byKey(Key('image-viewer-image-${f.id}')), findsOneWidget,
          reason: 'full screen shows a picture, at the size the service gives');
      expect(find.text(en.filesPreviewImageError), findsNothing, reason: 'never "Couldn\'t show the preview image"');
      expect(thumbs.asked.map((x) => x.$2), [cameraPhotoInline, ...steps],
          reason: 'the viewer steps down; the conversation\'s size is not asked twice');
      expect(thumbs.asked.map((x) => x.$1).toSet(), {f.savedPath!});
      expect(os.photos, isEmpty, reason: 'every size out of process: never the in-process decoder');
    });
  }

  testWidgets('a received PNG screenshot opens full screen from its safe preview, never the thumbnail service',
      (t) async {
    final wife = family();
    final d = FakeDaemon(contacts: [...demoContacts(), wife], history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    final f = _received(d, 36, wife, name: 'Screenshot.png', mime: 'image/png');
    d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(390, 844)]);
    await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
    await _decode(t);

    await openViewer(t, f);
    expect(find.byKey(Key('image-viewer-image-${f.id}')), findsOneWidget, reason: 'full screen');
    expect(find.text(en.filesPreviewImageError), findsNothing);
    expect(thumbs.asked, isEmpty, reason: 'not a camera photo: the daemon\'s safe preview');
    expect(os.photos, isEmpty);
  });

  testWidgets('a failed thumbnail shows no picture and never falls back to the in-process decoder', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    thumbs.fail = true;
    final f = _received(d, 32, jordan, name: 'IMG_0002.AVIF', mime: 'image/avif');
    await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
    await _decode(t);

    expect(thumbs.asked, isNotEmpty);
    expect(thumbs.asked.toSet(), {(f.savedPath!, 1280)});
    expect(os.photos, isEmpty);
    expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsNothing, reason: 'no picture');
  });

  testWidgets('a received video\'s poster comes from the thumbnail service, its length from the description',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    final f = _received(d, 33, jordan,
        name: 'IMG_0004.MOV',
        mime: 'video/quicktime',
        media: const FileMediaInfo(width: 1920, height: 1080, durationMs: 2000));
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    expect(thumbs.asked.map((x) => x.$1), [f.savedPath!]);
    expect(os.videos, isEmpty, reason: 'no in-process poster of a contact\'s video');
    expect(find.byKey(Key('chat-video-poster-${_k(f)}')), findsOneWidget);
    expect(find.text('0:02'), findsOneWidget, reason: 'its length, from the description');
    expect(t.getSize(find.byKey(Key('chat-video-${_k(f)}'))), const Size(320, 180), reason: 'the poster\'s 16:9');

    await t.tap(find.byKey(Key('chat-video-play-${_k(f)}')));
    await t.pump();
    expect(os.played, [f.savedPath!], reason: 'a tap plays it in the system\'s player');
  });

  testWidgets('a video whose thumbnail fails still plays on a tap, and is never opened in process for a poster',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    thumbs.fail = true;
    final f = _received(d, 34, jordan, name: 'clip.mp4', mime: 'video/mp4');
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    expect(os.videos, isEmpty);
    expect(find.byKey(Key('chat-video-failed-${_k(f)}')), findsNothing, reason: 'the poster failed, not the video');
    await t.tap(find.byKey(Key('chat-video-play-${_k(f)}')));
    await t.pump();
    expect(os.played, [f.savedPath!]);
  });

  testWidgets('the owner\'s own camera photo keeps the in-process decoder', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (os, thumbs) = _os();
    final picked = File('${_tmp.path}/IMG_0007.HEIC')..writeAsStringSync('mine');
    await m.shareFile(jordan.linkId, picked.path);
    final f = m.files.values.firstWhere((x) => x.name == 'IMG_0007.HEIC');
    await _host(t, m, FileRow(f, outgoing: true));
    await _decode(t);
    expect(os.photos, contains((picked.path, 1280)));
    expect(thumbs.asked, isEmpty);
  });

  test('a received video message\'s first frame comes from the thumbnail service; the owner\'s own from the decoder',
      () async {
    final (os, thumbs) = _os();
    final theirs = '${_tmp.path}/circle-theirs.mp4';
    final mine = '${_tmp.path}/circle-mine.mp4';
    expect(await circleFirstFrame(theirs, received: true), isA<Uint8List>());
    expect(thumbs.asked.map((x) => x.$1), [theirs]);
    expect(os.videos, isEmpty);
    await circleFirstFrame(mine);
    expect(os.videos, [mine]);
  });
}

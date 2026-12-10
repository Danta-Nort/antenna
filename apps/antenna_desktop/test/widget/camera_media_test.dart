// SPDX-License-Identifier: AGPL-3.0-only
// Camera photos and videos in the conversation (D-165): HEIC and HEVC are shown from the original by the OS's decoders
// (a fake `MediaShow` here), only when the gate allows: saved on this device, from level 3 or above, checked clean
// with the container parsed whole. A video is its poster with its length and HDR mark and plays in the system's
// player; one the OS cannot open says so. Without the OS decoders (Linux) the bubble says the format cannot be shown
// yet and offers the original. Save as compatible makes a JPEG or MP4 on the device and never touches the original;
// the iPhone saves the original to Photos and shares through the sheet. The rules under test are in each reason.

import 'dart:io';

import 'package:antenna_desktop/host/image_actions.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/camera_media.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/files/file_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';
import 'chat_media_test.dart' show FakeImageActions;

final en = l10nFor('en');

/// The OS's decoders as the test sets them up; records every original handed to them.
final class FakeMediaShow implements MediaShow {
  FakeMediaShow({this.phone = false});
  final bool phone;

  final photos = <(String, int)>[];
  final videos = <String>[];
  final played = <String>[];
  final converted = <String>[];
  final discarded = <String>[];
  final toPhotos = <String>[];
  final shared = <String>[];
  late Directory dir;

  bool failRender = false;
  bool failConvert = false;
  bool denyPhotos = false;
  int durationMs = 2000;
  bool hdr = true;

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async {
    photos.add((path, maxPixels));
    if (failRender) throw const MediaShowException(MediaShowFailure.unreadable, 'test');
    return MediaRender(bytes: plainPng(160, 120), width: 4032, height: 3024);
  }

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async {
    videos.add(path);
    if (failRender) throw const MediaShowException(MediaShowFailure.unreadable, 'test');
    return MediaRender(bytes: plainPng(160, 90), width: 1920, height: 1080, durationMs: durationMs, hdr: hdr);
  }

  @override
  Future<void> play(String path, {required String title}) async => played.add(path);

  /// Videos played as they arrive (D-166): id, size, mime; the player's first reads (the head and the end, where a
  /// camera's index is) go through [read] into [streamed]. [failStream]: the player refused.
  final streams = <(String, int, String)>[];
  final streamed = <Uint8List>[];
  bool failStream = false;

  @override
  Future<void> playStream(
      {required String id,
      required int size,
      required String mime,
      required String title,
      required Future<Uint8List> Function(int offset, int len) read}) async {
    if (failStream) throw const MediaShowException(MediaShowFailure.unsupported, 'test');
    streams.add((id, size, mime));
    streamed.add(await read(0, 2));
    streamed.add(await read(size > 64 ? size - 64 : 0, 64));
  }

  @override
  Future<String> compatibleCopy(String path) async {
    converted.add(path);
    if (failConvert) throw const MediaShowException(MediaShowFailure.convert, 'test');
    final out = File('${dir.path}/copy-${converted.length}');
    out.writeAsStringSync('compatible');
    return out.path;
  }

  @override
  Future<void> discard(String copy) async => discarded.add(copy);

  @override
  bool get canSaveToPhotos => phone;

  @override
  bool get canShare => phone;

  @override
  Future<void> saveToPhotos(String path) async {
    if (denyPhotos) throw const MediaShowException(MediaShowFailure.photosDenied);
    toPhotos.add(path);
  }

  @override
  Future<bool> share(String path) async {
    shared.add(path);
    return true;
  }

  /// Files handed to Quick Look, and whether Markup was offered on each; [canPreview]: Quick Look can show them;
  /// [markUp]: the person marks up and saves, and this is the copy Quick Look hands back (D-220).
  final previewed = <String>[];
  final editable = <bool>[];
  bool canPreview = true;
  String? Function(String path)? markUp;

  @override
  Future<QuickLookOutcome> preview(String path, {bool edit = false}) async {
    if (!phone || !canPreview) return QuickLookOutcome.notShown;
    previewed.add(path);
    editable.add(edit);
    final copy = edit ? markUp?.call(path) : null;
    return copy == null ? QuickLookOutcome.closed : QuickLookOutcome(shown: true, editedCopy: copy);
  }
}

String _k(FileInfo f) => f.id.substring(0, 8);

late Directory _tmp;

/// A received camera file from [from], saved by the daemon at a real path (the gate checks the file is there).
FileInfo _camera(FakeDaemon d, int seed, ContactInfo from,
    {String name = 'IMG_0001.HEIC',
    String mime = 'image/heic',
    String state = 'accepted',
    String? verdict = 'clean',
    List<String> labels = const [],
    bool saved = true}) {
  final path = '${_tmp.path}/$seed-$name';
  if (saved) File(path).writeAsStringSync('original $seed');
  final f = demoFile(seed,
      from: from,
      name: name,
      size: 76301,
      mime: mime,
      state: state,
      verdict: verdict,
      labels: labels,
      dest: state == 'accepted' ? 'shared' : null,
      savedPath: state == 'accepted' ? path : null,
      at: ago(minutes: 3));
  d.fileMap[f.id] = f;
  return f;
}

Future<(AppModel, FakeImageActions)> _model(FakeDaemon d) async {
  final m = AppModel(
      connector: (_) => d,
      socketPath: d.socketPath,
      live: false,
      clock: () => fixedNow,
      appLauncher: FakeAppLauncher());
  await m.connect();
  final actions = FakeImageActions();
  final before = ImageActions.instance;
  ImageActions.instance = actions;
  addTearDown(() => ImageActions.instance = before);
  return (m, actions);
}

FakeMediaShow _os({bool phone = false}) {
  final show = FakeMediaShow(phone: phone)..dir = _tmp;
  MediaShow.instance = show;
  addTearDown(() => MediaShow.instance = null);
  return show;
}

Future<void> _host(WidgetTester t, AppModel m, Widget child) async {
  t.view.physicalSize = const Size(1000, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  // As in the app: the model above the root navigator the viewer is pushed on.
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
    _tmp = Directory.systemTemp.createTempSync('camera-media-');
    clearVideoRendersForTest();
  });
  tearDown(() => _tmp.deleteSync(recursive: true));

  group('the rules', () {
    FileInfo f({String direction = 'in', String? mime, String sender = '', String name = 'x'}) => FileInfo(
        id: 'a' * 32,
        contact: 'c',
        linkId: 'l',
        direction: direction,
        name: name,
        size: 1,
        blake3: '',
        state: 'accepted',
        createdMs: 0,
        mime: mime,
        senderMime: sender);

    test('a received file is camera media only by this device\'s check, never by the sender\'s claim or name', () {
      expect(cameraMediaOf(f(mime: 'image/heic')), CameraMedia.photo);
      expect(cameraMediaOf(f(mime: 'image/avif')), CameraMedia.photo);
      expect(cameraMediaOf(f(mime: 'video/quicktime')), CameraMedia.video);
      expect(cameraMediaOf(f(mime: 'video/mp4')), CameraMedia.video);
      expect(cameraMediaOf(f(sender: 'image/heic', name: 'a.heic')), isNull, reason: 'before the check: unknown');
      expect(cameraMediaOf(f(mime: 'application/x-executable', sender: 'video/quicktime', name: 'a.mov')), isNull);
      expect(cameraMediaOf(f(direction: 'out', name: 'IMG_1.HEIC')), CameraMedia.photo, reason: 'the owner\'s own');
      expect(cameraMediaOf(f(direction: 'out', sender: 'video/quicktime', name: 'x')), CameraMedia.video);
    });

    test('the gate: saved, level 3 or above, clean, parsed whole', () {
      FileInfo g({String state = 'accepted', String? verdict = 'clean', List<String> labels = const []}) => FileInfo(
          id: 'a' * 32,
          contact: 'c',
          linkId: 'l',
          direction: 'in',
          name: 'a.heic',
          size: 1,
          blake3: '',
          state: state,
          createdMs: 0,
          mime: 'image/heic',
          verdict: verdict,
          labels: labels);
      expect(mediaGateOf(g(), level: 3, saved: true), MediaGate.show);
      expect(mediaGateOf(g(), level: 5, saved: true), MediaGate.show);
      expect(mediaGateOf(g(), level: 2, saved: true), MediaGate.lowLevel);
      expect(mediaGateOf(g(), level: 3, saved: false), MediaGate.notSaved);
      expect(mediaGateOf(g(state: 'checked'), level: 5, saved: true), MediaGate.notSaved);
      expect(mediaGateOf(g(verdict: 'suspicious'), level: 5, saved: true), MediaGate.notClean);
      expect(mediaGateOf(g(verdict: null), level: 5, saved: true), MediaGate.notClean);
      expect(mediaGateOf(g(labels: ['malformed_media']), level: 5, saved: true), MediaGate.unverified);
      expect(mediaGateOf(g(labels: ['media_unverified']), level: 4, saved: true), MediaGate.unverified);
    });

    test('the gate at level 2: a person kept Normal, Close or Family, never Limited or Blocked (D-165, as built)', () {
      FileInfo g({String? verdict = 'clean', List<String> labels = const []}) => FileInfo(
          id: 'a' * 32,
          contact: 'c',
          linkId: 'l',
          direction: 'in',
          name: 'IMG_3379.heic',
          size: 1,
          blake3: '',
          state: 'accepted',
          createdMs: 0,
          mime: 'image/heic',
          verdict: verdict,
          labels: labels);
      for (final c in ['normal', 'close', 'family']) {
        expect(mediaGateOf(g(), level: 2, closeness: c, saved: true), MediaGate.show, reason: c);
        expect(mediaGateOf(g(verdict: 'failed'), level: 2, closeness: c, saved: true), MediaGate.notClean);
        expect(mediaGateOf(g(labels: ['malformed_media']), level: 2, closeness: c, saved: true), MediaGate.unverified);
      }
      for (final c in ['limited', 'blocked', null]) {
        expect(mediaGateOf(g(), level: 2, closeness: c, saved: true), MediaGate.lowLevel, reason: '$c');
      }
      expect(mediaGateOf(g(), level: 1, closeness: 'family', saved: true), MediaGate.lowLevel, reason: 'level 1');
      expect(personMediaFrom(2, 'normal'), isTrue);
      expect(personMediaFrom(1, 'family'), isFalse);
    });

    test('compatible names and lengths', () {
      expect(compatibleName('IMG_0001.HEIC', CameraMedia.photo), 'IMG_0001.jpg');
      expect(compatibleName('clip.mov', CameraMedia.video), 'clip.mp4');
      expect(compatibleName('noext', CameraMedia.video), 'noext.mp4');
      expect(compatibleFormat(CameraMedia.photo), 'JPEG');
      expect(compatibleFormat(CameraMedia.video), 'MP4');
      expect(durationLabel(2000), '0:02');
      expect(durationLabel(754000), '12:34');
      expect(durationLabel(3723000), '1:02:03');
      expect(durationLabel(-5), '0:00');
    });
  });

  testWidgets('a received HEIC from level 3 is a picture from the OS decoder; the viewer asks for a larger copy',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os();
    final f = _camera(d, 1, jordan);
    await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
    await _decode(t);

    expect(find.byKey(Key('chat-picture-${_k(f)}')), findsOneWidget, reason: 'the photo itself, not a file row');
    expect(os.photos, [(f.savedPath!, 1280)], reason: 'the saved original, at the bubble\'s size');
    expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsOneWidget);

    await t.tap(find.byKey(Key('chat-picture-${_k(f)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await _decode(t);
    expect(find.byKey(Key('image-viewer-image-${f.id}')), findsOneWidget, reason: 'tap: the full-screen viewer');
    expect(os.photos.last, (f.savedPath!, 4096), reason: 'the viewer zooms into a larger copy');
    expect(find.byKey(const Key('image-viewer-zoom')), findsOneWidget, reason: 'pinch and wheel zoom');
  });

  testWidgets('the gate holds: level 2, a suspicious or unverified file, one not saved: nothing reaches the decoders',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os();
    final cases = [
      _camera(d, 2, ryan), // level 2
      _camera(d, 3, jordan, verdict: 'suspicious'),
      _camera(d, 4, jordan, labels: ['malformed_media']),
      _camera(d, 5, emily, labels: ['media_unverified']),
      _camera(d, 6, jordan, state: 'checked'), // waits for the owner: in quarantine
      _camera(d, 7, jordan, mime: 'video/quicktime', name: 'IMG_0002.MOV', labels: ['media_unverified']),
      _camera(d, 8, ryan, mime: 'video/quicktime', name: 'IMG_0003.MOV'),
    ];
    await _host(t, m, SingleChildScrollView(child: Column(children: [for (final f in cases) FileRow(f, outgoing: false)])));
    await _decode(t);

    expect(os.photos, isEmpty, reason: 'no photo outside the gate is decoded');
    expect(os.videos, isEmpty, reason: 'no video outside the gate is opened');
    for (final f in cases) {
      expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsNothing, reason: '${f.name}: nothing decoded shows');
      expect(find.byKey(Key('chat-video-${_k(f)}')), findsNothing);
      final look = fileLookOf(m, f);
      final photo = f.mime!.startsWith('image/');
      // A photo the gate holds is still a photo's tile, an empty placeholder (T-27: never a file row); a video and a
      // photo waiting for the owner keep their row or card
      expect(look, f.state == 'checked' ? FileLook.card : (photo ? FileLook.picture : FileLook.row), reason: f.name);
      if (photo && f.state != 'checked') {
        expect(find.byKey(Key('chat-photo-placeholder-${_k(f)}')), findsOneWidget, reason: '${f.name}: a placeholder');
      }
    }
  });

  testWidgets('a person kept Normal at level 2: their phone\'s HEIC is a picture in the bubble and opens full screen',
      (t) async {
    final wife = ryan.copyWith(closeness: 'normal');
    final d = FakeDaemon(
        contacts: [for (final c in demoContacts()) c.linkId == ryan.linkId ? wife : c], history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os(phone: true);
    final f = _camera(d, 21, wife, name: 'IMG_3379.heic');
    await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
    await _decode(t);

    expect(fileLookOf(m, f), FileLook.picture);
    expect(find.byKey(Key('chat-picture-${_k(f)}')), findsOneWidget, reason: 'the photo itself, inline');
    expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsOneWidget);
    expect(os.photos, [(f.savedPath!, 1280)], reason: 'decoded by the OS from the saved original');
    expect(find.text(en.filesReject), findsNothing, reason: 'no decision for a person\'s photo');

    await t.tap(find.byKey(Key('chat-picture-${_k(f)}')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await _decode(t);
    expect(find.byKey(Key('image-viewer-image-${f.id}')), findsOneWidget, reason: 'tap: full screen');
    expect(find.byKey(const Key('image-viewer-zoom')), findsOneWidget, reason: 'zoom');
    expect(os.photos.last, (f.savedPath!, 4096));
  });

  testWidgets('kept Limited or Blocked at level 2, the same photo never reaches the decoders', (t) async {
    for (final level in ['limited', 'blocked']) {
      final them = ryan.copyWith(closeness: level);
      final d = FakeDaemon(
          contacts: [for (final c in demoContacts()) c.linkId == ryan.linkId ? them : c], history: demoHistory());
      final (m, _) = await _model(d);
      final os = _os(phone: true);
      final f = _camera(d, 22, them, name: 'IMG_3380.heic');
      await _host(t, m, FileRow(f, outgoing: false, imageGallery: [f]));
      await _decode(t);
      expect(os.photos, isEmpty, reason: level);
      // Its tile, empty: a photo's placeholder, never its pixels (T-27: not a file row either)
      expect(find.byKey(Key('chat-picture-img-${_k(f)}')), findsNothing, reason: level);
      expect(find.byKey(Key('chat-photo-placeholder-${_k(f)}')), findsOneWidget, reason: level);
      expect(fileLookOf(m, f), FileLook.picture, reason: level);
    }
  });

  testWidgets('a video is its poster with its length and HDR; a tap plays it in the system\'s player', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os();
    final f = _camera(d, 9, jordan, mime: 'video/quicktime', name: 'IMG_0004.MOV');
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    expect(os.videos, [f.savedPath!]);
    expect(find.byKey(Key('chat-video-poster-${_k(f)}')), findsOneWidget);
    expect(find.text('0:02'), findsOneWidget, reason: 'its length');
    expect(find.byKey(Key('chat-video-hdr-${_k(f)}')), findsOneWidget, reason: 'an HDR video says so');
    expect(t.getSize(find.byKey(Key('chat-video-${_k(f)}'))), const Size(320, 180), reason: '16:9, bounded');

    await t.tap(find.byKey(Key('chat-video-play-${_k(f)}')));
    await t.pump();
    expect(os.played, [f.savedPath!], reason: 'the original, in the system\'s player');
  });

  testWidgets('a video the OS cannot open says so and keeps its actions', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    _os().failRender = true;
    final f = _camera(d, 10, emily, mime: 'video/mp4', name: 'clip.mp4');
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    expect(find.byKey(Key('chat-video-failed-${_k(f)}')), findsOneWidget);
    expect(find.text(en.mediaVideoFailed), findsOneWidget);
    expect(find.byKey(Key('file-more-${_k(f)}')), findsOneWidget, reason: 'Save as… and the rest still work');
  });

  testWidgets('without the OS decoders (Linux) the bubble says so and saves the original', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, actions) = await _model(d);
    MediaShow.instance = null;
    final photo = _camera(d, 11, jordan);
    final video = _camera(d, 12, jordan, mime: 'video/quicktime', name: 'IMG_0005.MOV');
    final low = _camera(d, 13, ryan);
    await _host(t, m, Column(children: [for (final f in [photo, video, low]) FileRow(f, outgoing: false)]));
    await t.pump();

    expect(find.byKey(Key('chat-media-unsupported-${_k(photo)}')), findsOneWidget);
    expect(find.text(en.mediaPhotoUnsupported('HEIC')), findsOneWidget);
    expect(find.text(en.mediaVideoUnsupported('MOV')), findsOneWidget);
    expect(find.byKey(Key('chat-media-unsupported-${_k(low)}')), findsNothing, reason: 'level 2 keeps its row');

    final to = '${_tmp.path}/saved.heic';
    actions.saveTo = to;
    await t.tap(find.byKey(Key('chat-media-save-original-${_k(photo)}')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    expect(actions.saveAsked, ['IMG_0001.HEIC'], reason: 'the original, under its own name');
    expect(File(to).readAsStringSync(), 'original 11', reason: 'the bytes of the original');
  });

  testWidgets('Save as compatible on a computer: a JPEG copy is saved where the owner says and then deleted',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, actions) = await _model(d);
    final os = _os();
    final f = _camera(d, 14, jordan);
    expect(fileActionsOf(m, f),
        [
          FileAction.open,
          FileAction.reveal,
          FileAction.saveAs,
          FileAction.forward,
          FileAction.saveCompatible,
          FileAction.copyPath,
        ],
        reason: 'the original first; no Copy image of the JPEG display copy');
    expect(fileActionLabel(en, FileAction.saveCompatible, f), en.filesSaveCompatible('JPEG'));
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    final to = '${_tmp.path}/out.jpg';
    actions.saveTo = to;
    final ctx = t.element(find.byKey(Key('chat-picture-${_k(f)}')));
    await t.runAsync(() => saveCompatibleCopy(ctx, f));
    await t.pump();
    expect(os.converted, [f.savedPath!]);
    expect(actions.saveAsked, ['IMG_0001.jpg']);
    expect(File(to).readAsStringSync(), 'compatible');
    expect(os.discarded, ['${_tmp.path}/copy-1'], reason: 'the temporary copy is deleted');
    expect(File(f.savedPath!).readAsStringSync(), 'original 14', reason: 'the original is never replaced');
  });

  testWidgets('a conversion that fails says so and asks nothing', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, actions) = await _model(d);
    final os = _os()..failConvert = true;
    final f = _camera(d, 15, jordan, mime: 'video/quicktime', name: 'IMG_0006.MOV');
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    final ctx = t.element(find.byKey(Key('chat-video-${_k(f)}')));
    final ok = await t.runAsync(() => saveCompatibleCopy(ctx, f));
    await t.pump();
    expect(ok, isFalse);
    expect(os.converted, [f.savedPath!]);
    expect(actions.saveAsked, isEmpty, reason: 'nothing to save');
    expect(find.text(en.filesConvertFailed('MP4')), findsOneWidget);
  });

  testWidgets('on the iPhone: Save to Photos and Share hand on the original; Share as compatible shares a copy',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os(phone: true);
    final f = _camera(d, 16, jordan);
    final pdf = demoFile(17,
        from: jordan,
        name: 'a.pdf',
        size: 3,
        mime: 'application/pdf',
        state: 'accepted',
        verdict: 'clean',
        dest: 'shared',
        savedPath: (File('${_tmp.path}/a.pdf')..writeAsStringSync('pdf')).path,
        at: ago(minutes: 1));
    d.fileMap[pdf.id] = pdf;
    expect(fileActionsOf(m, f),
        [FileAction.saveToPhotos, FileAction.share, FileAction.forward, FileAction.saveCompatible],
        reason: 'no Finder, no Save as dialog on a phone');
    expect(fileActionLabel(en, FileAction.saveCompatible, f), en.filesShareCompatible('JPEG'));
    expect(fileActionsOf(m, pdf), contains(FileAction.share), reason: 'any saved file can be shared');
    expect(fileActionsOf(m, pdf), isNot(contains(FileAction.saveToPhotos)));
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);
    final ctx = t.element(find.byKey(Key('chat-picture-${_k(f)}')));

    await t.runAsync(() => runFileAction(ctx, f, FileAction.saveToPhotos));
    await t.pump();
    expect(os.toPhotos, [f.savedPath!], reason: 'the original HEIC, not a copy');
    expect(find.text(en.filesSavedToPhotos), findsOneWidget);

    await t.runAsync(() => runFileAction(ctx, f, FileAction.share));
    await t.runAsync(() => saveCompatibleCopy(ctx, f));
    expect(os.shared, [f.savedPath!, '${_tmp.path}/copy-1'], reason: 'the original, then the compatible copy');
    expect(os.discarded, ['${_tmp.path}/copy-1']);

    os.denyPhotos = true;
    await t.runAsync(() => runFileAction(ctx, f, FileAction.saveToPhotos));
    await t.pump(const Duration(seconds: 4));
    await t.pump();
    expect(find.text(en.filesPhotosDenied), findsOneWidget, reason: 'where to allow it');
  });

  testWidgets('the owner\'s own sent photo shows from the file they picked', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os();
    final picked = File('${_tmp.path}/IMG_0007.HEIC')..writeAsStringSync('mine');
    await m.shareFile(jordan.linkId, picked.path);
    final f = m.files.values.firstWhere((x) => x.name == 'IMG_0007.HEIC');
    expect(cameraMediaOf(f), CameraMedia.photo);
    await _host(t, m, FileRow(f, outgoing: true));
    await _decode(t);
    expect(os.photos, contains((picked.path, 1280)), reason: 'the bubble from the picked original');
    expect(find.byKey(Key('chat-picture-${_k(f)}')), findsOneWidget);
  });

  /// A camera file on its way that the contact described (D-165): not checked yet, so this device's check has not
  /// named its type; the description and the poster are the contact's word, shown only as the daemon rebuilt it.
  FileInfo describedOffer(FakeDaemon d, int seed, ContactInfo from,
      {String state = 'offered', String? mime, int? durationMs = 2000, bool poster = true}) {
    final f = demoFile(seed,
        from: from,
        name: 'IMG_0100.MOV',
        size: 457031,
        mime: mime ?? 'video/quicktime',
        state: state,
        verdict: state == 'offered' || state == 'downloaded' ? null : 'clean',
        at: ago(minutes: 1));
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
      messageId: f.messageId,
      media: FileMediaInfo(width: 1920, height: 1080, durationMs: durationMs, poster: poster),
    );
    d.fileMap[g.id] = g;
    d.posterMap[g.id] = plainPng(160, 90, rgb: 0x226633);
    return g;
  }

  testWidgets('a described video on its way is a placeholder at its size with the rebuilt poster and its state',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    _os();
    final f = describedOffer(d, 20, jordan);
    expect(fileLookOf(m, f), FileLook.mediaPending);
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);

    expect(t.getSize(find.byKey(Key('chat-media-pending-${_k(f)}'))), const Size(320, 180), reason: 'its 16:9 size');
    expect(find.byKey(Key('chat-media-poster-${_k(f)}')), findsOneWidget, reason: 'the daemon\'s rebuilt poster');
    expect(d.calls, contains('file_poster'));
    expect(find.text(en.filesRowDownloading), findsOneWidget);
    expect(find.text('0:02'), findsOneWidget);
    expect(find.byKey(Key('file-accept-${_k(f)}')), findsNothing, reason: 'nothing to decide yet');
  });

  testWidgets('a described photo waiting for the owner keeps the decision under its poster', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    _os();
    final f = describedOffer(d, 21, emily, state: 'checked', mime: 'image/heic', durationMs: null);
    await _host(t, m, FileRow(f, outgoing: false));
    await _decode(t);
    expect(find.byKey(Key('chat-media-pending-${_k(f)}')), findsOneWidget);
    expect(find.text(en.filesRuleLevel34(4)), findsOneWidget, reason: 'what the level means, as under a picture');
    expect(find.byType(FileDecisionButtons), findsOneWidget);
  });

  testWidgets('no placeholder from level 2, nor once the check says the file is something else', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    _os();
    final low = describedOffer(d, 22, ryan);
    final other = describedOffer(d, 23, jordan, state: 'checked', mime: 'application/x-executable');
    await _host(t, m, Column(children: [for (final f in [low, other]) FileRow(f, outgoing: false)]));
    await _decode(t);
    expect(fileLookOf(m, low), isNot(FileLook.mediaPending));
    expect(fileLookOf(m, other), FileLook.card, reason: 'a checked program keeps its card');
    expect(find.byKey(Key('chat-media-pending-${_k(low)}')), findsNothing);
    expect(find.byKey(Key('chat-media-pending-${_k(other)}')), findsNothing);
    expect(d.calls, isNot(contains('file_poster')), reason: 'no poster is asked for');
  });

  testWidgets('sending a camera file describes it to the contact; an older daemon is no error', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final (m, _) = await _model(d);
    final os = _os();
    // A HEIC's `ftyp` box: a camera photo by its bytes, as the classifier types it
    final picked = File('${_tmp.path}/IMG_0200.HEIC')..writeAsBytesSync([...[0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63, 0, 0, 0, 0, 0x6D, 0x69, 0x66, 0x31, 0x68, 0x65, 0x69, 0x63], ...'photo'.codeUnits]);
    final doc = File('${_tmp.path}/notes.txt')..writeAsStringSync('text');
    await t.runAsync(() async {
      await m.shareFile(jordan.linkId, picked.path);
      await m.shareFile(jordan.linkId, doc.path);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    final f = m.files.values.firstWhere((x) => x.name == 'IMG_0200.HEIC');
    expect(d.described.map((x) => (x.$1, x.$2, x.$3, x.$4)), [(f.id, 4032, 3024, null)],
        reason: 'the photo only: its shown size, no length');
    expect(d.described.single.$5, greaterThan(0), reason: 'with a poster');
    expect(os.photos, unorderedEquals([(picked.path, 320), (picked.path, 1600)]),
        reason: 'a 320 px poster, and the owner\'s own preview copy of it (T-27)');

    d.mediaUnknown = true;
    final again = File('${_tmp.path}/IMG_0201.MOV')..writeAsStringSync('video');
    await t.runAsync(() async {
      await m.shareFile(jordan.linkId, again.path);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    expect(m.files.values.any((x) => x.name == 'IMG_0201.MOV'), isTrue, reason: 'sent all the same');
    expect(m.outgoing, isEmpty);
  });

  test('a poster that does not fit is made smaller, then left out', () async {
    final big = _Sized(sizes: {320: 40000, 240: 33000, 160: 20000});
    MediaShow.instance = big;
    addTearDown(() => MediaShow.instance = null);
    final r = await describeCameraFile('/x/IMG_1.HEIC');
    expect(big.asked, [320, 240, 160]);
    expect(r!.bytes.length, 20000);
    final huge = _Sized(sizes: {320: 40000, 240: 40000, 160: 40000});
    MediaShow.instance = huge;
    final none = await describeCameraFile('/x/IMG_2.MOV');
    expect(none!.bytes, isEmpty, reason: 'the size and length go without a poster');
    expect(none.durationMs, 1000);
    expect(await describeCameraFile('/x/report.pdf'), isNull, reason: 'not camera media');
  });

  group('the channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('antenna/media');
    final calls = <MethodCall>[];
    void answer(Object? Function(MethodCall c) f) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
          calls.add(c);
          return f(c);
        });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      calls.clear();
    });

    test('a render comes back as bytes, the shown size, the length and HDR', () async {
      answer((c) => {'bytes': Uint8List.fromList([0xFF, 0xD8]), 'width': 1920, 'height': 1080, 'durationMs': 2000, 'hdr': true});
      final r = await const ChannelMediaShow(phone: false).video('/v.mov', maxPixels: 960);
      expect((r.width, r.height, r.durationMs, r.hdr), (1920, 1080, 2000, true));
      expect(calls.single.arguments, {'path': '/v.mov', 'max': 960});
    });

    test('the OS\'s errors become reasons; a reply without a picture is unreadable', () async {
      const show = ChannelMediaShow(phone: true);
      Future<MediaShowFailure?> reason(Future<Object?> Function() f) async {
        try {
          await f();
          return null;
        } on MediaShowException catch (e) {
          return e.reason;
        }
      }

      answer((c) => throw PlatformException(code: 'photos_denied'));
      expect(await reason(() => show.saveToPhotos('/p')), MediaShowFailure.photosDenied);
      answer((c) => throw PlatformException(code: 'convert'));
      expect(await reason(() => show.compatibleCopy('/p')), MediaShowFailure.convert);
      answer((c) => throw PlatformException(code: 'unsupported'));
      expect(await reason(() => show.photo('/p', maxPixels: 1)), MediaShowFailure.unsupported);
      answer((c) => {'width': 1, 'height': 1});
      expect(await reason(() => show.photo('/p', maxPixels: 1)), MediaShowFailure.unreadable);
      answer((c) => null);
      expect(await reason(() => show.compatibleCopy('/p')), MediaShowFailure.convert);
    });

    test('discard deletes only a copy\'s own folder', () async {
      final root = Directory('${_tmp.path}/antenna-compatible/abc')..createSync(recursive: true);
      final copy = File('${root.path}/x.jpg')..writeAsStringSync('x');
      final other = File('${_tmp.path}/keep.jpg')..writeAsStringSync('x');
      const show = ChannelMediaShow(phone: false);
      await show.discard(other.path);
      expect(other.existsSync(), isTrue, reason: 'not a copy: untouched');
      await show.discard(copy.path);
      expect(root.existsSync(), isFalse);
    });
  });
}

/// Answers posters of the given byte counts by size.
final class _Sized extends FakeMediaShow {
  _Sized({required this.sizes});
  final Map<int, int> sizes;
  final asked = <int>[];

  MediaRender _r(int maxPixels, {int? durationMs}) {
    asked.add(maxPixels);
    return MediaRender(bytes: Uint8List(sizes[maxPixels]!), width: 4032, height: 3024, durationMs: durationMs);
  }

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) async => _r(maxPixels);

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async => _r(maxPixels, durationMs: 1000);
}

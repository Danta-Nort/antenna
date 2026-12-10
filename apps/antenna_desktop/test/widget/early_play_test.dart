// SPDX-License-Identifier: AGPL-3.0-only
// A contact's camera video played before all of it has arrived (D-166, FAMILY §4): the play button on the described
// video's placeholder, the daemon's index check (`file_play`), the system's player fed only by the daemon's verified
// ranges (`file_range`), and the states: preparing, plays once it has arrived, try again. Never below level 3, never for
// a photo, a saved file, a file the check refused, or on a computer without the OS's player.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/image_actions.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/early_play.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_connect.dart';
import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';
import 'camera_media_test.dart' show FakeMediaShow;
import 'chat_media_test.dart' show FakeImageActions;

final en = l10nFor('en');

String _k(FileInfo f) => f.id.substring(0, 8);

/// A camera video on its way that the contact described, and its bytes for `file_range`.
FileInfo _described(FakeDaemon d, int seed, ContactInfo from,
    {String state = 'offered', String? verdict, List<String> labels = const [], int? durationMs = 2000}) {
  final f = demoFile(seed,
      from: from,
      name: 'IMG_0200.MOV',
      size: 4096,
      mime: 'video/quicktime',
      state: state,
      verdict: verdict ?? (state == 'offered' || state == 'downloaded' ? null : 'clean'),
      labels: labels,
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
    labels: f.labels,
    mime: state == 'offered' || state == 'downloaded' ? null : f.mime,
    messageId: f.messageId,
    media: FileMediaInfo(width: 1920, height: 1080, durationMs: durationMs, poster: true),
  );
  d.fileMap[g.id] = g;
  d.posterMap[g.id] = plainPng(160, 90, rgb: 0x224466);
  d.playable[g.id] = Uint8List.fromList(List.generate(4096, (i) => (i * 7 + seed) & 0xFF));
  return g;
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(
      connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, appLauncher: FakeAppLauncher());
  await m.connect();
  final before = ImageActions.instance;
  ImageActions.instance = FakeImageActions();
  addTearDown(() => ImageActions.instance = before);
  return m;
}

FakeMediaShow _os(Directory dir) {
  final show = FakeMediaShow()..dir = dir;
  MediaShow.instance = show;
  addTearDown(() => MediaShow.instance = null);
  return show;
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
  await t.pump();
}

/// Runs the async work a tap started (the fake's replies) and rebuilds.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump();
  }
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('early-play-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  testWidgets('a described video from level 3 plays while it arrives: the index first, then only the daemon\'s ranges',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final show = _os(tmp);
    final f = _described(d, 40, jordan);
    await _host(t, m, FileRow(f, outgoing: false));
    expect(find.byKey(Key('chat-media-pending-${_k(f)}')), findsOneWidget);
    expect(find.text(en.filesRowDownloading), findsOneWidget, reason: 'its state stays on the placeholder');
    expect(find.bySemanticsLabel('${en.mediaPlayEarly}: ${f.name}'), findsOneWidget);

    await t.tap(find.byKey(Key('chat-media-play-${_k(f)}')));
    await _settle(t);
    final calls = d.calls.where((c) => c == 'file_play' || c == 'file_range').toList();
    expect(calls.first, 'file_play', reason: 'the index is checked before the player gets anything');
    expect(show.streams.single, (f.id, 4096, 'video/quicktime'), reason: 'the size and type the daemon read');
    final bytes = d.playable[f.id]!;
    expect(show.streamed, [bytes.sublist(0, 2), bytes.sublist(4096 - 64)], reason: 'the daemon\'s bytes, nothing else');
    expect(d.ranges, [(f.id, 0, 2), (f.id, 4032, 64)]);
    expect(m.earlyPlayOf(f.id), EarlyPlayState.idle, reason: 'played: the button is back for another time');
    expect(find.byKey(Key('chat-media-play-${_k(f)}')), findsOneWidget);
  });

  testWidgets('while the index is checked a spinner; a video that cannot play early says it plays once it has arrived',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final show = _os(tmp);
    final f = _described(d, 41, emily, state: 'checked');
    d.playGate = Completer<void>();
    d.playError = XErrorCode.notPlayable;
    await _host(t, m, FileRow(f, outgoing: false));
    await t.tap(find.byKey(Key('chat-media-play-${_k(f)}')));
    await t.pump();
    expect(find.byKey(Key('chat-media-play-preparing-${_k(f)}')), findsOneWidget);
    expect(find.text(en.mediaPlayPreparing), findsOneWidget);
    // A second tap while it prepares asks nothing more
    await t.tap(find.byKey(Key('chat-media-play-preparing-${_k(f)}')), warnIfMissed: false);
    d.playGate!.complete();
    await _settle(t);
    expect(d.calls.where((c) => c == 'file_play'), hasLength(1));
    expect(find.text(en.mediaPlayLater), findsOneWidget);
    expect(find.byKey(Key('chat-media-play-${_k(f)}')), findsNothing, reason: 'no button once the daemon said no');
    expect(show.streams, isEmpty, reason: 'the player never opened');
    expect(d.calls, isNot(contains('file_range')));
    expect(find.text(en.filesRuleLevel34(4)), findsOneWidget, reason: 'the owner\'s decision stays under it');
  });

  testWidgets('the contact not reachable: try again; an older daemon: it plays once it has arrived', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    _os(tmp);
    final f = _described(d, 42, jordan);
    d.playError = XErrorCode.network;
    await _host(t, m, FileRow(f, outgoing: false));
    await t.tap(find.byKey(Key('chat-media-play-${_k(f)}')));
    await _settle(t);
    expect(find.text(en.mediaPlayRetry), findsOneWidget);
    d.playError = XErrorCode.unknownCommand;
    await t.tap(find.byKey(Key('chat-media-play-${_k(f)}')));
    await _settle(t);
    expect(d.calls.where((c) => c == 'file_play'), hasLength(2), reason: 'a tap tries again');
    expect(find.text(en.mediaPlayLater), findsOneWidget);
    expect(find.text(en.mediaPlayRetry), findsNothing);
  });

  testWidgets('a player the OS refuses: it plays once it has arrived', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    _os(tmp).failStream = true;
    final f = _described(d, 43, jordan);
    await _host(t, m, FileRow(f, outgoing: false));
    await t.tap(find.byKey(Key('chat-media-play-${_k(f)}')));
    await _settle(t);
    expect(m.earlyPlayOf(f.id), EarlyPlayState.later);
    expect(find.text(en.mediaPlayLater), findsOneWidget);
  });

  testWidgets('no early play below level 3, for a photo, a refused check, a saved file, or without the OS player',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    _os(tmp);
    final low = _described(d, 44, ryan);
    final photo = _described(d, 45, jordan, durationMs: null);
    final suspicious = _described(d, 46, emily, state: 'checked', verdict: 'suspicious');
    final unverified = _described(d, 47, emily, state: 'checked', labels: ['media_unverified']);
    final ok = _described(d, 48, jordan);
    // The window's rule, per reason (the daemon decides again on every byte)
    expect(m.earlyPlayable(low, 2), isFalse, reason: 'level 2');
    expect(m.earlyPlayable(photo, 3), isFalse, reason: 'a photo has no length');
    expect(m.earlyPlayable(suspicious, 4), isFalse, reason: 'the check did not pass it');
    expect(m.earlyPlayable(unverified, 4), isFalse, reason: 'its container was not checked whole');
    expect(m.earlyPlayable(ok, 3), isTrue);
    final saved = FileInfo(
        id: ok.id,
        contact: ok.contact,
        linkId: ok.linkId,
        direction: 'in',
        name: ok.name,
        size: ok.size,
        blake3: ok.blake3,
        state: 'accepted',
        createdMs: ok.createdMs,
        media: ok.media);
    expect(m.earlyPlayable(saved, 3), isFalse, reason: 'a saved file plays from where it was saved');
    await _host(t, m, Column(children: [for (final f in [low, photo, suspicious]) FileRow(f, outgoing: false)]));
    for (final f in [low, photo, suspicious]) {
      expect(find.byKey(Key('chat-media-play-${_k(f)}')), findsNothing, reason: f.name);
    }
    MediaShow.instance = null;
    expect(m.earlyPlayable(ok, 3), isFalse, reason: 'no player on this computer (Linux)');
    expect(d.calls, isNot(contains('file_play')));
  });

  group('the channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('antenna/media');
    const codec = StandardMethodCodec();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    /// The player asking the Dart side for bytes, as the Swift resource loader does.
    Future<Object?> ask(String method, Map<String, Object?> args) async {
      final reply = Completer<ByteData?>();
      await messenger.handlePlatformMessage(
          'antenna/media', codec.encodeMethodCall(MethodCall(method, args)), reply.complete);
      return codec.decodeEnvelope((await reply.future)!);
    }

    test('the player\'s ranges come only from the stream\'s reader, by its token', () async {
      final opened = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(channel, (c) async {
        opened.add(c.arguments as Map<Object?, Object?>);
        return null;
      });
      final asked = <(int, int)>[];
      await const ChannelMediaShow(phone: false).playStream(
          id: 'ab' * 16,
          size: 100,
          mime: 'video/mp4',
          title: 'IMG_1.MP4',
          read: (o, n) async {
            asked.add((o, n));
            return Uint8List.fromList(List.filled(n, 7));
          });
      final args = opened.single;
      expect((args['size'], args['mime'], args['title']), (100, 'video/mp4', 'IMG_1.MP4'));
      expect(args.containsKey('path'), isFalse, reason: 'no file on disk for the player');
      final stream = args['stream']! as String;
      expect(await ask('readRange', {'stream': stream, 'offset': 10, 'len': 3}), Uint8List.fromList([7, 7, 7]));
      expect(asked, [(10, 3)]);
      // Another token, a negative offset or an empty range: an error, never bytes
      for (final bad in [
        {'stream': 'nope', 'offset': 0, 'len': 1},
        {'stream': stream, 'offset': -1, 'len': 1},
        {'stream': stream, 'offset': 0, 'len': 0},
      ]) {
        await expectLater(ask('readRange', bad), throwsA(isA<PlatformException>()), reason: '$bad');
      }
      // A closed stream reads nothing more
      await ask('streamClosed', {'stream': stream});
      await expectLater(
          ask('readRange', {'stream': stream, 'offset': 0, 'len': 1}), throwsA(isA<PlatformException>()));
      expect(asked, [(10, 3)]);
    });
  });
}

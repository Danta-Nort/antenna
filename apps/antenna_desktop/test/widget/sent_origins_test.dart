// SPDX-License-Identifier: AGPL-3.0-only
// A computer sends from the person's own file, which stays where it is. The window remembered where only for the
// session: after a restart a video it sent fell to its file's row and Open had nothing to open. `SentOrigins` keeps
// the path across restarts (only the path, never the file); a deleted message forgets it and leaves the file alone.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/sent_origins.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/message_targets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final _mov = [0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 2, 0, ...'qt  '.codeUnits, ...List.filled(64, 7)];

final _mia = contact('Mia Chen', 71, trust: 4);

/// The Mac's decoders and player (D-165): a poster and a length for any video.
final class _Os implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(64, 36), width: 1920, height: 1080, durationMs: 9000);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory dir;
  final originsBefore = SentOrigins.instance;
  final shownBefore = MediaShow.instance;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-sent-origins-');
    SentOrigins.instance = SentOrigins('${dir.path}/sent-origins');
    MediaShow.instance = _Os();
  });
  tearDown(() {
    SentOrigins.instance = originsBefore;
    MediaShow.instance = shownBefore;
    dir.deleteSync(recursive: true);
  });

  Future<(AppModel, FakeDaemon)> computer([FakeDaemon? daemon]) async {
    final d = daemon ?? (FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory())..shareAsNode = true);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    return (m, d);
  }

  Future<FileInfo> send(AppModel m, FakeDaemon d, File file) async {
    await m.shareFile(_mia.linkId, file.path);
    for (final h in d.historyMap[_mia.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: _mia.label, linkId: _mia.linkId, message: h));
    }
    return m.files.values.singleWhere((f) => f.name == file.uri.pathSegments.last);
  }

  test('a video sent from the Mac is still a video after a restart, and Open still finds the file', () async {
    final (m, d) = await computer();
    final movie = File('${dir.path}/Movies/Beach walk.mov')
      ..createSync(recursive: true)
      ..writeAsBytesSync(_mov);
    final f = await send(m, d, movie);
    expect(m.localFileOf(f), movie.path);
    expect(fileLookOf(m, f), FileLook.video);

    // A restart: a new window over the same daemon knows nothing of this session
    final (again, _) = await computer(d);
    final g = again.files[f.id] ?? f;
    expect(again.localFileOf(g), movie.path, reason: 'the person\'s file, where it still is');
    expect(fileLookOf(again, g), FileLook.video, reason: 'a video, not its file\'s row');
  });

  test('a document sent from the Mac opens after a restart; once moved away it is the row it was', () async {
    final (m, d) = await computer();
    final doc = File('${dir.path}/Documents/Lease.pdf')
      ..createSync(recursive: true)
      ..writeAsStringSync('%PDF-1.7\n');
    final f = await send(m, d, doc);
    final (again, _) = await computer(d);
    expect(again.localFileOf(again.files[f.id] ?? f), doc.path);

    doc.deleteSync();
    final (third, _) = await computer(d);
    expect(third.localFileOf(third.files[f.id] ?? f), isNull, reason: 'a path is only kept, never trusted');
  });

  for (final everyone in [true, false]) {
    test('deleted ${everyone ? 'for everyone' : 'for me'}, the record goes and the person\'s file stays', () async {
      final (m, d) = await computer();
      final movie = File('${dir.path}/Movies/Kids.mov')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_mov);
      final f = await send(m, d, movie);
      expect(SentOrigins.instance!.pathOf(f.id), movie.path);

      await m.deleteMessages([targetOfFile(m, f)!], everyone: everyone);
      expect(SentOrigins.instance!.pathOf(f.id), isNull);
      expect(movie.existsSync(), isTrue, reason: 'never the person\'s file');
      final (again, _) = await computer(d);
      expect(again.localFileOf(f), isNull);
    });
  }

  group('SentOrigins', () {
    test('keeps only a daemon\'s file ID and an absolute path', () {
      final s = SentOrigins.instance!;
      final id = hex(0xA7, 32);
      s.remember(id, '/Users/me/Movies/a.mov');
      expect(s.pathOf(id), '/Users/me/Movies/a.mov');
      s.remember('../../etc', '/Users/me/b.mov');
      s.remember(hex(0xA8, 32), 'relative/c.mov');
      s.remember(hex(0xA9, 32), '/Users/me/two\nlines.mov');
      expect(Directory(s.root).listSync().map((e) => e.uri.pathSegments.last), [id]);
      expect(s.pathOf('../../etc'), isNull);
      s.forget(id);
      expect(s.pathOf(id), isNull);
    });

    test('a computer\'s folder; a phone keeps none', () {
      expect(SentOrigins.forEnv({'HOME': '/Users/me'}, macos: true, phone: false)?.root,
          '/Users/me/Library/Application Support/Antenna/sent-origins');
      expect(SentOrigins.forEnv({'HOME': '/home/me'}, macos: false, phone: false)?.root,
          '/home/me/.local/share/antenna/sent-origins');
      expect(SentOrigins.forEnv({'HOME': '/home/me', 'XDG_DATA_HOME': '/data'}, macos: false, phone: false)?.root,
          '/data/antenna/sent-origins');
      expect(SentOrigins.forEnv({'HOME': '/var/mobile'}, phone: true), isNull);
      expect(SentOrigins.forEnv({}, macos: true, phone: false), isNull);
    });
  });
}

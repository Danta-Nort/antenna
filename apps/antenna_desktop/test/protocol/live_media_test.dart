// SPDX-License-Identifier: AGPL-3.0-only
// A camera video described to the window against real antennad (D-165, CONTROL §14 "Media", PROTOCOL §27): a contact
// at level 3 sends the HDR video fixture and describes it (`file_media`: its shown size, its length, a poster JPEG);
// the window's record of the file carries the description before anyone accepted it, the conversation shows it as a
// placeholder, and the poster the window gets (`file_poster`) is the daemon's rebuilt JPEG, never the contact's bytes.
// Then the video plays from the placeholder before the owner accepted it (D-166): `file_play` checks its index, and the
// player's reads (`file_range`) are the sent file's bytes. A video message (D-213): a square MP4 named
// `circle-….mp4`, described like any video, arrives with its name, size and length and is a circle on the other side.
// A person's video the check passes is saved by the node itself (D-165 as built, 2026-12-02): the test of what the
// window has before the accept keeps the decision step on the receiving node (`--hold-person-files`).
// Run: ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_media_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/early_play.dart';
import 'package:antenna_desktop/state/media.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

// ignore_for_file: avoid_print

Future<void> until(bool Function() cond, {Duration timeout = const Duration(seconds: 40), String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// The system's player as the window sees it: what it read through the daemon (D-166).
final class _Player implements MediaShow {
  final reads = <(int, Uint8List)>[];
  (String, int, String)? opened;

  @override
  Future<void> playStream(
      {required String id,
      required int size,
      required String mime,
      required String title,
      required Future<Uint8List> Function(int offset, int len) read}) async {
    opened = (id, size, mime);
    // As AVFoundation does with a camera's file: the head, then the index at the end, then the first samples
    for (final (o, n) in [(0, 64), (size - 4096, 4096), (28, 300000)]) {
      reads.add((o, await read(o, n)));
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The camera fixtures (crates/antenna-files/tests/corpus/media).
File corpus(String name) => File('${Directory.current.path}/../../crates/antenna-files/tests/corpus/media/$name');

void main() {
  final antennad = findXd();

  test('a described video: its size, length and rebuilt poster reach the window before the file is accepted', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!, holdPersonFiles: true);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    final m = AppModel(connector: XControlClient.new, socketPath: alice.socket, factsEvery: const Duration(seconds: 1));
    XDialog? bobSession;
    try {
      await a.init(alice.password);
      await b.init(bob.password);
      bobSession = await openOwnerSession(b, bob.password);
      await m.connect();
      expect(await m.login(alice.password), isNull);
      a.sessionToken = m.daemon.sessionToken;
      final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'bob', password: alice.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(b.open(JoinRequest(
        link: created.link,
        trust: 3,
        label: 'alice',
        connectTimeoutMs: 5000,
        password: bob.password,
      )));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;
      await until(() => m.contacts.isNotEmpty && m.subscribed, what: 'contact in the window');

      final video = File('${root.path}/IMG_0002.MOV')..writeAsBytesSync(corpus('video-hdr.mov').readAsBytesSync());
      final poster = corpus('poster.jpg').readAsBytesSync();
      final sent = await b.shareFile('alice', video.path);
      expect(
          await b.fileMedia(id: sent.id, width: 1280, height: 720, durationMs: 2000, posterJpeg: poster), isTrue,
          reason: 'both nodes have media/0');

      await until(() => m.files[sent.id]?.media != null && m.files[sent.id]?.state == 'checked',
          timeout: const Duration(seconds: 60), what: 'the described video checked in the window');
      final f = m.files[sent.id]!;
      expect((f.media!.width, f.media!.height, f.media!.durationMs, f.media!.poster), (1280, 720, 2000, true));
      expect(f.mime, 'video/quicktime');
      expect(fileLookOf(m, f), FileLook.mediaPending, reason: 'a placeholder with the decision under it');
      final shown = await m.posterOf(f);
      expect(shown, isNotNull);
      expect(shown!.sublist(0, 3), [0xFF, 0xD8, 0xFF], reason: 'a JPEG');
      expect(shown, isNot(equals(poster)), reason: 'rebuilt by the daemon, never the contact\'s bytes');
      print('POSTER: sent ${poster.length} bytes, shown ${shown.length} bytes (rebuilt)');

      // D-166: it plays from the placeholder, before the owner accepted it, from the daemon's verified ranges only
      final player = _Player();
      MediaShow.instance = player;
      addTearDown(() => MediaShow.instance = null);
      final level = m.contactById(f.linkId)?.trust ?? 0;
      expect(m.earlyPlayable(f, level), isTrue, reason: 'level $level, checked clean, a length');
      await m.playEarly(f);
      expect(m.earlyPlayOf(f.id), EarlyPlayState.idle);
      final bytes = video.readAsBytesSync();
      expect(player.opened, (f.id, bytes.length, 'video/quicktime'));
      for (final (o, got) in player.reads) {
        expect(got, bytes.sublist(o, (o + got.length).clamp(0, bytes.length)), reason: 'the sent bytes at $o');
        expect(got, isNotEmpty);
      }
      expect(m.files[sent.id]?.state, 'checked', reason: 'played while it still waits for the owner');
      final read = player.reads.fold<int>(0, (n, r) => n + r.$2.length);
      print('EARLY PLAY: ${player.reads.length} reads, $read bytes');
    } on TimeoutException {
      print('ALICE LOG:\n${alice.log}\nBOB LOG:\n${bob.log}');
      rethrow;
    } finally {
      m.dispose();
      await bobSession?.cancel();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, skip: antennad == null ? 'needs antennad' : false, timeout: const Timeout(Duration(minutes: 3)));

  test('a video message: a square circle-….mp4 arrives with its name, size and length and is a circle (D-213)', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    final m = AppModel(connector: XControlClient.new, socketPath: alice.socket, factsEvery: const Duration(seconds: 1));
    XDialog? bobSession;
    try {
      await a.init(alice.password);
      await b.init(bob.password);
      bobSession = await openOwnerSession(b, bob.password);
      await m.connect();
      expect(await m.login(alice.password), isNull);
      a.sessionToken = m.daemon.sessionToken;
      final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'bob', password: alice.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(b.open(JoinRequest(
        link: created.link,
        trust: 3,
        label: 'alice',
        connectTimeoutMs: 5000,
        password: bob.password,
      )));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;
      await until(() => m.contacts.isNotEmpty && m.subscribed, what: 'contact in the window');

      // As the phone sends one: the take under the recorder's name, then its description (square, its length, a poster)
      const name = 'circle-20261203-101500.mp4';
      final take = File('${root.path}/$name')..writeAsBytesSync(corpus('circle.mp4').readAsBytesSync());
      final sent = await b.shareFile('alice', take.path);
      expect(
          await b.fileMedia(
              id: sent.id, width: 720, height: 720, durationMs: 1000, posterJpeg: corpus('poster.jpg').readAsBytesSync()),
          isTrue);

      // Checked and waiting for the owner, or saved by the node itself (a person kept Normal or closer, D-165 as built)
      try {
        await until(
            () =>
                m.files[sent.id]?.media != null &&
                (m.files[sent.id]?.state == 'checked' || m.files[sent.id]?.state == 'accepted'),
            timeout: const Duration(seconds: 60),
            what: 'the circle checked in the window');
      } on TimeoutException {
        final x = m.files[sent.id];
        print('CIRCLE STATE: ${x?.state} media=${x?.media != null} verdict=${x?.verdict} labels=${x?.labels} '
            'files=${m.files.values.map((f) => '${f.name}:${f.state}').toList()}');
        rethrow;
      }
      var f = m.files[sent.id]!;
      expect(f.name, name, reason: 'the name, which says circle, arrives as it was sent');
      expect(f.size, take.lengthSync());
      expect(f.mime, 'video/mp4', reason: 'the check types it a video by its bytes');
      expect(f.verdict, 'clean');
      expect((f.media!.width, f.media!.height, f.media!.durationMs), (720, 720, 1000));
      expect(isVideoNote(f), isTrue, reason: 'the one classifier: a video, named circle, square');
      expect(fileLookOf(m, f), FileLook.circle, reason: 'from level 3, before or after the accept');
      if (f.state != 'accepted') expect(await m.acceptFile(f.id), isNull);
      await until(() => m.files[sent.id]?.state == 'accepted', what: 'saved');
      f = m.files[sent.id]!;
      expect(fileLookOf(m, f), FileLook.circle);
      expect(File(m.localFileOf(f)!).readAsBytesSync(), take.readAsBytesSync(), reason: 'the original bytes');
      print('CIRCLE: ${f.name}, ${f.size} bytes, ${f.media!.durationMs} ms, ${f.mime}');
    } on TimeoutException {
      print('ALICE LOG:\n${alice.log}\nBOB LOG:\n${bob.log}');
      rethrow;
    } finally {
      m.dispose();
      await bobSession?.cancel();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, skip: antennad == null ? 'needs antennad' : false, timeout: const Timeout(Duration(minutes: 3)));
}

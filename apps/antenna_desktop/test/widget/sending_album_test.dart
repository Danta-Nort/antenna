// SPDX-License-Identifier: AGPL-3.0-only
// Several photos sent at once on the phone (T-26): the moment Send is tapped they are pictures in the chat, one album
// in the order picked, each with its sending mark, and none is a file row with "Cancel sending"; they stay that one
// album once the daemon has them all, a picture larger than the window reads (a long screenshot) included. A photo
// that did not go keeps its tile with what went wrong and Retry; one still waiting its turn can be taken out.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/attachments.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => false;

  @override
  Future<String?> scanQr({String prompt = ''}) async => null;

  @override
  Future<String?> pickMedia() async => null;
}

final en = l10nFor('en');

/// The order the tester picked them in; the last is a PNG larger than the window reads for a preview.
const _picked = ['IMG_3393.jpeg', 'IMG_3391.jpeg', 'IMG_3394.png', 'IMG_3392.png'];

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('antenna-sending-album-'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// The phone's chat with Emily, the four photos waiting in its composer.
  Future<(AppModel, FakeDaemon)> chat(WidgetTester t) async {
    final assets = 'test/goldens/assets';
    final bytes = {
      'IMG_3393.jpeg': File('$assets/photo_square.jpg').readAsBytesSync(),
      'IMG_3391.jpeg': File('$assets/photo_wide.jpg').readAsBytesSync(),
      'IMG_3394.png': plainPng(1200, 900),
      'IMG_3392.png': storedPng(3400, 3400),
    };
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..shareAsNode = true;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    for (final name in _picked) {
      final f = File('${dir.path}/$name')..writeAsBytesSync(bytes[name]!);
      m.stageAttachment(emily.linkId, StagedFile(f.path));
    }
    await t.pump();
    return (m, d);
  }

  /// Real work (files, the engine's decoding) outside the fake clock, then a few frames.
  Future<void> settle(WidgetTester t, [int ms = 300]) async {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// The node's event for the offer it put into the history last (it may come a moment after the daemon's reply).
  void offerArrives(AppModel m, FakeDaemon d) => m.handleEvent(
      MessageEvent(contact: emily.label, linkId: emily.linkId, message: d.historyMap[emily.linkId]!.last));

  /// The one album in the chat, its pictures in order: those the daemon has, then those still going.
  List<String> album(WidgetTester t) {
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
    final a = t.widget<ChatAlbum>(find.byType(ChatAlbum));
    return [for (final f in a.files) f.name, for (final s in a.sending) s.name];
  }

  void noFileRows() {
    expect(find.byType(FileRowCompact), findsNothing, reason: 'no photo is a file row');
    expect(find.text(en.filesWithdraw), findsNothing, reason: 'no "Cancel sending" row');
  }

  testWidgets('four photos are one album in the chat the moment Send is tapped, and stay one once sent (T-26)',
      (t) async {
    final (m, d) = await chat(t);
    // The daemon is still hashing the first, the others wait their turn
    for (final name in _picked) {
      d.shareHolds[name] = Completer<void>();
    }
    await t.tap(find.byKey(const Key('send')));
    await t.pump();
    expect(album(t), _picked, reason: 'all four at once, in the order picked');
    expect(find.byType(SendingTile), findsNWidgets(4));
    expect(find.byType(AttachmentTile), findsNothing, reason: 'the composer let them go');
    noFileRows();

    d.shareHolds[_picked.first]!.complete();
    await settle(t);
    expect(d.shared.map((p) => p.split('/').last), ['IMG_3393.jpeg'], reason: 'the first went, the others wait');
    expect(album(t), _picked, reason: 'the sent one is the album\'s first picture, before its offer is in the chat');
    expect(find.byType(SendingTile), findsNWidgets(3));
    noFileRows();
    offerArrives(m, d);
    await settle(t);
    expect(album(t), _picked, reason: 'its offer in the chat: still one album');
    noFileRows();

    for (final name in _picked.skip(1)) {
      d.shareHolds[name]!.complete();
      await settle(t);
      offerArrives(m, d);
      await settle(t);
      expect(album(t), _picked, reason: 'after $name');
      noFileRows();
    }
    expect(d.shared.map((p) => p.split('/').last), _picked, reason: 'sent in the order picked');
    expect(find.byType(SendingTile), findsNothing);
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files.map((f) => f.messageId), everyElement(isNotNull));

    // Each kept its preview copy, the PNG over the window's read limit as well (read by the engine from its file)
    await settle(t, 1500);
    for (final f in m.files.values.where((f) => !f.incoming)) {
      expect(SentPreviews.instance!.has(f.linkId, f.id), isTrue, reason: f.name);
    }
    expect(album(t), _picked, reason: 'with the previews made: the same album');
    noFileRows();
  });

  testWidgets('a photo that did not go keeps its tile with Retry; one waiting its turn can be taken out', (t) async {
    final (m, d) = await chat(t);
    d.shareErrors['${dir.path}/IMG_3391.jpeg'] = const XControlException('file_quota_exceeded', 'the daily volume');
    d.shareHolds['IMG_3394.png'] = Completer<void>();
    await t.tap(find.byKey(const Key('send')));
    await settle(t);
    final staged = m.sendingIn(emily.linkId).going;
    final failed = staged.firstWhere((a) => a.name == 'IMG_3391.jpeg');
    final waiting = staged.firstWhere((a) => a.name == 'IMG_3392.png');
    expect(find.byKey(Key('chat-sending-failed-${failed.id}')), findsOneWidget, reason: 'the red mark on its tile');
    expect(find.text(en.filesErrQuota), findsOneWidget, reason: 'why, across the tile\'s foot');
    expect(find.byKey(Key('chat-sending-cancel-${waiting.id}')), findsOneWidget, reason: 'not its turn yet: ✕');
    expect(find.byType(AttachmentTile), findsNothing, reason: 'the composer stays empty');

    await t.tap(find.byKey(Key('chat-sending-cancel-${waiting.id}')));
    await t.pump();
    d.shareHolds['IMG_3394.png']!.complete();
    await settle(t);
    expect(d.shared.map((p) => p.split('/').last), ['IMG_3393.jpeg', 'IMG_3391.jpeg', 'IMG_3394.png'],
        reason: 'the photo taken out never went');
    expect(find.byKey(Key('chat-sending-${waiting.id}')), findsNothing);
    expect(find.byKey(Key('chat-sending-${failed.id}')), findsOneWidget, reason: 'the failed one is still there');

    d.shareErrors.clear();
    await t.tap(find.byKey(Key('chat-sending-failed-${failed.id}')));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.byKey(Key('chat-sending-retry-${failed.id}')));
    await t.pump(const Duration(milliseconds: 300));
    await settle(t);
    expect(d.shared.map((p) => p.split('/').last).last, 'IMG_3391.jpeg', reason: 'Retry sent it');
    expect(find.byType(SendingTile), findsNothing);
    expect(m.stagedOf(emily.linkId), isEmpty);
  });
}

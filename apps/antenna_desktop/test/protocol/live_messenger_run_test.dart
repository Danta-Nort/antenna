// SPDX-License-Identifier: AGPL-3.0-only
// The messenger's fundamentals on a real two-sided run: two REAL `antennad` nodes paired over loopback, Alice's and
// Bob's phone screens drawn from their own daemons. Alice writes, Bob reads and answers, and each screen is checked as a
// person sees it: mine on the right and theirs on the left at any length, a delivery mark on every message of mine,
// a long message read in its own bubble (no "Show all", no sheet); then two photos and a voice note sent together
// read as one group on both sides, and the viewer pages between the photos; the voice note shows its length on the
// receiving side, from its file when the sender's window shared it plainly, and with the sender's waveform when it went
// through the window's voice send (D-218). With ANTENNA_RUN_SHOTS=<dir> each screen
// is also saved as a PNG for a person to look at (the viewer mid-swipe too). Needs ffmpeg for the voice note.
// Run: ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_messenger_run_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/voice_notes.dart' show VoiceNotes;
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/camera_media.dart' show durationLabel;
import 'package:antenna_desktop/state/voice.dart' show isVoiceNote;
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/voice_bubble.dart' show VoiceWaveform;
import 'package:antenna_desktop/ui/widgets/badges.dart' show DeliveryMark;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/fake_voice.dart';
import '../support/xd_harness.dart';

const _phone = Size(390, 844);

/// About two thousand characters: a few screens of a phone, as the release notes the owner reads in a chat.
final _long = [
  for (var i = 1; i <= 24; i++)
    'Point $i: the build changes how messages look on the phone, and this line is long enough to wrap twice.',
].join('\n');

Future<void> _pair(XControlClient a, XdNode alice, XControlClient b, XdNode bob) async {
  final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'bob', password: alice.password)));
  final created = await inv.next<InviteCreated>();
  final join = Events(b.open(
      JoinRequest(link: created.link, trust: 3, label: 'alice', connectTimeoutMs: 5000, password: bob.password)));
  final sas = await inv.next<SasEvent>();
  await join.next<NeedInput>((e) => e.isSasCode);
  join.dialog.input(SasCodeInput(sas.code));
  await inv.next<NeedInput>((e) => e.isConfirm);
  inv.dialog.input(ConfirmInput(true, code: sas.code));
  await join.dialog.result;
}

void main() {
  final antennad = findXd();

  testWidgets('two real sides: sides, marks, a long message in its bubble, photos with a voice note, the viewer',
      (t) async {
    final shots = Platform.environment['ANTENNA_RUN_SHOTS'];
    // A phone plays voice messages: its player stands in (no sound in a test)
    VoiceNotes.instance = FakeVoiceNotes();
    late Directory root;
    late XdNode alice, bob;
    late XControlClient a, b;
    late AppModel ma, mb;
    await t.runAsync(() async {
      root = await tempRoot();
      alice = XdNode('alice', root, antennad!);
      bob = XdNode('bob', root, antennad);
      await Future.wait([alice.start(), bob.start()]);
      a = XControlClient(alice.socket);
      b = XControlClient(bob.socket);
      await a.init(alice.password);
      await b.init(bob.password);
      await openOwnerSession(a, alice.password);
      await openOwnerSession(b, bob.password);
      await _pair(a, alice, b, bob);
      ma = AppModel(connector: XControlClient.new, socketPath: alice.socket, factsEvery: const Duration(seconds: 1))
        ..phone = true;
      mb = AppModel(connector: XControlClient.new, socketPath: bob.socket, factsEvery: const Duration(seconds: 1))
        ..phone = true;
      for (final (m, pw) in [(ma, alice.password), (mb, bob.password)]) {
        await m.connect();
        expect(await m.login(pw), isNull);
      }
    });
    addTearDown(() async {
      await t.runAsync(() async {
        VoiceNotes.instance = null;
        ma.dispose();
        mb.dispose();
        await Future.wait([alice.stop(), bob.stop()]);
        await root.delete(recursive: true);
      });
    });

    /// Real time passes (the daemons, the subscription), then the screen catches up, until [cond] or 30 s.
    Future<void> until(bool Function() cond, String what) async {
      final sw = Stopwatch()..start();
      while (!cond()) {
        if (sw.elapsed > const Duration(seconds: 30)) throw TimeoutException('timeout: $what');
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    // Alice writes a short line and the long one; Bob answers short; Alice says one more short line
    final sent = <String>[];
    await t.runAsync(() async {
      for (final (from, to, text) in [
        (a, 'bob', 'On my way'),
        (a, 'bob', _long),
        (b, 'alice', 'Ok, see you'),
        (a, 'bob', 'Here'),
      ]) {
        sent.add((await from.send(to, text, wait: const Duration(seconds: 15))).id);
      }
    });

    /// A chat on screen tells its daemon what the person saw (`mark_read`, D-185) from inside the test's fake time, and
    /// each such call opens its connection with a connect timeout: a timer of the fake clock. Real time passes and the
    /// screen catches up until those calls are done, so no timer is left when the test ends.
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await t.pump();
      }
    }

    Future<void> save(String name) async {
      if (shots == null) return;
      final img = await t.runAsync(() => captureImage(find.byType(MaterialApp).evaluate().first));
      final png = await t.runAsync(() => img!.toByteData(format: ui.ImageByteFormat.png));
      await t.runAsync(() async {
        await Directory(shots).create(recursive: true);
        await File('$shots/$name.png').writeAsBytes(png!.buffer.asUint8List());
      });
    }

    Finder keyed(String prefix) =>
        find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith(prefix));

    Future<void> screen(AppModel m, String who, {bool media = false}) async {
      t.view.physicalSize = _phone * 2;
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      await t.runAsync(() => m.select(m.contacts.single.linkId));
      await t.pumpWidget(XApp(
        key: Key('app-$who'),
        model: m,
        appearance: Appearance(initial: ThemeChoice.dark),
        home: const Scaffold(body: SafeArea(child: ChatView(header: false))),
      ));
      final link = m.contacts.single.linkId;
      await until(() => sent.every((id) => m.chats[link]?.byId(id) != null), "$who's window has every message");
      if (media) {
        // New ones below come with the jump button, as in any messenger: go down to them
        await until(() => find.byKey(const Key('chat-jump-bottom-tap')).evaluate().isNotEmpty ||
            keyed('voice-caption-').evaluate().isNotEmpty, '$who: the new files below or on screen');
        if (find.byKey(const Key('chat-jump-bottom-tap')).evaluate().isNotEmpty) {
          await t.tap(find.byKey(const Key('chat-jump-bottom-tap')));
          await t.pump(const Duration(milliseconds: 800));
        }
        // The voice note is drawn under the photos, as their caption, once both sides have the files
        await until(() => keyed('voice-caption-').evaluate().isNotEmpty, '$who: the voice note under the photos');
        await until(() => keyed('chat-picture-img-').evaluate().length >= 2, '$who: both photos drawn');
      }
      // Every message of mine carries its mark once the other side has it
      await until(
          () => [for (final e in m.chats[link]!.entries) if (e.outgoing) e].every((e) => e.delivery != null),
          "$who's marks");
      await t.pump(const Duration(milliseconds: 400));

      final width = _phone.width;
      final chat = m.chats[link]!;
      if (!media) {
        for (final id in sent) {
          final e = chat.byId(id)!;
          final words = find.byKey(Key('bubble-text-$id'));
          if (words.evaluate().isEmpty) continue; // scrolled away: the long one pushes the first up
          final r = t.getRect(words);
          final line = e.text.split('\n').first;
          if (e.outgoing) {
            expect(r.right, greaterThan(width - 60), reason: '$who: mine "$line" on the right ($r)');
          } else {
            expect(r.left, lessThan(60), reason: '$who: theirs "$line" on the left ($r)');
          }
        }
        // The long message reads in its bubble: no "Show all", and no sheet or page above the chat
        expect(find.byKey(Key('show-all-${sent[1]}')), findsNothing, reason: '$who: the long message is whole');
        expect(find.textContaining('Point 24:', findRichText: true), findsWidgets,
            reason: "$who: the long message's last line is in the bubble");
      } else {
        final group = t.getRect(find.byKey(const Key('album-caption')).last);
        final mine = who == 'alice';
        if (mine) {
          expect(group.right, greaterThan(width - 60), reason: '$who: my photos with the voice note on the right');
        } else {
          expect(group.left, lessThan(60), reason: '$who: their photos with the voice note on the left');
        }
      }
      // A mark on every message of mine on the screen; an album with its voice note carries one, in its corner, as
      // a messenger draws a group
      for (final e in chat.entries.where((e) => e.outgoing && !e.isFile)) {
        final row = find.byKey(Key('message-row-${e.id}'));
        if (row.evaluate().isEmpty) continue;
        expect(find.descendant(of: row, matching: find.byType(DeliveryMark)), findsOneWidget,
            reason: '$who: a mark on my text "${e.text.split('\n').first}" (${e.delivery})');
      }
      if (media && who == 'alice') {
        expect(find.descendant(of: find.byKey(const Key('album-caption')).last, matching: find.byType(DeliveryMark)),
            findsOneWidget,
            reason: 'alice: one mark on my photos with the voice note');
      }
      await save(media ? '$who-2-media' : '$who-1-texts');

      if (media && who == 'bob') {
        // The voice note went from Alice's window as a plain file, with no description: Bob's own node read its length
        // from the file, and the bubble says it, never 0:00 (D-218)
        final voice = m.files.values.where((f) => f.incoming && isVoiceNote(f)).single;
        final k = voice.id.substring(0, 8);
        await until(() => (m.files[voice.id]?.media?.durationMs ?? 0) > 0, 'bob: the voice note\'s length');
        final ms = m.files[voice.id]!.media!.durationMs!;
        expect(ms, inInclusiveRange(2900, 3200), reason: 'bob: the 3 s voice note\'s length from its container');
        await until(() => find.byKey(Key('voice-time-$k')).evaluate().isNotEmpty, 'bob: the voice note\'s time');
        expect(t.widget<Text>(find.byKey(Key('voice-time-$k'))).data, durationLabel(ms));
        expect(find.text('0:00'), findsNothing, reason: 'bob: never 0:00');
        // The viewer: open the first photo, then drag half a page and look
        await t.tap(keyed('chat-picture-img-').first);
        await t.pump(const Duration(milliseconds: 600));
        final g = await t.startGesture(const Offset(300, 420));
        for (var i = 0; i < 10; i++) {
          await g.moveBy(const Offset(-19.5, 0));
          await t.pump(const Duration(milliseconds: 16));
        }
        await save('bob-3-viewer-mid-swipe');
        await g.up();
        await t.pump(const Duration(milliseconds: 600));
        await save('bob-4-viewer-second');
      }
      await t.pumpWidget(const SizedBox());
    }

    await screen(ma, 'alice');
    await screen(mb, 'bob');

    // Two photos and a voice note, one after the other, as the send review sends them
    await t.runAsync(() async {
      final dir = await Directory('${root.path}/media').create();
      final voice = '${dir.path}/voice.m4a';
      final r = await Process.run('ffmpeg', [
        '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=330:duration=3', '-c:a', 'aac', //
        '-b:a', '48k', voice,
      ]);
      expect(r.exitCode, 0, reason: 'ffmpeg makes the voice note: ${r.stderr}');
      for (final path in [File('test/goldens/assets/photo_wide.jpg').absolute.path, File('test/goldens/assets/photo_square.jpg').absolute.path, voice]) {
        // Through Alice's window, as the phone sends them (its own copy of each picture for the chat)
        await ma.shareFile(ma.contacts.single.linkId, path);
      }
    });
    await screen(ma, 'alice', media: true);
    await screen(mb, 'bob', media: true);

    // A voice note through Alice's window's own send (`sendVoice`: the file, then its length and waveform): Bob's
    // screen shows its length and the waveform Alice described, as the sender's does (D-218, the owner's report of
    // 0:00 and a flat line on the receiving phone)
    final wave = [for (var i = 0; i < 64; i++) (i * 37) % 256];
    late String id;
    await t.runAsync(() async {
      final path = '${root.path}/media/voice-20261204-120000.m4a';
      final r = await Process.run('ffmpeg', [
        '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=220:duration=2', '-c:a', 'aac', //
        '-b:a', '48k', path,
      ]);
      expect(r.exitCode, 0, reason: 'ffmpeg makes the voice note: ${r.stderr}');
      await ma.sendVoice(ma.contacts.single.linkId, path, durationMs: 2000, waveform: wave);
      id = ma.files.values.where((f) => !f.incoming && f.name == 'voice-20261204-120000.m4a').single.id;
    });
    await until(() => mb.files[id]?.media?.waveform != null, 'bob: the voice note described');
    expect(mb.files[id]!.media!.waveform, wave);
    expect(mb.files[id]!.media!.durationMs, 2000);
    t.view.physicalSize = _phone * 2;
    t.view.devicePixelRatio = 2;
    await t.pumpWidget(XApp(
      key: const Key('app-bob-voice'),
      model: mb,
      appearance: Appearance(initial: ThemeChoice.dark),
      home: const Scaffold(body: SafeArea(child: ChatView(header: false))),
    ));
    await t.pump(const Duration(milliseconds: 400));
    if (find.byKey(const Key('chat-jump-bottom-tap')).evaluate().isNotEmpty) {
      await t.tap(find.byKey(const Key('chat-jump-bottom-tap')));
      await t.pump(const Duration(milliseconds: 800));
    }
    final k = id.substring(0, 8);
    await until(() => find.byKey(Key('voice-time-$k')).evaluate().isNotEmpty, "bob: Alice's voice note on screen");
    await t.ensureVisible(find.byKey(Key('voice-time-$k')));
    await t.pump(const Duration(milliseconds: 400));
    expect(t.widget<Text>(find.byKey(Key('voice-time-$k'))).data, '0:02');
    expect(t.widget<VoiceWaveform>(find.byKey(Key('voice-wave-$k'))).waveform, wave);
    await save('bob-5-voice-note');
    await t.pumpWidget(const SizedBox());
    await settle();
  }, timeout: const Timeout(Duration(minutes: 5)));
}

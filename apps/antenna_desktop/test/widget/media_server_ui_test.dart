// SPDX-License-Identifier: AGPL-3.0-only
// Photos in the chat are pictures, never protocol (D-165, as built 2026-12-01; the owner's report of 18:19 UTC):
// (c) a file message the daemon no longer lists (a photo this node sent that the contact has answered) is its picture
//     or file, never its history line `file: … bytes … blake3 …`; one whose line cannot be read shows nothing;
// (b) on a phone, a person's photo whose original will not come says "Couldn't load — tap to try again", never
//     "Withdrawn" or "no longer offered", and the tap asks the daemon again;
// (a) the own sent photo's bubble shows the picture from the preview copy kept at send time, also after the daemon
//     forgot the transfer; a person's described photo on its way shows its preview with a thin ring, no words.

import 'dart:io';

import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

/// Ryan, kept Normal: a person whose photos arrive by themselves.
final ryanNormal = ryan.copyWith(closeness: 'normal');

/// A file message as the history gives it (CONTROL §14): its line, and nothing else of the file.
HistoryItem fileMsg(int seq, bool out, String text, {String? id}) => HistoryItem(
      seq: seq,
      id: id ?? hex(seq * 11 + 5),
      direction: out ? 'out' : 'in',
      kind: 'file',
      text: text,
      ts: ms(ago(minutes: 30 - seq)),
      localMs: ms(ago(minutes: 30 - seq)),
      lamport: seq,
      status: out ? 'delivered' : 'received',
    );

/// A file record the daemon lists.
FileInfo record(int seed, String name, String mime, String state, {bool out = false, FileMediaInfo? media}) => FileInfo(
      id: hex(0xF11E + seed, 32),
      contact: ryanNormal.label,
      linkId: ryanNormal.linkId,
      direction: out ? 'out' : 'in',
      name: name,
      size: 1500000,
      blake3: hex(0xB3B3 + seed),
      senderMime: mime,
      state: state,
      createdMs: ms(ago(minutes: 5)),
      messageId: hex(0xF11E + seed + 7),
      media: media,
    );

const _line = 'file: IMG_2069.png (198933 bytes, image/png, blake3 2504721324e00447)';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('antenna-media-ui-'));
  tearDown(() {
    SentPreviews.instance = null;
    dir.deleteSync(recursive: true);
  });

  Future<AppModel> model({required bool phone, List<FileInfo> files = const []}) async {
    final d = FakeDaemon(contacts: [for (final c in demoContacts()) c.linkId == ryan.linkId ? ryanNormal : c],
        history: demoHistory());
    for (final f in files) {
      d.fileMap[f.id] = f;
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = phone;
    await m.connect();
    return m;
  }

  /// Ryan's chat (his person chat) with [items] loaded, as a page of `history` fills it.
  Future<List<String>> chat(WidgetTester t, AppModel m, List<HistoryItem> items) async {
    t.view.physicalSize = const Size(430, 1400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    m.applyFileReceipts(items, linkId: ryan.linkId);
    m.chats[ryan.linkId] = ChatThread()..entries.addAll(items.map(ChatEntry.fromHistory));
    m.showThread(ryan.linkId, ThreadKey.person);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(builder: (context) {
            final model = AppScope.of(context);
            return ListView(children: buildTimeline(context, model, model.contactById(ryan.linkId)!));
          }),
        ),
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump(const Duration(milliseconds: 300));
    return [for (final w in t.widgetList<RichText>(find.byType(RichText))) w.text.toPlainText()];
  }

  for (final phone in [true, false]) {
    testWidgets('a file item never renders its history line (${phone ? 'phone' : 'computer'})', (t) async {
      final m = await model(phone: phone);
      final sent = fileMsg(1, true, _line);
      final texts = await chat(t, m, [sent, fileMsg(2, true, 'file: <unreadable manifest>')]);
      for (final s in texts) {
        expect(s, isNot(contains('blake3')), reason: '"$s"');
        expect(s, isNot(contains('bytes,')), reason: '"$s"');
        expect(s, isNot(contains('unreadable manifest')), reason: '"$s"');
      }
      expect(m.fileByMessage(sent.id)?.name, 'IMG_2069.png', reason: 'known as the file it was');
      expect(find.byType(FileRow), findsOneWidget, reason: 'the readable one is its file; the other shows nothing');
    });
  }

  testWidgets('own sent photo: its bubble is the picture, also once the daemon forgot the transfer', (t) async {
    final store = SentPreviews('${dir.path}/previews');
    SentPreviews.instance = store;
    final sent = fileMsg(3, true, _line);
    // The preview copy kept at send time under the message (`_keepPreview`)
    expect(store.store(ryan.linkId, sent.id, plainPng(240, 160)), isTrue);
    final m = await model(phone: true);
    await chat(t, m, [sent]);
    final f = m.fileByMessage(sent.id)!;
    expect(fileLookOf(m, f), FileLook.picture);
    expect(find.byKey(Key('chat-picture-${f.id.substring(0, 8)}')), findsOneWidget);
    expect(find.textContaining('Withdrawn'), findsNothing);
    expect(find.text(en.filesRowSent), findsNothing, reason: 'a phone says nothing of "offered" or "sent"');
  });

  testWidgets('a person\'s withdrawn photo on a phone: "Couldn\'t load — tap to try again", never "Withdrawn"; the own one '
      'stays a photo tile (T-27)',
      (t) async {
    final gone = record(7, 'IMG_3377.heic', 'image/heic', 'withdrawn');
    final mine = record(8, 'IMG_2086.jpeg', 'image/jpeg', 'withdrawn', out: true);
    final m = await model(phone: true, files: [gone, mine]);
    final texts = await chat(t, m, [
      fileMsg(7, false, 'file: IMG_3377.heic (1500000 bytes, image/heic, blake3 00ff00ff00ff00ff)', id: gone.messageId),
      fileMsg(8, true, 'file: IMG_2086.jpeg (22700 bytes, image/jpeg, blake3 00ff00ff00ff00ff)', id: mine.messageId),
    ]);
    for (final s in texts) {
      expect(s.toLowerCase(), isNot(contains('withdrawn')), reason: '"$s"');
      expect(s, isNot(contains('no longer offered')), reason: '"$s"');
    }
    expect(find.text(en.mediaLoadFailed), findsOneWidget, reason: 'the person\'s photo will not come');
    // The owner's own photo stays a photo: its tile, never a file row or "Couldn't load" (T-27)
    expect(fileLookOf(m, mine), FileLook.picture);
    expect(find.byKey(Key('chat-picture-${mine.id.substring(0, 8)}')), findsOneWidget);
    final d = (m.daemon as CoreGate).inner as FakeDaemon;
    final before = d.calls.where((c) => c == 'files_pending').length;
    await t.tap(find.byKey(Key('chat-media-failed-${gone.id.substring(0, 8)}')));
    await t.pump();
    expect(d.calls.where((c) => c == 'files_pending').length, before + 1, reason: 'the tap asks the daemon again');
  });

  testWidgets('a person\'s photo on its way: its preview with a thin ring, no words', (t) async {
    final coming = record(9, 'IMG_3400.heic', 'image/heic', 'offered',
        media: const FileMediaInfo(width: 4032, height: 3024));
    final m = await model(phone: true, files: [coming]);
    final texts = await chat(t, m, [
      fileMsg(9, false, 'file: IMG_3400.heic (1500000 bytes, image/heic, blake3 00ff00ff00ff00ff)', id: coming.messageId),
    ]);
    expect(fileLookOf(m, coming), FileLook.mediaPending);
    expect(find.byKey(Key('chat-media-ring-${coming.id.substring(0, 8)}')), findsOneWidget);
    expect(texts.join('\n'), isNot(contains(en.filesRowDownloading)));
  });
}

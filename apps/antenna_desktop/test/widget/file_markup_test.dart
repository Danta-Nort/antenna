// SPDX-License-Identifier: AGPL-3.0-only
// Markup and signing in Quick Look (D-220): a PDF opened from a chat can be marked up and signed with Apple's Markup
// on a copy; when the person saves it, the copy goes into the same chat's send review (T-29), the same Send as any
// picked file, and ✕ deletes it. The original is never changed. A document the phone sent stays on the phone, so it
// opens in Quick Look after the send and after a restart. The native side's "edited copy saved" is faked here
// (`FakeMediaShow.markUp`); `ios/Runner/MediaShowChannel.swift` is checked on the build Mac.

import 'dart:io';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/sent_files.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import 'camera_media_test.dart' show FakeMediaShow;

final _mia = contact('Mia Chen', 71, trust: 4, closeness: 'normal');
final en = l10nFor('en');

void main() {
  late Directory dir;
  late FakeMediaShow os;
  final wasPhoneOs = isPhoneOs;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-markup-');
    os = FakeMediaShow(phone: true)..dir = dir;
    // Markup's Done: Quick Look's copy, moved by the native side into a folder of its own
    var n = 0;
    os.markUp = (path) {
      final copy = File('${dir.path}/tmp/antenna-edited/u${++n}/${path.split('/').last}')
        ..createSync(recursive: true)
        ..writeAsStringSync('signed copy');
      return copy.path;
    };
    MediaShow.instance = os;
    isPhoneOs = true;
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    SentFiles.instance = SentFiles('${dir.path}/sent-files');
  });
  tearDown(() {
    MediaShow.instance = null;
    OutgoingStaging.instance = null;
    SentFiles.instance = null;
    isPhoneOs = wasPhoneOs;
    dir.deleteSync(recursive: true);
  });

  /// A PDF from [c], saved and checked clean, with its history line.
  (FileInfo, HistoryItem) pdf(ContactInfo c, int seed) {
    final saved = File('${dir.path}/in-$seed/contract.pdf')
      ..createSync(recursive: true)
      ..writeAsStringSync('%PDF-1.7 the original');
    final at = ms(ago(minutes: 5));
    final message = hex(0xE0E0 + seed);
    final f = FileInfo(
      id: hex(0xFE00 + seed, 32),
      contact: c.label,
      linkId: c.linkId,
      direction: 'in',
      name: 'contract.pdf',
      size: 21,
      blake3: hex(0xB3B3 + seed),
      senderMime: 'application/pdf',
      mime: 'application/pdf',
      verdict: 'clean',
      state: 'accepted',
      savedPath: saved.path,
      messageId: message,
      createdMs: at,
    );
    final h = HistoryItem(
        seq: 800 + seed,
        id: message,
        direction: 'in',
        kind: 'file',
        text: 'file: contract.pdf (21 bytes, application/pdf, blake3 ${hex(0xB3B3 + seed, 16)})',
        ts: at,
        localMs: at,
        lamport: 800 + seed,
        status: 'received');
    return (f, h);
  }

  Future<(AppModel, FakeDaemon)> model({List<FileInfo> files = const [], void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _mia], history: demoHistory())..shareAsNode = true;
    setUp?.call(d);
    for (final f in files) {
      d.fileMap[f.id] = f;
    }
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = true;
    await m.connect();
    return (m, d);
  }

  Future<void> host(WidgetTester t, AppModel m, Widget Function(BuildContext context, AppModel m) body) async {
    t.view.physicalSize = const Size(390, 1200);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(AppScope(
      model: m,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Builder(builder: (context) => body(context, AppScope.of(context)))),
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      for (var j = 0; j < 6; j++) {
        await t.pump(const Duration(milliseconds: 60));
      }
    }
  }

  Future<(AppModel, FakeDaemon, FileInfo)> personChat(WidgetTester t) async {
    final (f, h) = pdf(_mia, 1);
    final (m, d) = await model(files: [f]);
    await m.select(_mia.linkId);
    m.chats[_mia.linkId] = ChatThread()..entries.add(ChatEntry.fromHistory(h));
    m.showThread(_mia.linkId, ThreadKey.person);
    await host(t, m, (context, m) => ListView(children: buildTimeline(context, m, m.contactById(_mia.linkId)!)));
    await settle(t);
    return (m, d, f);
  }

  testWidgets('signed in Quick Look, the copy goes to the same chat through the send review', (t) async {
    final (m, d, f) = await personChat(t);
    await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
    await settle(t);
    expect(os.previewed, [f.savedPath], reason: 'the saved, checked copy');
    expect(os.editable, [true], reason: 'Markup is offered: the copy can go back into this chat');
    // The review is the chat's own: the signed copy, said in plain words, and its one Send
    expect(find.byKey(const Key('review-marked-up')), findsOneWidget);
    expect(find.text(en.reviewMarkedUpCopy), findsOneWidget);
    expect(find.text('contract'), findsOneWidget, reason: 'its title, not its format');
    expect(os.discarded.single, contains('/antenna-edited/'), reason: 'the native side\'s folder is emptied');
    await t.tap(find.byKey(const Key('review-send')));
    await settle(t);
    expect(d.shared, hasLength(1), reason: 'one send, the normal one');
    expect(d.sharedContent[d.shared.single], 'signed copy'.codeUnits, reason: 'the signed copy goes');
    expect(d.shared.single.split('/').last, 'contract.pdf', reason: 'under the file\'s own name');
    final sent = m.files.values.where((x) => !x.incoming).single;
    expect(sent.linkId, _mia.linkId, reason: 'into the same chat');
    expect(File(f.savedPath!).readAsStringSync(), '%PDF-1.7 the original', reason: 'the original is never changed');
    // The phone keeps what it sent: a tap on the sent copy opens it, now and after a restart
    final kept = m.localFileOf(sent);
    expect(kept, startsWith('${dir.path}/sent-files/${sent.id}/'));
    expect(File(kept!).readAsStringSync(), 'signed copy');
    expect(SentFiles.instance!.pathOf(sent.id), kept, reason: 'found again from the file ID alone');
    expect(Directory('${dir.path}/outgoing').listSync(), isEmpty, reason: 'no staging copy left behind');
  });

  testWidgets('✕ on the review sends nothing and deletes the copy', (t) async {
    final (_, d, f) = await personChat(t);
    await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
    await settle(t);
    expect(find.byKey(const Key('review-marked-up')), findsOneWidget);
    await t.tap(find.byKey(const Key('review-close')));
    await settle(t);
    expect(d.shared, isEmpty);
    final left = Directory('${dir.path}/outgoing').existsSync()
        ? Directory('${dir.path}/outgoing').listSync(recursive: true).whereType<File>().toList()
        : const <File>[];
    expect(left, isEmpty, reason: 'the copy is deleted');
    expect(File(f.savedPath!).readAsStringSync(), '%PDF-1.7 the original');
  });

  testWidgets('viewed without a save: no review, nothing sent', (t) async {
    os.markUp = null;
    final (_, d, f) = await personChat(t);
    await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
    await settle(t);
    expect(os.previewed, [f.savedPath]);
    expect(find.byKey(const Key('review-marked-up')), findsNothing);
    expect(d.shared, isEmpty);
  });

  testWidgets('a group: the signed copy goes back into the group', (t) async {
    final gid = demoGroupId(1);
    final (f, _) = pdf(_mia, 2);
    final (m, d) = await model(
        files: [f],
        setUp: (d) => d
          ..protoVersion = 8
          ..groupList.add(demoFamily()));
    d.groupLinesMap[gid] = [
      GroupMessage(
        id: 'd${'1'.padLeft(63, '0')}',
        author: demoMember(1),
        contact: _mia.label,
        linkId: _mia.linkId,
        own: false,
        ts: groupNow - 60000,
        kind: 'file',
        fileName: f.name,
        file: GroupFileRef(id: f.id, size: f.size, senderMime: f.senderMime, linkId: _mia.linkId),
      ),
    ];
    await m.refreshGroups();
    await m.loadGroupMessages(gid);
    await host(t, m, (context, m) => GroupChatView(gid));
    await settle(t);
    await t.tap(find.byKey(Key('file-row-${f.id.substring(0, 8)}')));
    await settle(t);
    expect(os.editable, [true]);
    expect(find.byKey(const Key('review-marked-up')), findsOneWidget);
    await t.tap(find.byKey(const Key('review-send')));
    await settle(t);
    expect(d.groupFileSends.single.path.split('/').last, 'contract.pdf', reason: 'into the group');
    expect(d.shared, isEmpty, reason: 'not to a person');
    expect(File(f.savedPath!).readAsStringSync(), '%PDF-1.7 the original');
  });

  testWidgets('Note to Self: the signed copy is saved as a new note', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    final p = File('${dir.path}/note/contract.pdf')
      ..createSync(recursive: true)
      ..writeAsStringSync('%PDF-1.7 the note');
    d.noteList.add(NoteInfo(
        id: 'n1',
        seq: 1,
        ts: ms(ago(minutes: 5)),
        kind: 'file',
        file: NoteFileInfo(name: 'contract.pdf', size: 17, mime: 'application/pdf', state: 'saved', path: p.path)));
    await m.refreshNotes();
    await host(t, m, (context, m) => const NotesChatView());
    await settle(t);
    await t.tap(find.byKey(const Key('note-file-n1')));
    await settle(t);
    expect(os.previewed, [p.path]);
    expect(find.byKey(const Key('review-marked-up')), findsOneWidget);
    await t.tap(find.byKey(const Key('review-send')));
    await settle(t);
    expect(d.noteFileSends.single.path.split('/').last, 'contract.pdf', reason: 'a new note');
    expect(p.readAsStringSync(), '%PDF-1.7 the note', reason: 'the note itself is never changed');
  });

  test('the phone keeps a sent document by its file ID; a computer keeps nothing', () {
    final store = SentFiles('${dir.path}/kept');
    final ours = File('${dir.path}/outgoing/x1/plan.pdf')
      ..createSync(recursive: true)
      ..writeAsStringSync('ours');
    final theirs = File('${dir.path}/picked/plan.docx')
      ..createSync(recursive: true)
      ..writeAsStringSync('picked');
    final a = store.keep(hex(0xA1, 32), ours.path, owned: true);
    final b = store.keep(hex(0xA2, 32), theirs.path, owned: false);
    expect(ours.existsSync(), isFalse, reason: 'a copy of ours is moved in');
    expect(theirs.existsSync(), isTrue, reason: 'anything else is copied, never moved');
    expect([store.pathOf(hex(0xA1, 32)), store.pathOf(hex(0xA2, 32))], [a, b]);
    expect(store.keep('../escape', theirs.path, owned: false), isNull, reason: 'a file ID only');
    store.drop(hex(0xA1, 32));
    expect(store.pathOf(hex(0xA1, 32)), isNull, reason: 'deleted with its message');
  });
}

// SPDX-License-Identifier: AGPL-3.0-only
// Message actions on screen (T-30, D-215), the tester's report as tests: on a phone a long press lifts a message with
// the reaction bar and the menu Reply / Copy / Forward / Select / Select text / Edit / Delete / Info; a swipe to the
// right puts the quote in the composer and the reply goes with `reply_to`; Select turns on selection mode (circles,
// the count and Cancel, Forward / Copy / Delete below); Edit puts the words in the composer and sends `message_edit`;
// Delete asks for me or for everyone; Forward picks a chat. The receiving side sees the quote, "Forwarded", "edited"
// and "This message was deleted", from a history page and from the `message_changed` event. A double tap still reacts
// and a vertical drag still scrolls. Groups go through the same rows; a computer's right click has the same actions.
// A received file that is not saved is forwarded at once from the daemon's copy once its check passed it clean, from
// the message menu and from the file's own menu alike; one not checked yet or held says why (D-216).
// Gestures are real pointer events.

import 'dart:async';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/message_ops.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/message_menu.dart' show messageOpFailureText;
import 'package:antenna_desktop/ui/chat/message_row.dart';
import 'package:antenna_desktop/ui/chat/message_targets.dart';
import 'package:antenna_desktop/ui/files/file_menu.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

/// Emily's "Let's do 30…" (seq 6), the owner's "Will do…" (seq 8, three minutes ago), Emily's first (seq 1).
final _theirs = hex(6 * 7 + 3);
final _mine = hex(8 * 7 + 3);
final _first = hex(1 * 7 + 3);

HistoryItem _with(HistoryItem m,
        {ReplyView? reply, bool forwarded = false, int? editedMs, bool deleted = false, String? text}) =>
    HistoryItem(
      seq: m.seq,
      id: m.id,
      direction: m.direction,
      kind: m.kind,
      text: text ?? (deleted ? '' : m.text),
      ts: m.ts,
      localMs: m.localMs,
      lamport: m.lamport,
      status: m.status,
      reply: reply,
      forwarded: forwarded,
      editedMs: editedMs,
      deleted: deleted,
    );

Future<(AppModel, FakeDaemon)> _model({bool phone = true, void Function(Map<String, List<HistoryItem>> h)? edit}) async {
  final history = demoHistory();
  edit?.call(history);
  final d = FakeDaemon(contacts: demoContacts(), history: history)..protoVersion = 9;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  await m.select(emily.linkId);
  return (m, d);
}

Future<void> _host(WidgetTester t, AppModel m, Widget body, {Size size = const Size(390, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: body),
    ),
  ));
  await t.pumpAndSettle();
}

Future<void> _chat(WidgetTester t, AppModel m, {Size size = const Size(390, 900)}) =>
    _host(t, m, const ChatView(header: false), size: size);

Finder _key(String k) => find.byKey(Key(k));

/// The bubble's own text (not the lifted copy in an open menu).
Finder _bubble(String id) => _key('reactable-$id');

/// A finger drags [by] slowly, in ten moves, then lets go.
Future<void> _drag(WidgetTester t, Finder f, Offset by) async {
  final g = await t.startGesture(t.getCenter(f));
  for (var i = 0; i < 10; i++) {
    await g.moveBy(by / 10);
    await t.pump(const Duration(milliseconds: 16));
  }
  await g.up();
  await t.pumpAndSettle();
}

void main() {
  testWidgets('a long press lifts the message with the bar and every action of the table', (t) async {
    final (m, _) = await _model();
    await _chat(t, m);
    await t.longPress(_bubble(_mine));
    await t.pumpAndSettle();
    expect(_key('reaction-bar'), findsOneWidget);
    expect(_key('message-menu-lifted'), findsOneWidget);
    for (final a in ['reply', 'copy', 'forward', 'select', 'selectText', 'edit', 'deleteForMe', 'info']) {
      expect(_key('message-menu-$a'), findsOneWidget, reason: a);
    }
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    // The contact's message: no Edit, no Info
    await t.longPress(_bubble(_theirs));
    await t.pumpAndSettle();
    expect(_key('message-menu-reply'), findsOneWidget);
    expect(_key('message-menu-edit'), findsNothing);
    expect(_key('message-menu-info'), findsNothing);
    expect(_key('message-menu-deleteForMe'), findsOneWidget);
  });

  testWidgets('a swipe to the right puts the quote in the composer, and the reply goes with reply_to', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await _drag(t, _bubble(_theirs), const Offset(120, 0));
    expect(_key('composer-quote-bar'), findsOneWidget);
    expect(find.descendant(of: _key('composer-quote-bar'), matching: find.textContaining("Let's do 30")), findsOneWidget);
    await t.enterText(_key('composer'), 'Agreed');
    await t.pump();
    await t.tap(_key('send'));
    await t.pumpAndSettle();
    final sent = d.historyMap[emily.linkId]!.last;
    expect(sent.text, 'Agreed');
    expect(sent.reply?.id, _theirs, reason: 'the send carried reply_to');
    expect(_key('composer-quote-bar'), findsNothing, reason: 'the bar closes once sent');
    expect(_key('quote-${sent.id}'), findsOneWidget, reason: 'the reply shows its quote');
  });

  testWidgets('a swipe short of the threshold, or to the left, does nothing; ✕ closes the bar', (t) async {
    final (m, _) = await _model();
    await _chat(t, m);
    await _drag(t, _bubble(_theirs), const Offset(30, 0));
    expect(_key('composer-quote-bar'), findsNothing);
    await _drag(t, _bubble(_theirs), const Offset(-120, 0));
    expect(_key('composer-quote-bar'), findsNothing);
    await _drag(t, _bubble(_theirs), const Offset(120, 0));
    expect(_key('composer-quote-bar'), findsOneWidget);
    await t.tap(_key('composer-action-close'));
    await t.pumpAndSettle();
    expect(_key('composer-quote-bar'), findsNothing);
  });

  testWidgets('a vertical drag still scrolls the chat, and starts no reply', (t) async {
    final (m, _) = await _model();
    await _chat(t, m, size: const Size(390, 420));
    final list = t.widget<ListView>(_key('chat-messages'));
    final before = list.controller!.offset;
    await _drag(t, _bubble(_mine), const Offset(8, 200));
    expect(list.controller!.offset, greaterThan(before), reason: 'the list moved');
    expect(_key('composer-quote-bar'), findsNothing);
  });

  testWidgets('a double tap still puts ❤️', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.tap(_bubble(_theirs));
    await t.pump(const Duration(milliseconds: 60));
    await t.tap(_bubble(_theirs));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, '❤️');
    expect(_key('message-menu'), findsNothing);
  });

  testWidgets('Select: circles, the count and Cancel on top, Forward / Copy / Delete below', (t) async {
    final (m, _) = await _model();
    await _chat(t, m);
    await t.longPress(_bubble(_theirs));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-select'));
    await t.pumpAndSettle();
    expect(_key('selection-header'), findsOneWidget);
    expect(_key('selection-bar'), findsOneWidget);
    expect(_key('composer'), findsNothing, reason: 'the bar takes the composer\'s place');
    expect(find.text(en.msgSelectedCount(1)), findsOneWidget);
    await t.tap(_key('select-row-$_mine'));
    await t.pumpAndSettle();
    expect(find.text(en.msgSelectedCount(2)), findsOneWidget);
    await t.tap(_key('select-row-$_mine'));
    await t.pumpAndSettle();
    expect(find.text(en.msgSelectedCount(1)), findsOneWidget);
    await t.tap(_key('selection-cancel'));
    await t.pumpAndSettle();
    expect(_key('selection-header'), findsNothing);
    expect(_key('composer'), findsOneWidget);
  });

  testWidgets('Edit puts the words in the composer and sends message_edit; the bubble says edited', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.longPress(_bubble(_mine));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-edit'));
    await t.pumpAndSettle();
    expect(_key('composer-edit-bar'), findsOneWidget);
    final field = t.widget<TextField>(_key('composer'));
    expect(field.controller!.text, 'Will do. Asked him, waiting for his reply.');
    await t.enterText(_key('composer'), 'Will do. Jordan says the build is green.');
    await t.tap(_key('send'));
    await t.pumpAndSettle();
    final r = d.messageActionRequests.single as MessageEditRequest;
    expect((r.id, r.text), (_mine, 'Will do. Jordan says the build is green.'));
    expect(find.text('Will do. Jordan says the build is green.'), findsOneWidget);
    expect(_key('edited-$_mine'), findsOneWidget);
    expect(_key('composer-edit-bar'), findsNothing);
  });

  testWidgets('Delete asks for me or for everyone; for everyone leaves the deleted line', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.longPress(_bubble(_mine));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-deleteForMe'));
    await t.pumpAndSettle();
    expect(_key('message-delete-everyone'), findsOneWidget);
    await t.tap(_key('message-delete-everyone'));
    await t.pumpAndSettle();
    final r = d.messageActionRequests.single as MessageDeleteRequest;
    expect((r.id, r.everyone), (_mine, true));
    expect(_key('deleted-$_mine'), findsOneWidget);
    // The contact's message: only for me, and it goes
    await t.longPress(_bubble(_theirs));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-deleteForMe'));
    await t.pumpAndSettle();
    expect(_key('message-delete-everyone'), findsNothing);
    await t.tap(_key('message-delete-me'));
    await t.pumpAndSettle();
    expect(_bubble(_theirs), findsNothing);
  });

  testWidgets('Forward picks a chat and sends forward', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.longPress(_bubble(_theirs));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-forward'));
    await t.pumpAndSettle();
    expect(_key('forward-picker'), findsOneWidget);
    await t.tap(_key('forward-to-${jordan.linkId.substring(0, 8)}'));
    await t.pumpAndSettle();
    final r = d.messageActionRequests.single as ForwardRequest;
    expect((r.contact, r.id, r.toContact), (emily.linkId, _theirs, jordan.linkId));
    expect(d.historyMap[jordan.linkId]!.last.forwarded, isTrue);
    expect(find.text(en.msgForwardedTo(jordanName)), findsOneWidget);
  });

  testWidgets('a message whose content has no gesture of its own still opens its menu (a file card, a voice message, '
      'a video; T-30)', (t) async {
    // The row is the one place: a long press on a phone, a right click on a computer. A bubble with its own gesture
    // (a text's reactions, a picture's menu) wins the arena; everything else used to answer with nothing.
    for (final phone in [true, false]) {
      final (m, _) = await _model(phone: phone);
      final e = m.chats[emily.linkId]!.entries.firstWhere((x) => x.id == _theirs);
      await _host(
          t,
          m,
          // At the left edge, as a received message is drawn
          Align(
            alignment: Alignment.centerLeft,
            child: MessageRow(
              target: targetOfEntry(m, emily.linkId, e),
              child: const ColoredBox(
                  key: Key('plain-content'), color: Color(0xFFEEEEEE), child: SizedBox(width: 200, height: 60)),
            ),
          ));
      if (phone) {
        await t.longPress(_key('plain-content'));
      } else {
        await t.tap(_key('plain-content'), buttons: kSecondaryMouseButton);
      }
      await t.pumpAndSettle();
      expect(_key('message-menu-reply'), findsOneWidget, reason: phone ? 'a long press' : 'a right click');
      await t.pumpWidget(const SizedBox());
    }
  });

  group('a received file not saved (D-216)', () {
    final clean = demoFile(41,
        from: emily, name: 'boarding_pass.pdf', size: 52000, mime: 'application/pdf', state: 'checked', verdict: 'clean',
        at: ago(minutes: 4));
    final held = demoFile(42,
        from: emily, name: 'invoice.pdf', size: 9000, mime: 'application/pdf', state: 'checked', verdict: 'threat',
        at: ago(minutes: 3));
    final arriving = demoFile(43,
        from: emily, name: 'video.mov', size: 9000000, mime: 'video/quicktime', state: 'offered', at: ago(minutes: 2));

    Future<(AppModel, FakeDaemon)> withFiles() async {
      final (m, d) = await _model(edit: (h) {
        final list = h[emily.linkId]!;
        var seq = 100;
        for (final f in [clean, held, arriving]) {
          list.add(fileMsg(seq++, f, DateTime.fromMillisecondsSinceEpoch(f.createdMs)));
        }
      });
      for (final f in [clean, held, arriving]) {
        d.fileMap[f.id] = f;
      }
      await m.refreshFiles();
      await m.select(emily.linkId);
      return (m, d);
    }

    test('goes from the daemon when its check passed it; otherwise the reason, and nothing goes', () async {
      final (m, d) = await withFiles();
      for (final f in [clean, held, arriving]) {
        expect(m.localFileOf(m.files[f.id]!), isNull, reason: '${f.name} is not saved');
      }
      MessageTarget target(FileInfo f) => forwardTargetOfFile(m, m.files[f.id]!)!;
      await m.forwardMessage(target(clean), MsgChat.link(jordan.linkId));
      final r = d.messageActionRequests.single as ForwardRequest;
      expect((r.contact, r.id, r.toContact), (emily.linkId, clean.messageId, jordan.linkId));
      expect(d.historyMap[jordan.linkId]!.last.forwarded, isTrue);
      expect(d.forwardedFiles.values.single.id, clean.id);
      final before = d.historyMap[jordan.linkId]!.length;
      Future<MessageOpFailure?> refused(FileInfo f) async {
        try {
          await m.forwardMessage(target(f), MsgChat.link(jordan.linkId));
          return null;
        } on MessageOpException catch (e) {
          return e.reason;
        }
      }

      expect(await refused(held), MessageOpFailure.held);
      expect(await refused(arriving), MessageOpFailure.notReady);
      expect(d.historyMap[jordan.linkId]!.length, before, reason: 'nothing went');
    });

    test("a forward the daemon refuses says why: the secret scan, a level that takes no files, not 'too late'",
        () async {
      final (m, d) = await withFiles();
      final target = forwardTargetOfFile(m, m.files[clean.id]!)!;
      Future<MessageOpFailure?> refusedWith(XControlException e) async {
        d.messageActionRefusal = e;
        try {
          await m.forwardMessage(target, MsgChat.link(jordan.linkId));
          return null;
        } on MessageOpException catch (x) {
          return x.reason;
        }
      }

      expect(await refusedWith(const XControlException(XErrorCode.forbidden, 'looks like a secret')),
          MessageOpFailure.secret);
      expect(await refusedWith(const XControlException(XErrorCode.denied, 'trust level 1 exchanges no files')),
          MessageOpFailure.noFiles);
      expect(messageOpFailureText(en, MessageOpFailure.secret), en.msgForwardSecret);
      expect(messageOpFailureText(en, MessageOpFailure.noFiles), en.msgForwardNoFiles);
      expect(en.msgForwardSecret, isNot(en.msgNotAllowed));
    });

    testWidgets("the file's own menu offers Forward without saving, and it goes the message's way", (t) async {
      final (m, d) = await withFiles();
      expect(fileActionsOf(m, m.files[clean.id]!), contains(FileAction.forward));
      await _chat(t, m);
      // The file menu's Forward (the same in the photo viewer)
      final ctx = t.element(find.byType(ChatView));
      unawaited(runFileAction(ctx, m.files[clean.id]!, FileAction.forward));
      await t.pumpAndSettle();
      await t.tap(_key('forward-to-${jordan.linkId.substring(0, 8)}'));
      await t.pumpAndSettle();
      expect((d.messageActionRequests.single as ForwardRequest).id, clean.messageId);
      expect(find.text(en.msgForwardedTo(jordanName)), findsOneWidget);
      // A held one: the reason in plain words
      await t.pumpAndSettle(const Duration(seconds: 4));
      expect(fileActionsOf(m, m.files[held.id]!), contains(FileAction.forward));
      unawaited(runFileAction(ctx, m.files[held.id]!, FileAction.forward));
      await t.pumpAndSettle();
      await t.tap(_key('forward-to-${jordan.linkId.substring(0, 8)}'));
      await t.pumpAndSettle();
      expect(find.text(en.msgForwardHeld), findsOneWidget);
    });
  });

  testWidgets('the receiver sees the quote, Forwarded, edited and the deleted line, and the event changes them',
      (t) async {
    final (m, d) = await _model(edit: (h) {
      final list = h[emily.linkId]!;
      list[6] = _with(list[6], reply: ReplyView(id: _first, snippet: "Hi! I'm not on my phone yet", found: true));
      list[5] = _with(list[5], forwarded: true, editedMs: ms(ago(minutes: 1)));
      list[2] = _with(list[2], deleted: true);
    });
    await _chat(t, m);
    final seven = hex(7 * 7 + 3), three = hex(3 * 7 + 3);
    expect(_key('quote-$seven'), findsOneWidget);
    expect(_key('forwarded-$_theirs'), findsOneWidget);
    expect(_key('edited-$_theirs'), findsOneWidget);
    expect(_key('deleted-$three'), findsOneWidget);
    expect(find.text(en.msgDeleted), findsOneWidget);
    // The contact edits and deletes: the event changes the chat
    m.onMessageChanged(MessageChanged(id: _first, linkId: emily.linkId, text: 'Hi! Now on my phone.', editedMs: 1));
    await t.pumpAndSettle();
    expect(find.text('Hi! Now on my phone.'), findsOneWidget);
    expect(_key('edited-$_first'), findsOneWidget);
    m.onMessageChanged(MessageChanged(id: _theirs, linkId: emily.linkId, deleted: true));
    await t.pumpAndSettle();
    expect(_key('deleted-$_theirs'), findsOneWidget);
    expect(_key('forwarded-$_theirs'), findsNothing);
    // A tap on the quote goes to the original
    await t.tap(_key('quote-$seven'));
    await t.pump(const Duration(milliseconds: 400));
    expect(m.focusMessageId, _first);
    await t.pumpAndSettle(const Duration(seconds: 3));
    expect(d.messageActionRequests, isEmpty);
  });

  testWidgets('a refusal puts the edit back and says why', (t) async {
    final (m, d) = await _model();
    d.messageActionRefusal = const XControlException(XErrorCode.forbidden, 'too late');
    await _chat(t, m);
    await t.longPress(_bubble(_mine));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-edit'));
    await t.pumpAndSettle();
    await t.enterText(_key('composer'), 'changed');
    await t.tap(_key('send'));
    await t.pumpAndSettle();
    expect(find.text('Will do. Asked him, waiting for his reply.'), findsOneWidget);
    expect(_key('edited-$_mine'), findsNothing);
    expect(find.text(en.msgNotAllowed), findsOneWidget);
  });

  testWidgets('a computer: a right click on a text opens the same menu', (t) async {
    final (m, _) = await _model(phone: false);
    await _host(t, m, ListenableBuilder(
      listenable: m,
      builder: (context, _) => ListView(children: buildTimeline(context, m, m.contactById(emily.linkId)!)),
    ), size: const Size(900, 1400));
    final g = await t.startGesture(t.getCenter(_key('bubble-text-$_mine')),
        kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await g.up();
    await t.pumpAndSettle();
    // Nothing selected: the message's own menu at the pointer, every action of the table
    for (final a in ['reply', 'copy', 'forward', 'select', 'selectText', 'edit', 'deleteForMe', 'info']) {
      expect(_key('message-menu-$a'), findsOneWidget, reason: a);
    }
    expect(_key('message-menu-lifted'), findsNothing, reason: 'a computer lifts nothing');
    await t.tap(_key('message-menu-reply'));
    await t.pumpAndSettle();
    expect(m.quoteOf(MsgChat.link(emily.linkId))?.target.id, _mine);
  });

  // The owner's report (264330000, P0): on the phone every message stood on the left, "as if one person talks to
  // themselves". The row's swipe wrapper handed the bubble a loose width, so the column that puts mine on the right
  // shrank to its text. The class: in every chat, on a phone and on a computer, my message ends at the right edge and
  // the contact's starts at the left.
  testWidgets('mine on the right, theirs on the left, in a chat and a group, on a phone and a computer', (t) async {
    for (final phone in [true, false]) {
      const width = 390.0;
      // Short words, as "on my way": a long message fills the bubble's whole width and hides which side it is on
      final (m, _) = await _model(
          phone: phone,
          edit: (h) => h[emily.linkId] = [
                for (final x in h[emily.linkId]!) x.id == _mine ? _with(x, text: 'Ok') : x,
              ]);
      await _chat(t, m, size: const Size(width, 900));
      // The words inside the bubble: the same key on a phone and a computer
      final mine = t.getRect(_key('bubble-text-$_mine'));
      final theirs = t.getRect(_key('bubble-text-$_theirs'));
      final where = phone ? 'phone' : 'computer';
      expect(mine.right, greaterThan(width - 60), reason: '$where: mine ends at the right edge ($mine)');
      expect(theirs.left, lessThan(60), reason: '$where: theirs starts at the left edge ($theirs)');
      await t.pumpWidget(const SizedBox());

      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
      d.groupList.add(demoFamily());
      d.groupLinesMap[demoGroupId(1)] = [
        demoText(1, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
        demoText(2, 'Ok', own: true, minutesAgo: 10),
      ];
      final g = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
        ..phone = phone;
      await g.connect();
      await g.refreshGroups();
      await g.loadGroupMessages(demoGroupId(1));
      await _host(t, g, GroupChatView(demoGroupId(1)), size: const Size(width, 900));
      final lines = g.linesOf(demoGroupId(1));
      final own = lines.lastWhere((x) => x.kind == 'text' && x.own);
      final member = lines.lastWhere((x) => x.kind == 'text' && !x.own);
      final ownRect = t.getRect(find.text(own.text!));
      final memberRect = t.getRect(find.text(member.text!));
      expect(ownRect.right, greaterThan(width - 60), reason: '$where group: mine at the right ($ownRect)');
      expect(memberRect.left, lessThan(80), reason: '$where group: a member at the left ($memberRect)');
      await t.pumpWidget(const SizedBox());
    }
  });

  group('groups go through the same rows', () {
    Future<(AppModel, FakeDaemon)> groupModel() async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
      d.groupList.add(demoFamily());
      d.groupLinesMap[demoGroupId(1)] = [
        demoText(1, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
        demoText(2, 'And I the cake', minutesAgo: 10),
      ];
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
      await m.connect();
      await m.refreshGroups();
      await m.loadGroupMessages(demoGroupId(1));
      return (m, d);
    }

    testWidgets('a long press on a member\'s text opens the menu (no reaction bar); a swipe replies', (t) async {
      final (m, d) = await groupModel();
      await _host(t, m, GroupChatView(demoGroupId(1)));
      final x = m.linesOf(demoGroupId(1)).lastWhere((x) => x.kind == 'text' && !x.own);
      final bubble = _key('group-bubble-${x.id}');
      await t.longPress(bubble);
      await t.pumpAndSettle();
      expect(_key('message-menu'), findsOneWidget);
      expect(_key('reaction-bar'), findsNothing, reason: 'groups take no reactions yet');
      expect(_key('message-menu-edit'), findsNothing);
      await t.tapAt(const Offset(5, 5));
      await t.pumpAndSettle();
      await _drag(t, bubble, const Offset(120, 0));
      expect(_key('composer-quote-bar'), findsOneWidget);
      await t.enterText(_key('group-input'), 'Yes!');
      await t.pump();
      await t.tap(_key('group-send'));
      await t.pumpAndSettle();
      expect(d.groupSends.last.replyTo, x.id);
      final sent = m.linesOf(demoGroupId(1)).last;
      expect(sent.reply?.id, x.id);
      expect(_key('quote-${sent.id}'), findsOneWidget);
    });

    testWidgets('an own text is edited and deleted for everyone', (t) async {
      final (m, d) = await groupModel();
      await _host(t, m, GroupChatView(demoGroupId(1)));
      await t.enterText(_key('group-input'), 'See you at seven');
      await t.pump();
      await t.tap(_key('group-send'));
      await t.pumpAndSettle();
      final own = m.linesOf(demoGroupId(1)).last;
      await t.longPress(_key('group-bubble-${own.id}'));
      await t.pumpAndSettle();
      await t.tap(_key('message-menu-edit'));
      await t.pumpAndSettle();
      await t.enterText(_key('group-input'), 'See you at eight');
      await t.pump();
      await t.tap(_key('group-send'));
      await t.pumpAndSettle();
      expect((d.messageActionRequests.last as MessageEditRequest).group, demoGroupId(1));
      expect(find.text('See you at eight'), findsOneWidget);
      expect(_key('edited-${own.id}'), findsOneWidget);
      await t.longPress(_key('group-bubble-${own.id}'));
      await t.pumpAndSettle();
      await t.tap(_key('message-menu-deleteForMe'));
      await t.pumpAndSettle();
      await t.tap(_key('message-delete-everyone'));
      await t.pumpAndSettle();
      expect(_key('deleted-${own.id}'), findsOneWidget);
    });
  });
}

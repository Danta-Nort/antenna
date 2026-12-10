// SPDX-License-Identifier: AGPL-3.0-only
// Reactions in the conversation (CONTROL §47, D-195), as in iMessage, Signal, Telegram and WhatsApp: on a phone a long
// press on a bubble opens the bar 👍 ❤️ 😂 😮 😢 👎 and "more" above the message's menu (message_menu.dart, T-30), and an
// emoji sends `react`; a double tap sends ❤️; the pills under the bubble show each emoji once with a count; a tap on
// the owner's own pill takes it back; a refusal puts the bubble back and says why. On a computer the text stays
// selectable and a right click opens the same bar and menu. A long press on a photo goes to the same bar through the
// photo's hook; photos of an album show theirs under it; a group's photo (groups have no reactions yet) gets the
// message's menu without the bar, its own file menu as the last row.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/reactions.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_menu.dart' show FileAction;
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

/// Emily's message "Let's do 30…" (seq 6 of the demo history) and the owner's "Will do…" (seq 8).
final _theirs = hex(6 * 7 + 3);
final _mine = hex(8 * 7 + 3);

Future<(AppModel, FakeDaemon)> _model({bool phone = true, List<Map<String, Object?>> reactionsOnTheirs = const []}) async {
  final history = demoHistory();
  final list = history[emily.linkId]!;
  final i = list.indexWhere((m) => m.id == _theirs);
  final m0 = list[i];
  list[i] = HistoryItem.fromJson({
    'seq': m0.seq, 'id': m0.id, 'direction': m0.direction, 'kind': m0.kind, 'text': m0.text, 'ts': m0.ts, //
    'local_ms': m0.localMs, 'lamport': m0.lamport, 'status': m0.status, 'reactions': reactionsOnTheirs,
  });
  final d = FakeDaemon(contacts: demoContacts(), history: history);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  await m.select(emily.linkId);
  return (m, d);
}

Future<void> _chat(WidgetTester t, AppModel m, {Size size = const Size(430, 1400), ContactInfo? contact}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: ListenableBuilder(
          listenable: m,
          builder: (context, _) => ListView(children: buildTimeline(context, m, m.contactById((contact ?? emily).linkId)!)),
        ),
      ),
    ),
  ));
  await t.pumpAndSettle();
}

Finder _key(String k) => find.byKey(Key(k));

void main() {
  testWidgets('a long press opens the bar above Copy text, and an emoji sends react', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.longPress(_key('reactable-$_theirs'));
    await t.pumpAndSettle();
    expect(_key('reaction-bar'), findsOneWidget);
    for (final e in quickReactions) {
      expect(_key('reaction-bar-$e'), findsOneWidget, reason: e);
    }
    expect(_key('reaction-more'), findsOneWidget);
    expect(_key('message-menu-copy'), findsOneWidget);
    await t.tap(_key('reaction-bar-👍'));
    await t.pumpAndSettle();
    expect(_key('reaction-bar'), findsNothing);
    expect(d.reactRequests.single.id, _theirs);
    expect(d.reactRequests.single.emoji, '👍');
    expect(_key('reaction-pill-$_theirs-👍'), findsOneWidget);
  });

  testWidgets('"more" offers other emoji', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    await t.longPress(_key('reactable-$_mine'));
    await t.pumpAndSettle();
    await t.tap(_key('reaction-more'));
    await t.pumpAndSettle();
    expect(find.text(en.reactionMoreTitle), findsOneWidget);
    await t.tap(_key('reaction-pick-🔥'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, '🔥');
    expect(d.reactRequests.single.id, _mine);
    expect(_key('reaction-pill-$_mine-🔥'), findsOneWidget);
  });

  testWidgets('a double tap sends ❤️', (t) async {
    final (m, d) = await _model();
    await _chat(t, m);
    final bubble = _key('reactable-$_theirs');
    await t.tap(bubble);
    await t.pump(const Duration(milliseconds: 60));
    await t.tap(bubble);
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, doubleTapReaction);
    expect(_key('reaction-pill-$_theirs-❤️'), findsOneWidget);
    expect(_key('reaction-bar'), findsNothing, reason: 'a double tap is not a long press');
  });

  testWidgets('the pills: each emoji once with a count; a tap on the own one takes it back', (t) async {
    final (m, d) = await _model(reactionsOnTheirs: [
      {'emoji': '❤️'},
      {'emoji': '❤️', 'mine': true},
    ]);
    await _chat(t, m);
    expect(_key('reaction-pill-$_theirs-❤️'), findsOneWidget);
    expect(t.widget<Text>(_key('reaction-count-$_theirs-❤️')).data, '2');
    await t.tap(_key('reaction-pill-$_theirs-❤️'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, isNull, reason: 'the own reaction is taken back');
    expect(_key('reaction-pill-$_theirs-❤️'), findsOneWidget, reason: "Emily's stays");
    expect(_key('reaction-count-$_theirs-❤️'), findsNothing, reason: 'one person now');
  });

  testWidgets("a tap on the contact's pill answers with the same emoji", (t) async {
    final (m, d) = await _model(reactionsOnTheirs: [
      {'emoji': '😂'},
    ]);
    await _chat(t, m);
    await t.tap(_key('reaction-pill-$_theirs-😂'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, '😂');
    expect(t.widget<Text>(_key('reaction-count-$_theirs-😂')).data, '2');
  });

  testWidgets('choosing the own reaction again in the bar takes it back', (t) async {
    final (m, d) = await _model(reactionsOnTheirs: [
      {'emoji': '👍', 'mine': true},
    ]);
    await _chat(t, m);
    await t.longPress(_key('reactable-$_theirs'));
    await t.pumpAndSettle();
    await t.tap(_key('reaction-bar-👍'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, isNull);
    expect(_key('reactions-$_theirs'), findsNothing);
  });

  testWidgets('a refusal puts the bubble back and says why', (t) async {
    final (m, d) = await _model();
    d.reactRefusal = const XControlException(XErrorCode.forbidden, 'needs an update');
    await _chat(t, m);
    await t.longPress(_key('reactable-$_theirs'));
    await t.pumpAndSettle();
    await t.tap(_key('reaction-bar-😮'));
    await t.pumpAndSettle();
    expect(_key('reaction-pill-$_theirs-😮'), findsNothing);
    expect(find.text(en.reactionNeedsUpdate(emily.label)), findsOneWidget);
  });

  testWidgets('a reactions event from the contact shows under the message', (t) async {
    final (m, _) = await _model();
    await _chat(t, m);
    m.handleEvent(ReactionsEvent(ReactionsInfo(
        contact: emily.label, linkId: emily.linkId, id: _mine, reactions: const [ReactionView(emoji: '🎉')])));
    await t.pumpAndSettle();
    expect(_key('reaction-pill-$_mine-🎉'), findsOneWidget);
  });

  testWidgets('a computer: the text stays selectable, a right click opens the bar and the menu', (t) async {
    final (m, d) = await _model(phone: false);
    await _chat(t, m, size: const Size(1200, 1400));
    expect(_key('reactable-$_theirs'), findsNothing);
    expect(find.descendant(of: _key('bubble-text-$_theirs'), matching: find.byType(SelectionArea)), findsOneWidget);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.down(t.getCenter(_key('bubble-text-$_theirs')));
    await mouse.up();
    await t.pumpAndSettle();
    // The message's menu (T-30): the reaction bar over the actions, as on a phone
    expect(_key('reaction-bar'), findsOneWidget);
    expect(_key('message-menu-reply'), findsOneWidget);
    await t.tap(_key('reaction-bar-😢'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.emoji, '😢');
  });

  // T-20 (the owner, 2026-12-02: a reaction "appears nowhere"): photos sent one after another are one album, and the
  // album showed no reactions at all, on either side; the reaction went out and nobody saw it.
  testWidgets('photos in an album: a reaction shows under the album', (t) async {
    final d = FakeDaemon(contacts: [...demoContacts(), buildBot], history: demoHistory());
    final pics = [
      for (var i = 0; i < 2; i++)
        () {
          final at = ago(minutes: 5).add(Duration(seconds: i * 5));
          final f = demoFile(30 + i,
              from: buildBot, name: 'photo-$i.png', size: 100, mime: 'image/png', state: 'accepted', verdict: 'clean', at: at);
          d.fileMap[f.id] = f;
          d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(120, 90)]);
          return (f, at);
        }(),
    ];
    d.historyMap[buildBot.linkId] = [for (var i = 0; i < pics.length; i++) fileMsg(70 + i, pics[i].$1, pics[i].$2)];
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    await m.select(buildBot.linkId);
    await _chat(t, m, contact: buildBot);
    final second = pics[1].$1;
    expect(_key('chat-album-${pics.first.$1.id.substring(0, 8)}'), findsOneWidget, reason: 'the two are one album');
    await t.longPress(_key('chat-picture-${second.id.substring(0, 8)}'));
    await t.pumpAndSettle();
    await t.tap(_key('reaction-bar-👍'));
    await t.pumpAndSettle();
    expect(d.reactRequests.single.id, second.messageId);
    expect(_key('reaction-pill-${second.messageId}-👍'), findsOneWidget, reason: 'the own reaction shows under the album');
    // The contact's reaction to the first photo shows there too
    m.handleEvent(ReactionsEvent(ReactionsInfo(
        contact: buildBot.label,
        linkId: buildBot.linkId,
        id: pics.first.$1.messageId!,
        reactions: const [ReactionView(emoji: '🎉')])));
    await t.pumpAndSettle();
    expect(_key('reaction-pill-${pics.first.$1.messageId}-🎉'), findsOneWidget);
  });

  // T-20: a group has no reactions yet (MAP "What's next"), but a long press on a member's photo opened the bar, and
  // the reaction went to the member's one-to-one chat, where no such message is: refused, and shown nowhere.
  testWidgets("a photo in a group: no reaction bar, the message's menu and the photo's own", (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 9;
    d.groupList.add(demoFamily());
    final fileId = 'f1${'ab' * 15}';
    final link = 'a1' * 16;
    final msg = demoFileMessage(20, fileId, name: 'IMG_0001.png', mime: 'image/png', contact: 'alice', linkId: link);
    d.groupLinesMap[demoGroupId(1)] = [msg];
    d.fileMap[fileId] = FileInfo(
      id: fileId,
      contact: 'alice',
      linkId: link,
      direction: 'in',
      name: 'IMG_0001.png',
      size: 100,
      blake3: '00' * 32,
      state: 'accepted',
      senderVerdict: 'clean',
      createdMs: groupNow,
      senderMime: 'image/png',
      messageId: msg.id,
    );
    d.previewMap[fileId] = FilePreview(kind: 'image', imagesPng: [plainPng(120, 90)]);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    await m.refreshFiles();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _NoPlatform())));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(_key('group-Family'));
    await t.pumpAndSettle();
    expect(find.byType(GroupChatPage), findsOneWidget);
    await t.longPress(_key('chat-picture-${fileId.substring(0, 8)}'));
    await t.pumpAndSettle();
    expect(_key('reaction-bar'), findsNothing, reason: 'no reaction where it cannot go');
    // The message's menu (T-30), with the photo's own menu as its last row
    expect(_key('message-menu-reply'), findsOneWidget);
    await t.tap(_key('message-menu-file'));
    await t.pumpAndSettle();
    expect(find.byType(PopupMenuItem<FileAction>), findsWidgets, reason: "the photo's own menu, as before reactions");
    expect(d.reactRequests, isEmpty);
  });
}

final class _NoPlatform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

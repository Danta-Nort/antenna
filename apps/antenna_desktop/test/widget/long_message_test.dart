// SPDX-License-Identifier: AGPL-3.0-only
// A long message reads in its own bubble (T-36, D-UI-50; ui/chat/bubble_text.dart), in every chat that shows text (a
// contact's, a group, Note to Self, a local agent's), on a phone and on a computer: a message of a screen or so is
// whole, with no "Read more"; only a very long one (over `readMoreAfter` characters) is cut, and "Read more" opens the
// rest in the same bubble, with no sheet, dialog or screen pushed, and it stays open across a rebuild. The menu's Copy
// copies the whole text, and on a phone the menu's Select text selects all of it in the bubble itself. An `@name`
// stays tappable cut and open.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/bubble_text.dart' show foldAllMessages, readMoreAfter;
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/local_chat_view.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_local.dart';
import '../support/fake_notes.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

enum _Chat { contact, group, notes, local }

const _phone = Size(390, 844);
const _computer = Size(1440, 900);

/// A crash report of [lines] numbered lines, with an `@name` first.
String _log(int lines) =>
    ['@leo_park have a look:', for (var i = 1; i <= lines; i++) 'line $i: Thread $i Crashed:: com.apple.main-thread']
        .join('\n');

/// The clipboard as the platform channel sees it.
List<String> _clipboard(WidgetTester t) {
  final copied = <String>[];
  t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
    if (call.method == 'Clipboard.hasStrings') return <String, Object?>{'value': copied.isNotEmpty};
    return null;
  });
  addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

class _Pushes extends NavigatorObserver {
  final routes = <Route<dynamic>>[];
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => routes.add(route);
}

/// [chat] with one message, [text], open on a [size] screen; the message's ID.
Future<String> _open(WidgetTester t, _Chat chat, String text, Size size, _Pushes pushes) async {
  final phone = size == _phone;
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..protoVersion = 9
    ..notesEnabled = true
    ..localModelsEnabled = true;
  late final String id;
  late final Widget view;
  switch (chat) {
    case _Chat.contact:
      final item = msg(90, false, text, fixedNow.subtract(const Duration(minutes: 1)));
      d.historyMap[emily.linkId] = [...?d.historyMap[emily.linkId], item];
      id = item.id;
      view = const ChatView(header: false);
    case _Chat.group:
      d.groupList.add(demoFamily());
      d.groupLinesMap[demoGroupId(1)] = [demoText(1, text, contact: 'alice', linkId: 'a1' * 16, minutesAgo: 1)];
      id = demoTextId(1);
      view = GroupChatView(demoGroupId(1));
    case _Chat.notes:
      d.noteList.add(demoNote(1, text, minutesAgo: 1));
      id = d.noteList.single.id;
      view = const NotesChatView();
    case _Chat.local:
      d.localModelList = demoCatalog(smallState: LocalModelState.ready, smallAgents: const ['helper']);
      d.setLocalAgent(demoLocalAgent('helper'));
      d.agentList = [AgentInfo(name: 'helper', createdMs: 0, links: const [], localModel: 'qwen3.5-2b')];
      d.localReply('helper', 'Show me the log', text);
      id = 'local-${d.localHistoryMap['helper']!.last.seq}';
      view = const LocalChatView('helper');
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  switch (chat) {
    case _Chat.contact:
      await m.select(emily.linkId);
    case _Chat.group:
      await m.refreshGroups();
      await m.loadGroupMessages(demoGroupId(1));
    case _Chat.notes:
      await m.refreshNotes();
    case _Chat.local:
      await m.selectLocalAgent('helper');
  }
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(AppScope(
    model: m,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      navigatorObservers: [pushes],
      home: Scaffold(body: view),
    ),
  ));
  await t.pumpAndSettle();
  pushes.routes.clear();
  return id;
}

Finder _bubble(String id) => find.byKey(Key('bubble-text-$id')).first;

/// What the bubble's text says now (cut or whole).
String _shown(WidgetTester t, String id) =>
    t.widget<RichText>(find.descendant(of: _bubble(id), matching: find.byType(RichText)).first).text.toPlainText();

/// The `@leo_park` of the bubble is a tappable span.
bool _mentionTappable(WidgetTester t, String id) {
  var hit = false;
  t.widget<RichText>(find.descendant(of: _bubble(id), matching: find.byType(RichText)).first).text.visitChildren((s) {
    if (s is TextSpan && s.text == '@leo_park' && s.recognizer is TapGestureRecognizer) hit = true;
    return !hit;
  });
  return hit;
}

/// A point of the bubble that is on screen, inside its list.
Offset _onScreen(WidgetTester t, String id) {
  final list = t.getRect(find.ancestor(of: _bubble(id), matching: find.byType(Scrollable)).first);
  final shown = t.getRect(_bubble(id)).intersect(list);
  return Offset(shown.left + 24, shown.center.dy);
}

/// The message's menu: a long press on a phone, a right click on a computer.
Future<void> _menu(WidgetTester t, String id, {required bool phone}) async {
  final at = _onScreen(t, id);
  if (phone) {
    await t.longPressAt(at);
  } else {
    final g = await t.startGesture(at, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await g.up();
  }
  await t.pumpAndSettle();
}

void main() {
  for (final size in [_phone, _computer]) {
    final phone = size == _phone;
    final screen = phone ? 'phone' : 'computer';
    for (final chat in _Chat.values) {
      testWidgets('$screen, ${chat.name} chat: a screen of text is whole; a very long one reads on in its bubble',
          (t) async {
        final copied = _clipboard(t);
        final pushes = _Pushes();
        addTearDown(foldAllMessages);

        // About a screen and a half of a phone: whole, nothing to tap
        final page = _log(40);
        expect(page.length, lessThan(readMoreAfter));
        var id = await _open(t, chat, page, size, pushes);
        expect(find.byKey(Key('read-more-$id')), findsNothing, reason: 'a message of a screen is shown whole');
        expect(_shown(t, id), page);
        expect(_mentionTappable(t, id), isTrue);

        // Very long: cut, with Read more, which opens it in the same bubble
        final long = _log(300);
        expect(long.length, greaterThan(readMoreAfter));
        id = await _open(t, chat, long, size, pushes);
        expect(find.byKey(Key('read-more-$id')), findsOneWidget);
        expect(_shown(t, id).length, lessThan(long.length));
        expect(long, startsWith(_shown(t, id).replaceAll('…', '')));
        expect(_mentionTappable(t, id), isTrue, reason: 'an @name stays tappable in the cut text');
        await t.ensureVisible(find.byKey(Key('read-more-$id')));
        await t.pumpAndSettle();
        // The reader keeps their place: the bubble's top stays where it was (a chat is a reversed list, where the
        // opened text grew upward and the view landed on its last lines)
        final topBefore = t.getRect(_bubble(id)).top;
        await t.tap(find.byKey(Key('read-more-$id')));
        await t.pumpAndSettle();
        expect(t.getRect(_bubble(id)).top, moreOrLessEquals(topBefore, epsilon: 2),
            reason: "the message's beginning stays in place when it opens");
        expect(pushes.routes, isEmpty, reason: 'no sheet, dialog or screen: the same bubble');
        expect(find.byType(BottomSheet), findsNothing);
        expect(find.byKey(Key('read-more-$id')), findsNothing);
        expect(_shown(t, id), long);
        expect(_mentionTappable(t, id), isTrue);

        // A rebuild (the model changes) keeps it open
        AppScope.read(t.element(_bubble(id))).safeNotify();
        await t.pumpAndSettle();
        expect(_shown(t, id), long);

        if (chat == _Chat.local) {
          // An agent's chat has no message menu: the text's own Copy text copies it whole
          await _menu(t, id, phone: phone);
          // A phone's narrow toolbar keeps the rest behind its overflow button
          if (find.text(en.bubbleCopyText).evaluate().isEmpty) {
            await t.tap(find.byIcon(Icons.more_vert));
            await t.pumpAndSettle();
          }
          await t.tap(find.text(en.bubbleCopyText).last);
          await t.pumpAndSettle();
          expect(copied.last, long);
          return;
        }
        // The message menu's Copy copies the whole text
        await _menu(t, id, phone: phone);
        await t.tap(find.byKey(const Key('message-menu-copy')));
        await t.pumpAndSettle();
        expect(copied.last, long);

        // Select text selects all of it in the bubble itself; its Copy copies the whole text
        pushes.routes.clear();
        await _menu(t, id, phone: phone);
        expect(pushes.routes, hasLength(1), reason: 'the menu');
        await t.tap(find.byKey(const Key('message-menu-selectText')));
        await t.pumpAndSettle();
        expect(pushes.routes, hasLength(1), reason: 'Select text opens nothing of its own');
        expect(find.descendant(of: _bubble(id), matching: find.byType(SelectionArea)), findsOneWidget);
        copied.clear();
        await t.tap(find.text('Copy').first);
        await t.pumpAndSettle();
        expect(copied, [long]);
      });
    }
  }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Message actions on the phone (T-30, D-215), as Signal on the iPhone: a long press lifts the message over the dimmed
// chat with the reaction bar above it and the menu under it; selection mode with circles, the count and Cancel on top,
// Forward / Copy / Delete below. Light and dark.

part of 'scenarios.dart';

/// The phone app with Emily's chat open; a reply and a forwarded message among her messages.
Future<AppModel> _messagesModel({bool shortMine = false}) async {
  final history = demoHistory();
  final list = history[emily.linkId]!;
  if (shortMine) {
    // The owner's last words short ("On my way"), as a real chat has them: a long bubble fills the width either side
    final i = list.indexWhere((x) => x.id == _shotMine);
    final x = list[i];
    list[i] = HistoryItem.fromJson({
      'seq': x.seq, 'id': x.id, 'direction': x.direction, 'kind': x.kind, 'text': 'On my way', //
      'ts': x.ts, 'local_ms': x.localMs, 'lamport': x.lamport, 'status': x.status,
    });
  }
  final seven = list[6];
  list[6] = HistoryItem.fromJson({
    'seq': seven.seq, 'id': seven.id, 'direction': seven.direction, 'kind': seven.kind, 'text': seven.text, //
    'ts': seven.ts, 'local_ms': seven.localMs, 'lamport': seven.lamport, 'status': seven.status,
    'reply': {'id': list[4].id, 'snippet': list[4].text, 'own': true, 'found': true},
  });
  final d = FakeDaemon(contacts: demoContacts(), history: history)..protoVersion = 9;
  final m = await _model(d);
  m.phone = true;
  return m;
}

Future<void> _messagesFrame(WidgetTester t, AppModel m, {bool dark = false}) async {
  XColors.palette = XPalette.light;
  t.view.physicalSize = _phoneSize * shotDpr;
  t.view.devicePixelRatio = shotDpr;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
      model: m,
      appearance: dark ? Appearance(initial: ThemeChoice.dark) : null,
      home: const PhoneHome(platform: _phoneOf)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await t.pumpAndSettle();
}

/// The owner's "Will do…" (seq 8 of the demo).
final _shotMine = hex(8 * 7 + 3);

void _defineMessageScenarios() {
  for (final dark in [false, true]) {
    // The phone's chat at rest, as the owner sees it: mine on the right, Emily's on the left. Every other phone shot of
    // the chat had a menu or selection open, which skip the swipe wrapper; that is how mine slid to the left unseen.
    final chat = dark ? '106_phone_chat_dark' : '106_phone_chat';
    _s(chat, (t) async {
      final m = await _messagesModel(shortMine: true);
      await _messagesFrame(t, m, dark: dark);
      await _snap(t, chat);
    });
    final menu = dark ? '104_message_menu_dark' : '104_message_menu';
    _s(menu, (t) async {
      final m = await _messagesModel();
      await _messagesFrame(t, m, dark: dark);
      await t.longPress(find.byKey(Key('reactable-$_shotMine')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('message-menu')), findsOneWidget);
      await _snap(t, menu);
    });
    final select = dark ? '105_message_select_dark' : '105_message_select';
    _s(select, (t) async {
      final m = await _messagesModel();
      await _messagesFrame(t, m, dark: dark);
      await t.longPress(find.byKey(Key('reactable-$_shotMine')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('message-menu-select')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(Key('select-row-${hex(7 * 7 + 3)}')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('selection-bar')), findsOneWidget);
      await _snap(t, select);
    });
  }
}

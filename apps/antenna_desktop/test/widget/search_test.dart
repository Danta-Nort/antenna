// SPDX-License-Identifier: AGPL-3.0-only
// Search as Signal's (#513, CONTROL §45): one field finds the chats by name and the messages by their text, newest first,
// any letter case; a message opens its chat at that message, scrolled to and tinted; the contact page's Search looks in
// that chat only; nothing found says so.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/search/search_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

Future<(AppModel, FakeDaemon)> _model() async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

Future<void> _search(WidgetTester t, AppModel m, String q, {String? linkId}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: SearchPage(linkId: linkId)));
  await t.enterText(find.byKey(const Key('search-field')), q);
  await t.pump(const Duration(milliseconds: 300));
  await t.pumpAndSettle();
}

/// A word that is in the demo history (so the test does not depend on its exact lines).
(String, HistoryItem, String) _someText(FakeDaemon d) {
  for (final e in d.historyMap.entries) {
    for (final m in e.value.reversed) {
      final words = m.text.split(RegExp(r'\s+')).where((w) => RegExp(r'^[A-Za-z]{5,}$').hasMatch(w));
      if (m.kind == 'text' && words.isNotEmpty) return (words.first, m, e.key);
    }
  }
  throw StateError('no text in the demo history');
}

void main() {
  testWidgets('a word finds its message in any case, and a tap opens the chat at it', (t) async {
    final (m, d) = await _model();
    final (word, item, link) = _someText(d);
    await _search(t, m, word.toUpperCase());
    final hit = find.byKey(Key('search-hit-${item.id.substring(0, 8)}'));
    expect(hit, findsOneWidget);
    await t.tap(hit);
    await t.pumpAndSettle();
    expect(m.selectedLinkId, link);
    expect(m.focusMessageId, item.id);
  });

  testWidgets('a chat is found by its name', (t) async {
    final (m, _) = await _model();
    final c = m.contacts.first;
    await _search(t, m, c.label.substring(0, 3));
    expect(find.byKey(Key('search-chat-${c.linkId.substring(0, 8)}')), findsOneWidget);
  });

  testWidgets('in one chat only, and nothing found says so', (t) async {
    final (m, d) = await _model();
    final (word, _, link) = _someText(d);
    final other = m.contacts.firstWhere((c) => c.linkId != link).linkId;
    await _search(t, m, word, linkId: other);
    expect(find.byKey(const Key('search-nothing')), findsOneWidget);
  });
}

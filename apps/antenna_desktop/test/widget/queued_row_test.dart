// SPDX-License-Identifier: AGPL-3.0-only
// A chat row says "N messages queued" only for the person's own chat messages waiting in the queue: the daemon's
// outbox also holds pictures and announcements, and Support said "3 messages queued" over an empty chat.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

void main() {
  testWidgets('an empty chat with pictures in the outbox says nothing is queued; own queued messages count',
      (t) async {
    final amira = contact('Amira Haddad', 61, trust: 3, outbox: 3);
    final d = FakeDaemon(contacts: [amira, ...demoContacts()], history: demoHistory());
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    t.view.physicalSize = const Size(1200, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byKey(Key('contact-${amira.label}')), findsOneWidget);
    expect(find.text(en.listPreviewQueued(3)), findsNothing, reason: 'nothing of the person waits');
    expect(ownQueued(m, amira), 0);

    m.chats.putIfAbsent(amira.linkId, ChatThread.new).merge([
      ChatEntry(id: 'q1', kind: EntryKind.outgoing, text: 'Hi', at: fixedNow, delivery: Delivery.queued),
      ChatEntry(id: 'q2', kind: EntryKind.outgoing, text: 'Sent', at: fixedNow, delivery: Delivery.delivered),
    ]);
    expect(ownQueued(m, amira), 1);
    m.dispose();
  });
}

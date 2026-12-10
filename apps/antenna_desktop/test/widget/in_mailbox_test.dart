// SPDX-License-Identifier: AGPL-3.0-only
// "On the server" (x-control/8, D-147): an outgoing message whose copy waits in the contact's offline mailbox. The
// history and the `message_status` event say `in_mailbox`; the window shows one check with its own tooltip, and the
// status still only moves forward (queued → on the server → delivered).

import 'dart:async';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart' show DeliveryMark;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

FakeDaemon _demo() {
  final h = demoHistory();
  h[emily.linkId]!.add(msg(9, true, 'Sent while you were away.', ago(minutes: 1), status: 'in_mailbox'));
  return FakeDaemon(contacts: demoContacts(), history: h);
}

final en = l10nFor('en');
final ru = l10nFor('ru');

void main() {
  test('in_mailbox is between queued and delivered, and never takes a status back', () async {
    expect(Delivery.parse('in_mailbox'), Delivery.inMailbox);
    expect(Delivery.later(Delivery.queued, Delivery.inMailbox), Delivery.inMailbox);
    expect(Delivery.later(Delivery.inMailbox, Delivery.queued), Delivery.inMailbox);
    expect(Delivery.later(Delivery.inMailbox, Delivery.delivered), Delivery.delivered);
    expect(Delivery.later(Delivery.delivered, Delivery.inMailbox), Delivery.delivered);

    final m = await _model(_demo());
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.inMailbox, reason: 'from the history');
    // A queued message: the event moves it to "on the server", then to delivered; a late repeat changes nothing
    m.handleEvent(MessageEvent(
      contact: emilyName,
      linkId: emily.linkId,
      message: msg(10, true, 'and one more', fixedNow, status: 'queued'),
    ));
    final id = hex(10 * 7 + 3);
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.queued);
    m.handleEvent(MessageStatusEvent(contact: emilyName, linkId: emily.linkId, id: id, status: 'in_mailbox'));
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.inMailbox);
    m.handleEvent(MessageStatusEvent(contact: emilyName, linkId: emily.linkId, id: id, status: 'delivered'));
    m.handleEvent(MessageStatusEvent(contact: emilyName, linkId: emily.linkId, id: id, status: 'in_mailbox'));
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.delivered);
  });

  // D-189: the core's `queued` of a message just appended is not shown as the warning clock while this window sends
  // it, and a server tick that comes before the window knows the message's ID is kept for it (the phone, 2026-12-01:
  // "Queued" at 1.6 s, "On the server" only at 2.7 s, though the server took it at 0.4 s).
  test('a message on its way to the server never shows "Queued", and an early server tick is kept', () async {
    final d = _demo()..sendGate = Completer<void>();
    final m = await _model(d);
    await m.select(emily.linkId);
    final sending = m.send('see you at the station');
    await Future<void>.delayed(Duration.zero);
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.sending);
    m.handleEvent(MessageEvent(
      contact: emilyName,
      linkId: emily.linkId,
      message: msg(11, true, 'see you at the station', fixedNow, status: 'queued'),
    ));
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.sending, reason: 'not the queued clock');
    m.handleEvent(MessageStatusEvent(contact: emilyName, linkId: emily.linkId, id: hex(11 * 7 + 3), status: 'in_mailbox'));
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.inMailbox);
    d.sendGate!.complete();
    await sending;

    // The server's tick for a message this window has not seen yet (written from the CLI or an agent)
    final early = hex(12 * 7 + 3);
    m.handleEvent(MessageStatusEvent(contact: emilyName, linkId: emily.linkId, id: early, status: 'in_mailbox'));
    m.handleEvent(MessageEvent(
      contact: emilyName,
      linkId: emily.linkId,
      message: msg(12, true, 'from the terminal', fixedNow, status: 'queued'),
    ));
    expect(m.chatOf(emily.linkId).last.delivery, Delivery.inMailbox);
  });

  testWidgets('the bubble and the contact list show one check and "On the server"', (t) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final m = await _model(_demo());
    await m.select(emily.linkId);
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));

    expect(find.text('Sent while you were away.'), findsOneWidget);
    final mark = find.byWidgetPredicate((w) => w is DeliveryMark && w.delivery == Delivery.inMailbox);
    // The bubble and the contact's row (its latest message)
    expect(mark, findsNWidgets(2));
    expect(find.descendant(of: mark, matching: find.byIcon(Icons.done)), findsNWidgets(2));
    expect(find.descendant(of: mark, matching: find.byIcon(Icons.schedule)), findsNothing);
    expect(find.byTooltip(en.deliveryInMailbox), findsNWidgets(2));
    expect(en.deliveryInMailbox, startsWith('On the server'));
    expect(ru.deliveryInMailbox, isNot(en.deliveryInMailbox), reason: 'translated');
  });
}

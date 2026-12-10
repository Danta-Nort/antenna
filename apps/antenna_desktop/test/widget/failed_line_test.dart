// SPDX-License-Identifier: AGPL-3.0-only
// A message that failed to send keeps its Retry on screen at a phone's width however long the reason is: the reason is
// cut at two lines, and the core's own code and text stay for a long press.

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/chat/message_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

void main() {
  testWidgets('a long refusal on a 390-wide phone: Retry stays tappable', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    final e = ChatEntry(
      id: 'm1',
      kind: EntryKind.outgoing,
      text: 'See you at nine',
      at: fixedNow,
      delivery: Delivery.failed,
      error: XErrorCode.badRequest,
    )..errorMessage = 'the request could not be carried out because ${'a very long reason from the core ' * 6}';
    var retried = 0;
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AppScope(
        model: m,
        child: Scaffold(
          body: ListView(padding: const EdgeInsets.all(12), children: [
            Align(
              alignment: Alignment.centerRight,
              child: MessageBubble(e, contact: emily.label, onRetry: () => retried++),
            ),
          ]),
        ),
      ),
    ));
    await t.pump();
    expect(t.takeException(), isNull, reason: 'no overflow');
    final retry = find.byKey(const Key('retry-m1'));
    expect(retry.hitTestable(), findsOneWidget);
    expect(t.getRect(retry).right, lessThanOrEqualTo(390));
    await t.tap(retry);
    expect(retried, 1);
    final reason = t.widget<Text>(find.byKey(const Key('failed-reason-m1')));
    expect(reason.maxLines, 2);
    expect(find.byWidgetPredicate((w) => w is Tooltip && (w.message ?? '').startsWith('bad_request: the request')),
        findsOneWidget, reason: "the core's own text for a long press");
    m.dispose();
  });
}

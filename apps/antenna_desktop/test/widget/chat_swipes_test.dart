// SPDX-License-Identifier: AGPL-3.0-only
// The phone's chat rows swipe as Signal's (the owner, 2026-12-01): right reveals Unread/Read and Pin/Unpin, left
// reveals Mute/Unmute, Delete and Archive; a full swipe does the first action of its side; Delete asks first; a pinned
// chat sorts first with a pin; an archived one leaves the list for the Archived row at its top.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/chat_rows.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/chat_row_actions.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

Future<(AppModel, FakeDaemon)> _app(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  return (m, d);
}

Finder _key(String k) => find.byKey(Key(k));
Finder _row(String label) => _key('contact-$label');

Future<void> _swipe(WidgetTester t, String label, double dx) async {
  await t.drag(_row(label), Offset(dx, 0));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('right: Unread and Pin; a full swipe toggles unread, and back to read', (t) async {
    final (m, _) = await _app(t);
    final read = m.contacts.firstWhere((c) => m.unreadOf(c) == 0 && !c.blocked);
    await _swipe(t, read.label, 120);
    expect(_key('row-action-unread'), findsOneWidget);
    expect(_key('row-action-pin'), findsOneWidget);
    expect(_key('row-action-delete'), findsNothing);
    // A tap on the row closes it
    await t.tap(_row(read.label), warnIfMissed: false);
    await t.pumpAndSettle();
    expect(_key('row-action-unread'), findsNothing);
    // A full swipe: marked unread, with its dot
    await _swipe(t, read.label, 330);
    expect(m.isRowMarkedUnread(personRowId(read.linkId)), isTrue);
    expect(find.descendant(of: _row(read.label), matching: _key('row-marked-unread')), findsOneWidget);
    // A chat with unread messages: the full swipe reads it (the core's mark_read)
    final jordan = m.contacts.firstWhere((c) => ChatRowTarget.person(c).count(m) > 0 && !c.blocked);
    await _swipe(t, jordan.label, 330);
    expect(ChatRowTarget.person(m.contactById(jordan.linkId)!).count(m), 0);
    // Opening the marked chat ends the mark
    await m.select(read.linkId);
    expect(m.isRowMarkedUnread(personRowId(read.linkId)), isFalse);
  });

  testWidgets('left: Mute, Delete and Archive; Mute is the core\'s notify off; Delete asks first', (t) async {
    final (m, _) = await _app(t);
    await _swipe(t, emily.label, -120);
    for (final k in ['row-action-mute', 'row-action-delete', 'row-action-archive']) {
      expect(_key(k), findsOneWidget, reason: k);
    }
    expect(_key('row-action-unread'), findsNothing);
    await t.tap(_key('row-action-mute'));
    await t.pumpAndSettle();
    expect(m.chatNotify(emily.linkId, ThreadKey.person), ChatNotify.off);
    await _swipe(t, emily.label, -120);
    expect(_key('row-action-unmute'), findsOneWidget);
    await t.tap(_key('row-action-delete'));
    await t.pumpAndSettle();
    expect(_key('revoke-dialog'), findsOneWidget, reason: 'the confirmation first');
    expect(m.contactById(emily.linkId), isNotNull, reason: 'nothing deleted yet');
  });

  testWidgets('a pinned chat sorts first with its pin; an archived one moves behind the Archived row', (t) async {
    final (m, _) = await _app(t);
    final ryan = demoContacts().firstWhere((c) => c.label == 'Ryan Brooks');
    expect(t.getTopLeft(_row(ryan.label)).dy, greaterThan(t.getTopLeft(_row(emily.label)).dy));
    await _swipe(t, ryan.label, 120);
    await t.tap(_key('row-action-pin'));
    await t.pumpAndSettle();
    expect(t.getTopLeft(_row(ryan.label)).dy, lessThan(t.getTopLeft(_row(emily.label)).dy), reason: 'pinned on top');
    expect(find.descendant(of: _row(ryan.label), matching: _key('row-pinned')), findsOneWidget);
    // A full left swipe does Mute (the first on that side); Archive from the buttons
    await _swipe(t, emily.label, -120);
    await t.tap(_key('row-action-archive'));
    await t.pumpAndSettle();
    expect(_row(emily.label), findsNothing);
    expect(_key('chats-archived-row'), findsOneWidget);
    expect(t.getTopLeft(_key('chats-archived-row')).dy, lessThan(t.getTopLeft(_row(ryan.label)).dy),
        reason: 'the Archived row at the top');
    await t.tap(_key('chats-archived-row'));
    await t.pumpAndSettle();
    expect(_key('archived-page'), findsOneWidget);
    expect(_row(emily.label), findsOneWidget);
    await _swipe(t, emily.label, -120);
    await t.tap(_key('row-action-unarchive'));
    await t.pumpAndSettle();
    expect(m.isRowArchived(personRowId(emily.linkId)), isFalse);
  });
}

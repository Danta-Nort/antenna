// SPDX-License-Identifier: AGPL-3.0-only
// The keyboard in a phone conversation: a drag of the messages closes it, as in Messages, Signal and Telegram, also in
// a chat whose messages do not fill the screen. A computer keeps the composer focused while the owner scrolls.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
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

Future<AppModel> _open(WidgetTester t, {required bool phone, bool empty = false}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: empty ? const <String, List<HistoryItem>>{} : demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = phone;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await t.pumpAndSettle();
  return m;
}

bool _typing(WidgetTester t) {
  final field = t.widget<TextField>(find.byKey(const Key('composer')));
  return field.focusNode!.hasFocus;
}

Future<void> _focusComposer(WidgetTester t) async {
  await t.tap(find.byKey(const Key('composer')));
  await t.pump();
  expect(_typing(t), isTrue);
}

void main() {
  testWidgets('phone: dragging the messages down closes the keyboard', (t) async {
    await _open(t, phone: true);
    await _focusComposer(t);
    await t.drag(find.byKey(const Key('chat-messages')), const Offset(0, 200));
    await t.pumpAndSettle();
    expect(_typing(t), isFalse);
  });

  /// Negative control (seen failing): `ChatKeyboardDismiss` taking only `ScrollUpdateNotification`, as Flutter's
  /// `onDrag` does (a short chat only overscrolls).
  testWidgets('phone: a chat shorter than the screen closes it too', (t) async {
    await _open(t, phone: true, empty: true);
    await _focusComposer(t);
    await t.drag(find.byKey(const Key('chat-messages')), const Offset(0, 200));
    await t.pumpAndSettle();
    expect(_typing(t), isFalse);
  });

  testWidgets('a computer keeps the composer focused while the list scrolls', (t) async {
    await _open(t, phone: false);
    await _focusComposer(t);
    await t.drag(find.byKey(const Key('chat-messages')), const Offset(0, 200));
    await t.pumpAndSettle();
    expect(_typing(t), isTrue);
  });
}

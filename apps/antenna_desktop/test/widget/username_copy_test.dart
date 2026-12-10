// SPDX-License-Identifier: AGPL-3.0-only
// The @name on the phone's contact page and my own profile (the owner, 2026-12-01: "why can't I copy her @name?"):
// shown under the name, a tap copies it with "Copied", a long press opens the share sheet with it; none known: a grey
// "@name not set".

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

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

final class _Sharer implements TextSharer {
  final shared = <String>[];
  @override
  Future<bool> share(String text) async {
    shared.add(text);
    return true;
  }
}

/// Amiga (her @name came with the pairing) and Leo (none known).
Future<(AppModel, FakeDaemon)> _app(WidgetTester t, {String? mine}) async {
  final d = FakeDaemon(contacts: [emily], history: demoHistory())..protoVersion = contactsVersion;
  final amiga = ContactInfo.fromJson({...d.v9Contact('Amiga', 61).raw, 'peer_username': 'amiga_k'});
  final leo = d.v9Contact('Leo Park', 60);
  d.contactList = [amiga, leo];
  if (mine != null) d.username = UsernameInfo(name: mine, state: 'shown');
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  return (m, d);
}

Future<void> _tap(WidgetTester t, String key) async {
  await t.tap(find.byKey(Key(key)));
  await t.pumpAndSettle();
}

/// What the app put on the clipboard.
List<String> _clipboard(WidgetTester t) {
  final copied = <String>[];
  t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
    return null;
  });
  addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

void main() {
  late _Sharer sharer;
  setUp(() {
    sharer = _Sharer();
    TextSharer.instance = sharer;
  });
  tearDown(() => TextSharer.instance = null);

  testWidgets('a contact\'s @name: shown under the name; a tap copies it, a long press shares it', (t) async {
    await _app(t);
    final copied = _clipboard(t);
    await _tap(t, 'contact-Amiga');
    await _tap(t, 'chat-header-name');
    final line = find.byKey(const Key('username-line'));
    expect(find.descendant(of: line, matching: find.text('@amiga_k')), findsOneWidget);
    expect(t.getTopLeft(line).dy, greaterThan(t.getTopLeft(find.byKey(const Key('card-name'))).dy));
    await t.tap(line);
    await t.pump();
    expect(copied, ['@amiga_k']);
    expect(find.text(en.bubbleCopied), findsOneWidget, reason: 'the toast');
    await t.longPress(line);
    await t.pumpAndSettle();
    expect(sharer.shared, ['@amiga_k']);
  });

  testWidgets('no @name known: a grey "@name not set"', (t) async {
    await _app(t);
    await _tap(t, 'contact-Leo Park');
    await _tap(t, 'chat-header-name');
    expect(find.byKey(const Key('username-line')), findsNothing);
    expect(find.text(en.usernameAtNotSet), findsOneWidget);
  });

  testWidgets('my own profile: my @name copies and shares the same way; none: "@name not set"', (t) async {
    await _app(t, mine: 'me_here');
    final copied = _clipboard(t);
    await _tap(t, 'phone-tab-settings');
    await _tap(t, 'phone-profile');
    final line = find.byKey(const Key('username-line'));
    expect(find.descendant(of: line, matching: find.text('@me_here')), findsOneWidget);
    await t.tap(line);
    await t.pump();
    expect(copied, ['@me_here']);
    await t.longPress(line);
    await t.pumpAndSettle();
    expect(sharer.shared, ['@me_here']);
  });

  testWidgets('my own profile without an @name: "@name not set"', (t) async {
    await _app(t);
    await _tap(t, 'phone-tab-settings');
    await _tap(t, 'phone-profile');
    expect(find.text(en.usernameAtNotSet), findsOneWidget);
  });
}

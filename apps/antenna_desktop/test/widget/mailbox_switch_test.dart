// SPDX-License-Identifier: AGPL-3.0-only
// "Deliver while you're offline" (D-162) on the fake daemon. A computer: off by default, nothing turned on by itself;
// the switch in Settings → Network asks for the password (or one touch) and then calls `mailbox_set` with the default
// server; off needs neither; where messages wait and a failing server in plain words; a daemon before mailboxes shows
// no switch. A phone: on by itself once with the password the owner typed to create or unlock the node, or with one
// Face ID touch after a Face ID unlock; never again once the owner turned it off; its Settings row says what the
// server keeps, and, until the phone is registered for wakes (D-163), that it reads it while the app is open.

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/mailbox.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/security/owner_confirm.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_touch_id.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');
const _host = 'sync.antennachat.com';

final class _Platform implements PhonePlatform {
  const _Platform();

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => false;

  @override
  Future<String?> scanQr({String prompt = ''}) async => null;

  @override
  Future<String?> pickMedia() async => null;
}

/// A model on [d]; [phone]: as the phone app makes it; [touch]: Touch ID / Face ID ready.
Future<(AppModel, FakeTouchId)> _model(FakeDaemon d, {bool phone = false, bool touch = false}) async {
  final h = FakeTouchId();
  if (touch) h.preset(h.dirFor(d.socketPath), d.ownerKeys);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: h);
  // The phone app sets it (main_phone.dart); a computer's model is left as it is made.
  if (phone) m.mailboxOnByDefault = true;
  await m.connect();
  return (m, h);
}

Future<void> _settle(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
}

Finder _key(String k) => find.byKey(Key(k));

Future<void> _tap(WidgetTester t, String key) async {
  await t.tap(_key(key));
  await _settle(t);
}

Future<void> _desktop(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(1440, 1000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await _settle(t);
  await _tap(t, 'nav-settings');
  await _tap(t, 'settings-network');
}

Future<void> _phone(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(), home: PhoneHome(platform: _Platform())));
  await _settle(t);
}

bool _switchOn(WidgetTester t, String key) => t.widget<Switch>(_key(key)).value;

void main() {
  test('the default server is the one place the address is written', () {
    expect(defaultMailboxServer, 'https://$_host/');
  });

  group('computer', () {
    /// Negative control (seen failing): `mailboxOnByDefault` true by default.
    test('unlocking with the password leaves the mailbox off', () async {
      final d = FakeDaemon(state: DaemonState.locked);
      final (m, _) = await _model(d);
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, isEmpty);
      expect(d.mailboxEnabled, isFalse);
      m.dispose();
    });

    testWidgets('the switch asks for the password, turns on with the default server, and off without one', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final (m, _) = await _model(d);
      await _desktop(t, m);
      expect(find.text(en.mailboxTitle), findsOneWidget);
      expect(_switchOn(t, 'mailbox-switch'), isFalse, reason: 'off by default on a computer');

      // The prompt, backed out of: nothing changes.
      await _tap(t, 'mailbox-switch');
      expect(_key('owner-password'), findsOneWidget);
      expect(find.text(en.mailboxEnable), findsWidgets, reason: 'the prompt names the action');
      await t.tap(find.text(en.commonCancel));
      await _settle(t);
      expect(d.mailboxSets, isEmpty);
      expect(_switchOn(t, 'mailbox-switch'), isFalse);

      // A wrong password: refused, still off, and said.
      await _tap(t, 'mailbox-switch');
      await t.enterText(_key('owner-password'), 'not the password');
      await _tap(t, 'password-ok');
      expect(d.mailboxSets, isEmpty);
      expect(_switchOn(t, 'mailbox-switch'), isFalse);

      await _tap(t, 'mailbox-switch');
      await t.enterText(_key('owner-password'), d.password);
      await _tap(t, 'password-ok');
      expect(d.mailboxSets, [(true, defaultMailboxServer)]);
      expect(d.passwords['mailbox_set'], d.password);
      expect(_switchOn(t, 'mailbox-switch'), isTrue);
      expect(find.text(en.mailboxOnOurs), findsOneWidget);
      expect(find.textContaining(_host), findsNothing, reason: 'our own server goes unnamed');

      await _tap(t, 'mailbox-switch');
      expect(_key('owner-password'), findsNothing, reason: 'turning off needs no password');
      expect(d.mailboxSets.last, (false, null));
      expect(_switchOn(t, 'mailbox-switch'), isFalse);
      expect(find.text(en.mailboxOnOurs), findsNothing);

      // On again: the servers it has stay (they may be the owner's own, set with the CLI).
      await _tap(t, 'mailbox-switch');
      await t.enterText(_key('owner-password'), d.password);
      await _tap(t, 'password-ok');
      expect(d.mailboxSets.last, (true, null));
      expect(d.mailboxServers, [defaultMailboxServer]);
    });

    testWidgets('with Touch ID on, one touch turns it on', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
      final (m, h) = await _model(d, touch: true);
      await _desktop(t, m);
      await _tap(t, 'mailbox-switch');
      expect(d.proven, ['mailbox_set']);
      expect(d.passwords['mailbox_set'], '', reason: 'the proof stands in for the password');
      expect(h.prompts.single.reason, touchIdConfirmReason(en, en.mailboxEnable));
      expect(h.prompts.single.request, contains('"cmd":"mailbox_set"'));
      expect(_switchOn(t, 'mailbox-switch'), isTrue);
    });

    testWidgets('a failing server is said in plain words (ru)', (t) async {
      t.platformDispatcher.localesTestValue = const [Locale('ru', 'RU')];
      addTearDown(t.platformDispatcher.clearLocalesTestValue);
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
        ..mailboxEnabled = true
        ..mailboxServers = [defaultMailboxServer, 'https://203.0.113.7:8443/#pin-sha256=AAAA']
        ..mailboxFailing = const [
          MailboxFailure(server: 'https://203.0.113.7:8443/', code: MailboxFailCode.tls),
          MailboxFailure(server: defaultMailboxServer, code: MailboxFailCode.network),
          MailboxFailure(server: defaultMailboxServer, code: 'rate_limited'),
        ];
      final (m, _) = await _model(d);
      await _desktop(t, m);
      expect(_switchOn(t, 'mailbox-switch'), isTrue);
      expect(find.text(ru.mailboxOnOurs), findsOneWidget);
      expect(find.text(ru.mailboxOn('203.0.113.7:8443')), findsOneWidget, reason: 'an own server is named, no pins');
      expect(find.text(ru.mailboxFailTls('203.0.113.7:8443')), findsOneWidget);
      expect(find.text(ru.mailboxFailNetwork(_host)), findsOneWidget);
      expect(find.text(ru.mailboxFailOther(_host, 'rate_limited')), findsOneWidget);
    });

    testWidgets('a daemon before mailboxes: no switch, the local network card stays', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..mailboxCommands = false;
      final (m, _) = await _model(d);
      await _desktop(t, m);
      expect(_key('mailbox-card'), findsNothing);
      expect(_key('lan-switch'), findsOneWidget);
    });
  });

  group('phone', () {
    /// Negative control (seen failing): `_keyOp` not passing the typed password on.
    test('a new node: on by itself with the password that created it', () async {
      final d = FakeDaemon(state: DaemonState.uninitialized);
      final (m, _) = await _model(d, phone: true);
      expect(await m.init('a new password'), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, [(true, defaultMailboxServer)]);
      expect(d.passwords['mailbox_set'], 'a new password');
      expect(m.mailbox?.enabled, isTrue);
      m.dispose();
    });

    test('an existing node after the update: on at the first unlock, and only once', () async {
      final d = FakeDaemon(state: DaemonState.locked);
      final (m, _) = await _model(d, phone: true);
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, [(true, defaultMailboxServer)]);
      await m.lock();
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, hasLength(1));
      m.dispose();
    });

    /// Negative control (seen failing): `neverSet` reading only `enabled`.
    test('the owner turned it off: it stays off', () async {
      final d = FakeDaemon(state: DaemonState.locked)..mailboxServers = [defaultMailboxServer];
      final (m, _) = await _model(d, phone: true);
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, isEmpty);
      expect(m.mailboxDefaultPending, isFalse);
      m.dispose();
    });

    test('a refused turn-on is tried again at the next unlock', () async {
      final d = FakeDaemon(state: DaemonState.locked)
        ..mailboxRefusal = const XControlException(XErrorCode.internal, 'disk full');
      final (m, _) = await _model(d, phone: true);
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxEnabled, isFalse);
      await m.lock();
      expect(await m.unlock(d.password), isNull);
      await pumpEventQueue();
      expect(d.mailboxSets, [(true, defaultMailboxServer)]);
      m.dispose();
    });

    /// The owner, 2026-12-01 (amends D-162): Face ID is asked once to open the app, never again by itself inside it.
    /// Before: the home screen asked for one more touch when the default was pending (the test then saw two looks).
    testWidgets('unlocked with Face ID at start: no second Face ID; it turns on with the next PIN or password',
        (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory(), state: DaemonState.locked)
        ..protoVersion = 7;
      final (m, h) = await _model(d, phone: true, touch: true);
      m.touchIdAtStart = true;
      await _phone(t, m);
      await _settle(t);
      expect(m.phase, Phase.unlocked);
      expect(h.shown, 1, reason: 'one look opened the app');
      expect(h.prompts.first.method, 'openSlot');
      expect(d.mailboxSets, isEmpty);
      expect(m.mailboxDefaultPending, isTrue);
      m.notifyListeners();
      await _settle(t);
      expect(h.shown, 1);
      await m.lock();
      expect(await m.unlock(d.password), isNull);
      await t.pump();
      await _settle(t);
      expect(d.mailboxSets, [(true, defaultMailboxServer)]);
    });

    testWidgets('Settings: on, one line on what the server keeps; off and on again with Face ID', (t) async {
      final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
        ..mailboxEnabled = true
        ..mailboxServers = [defaultMailboxServer];
      final (m, h) = await _model(d, phone: true, touch: true);
      await _phone(t, m);
      await _tap(t, 'phone-tab-settings');
      await openSettingsCategory(t, 'network');
      expect(find.text(en.mailboxTitle), findsOneWidget);
      expect(find.text(en.phoneMailboxHint), findsOneWidget);
      expect(en.phoneMailboxHint, contains('30 days'));
      expect(en.phoneMailboxHint, contains('New message'));
      // Not registered for wakes (D-163): the phone says it collects messages while it is open
      expect(find.text(en.phoneMailboxNoWake), findsOneWidget);
      expect(en.phoneMailboxNoWake, contains('while Antenna is open'), reason: 'said honestly');
      expect(_switchOn(t, 'phone-mailbox-switch'), isTrue);
      expect(find.text(en.mailboxOnOurs), findsOneWidget);
      expect(find.textContaining(_host), findsNothing, reason: 'no server address on the phone');

      await _tap(t, 'phone-mailbox-switch');
      expect(d.mailboxSets.last, (false, null));
      expect(_switchOn(t, 'phone-mailbox-switch'), isFalse);
      expect(h.prompts, isEmpty);

      await _tap(t, 'phone-mailbox-switch');
      expect(d.proven, ['mailbox_set']);
      expect(h.prompts.single.reason, touchIdConfirmReason(en, en.mailboxEnable));
      expect(_switchOn(t, 'phone-mailbox-switch'), isTrue);
    });
  });
}

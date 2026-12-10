// SPDX-License-Identifier: AGPL-3.0-only
// Wakes on the phone (D-163, CONTROL §38) on the fake daemon and a fake iOS: after an unlock with the mailbox on, the
// app asks iOS for a token once and hands it to the core; the code of the verification push goes to the core too,
// also when it came before the token or before the unlock; a "New message" push or a tap reads the mailboxes at once;
// turning the mailbox off drops the wakes; a computer (no push host) does none of it. The Settings row says when the
// phone is not woken yet. The PushKit token (D-209) rides on the device token's registration.

import 'dart:async';

import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/mailbox.dart';
import 'package:antenna_desktop/state/owner_auth.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
const _token = PushToken(token: 'ab01ab01', platform: 'apns', app: 'com.example.antenna');

final class _FakePush implements PushHost {
  final _events = StreamController<PushEvent>.broadcast();
  int registers = 0;

  @override
  Future<void> register() async => registers++;

  @override
  Stream<PushEvent> get events => _events.stream;

  void emit(PushEvent e) => _events.add(e);
}

FakeDaemon _daemon({bool on = true}) => FakeDaemon(contacts: demoContacts(), history: demoHistory())
  ..mailboxEnabled = on
  ..mailboxServers = [defaultMailboxServer];

Future<(AppModel, _FakePush)> _phone(FakeDaemon d, {bool push = true}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..mailboxOnByDefault = true;
  final p = _FakePush();
  if (push) m.attachPush(p);
  await m.connect();
  return (m, p);
}

/// Lock and unlock with the password: the phone's own way in, which starts the registration.
Future<void> _unlock(AppModel m, FakeDaemon d) async {
  await m.lock();
  expect(await m.unlock(d.password), isNull);
  await pumpEventQueue();
}

void main() {
  test('after an unlock the token goes to the core, then the code, and the phone is woken', () async {
    final d = _daemon();
    final (m, p) = await _phone(d);
    await _unlock(m, d);
    expect(p.registers, 1, reason: 'iOS is asked for a token');
    p.emit(_token);
    await pumpEventQueue();
    expect(d.pushRegisters, [('apns', 'ab01ab01', 'com.example.antenna')]);
    expect(m.mailbox?.push?.state, 'verifying');
    p.emit(const PushCode('AAAAAAAAAAAAAAAAAAAAAA'));
    await pumpEventQueue();
    expect(d.pushCodes, ['AAAAAAAAAAAAAAAAAAAAAA']);
    expect(m.mailbox?.push?.state, 'on');
    // A second unlock in the same run: the known token again (the core asks the gateway for nothing then), no new
    // question to iOS
    await _unlock(m, d);
    expect(p.registers, 1);
    expect(d.pushRegisters.length, 2);
    m.dispose();
  });

  test('the PushKit token goes to the core with the device token, before or after it (D-209)', () async {
    final d = _daemon();
    final (m, p) = await _phone(d);
    await _unlock(m, d);
    p.emit(const PushVoipToken('c0ffee'));
    await pumpEventQueue();
    expect(d.pushRegisters, isEmpty, reason: 'the VoIP token rides on the device token');
    p.emit(_token);
    await pumpEventQueue();
    expect(d.pushVoips, ['c0ffee']);
    p.emit(const PushVoipToken('c0ffee'));
    await pumpEventQueue();
    expect(d.pushVoips, ['c0ffee'], reason: 'the same token changes nothing');
    p.emit(const PushVoipToken('beef'));
    await pumpEventQueue();
    expect(d.pushVoips, ['c0ffee', 'beef']);
    // A call's push on a phone without a park host (this test's) opens nothing and fails nothing
    p.emit(const PushCall(call: '0123456789abcdef0123456789abcdef'));
    await pumpEventQueue();
    p.emit(const PushCallGone());
    await pumpEventQueue();
    m.dispose();
  });

  test('a code that came first waits for the token and the unlock', () async {
    final d = _daemon();
    final (m, p) = await _phone(d);
    await m.lock();
    p.emit(const PushCode('BBBBBBBBBBBBBBBBBBBBBB'));
    p.emit(_token);
    await pumpEventQueue();
    expect(d.pushRegisters, isEmpty, reason: 'locked: the core takes nothing');
    expect(await m.unlock(d.password), isNull);
    await pumpEventQueue();
    expect(d.pushRegisters, hasLength(1));
    expect(d.pushCodes, ['BBBBBBBBBBBBBBBBBBBBBB']);
    m.dispose();
  });

  test('a push or a tap reads the mailboxes at once', () async {
    final d = _daemon();
    final (m, p) = await _phone(d);
    await _unlock(m, d);
    p.emit(const PushOpened());
    await pumpEventQueue();
    expect(d.mailboxFetches, 1);
    await m.fetchMailboxNow();
    expect(d.mailboxFetches, 2);
    m.dispose();
  });

  test('no mailbox, no wakes; turning it off drops them, on again registers again', () async {
    final d = _daemon(on: false)..mailboxServers = [];
    final (m, p) = await _phone(d);
    await m.lock();
    // The default turns it on with the typed password, then the registration follows
    expect(await m.unlock(d.password), isNull);
    await pumpEventQueue();
    expect(d.mailboxEnabled, isTrue);
    expect(p.registers, 1);
    p.emit(_token);
    await pumpEventQueue();
    expect(d.pushRegisters, hasLength(1));
    expect(await m.setMailbox(enabled: false), isNull);
    await pumpEventQueue();
    expect(d.calls, contains('push_off'));
    expect(d.pushStatus, isNull);
    expect(await m.setMailbox(enabled: true, auth: PasswordAuth(d.password)), isNull);
    await pumpEventQueue();
    expect(d.pushRegisters, hasLength(2), reason: 'the known token goes to the core again');
    m.dispose();
  });

  test('a computer has no push host: nothing is registered or fetched', () async {
    final d = _daemon();
    final (m, _) = await _phone(d, push: false);
    await _unlock(m, d);
    await m.fetchMailboxNow();
    expect(d.calls.where((c) => c.startsWith('push_') || c == 'mailbox_fetch'), isEmpty);
    m.dispose();
  });

  test('the Runner queue becomes events; anything else is dropped', () {
    expect(parsePushEvent({'kind': 'token', 'token': 'ab', 'platform': 'apns', 'app': 'x'}), isA<PushToken>());
    expect(parsePushEvent({'kind': 'code', 'code': 'AAAA'}), isA<PushCode>());
    expect(parsePushEvent({'kind': 'opened'}), isA<PushOpened>());
    expect((parsePushEvent({'kind': 'voip', 'token': 'c0ffee'}) as PushVoipToken?)?.token, 'c0ffee');
    expect(parsePushEvent({'kind': 'voip'}), isNull);
    expect((parsePushEvent({'kind': 'call', 'call': 'ab'}) as PushCall?)?.call, 'ab');
    expect((parsePushEvent({'kind': 'call'}) as PushCall?)?.call, isNull);
    expect(parsePushEvent({'kind': 'callGone'}), isA<PushCallGone>());
    expect(parsePushEvent({'kind': 'token', 'token': 'ab'}), isNull);
    expect(parsePushEvent({'kind': 'other'}), isNull);
    expect(parsePushEvent({}), isNull);
  });

  test('the push state parses from the core, and is absent from an older one', () {
    final r = MailboxReply.fromJson({
      'type': 'mailbox',
      'enabled': true,
      'servers': ['https://sync.example.com/'],
      'trusted': [],
      'links': [],
      'push': {'platform': 'apns', 'gateway': 'https://sync.example.com/', 'state': 'on', 'boxes': 3, 'waiting': 1},
    });
    expect(r.push?.state, 'on');
    expect(r.push?.boxes, 3);
    expect(r.push?.waiting, 1);
    final old = MailboxReply.fromJson({'type': 'mailbox', 'enabled': true, 'servers': [], 'trusted': [], 'links': []});
    expect(old.push, isNull);
    expect(en.phoneMailboxNoWake, isNotEmpty);
  });
}

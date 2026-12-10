// SPDX-License-Identifier: AGPL-3.0-only
// One gate for every request to the core (T-13, T-14, D-164, docs/CHECKLIST.md "Suspend, resume, sleep"). Actions right
// after the phone app came back failed with `locked` because the wait for the core was added action by action and two
// were missed. Now the model's daemon is a `CoreGate`, and this test keeps it the only way to the core: every member of
// the gate goes through its wait (a new member of `XDaemon` does not compile there until it is routed); every command
// it names exists; a command waits unless it is on one of two short lists, pinned here so that adding one is a
// decision; the model's daemon is the gate however it connects; and no screen or state talks to a client of its own.

import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';

const _gate = 'lib/protocol/src/core_gate.dart';

/// Members of the gate that carry no request: the client's own facts and the connection's greeting.
const _noRequest = {'socketPath', 'sessionToken', 'hello'};

/// Every command name a request of the client sends.
Set<String> _commands() => {
      for (final f in Directory('lib/protocol/src').listSync().whereType<File>().where((f) => f.path.endsWith('.dart')))
        for (final m in RegExp(r"cmd\s*=>\s*'([a-z_]+)'").allMatches(f.readAsStringSync())) m.group(1)!,
    };

/// The members of `CoreGate` (name, body), from its source.
List<(String, String)> _gateMembers() {
  final src = File(_gate).readAsStringSync();
  final start = src.indexOf('final class CoreGate implements XDaemon');
  final end = src.indexOf('final class _WaitingDialog');
  final body = src.substring(start, end);
  final name = RegExp(r'^\s*(?:[\w<>?, ]+\s+)?(?:get |set )?(\w+)\s*(?:\(|=>|;)', multiLine: true);
  return [
    for (final chunk in body.split('@override').skip(1))
      (name.firstMatch(chunk.trimLeft())?.group(1) ?? chunk.trimLeft().split('\n').first, chunk),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('every member of the gate goes through its wait', () {
    final members = _gateMembers();
    expect(members.length, greaterThan(100), reason: 'the parse found the members');
    final bypass = [
      for (final (name, body) in members)
        if (!_noRequest.contains(name) && !body.contains('_run(') && !body.contains('_open(')) name,
    ];
    expect(bypass, isEmpty, reason: 'a member that calls `inner` directly skips the wait for the core');
  });

  test('every command the gate names is a command of the client', () {
    final known = _commands();
    expect(known, containsAll(['send', 'react', 'call_start', 'share_file', 'message_edit', 'message_delete']));
    final named = {
      for (final m in RegExp(r"_(?:run|open)\('([a-z_]+)'").allMatches(File(_gate).readAsStringSync())) m.group(1)!,
    };
    expect(named.difference(known), isEmpty, reason: 'a misspelt command would be classified as another one');
    expect(coreFreeCommands.difference(known), isEmpty);
    expect(coreNodeCommands.difference(known), isEmpty);
  });

  // A new command waits for the owner unless someone decides otherwise here: these are what the way in and the lock
  // need (the core's own `allowed_without_session` without the password commands) and the app's own subscription,
  // and what a calls-only session may do (`call_session_allows`, D-217).
  test('only the way in, the lock and a call\'s own steps go without the owner', () {
    expect(coreFreeCommands, {
      'status', 'init', 'unlock', 'lock', 'login', 'logout', 'pin_status', 'owner_challenge', 'owner_key_remove', //
      'call_session', 'subscribe', 'agent_watch', 'agent_terminal',
    });
    expect(coreNodeCommands, {'calls', 'call_servers', 'call_answer', 'call_ice', 'call_renegotiate', 'call_hangup'});
    for (final cmd in _commands().difference({...coreFreeCommands, ...coreNodeCommands})) {
      expect(coreNeedOf(cmd), CoreNeed.owner, reason: cmd);
    }
    expect(coreNeedOf('a_command_added_tomorrow'), CoreNeed.owner);
  });

  test('the model\'s daemon is the gate, from the start and after another socket', () async {
    final d = FakeDaemon();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false);
    expect(m.daemon, isA<CoreGate>());
    expect((m.daemon as CoreGate).inner, same(d));
    expect((m.daemon as CoreGate).door, same(m));
    await m.useSocket('/tmp/another.sock');
    expect(m.daemon, isA<CoreGate>());
    m.dispose();
  });

  test('no screen or state opens a daemon client of its own', () {
    final own = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') &&
            !f.path.startsWith('lib/protocol/') &&
            f.readAsStringSync().contains(RegExp(r'\bXControlClient\(')))
          f.path,
    ];
    // The two entry points hand the model a connector; the model puts the gate in front of what it connects
    expect(own..sort(), ['lib/main.dart', 'lib/phone/main_phone.dart']);
  });
}

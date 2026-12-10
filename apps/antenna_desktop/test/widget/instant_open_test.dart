// SPDX-License-Identifier: AGPL-3.0-only
// Opening the phone app from a message notification (D-164, MAILBOX §6.5; fake daemon and a fake iOS): the extension
// already committed the message to the history, so the chat list and the tapped chat show it as soon as the core is
// open again, while the mailbox read (the network) is still on its way.

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/mailbox.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

/// iOS's side: parked, the fake core answers `locked`, as the real one does.
final class _Park implements ParkHost {
  _Park(this.d);
  final FakeDaemon d;

  @override
  Future<int> park() async {
    d.state = DaemonState.locked;
    for (final s in d.dialogs.where((x) => x.request is SubscribeRequest)) {
      s.fail(const XControlException(XErrorCode.locked, 'the app is in the background'));
    }
    return 1;
  }

  @override
  Future<int> resume() async {
    d.state = DaemonState.unlocked;
    return 0;
  }
}

/// The tapped notification's thread stands for Emily's link.
const _emilyThread = '0123456789abcdef';

final class _Push implements PushHost, NotifyThreadHost {
  final _events = StreamController<PushEvent>.broadcast();

  @override
  Future<void> register() async {}

  @override
  Stream<PushEvent> get events => _events.stream;

  @override
  Future<String?> linkOfThread(String thread, List<String> links) async =>
      thread == _emilyThread && links.contains(emily.linkId) ? emily.linkId : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('opened from a notification: the stored message and its chat show before the slow mailbox read ends', () async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
      ..mailboxEnabled = true
      ..mailboxServers = [defaultMailboxServer];
    final push = _Push();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..mailboxOnByDefault = true;
    m
      ..attachPush(push)
      ..attachPark(_Park(d));
    await m.connect();
    await m.refreshMailbox();
    await pumpEventQueue();
    await m.parkNow();
    // Asleep, the extension read the mailbox and committed Emily's text to the history
    d.historyMap[emily.linkId] = [
      ...d.historyMap[emily.linkId]!,
      msg(900, false, 'Are you home yet?', fixedNow, unread: true),
    ];
    // The network is slow: the mailbox read takes its time
    final network = Completer<void>();
    d.mailboxFetchGate = network;
    push._events.add(const PushOpened(thread: _emilyThread));
    unawaited(m.resumeNow());
    await pumpEventQueue();
    expect(network.isCompleted, isFalse);
    expect(m.chatInfoOf(emily.linkId, ThreadKey.person)?.last?.text, 'Are you home yet?',
        reason: 'the chat list shows the message before the network answers');
    expect(m.takeOpenedChat(), emily.linkId, reason: 'the tapped notification opens its chat');
    await m.select(emily.linkId);
    expect(m.chatOf(emily.linkId).map((e) => e.text), contains('Are you home yet?'));
    expect(network.isCompleted, isFalse);
    network.complete();
    await pumpEventQueue();
    m.dispose();
  });

  test("a group's notification is found among the threads too: the group's ID is offered with the links", () async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    m.groups = [demoFamily()];
    expect(m.notifyLinks, containsAll([emily.linkId, demoGroupId(1)]),
        reason: 'the extension groups a group by its ID as a contact by the link (extension.rs thread_of_group)');
    m.dispose();
  });
}

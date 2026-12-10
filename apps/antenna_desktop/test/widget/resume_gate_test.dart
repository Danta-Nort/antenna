// SPDX-License-Identifier: AGPL-3.0-only
// Every action the person takes in the first second after the phone app comes back to the front (T-13, T-14, D-164):
// the core is still opening again (parked), or it came back locked for the owner's Face ID or PIN. Each action waits
// for the core in the daemon client's one gate and goes once the core is open; nothing meets the park's `locked`.
// One row per action, so a new action is one more row. What the way in needs (status, the PIN's state, unlock) never
// waits, or the app could not open the core at all.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/message_ops.dart';
import 'package:antenna_desktop/ui/chat/message_targets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

/// A core that refuses everything with `locked` until it is open, as the real one does while parked or locked, and
/// keeps what it refused.
class _Daemon extends FakeDaemon {
  _Daemon() : super(contacts: demoContacts(), history: demoHistory()) {
    sendsNeedUnlocked = true;
  }

  /// Every request that met `locked`, by command.
  final refused = <String>[];

  void _open(String cmd) {
    if (state == DaemonState.unlocked) return;
    refused.add(cmd);
    throw const XControlException(XErrorCode.locked, 'the app is in the background');
  }

  @override
  Future<Reply> call(XRequest request) async {
    _open(request.cmd);
    return switch (request) {
      CallServersRequest() => const CallServersReply(servers: [], policy: 'all'),
      CallStartRequest(:final contact, :final video) => CallReply(CallInfo(
          call: '0123456789abcdef0123456789abcdef',
          contact: contact,
          linkId: contact,
          outgoing: true,
          video: video,
          phase: CallPhase.calling,
          relayOnly: false,
          startedMs: 1)),
      CallIceRequest() || CallHangupRequest() => const DoneReply(DaemonState.unknown),
      CallsRequest() => const CallsReply([]),
      _ => await super.call(request),
    };
  }

  @override
  Future<SentReply> send(String contact, String text,
      {Duration wait = const Duration(seconds: 2),
      MessageAddress? address,
      String? approvalId,
      bool urgent = false,
      String? replyTo}) {
    _open('send');
    return super
        .send(contact, text, wait: wait, address: address, approvalId: approvalId, urgent: urgent, replyTo: replyTo);
  }

  @override
  Future<FileInfo> shareFile(String contact, String path,
      {String? name, String? approvalId, String? to, String? toAgent}) {
    _open('share_file');
    return super.shareFile(contact, path, name: name, approvalId: approvalId, to: to, toAgent: toAgent);
  }
}

/// iOS's side: a park locks the fake core; a resume waits for [opening] (the core taking its folder back), then
/// opens it, or leaves it locked for the owner when [parks] is 2.
final class _Park implements ParkHost {
  _Park(this.d);
  final _Daemon d;
  int parks = 1;
  Completer<void>? opening;

  @override
  Future<int> park() async {
    d.state = DaemonState.locked;
    for (final s in d.dialogs.where((x) => x.request is SubscribeRequest)) {
      s.fail(const XControlException(XErrorCode.locked, 'the app is in the background'));
    }
    return parks;
  }

  @override
  Future<int> resume() async {
    final o = opening;
    opening = null;
    if (o != null) await o.future;
    if (parks == 1) d.state = DaemonState.unlocked;
    return 0;
  }
}

final class _Peer implements CallPeer {
  @override
  Stream<CallCandidate?> get candidates => const Stream.empty();
  @override
  Stream<CallPathState> get pathStates => const Stream.empty();
  @override
  Future<String> offer() async => 'v=0 offer';
  @override
  Future<String> answer(String offerSdp) async => 'v=0 answer';
  @override
  Future<void> accept(String answerSdp) async {}
  @override
  Future<void> addCandidate(CallCandidate c) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> setCamera(bool on) async {}
  @override
  Future<bool?> flipCamera() async => null;
  @override
  Future<void> setSpeaker(bool on) async {}
  @override
  Future<void> close() async {}
}

final class _Engine implements CallEngine {
  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) async =>
      _Peer();
}

/// What a row needs: the model, its core, the chat on screen, a file to send.
typedef _Ctx = ({AppModel m, _Daemon d, String linkId, String file});

/// The person's own last message in the chat on screen (what they react to, edit or delete).
MessageTarget _mine(_Ctx c) =>
    targetOfEntry(c.m, c.linkId, c.m.chatOf(c.linkId).lastWhere((e) => e.outgoing && e.id.isNotEmpty));

/// Every action the person can take right after the app comes back: (name, the action, what shows it went).
final List<(String, Future<void> Function(_Ctx), void Function(_Ctx))> _actions = [
  (
    'send a text',
    (c) async => expect(await c.m.send('on my way'), isNotNull),
    (c) => expect(c.d.calls.where((x) => x == 'send'), hasLength(1)),
  ),
  (
    'react',
    (c) => c.m.react(c.linkId, _mine(c).id, '👍'),
    (c) => expect(c.d.reactRequests, hasLength(1)),
  ),
  (
    'start a call',
    (c) async {
      await c.m.startCall(c.linkId, video: false);
      expect(c.m.activeCall?.over, isFalse, reason: 'the call rings, it did not end');
    },
    (c) => expect(c.m.activeCall?.id, isNotNull),
  ),
  (
    'send a file',
    (c) async {
      c.m.stageAttachment(c.linkId, StagedFile(c.file));
      expect(await c.m.sendStaged(c.linkId), isTrue);
    },
    (c) => expect(c.d.shared, [c.file]),
  ),
  (
    'send a voice message',
    (c) => c.m.sendVoice(c.linkId, c.file, durationMs: 4200, waveform: const [1, 2, 3]),
    (c) {
      expect(c.d.shared, [c.file]);
      expect(c.m.outgoing.values.where((o) => o.error != null), isEmpty);
    },
  ),
  (
    'edit a message',
    (c) => c.m.editMessage(_mine(c), 'Will do. Asked him again.'),
    (c) => expect(c.d.messageActionRequests.single, isA<MessageEditRequest>()),
  ),
  (
    'delete a message',
    (c) => c.m.deleteMessages([_mine(c)], everyone: true),
    (c) => expect(c.d.messageActionRequests.single, isA<MessageDeleteRequest>()),
  ),
];

Future<(AppModel, _Park)> _phone(_Daemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..callEngine = _Engine()
    ..callEndLinger = Duration.zero
    ..callReportLinger = Duration.zero;
  final park = _Park(d);
  m.attachPark(park);
  await m.connect();
  await pumpEventQueue();
  return (m, park);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('resume-gate-'));
  tearDown(() => dir.deleteSync(recursive: true));

  for (final (how, parks) in [('opens again by itself', 1), ('comes back locked for the owner', 2)]) {
    group('the core $how:', () {
      for (final (name, act, went) in _actions) {
        test('$name in the first second after the app comes back waits for the core and goes', () async {
          final d = _Daemon();
          final (m, park) = await _phone(d);
          final file = File('${dir.path}/notes.txt')..writeAsStringSync('the draft contract');
          final c = (m: m, d: d, linkId: m.selected!.linkId, file: file.path);
          await m.parkNow();
          expect(m.parked, isTrue);
          // The app comes back to the front: the core is still opening
          park.parks = parks;
          final opening = park.opening = Completer<void>();
          final back = m.resumeNow();
          await pumpEventQueue();
          final done = act(c);
          await pumpEventQueue();
          expect(d.refused, isEmpty, reason: 'nothing goes to a core that is not open');
          opening.complete();
          await back;
          if (parks == 2) {
            expect(m.phase, Phase.locked);
            expect(await m.unlock(d.password), isNull);
          }
          await done.timeout(const Duration(seconds: 5));
          went(c);
          expect(d.refused, isEmpty, reason: "the person never sees the park's `locked`");
          expect(m.phase, Phase.unlocked);
          m.dispose();
        });
      }
    });
  }

  // The negative side: what the way in needs answers at once while the core is closed, or the app could never open
  // it (the gate would wait for itself).
  test('status, the PIN\'s state and unlock answer at once while the core is parked or opening', () async {
    final d = _Daemon();
    final (m, park) = await _phone(d);
    await m.parkNow();
    final opening = park.opening = Completer<void>();
    final back = m.resumeNow();
    await pumpEventQueue();
    const once = Duration(seconds: 1);
    expect((await m.daemon.status().timeout(once)).state, DaemonState.locked);
    await m.daemon.pinStatus().timeout(once);
    await expectLater(m.daemon.unlock('not the password').timeout(once),
        throwsA(isA<XControlException>().having((e) => e.code, 'code', XErrorCode.wrongPassword)));
    expect(d.refused, isEmpty);
    opening.complete();
    await back;
    m.dispose();
  });

  // A dialog (pairing, a turn with an agent) waits the same way: it opens once the core is open, with what the owner
  // typed meanwhile, and its events and result are the opened dialog's.
  test('a dialog opened while the core is opening starts once it is open, with the input given meanwhile', () async {
    final d = _Daemon();
    final (m, park) = await _phone(d);
    await m.parkNow();
    final opening = park.opening = Completer<void>();
    final back = m.resumeNow();
    await pumpEventQueue();
    final opened = d.dialogs.length;
    final dialog = m.daemon.open(const JoinRequest(link: 'x://pair#example', trust: 2, password: 'p'));
    dialog.input(const SasCodeInput('1234'));
    await pumpEventQueue();
    expect(d.dialogs, hasLength(opened), reason: 'nothing opens on a parked core');
    opening.complete();
    await back;
    await pumpEventQueue();
    final inner = d.dialogs.last;
    expect(inner.request, isA<JoinRequest>());
    expect(inner.inputs.single, isA<SasCodeInput>());
    final events = <XEvent>[];
    dialog.events.listen(events.add);
    inner
      ..emit(const SasEvent(code: '123456'))
      ..finish(const DoneReply(DaemonState.unlocked));
    expect(await dialog.result.timeout(const Duration(seconds: 5)), isA<DoneReply>());
    await pumpEventQueue();
    expect(events.single, isA<SasEvent>());
    m.dispose();
  });

  // A wait has a bound: a core that never opens fails the action with `locked` (the chat shows it failed, with its
  // Retry) instead of leaving it waiting for ever; a model that goes away ends its waits at once.
  test('an action waits no longer than the bound, then fails with locked; a model going away ends the wait', () async {
    final d = _Daemon();
    final (m, park) = await _phone(d);
    m.coreOpenWait = const Duration(milliseconds: 200);
    await m.parkNow();
    final locked = throwsA(isA<XControlException>().having((e) => e.code, 'code', XErrorCode.locked));
    await expectLater(m.daemon.react(m.selected!.linkId, 'x', '👍').timeout(const Duration(seconds: 5)), locked);
    expect(d.refused, isEmpty, reason: 'it never reached the closed core');
    m.coreOpenWait = const Duration(hours: 1);
    final waiting = m.daemon.contacts();
    await pumpEventQueue();
    m.dispose();
    await expectLater(waiting.timeout(const Duration(seconds: 5)), locked);
    expect(park.opening, isNull, reason: 'nothing resumed the core');
  });
}

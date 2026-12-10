// SPDX-License-Identifier: AGPL-3.0-only
// Group calls on the phone (D-210), on the fake daemon with a fake SFU connection: the header's call buttons start one
// and the screen shows the tiles and the 1:1 call's controls row; every participant's frame key goes into the cryptor
// at the epoch's index before anything is published, and without this device's own key nothing is (fail closed);
// a member's start rings with Decline and Join; a running call shows its bar in the chat; a new epoch rekeys; End
// leaves; no server and a full call say so.

import 'dart:async';
import 'dart:typed_data';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/group_call.dart';
import 'package:antenna_desktop/state/group_call_keys.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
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

final class _Media implements GroupCallMedia {
  final Map<(String, int), Uint8List> keys = {};
  final List<int> senderIndices = [];
  final List<String> log = [];
  bool published = false;
  bool closed = false;

  @override
  Future<void> setKey(String participantId, int keyIndex, Uint8List key) async {
    keys[(participantId, keyIndex)] = Uint8List.fromList(key);
    log.add('key $participantId $keyIndex');
  }

  @override
  Future<void> setSenderKeyIndex(int keyIndex) async {
    senderIndices.add(keyIndex);
    log.add('send $keyIndex');
  }

  @override
  Future<void> publish({required bool video}) async {
    published = true;
    log.add('publish');
  }

  @override
  Map<String, bool> get remote => const {};
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<void> setMuted(bool muted) async => log.add('muted $muted');
  @override
  Future<void> setCamera(bool on) async => log.add('camera $on');
  @override
  Future<void> setSpeaker(bool on) async => log.add('speaker $on');
  @override
  Future<void> flipCamera() async {}
  @override
  Future<void> close() async => closed = true;
}

final class _Engine implements GroupCallEngine {
  final List<GroupCallConnect> connects = [];
  _Media? media;
  @override
  Future<GroupCallMedia> connect(GroupCallConnect c) async {
    connects.add(c);
    return media = _Media();
  }
}

/// The core's keys: a key names its epoch, leaf and context; [refuse] stands for a core that gives none.
final class _Keys {
  bool refuse = false;
  final List<(String, int, int, int)> asked = [];
  Uint8List? call(String group, {required int epoch, required int index, required int ctx}) {
    asked.add((group, epoch, index, ctx));
    if (refuse) return null;
    return Uint8List(16)..[0] = epoch..[1] = index..[2] = ctx % 256;
  }
}

/// The system's part outside the app (Android's ongoing notification and service).
final class _System implements GroupCallSystem {
  final List<String> log = [];
  void Function(String callId)? end;
  @override
  void listenGroupCall(void Function(String callId) onEnd) => end = onEnd;
  @override
  Future<void> groupCallOngoing(String callId, String groupName, {required bool video}) async =>
      log.add('ongoing $callId $groupName ${video ? 'video' : 'voice'}');
  @override
  Future<void> groupCallEnded(String callId) async => log.add('ended $callId');
}

typedef _World = ({FakeDaemon d, AppModel m, _Engine engine, _Keys keys});

Future<_World> _open(WidgetTester t, {bool chat = true, bool sfu = true, String builtIn = ''}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  d.groupList.add(demoFamily());
  if (!sfu) d.groupCallSfu = null;
  final engine = _Engine();
  final keys = _Keys();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..groupCallEngine = engine
    ..groupCallKeySource = keys.call
    ..builtInGroupCallSfu = builtIn;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  if (chat) {
    await t.tap(find.byKey(Key('group-${demoFamily().name}')));
    await t.pumpAndSettle();
  }
  return (d: d, m: m, engine: engine, keys: keys);
}

Finder _key(String k) => find.byKey(Key(k));
final _gid = demoGroupId(1);

GroupCallInfo _call(List<GroupCallParticipant> ps, {String startedBy = '', bool video = false}) => GroupCallInfo(
    groupId: _gid,
    callId: 'c0' * 16,
    room: 'c0' * 16,
    running: ps.isNotEmpty,
    startedBy: startedBy,
    video: video,
    sfu: 'wss://sfu.example.com',
    participants: ps);

/// The demo family at [epoch] with [members].
GroupInfo _family(int epoch, List<GroupMember> members) => GroupInfo(
    groupId: _gid, name: demoFamily().name, status: GroupStatus.member, epoch: epoch, members: members);

GroupCallParticipant _alice({int ctx = 41}) =>
    GroupCallParticipant(memberId: demoMember(1), sid: '00000000000000a1', ctx: ctx, contact: 'alice', index: 1);

void main() {
  testWidgets('the header starts a call: keys first, then publishing; the screen, mute, End', (t) async {
    final w = await _open(t);
    expect(_key('group-call-voice'), findsOneWidget);
    expect(_key('group-call-video'), findsOneWidget);
    await t.tap(_key('group-call-voice'));
    await t.pumpAndSettle();

    expect(w.d.groupCallRequests.single, isA<GroupCallStartRequest>());
    final c = w.engine.connects.single;
    expect(c.identity, w.d.groupCallIdentity);
    expect(c.token, 'header.claims.signature');
    final media = w.engine.media!;
    // Own key at the epoch's index (demoFamily is at epoch 3), the sender switched to it, and only then published
    expect(media.keys.keys, contains((w.d.groupCallIdentity, keyIndexOf(3))));
    expect(media.log.indexOf('send 3'), lessThan(media.log.indexOf('publish')));
    expect(media.log.indexOf('key ${w.d.groupCallIdentity} 3'), lessThan(media.log.indexOf('publish')));
    expect(w.keys.asked.single, (_gid, 3, w.d.groupCallIndex, w.d.groupCallCtx));
    expect(w.m.groupCall!.stage, GroupCallStage.live);

    expect(_key('group-call-screen'), findsOneWidget);
    expect(t.widget<Text>(_key('group-call-title')).data, 'Family');
    expect(find.text(en.groupCallWaiting), findsOneWidget);
    expect(_key('group-call-tile-${w.d.groupCallIdentity}'), findsOneWidget);
    for (final k in ['mute', 'camera', 'speaker', 'end']) {
      expect(_key('group-call-$k'), findsOneWidget, reason: k);
    }

    // Alice joins: her key goes in at the same index, and her tile appears
    w.m.handleEvent(GroupEvent(
        groupId: _gid,
        change: 'call',
        call: _call([w.m.groupCall!.info.participants.first, _alice()]),
        callStep: GroupCallStep(step: 'join', memberId: demoMember(1), contact: 'alice')));
    await t.pumpAndSettle();
    expect(media.keys[('00000000000000a1', 3)]!.sublist(0, 3), [3, 1, 41]);
    expect(_key('group-call-tile-00000000000000a1'), findsOneWidget);
    expect(find.text('alice'), findsWidgets);

    await t.tap(_key('group-call-mute'));
    await t.pump();
    expect(media.log, contains('muted true'));

    await t.tap(_key('group-call-end'));
    await t.pumpAndSettle();
    expect(w.d.groupCallRequests.last, isA<GroupCallLeaveRequest>());
    expect(media.closed, isTrue);
    expect(find.text(en.callEnded), findsOneWidget);
    await t.tap(_key('group-call-close'));
    await t.pumpAndSettle();
    expect(_key('group-call-screen'), findsNothing);
  });

  testWidgets('on Android the call is held outside the app from joining to leaving; the notification\'s End leaves',
      (t) async {
    final w = await _open(t);
    final system = _System();
    w.m.attachGroupCallSystem(system);
    await t.tap(_key('group-call-video'));
    await t.pumpAndSettle();
    final id = w.m.groupCall!.callId;
    expect(system.log, ['ongoing $id Family video'], reason: 'started before the media, while the app is in front');
    expect(w.engine.media!.published, isTrue);

    // End on the notification: this device leaves the call, the daemon is told, and the notification goes
    system.end!(id);
    await t.pumpAndSettle();
    expect(w.m.groupCall!.stage, GroupCallStage.ended);
    expect(w.d.groupCallRequests.last, isA<GroupCallLeaveRequest>());
    expect(w.engine.media!.closed, isTrue);
    expect(system.log, ['ongoing $id Family video', 'ended $id']);

    // Another call's End does nothing to this one
    await t.tap(_key('group-call-close'));
    await t.pumpAndSettle();
    await t.tap(_key('group-call-voice'));
    await t.pumpAndSettle();
    system.end!('ff' * 16);
    await t.pumpAndSettle();
    expect(w.m.groupCall!.stage, GroupCallStage.live);
    await t.tap(_key('group-call-end'));
    await t.pumpAndSettle();
    expect(system.log.last, 'ended ${w.m.groupCall!.callId}');
  });

  testWidgets('fail closed: without its own frame key the device publishes nothing and leaves', (t) async {
    final w = await _open(t);
    w.keys.refuse = true;
    await t.tap(_key('group-call-video'));
    await t.pumpAndSettle();
    final media = w.engine.media!;
    expect(media.published, isFalse, reason: 'nothing may leave without a key');
    expect(media.closed, isTrue);
    expect(w.d.groupCallRequests.last, isA<GroupCallLeaveRequest>());
    expect(w.m.groupCall!.end, GroupCallEnd.notSecured);
    expect(find.text(en.groupCallEndNotSecured), findsOneWidget);
  });

  testWidgets('a new epoch rekeys every participant at its index and switches the sender', (t) async {
    final w = await _open(t);
    await t.tap(_key('group-call-voice'));
    await t.pumpAndSettle();
    final media = w.engine.media!;
    final own = w.m.groupCall!.info;
    w.d.groupCallMap[_gid] = GroupCallInfo(
        groupId: _gid,
        callId: own.callId,
        room: own.room,
        running: true,
        sfu: own.sfu,
        participants: [...own.participants, _alice()]);
    // Alice's leaf was updated: the same members at epoch 4
    w.d.groupList[0] = _family(4, demoFamily().members);
    w.m.handleEvent(GroupEvent(groupId: _gid, change: 'epoch', epoch: 4));
    await t.pumpAndSettle();
    expect(media.senderIndices.last, 4);
    expect(media.keys[(w.d.groupCallIdentity, 4)]!.first, 4);
    expect(media.keys[('00000000000000a1', 4)]!.first, 4);
    // The previous epoch is kept for decryption for 2 s, then overwritten
    final before = media.keys[(w.d.groupCallIdentity, 3)]!;
    expect(before.sublist(0, 3), [3, w.d.groupCallIndex, w.d.groupCallCtx]);
    await t.pump(const Duration(seconds: 3));
    expect(media.keys[(w.d.groupCallIdentity, 3)], isNot(equals(before)));
  });

  // A member removed with an epoch still holds the previous epoch's keys (GROUP-CALLS-READY §3 rule 3, §5)
  Future<void> removalCase(WidgetTester t, {required bool listed}) async {
    final w = await _open(t);
    await t.tap(_key('group-call-voice'));
    await t.pumpAndSettle();
    final media = w.engine.media!;
    final own = (w.d.groupCallIdentity, keyIndexOf(3));
    final before = media.keys[own]!;
    expect(before.sublist(0, 3), [3, w.d.groupCallIndex, w.d.groupCallCtx]);
    // The third member is removed: epoch 4 lists only the other two. Unlisted: the list still says epoch 3.
    if (listed) w.d.groupList[0] = _family(4, demoFamily().members.take(2).toList());
    w.m.handleEvent(GroupEvent(groupId: _gid, change: 'epoch', epoch: 4));
    await t.pump();
    await t.pump();
    expect(media.senderIndices.last, 4);
    expect(media.keys[(w.d.groupCallIdentity, 4)]!.first, 4);
    // A frame sealed under epoch 3 finds no key at once, not after 2 s
    expect(media.keys[own], isNot(equals(before)), reason: 'the previous epoch is gone without waiting');
  }

  testWidgets('a member removed with a new epoch: frames under the previous epoch are refused at once', (t) async {
    await removalCase(t, listed: true);
  });

  testWidgets('a member list older than the new epoch counts as a removal (fail closed)', (t) async {
    await removalCase(t, listed: false);
  });

  testWidgets('a member starts: the phone rings; Join joins, Decline only stops the ring', (t) async {
    final w = await _open(t, chat: false);
    final started = _call([_alice()], startedBy: demoMember(1));
    w.d.groupCallMap[_gid] = started;
    w.m.handleEvent(GroupEvent(
        groupId: _gid,
        change: 'call',
        call: started,
        callStep: GroupCallStep(step: 'start', memberId: demoMember(1), contact: 'alice')));
    await t.pumpAndSettle();
    expect(_key('group-call-ring'), findsOneWidget);
    expect(find.text(en.groupCallRinging('alice')), findsOneWidget);
    await t.tap(_key('group-call-decline'));
    await t.pumpAndSettle();
    expect(_key('group-call-ring'), findsNothing);
    expect(w.d.groupCallRequests, isEmpty, reason: 'declining tells nobody');

    w.m.handleEvent(GroupEvent(
        groupId: _gid,
        change: 'call',
        call: started,
        callStep: GroupCallStep(step: 'start', memberId: demoMember(1), contact: 'alice')));
    await t.pumpAndSettle();
    await t.tap(_key('group-call-join'));
    await t.pumpAndSettle();
    expect(w.d.groupCallRequests.single, isA<GroupCallJoinRequest>());
    expect(w.engine.media!.published, isTrue);
    expect(_key('group-call-screen'), findsOneWidget);
  });

  testWidgets('a running call shows its bar in the chat; Join joins', (t) async {
    final w = await _open(t, chat: false);
    w.d.groupCallMap[_gid] = _call([_alice()], startedBy: demoMember(1));
    await t.tap(find.byKey(Key('group-${demoFamily().name}')));
    await t.pumpAndSettle();
    expect(_key('group-call-bar'), findsOneWidget);
    expect(find.text(en.groupCallRunning), findsOneWidget);
    await t.tap(_key('group-call-bar-join'));
    await t.pumpAndSettle();
    expect(w.d.groupCallRequests.single, isA<GroupCallJoinRequest>());
    expect(_key('group-call-bar'), findsNothing);
  });

  testWidgets('no server, or a full call: the screen says so and nothing connects', (t) async {
    final w = await _open(t);
    w.d.groupCallSfu = null;
    await t.tap(_key('group-call-voice'));
    await t.pumpAndSettle();
    expect(find.text(en.groupCallEndNoServer), findsOneWidget);
    expect(w.engine.connects, isEmpty);
    await t.tap(_key('group-call-close'));
    await t.pumpAndSettle();

    w.d.groupCallSfu = 'wss://sfu.example.com';
    w.d.groupCallMap[_gid] = _call([
      for (var i = 1; i <= 4; i++)
        GroupCallParticipant(memberId: demoMember(i), sid: '000000000000000$i', ctx: i, index: i),
    ]);
    await w.m.joinGroupCall(_gid, 'c0' * 16);
    await t.pumpAndSettle();
    expect(find.text(en.groupCallEndFull), findsOneWidget);
    expect(w.engine.connects, isEmpty);
  });

  testWidgets('without a core in this process there are no call buttons (the computer, D-203)', (t) async {
    final w = await _open(t, chat: false);
    w.m.groupCallKeySource = null;
    await t.tap(find.byKey(Key('group-${demoFamily().name}')));
    await t.pumpAndSettle();
    expect(_key('group-call-voice'), findsNothing);
    expect(_key('group-call-video'), findsNothing);
  });

  testWidgets('no server for group calls on this node: no buttons, no bar, a member\'s start rings nothing', (t) async {
    final w = await _open(t, chat: false, sfu: false);
    expect(w.m.groupCallSfuReady, isFalse);
    final started = _call([_alice()], startedBy: demoMember(1));
    w.d.groupCallMap[_gid] = started;
    await t.tap(find.byKey(Key('group-${demoFamily().name}')));
    await t.pumpAndSettle();
    expect(_key('group-call-voice'), findsNothing);
    expect(_key('group-call-video'), findsNothing);
    expect(_key('group-call-bar'), findsNothing);
    w.m.handleEvent(GroupEvent(
        groupId: _gid,
        change: 'call',
        call: started,
        callStep: GroupCallStep(step: 'start', memberId: demoMember(1), contact: 'alice')));
    await t.pumpAndSettle();
    expect(_key('group-call-ring'), findsNothing);
    expect(w.m.groupCallRinging, isNull);
    expect(w.d.groupCallRequests, isEmpty);
  });

  testWidgets('a private build\'s server is set on the node once, and then the buttons show', (t) async {
    final w = await _open(t, sfu: false, builtIn: 'wss://sfu.example.org|APIfamily|${'s' * 40}');
    final set = w.d.groupCallRequests.whereType<GroupCallSfuRequest>().single;
    expect((set.url, set.key), ('wss://sfu.example.org', 'APIfamily'));
    expect(w.m.groupCallSfuReady, isTrue);
    expect(_key('group-call-voice'), findsOneWidget);
    // Already set: not again
    await w.m.refreshGroupCallSfu();
    expect(w.d.groupCallRequests.whereType<GroupCallSfuRequest>(), hasLength(1));
  });
}

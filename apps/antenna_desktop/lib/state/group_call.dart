// SPDX-License-Identifier: AGPL-3.0-only
// Group calls on the phone (D-210, PROTOCOL §28.11, CONTROL §40; experimental). The daemon carries the call inside the
// group (start, join, leave) and mints this device's SFU token; this state connects to the SFU through a
// [GroupCallEngine] (the host's flutter_webrtc, a fake in tests), keys the frame cryptor with [GroupCallKeyring] and
// keeps what the group call screen shows. Fail closed: nothing is published before this device's own frame key is in
// the cryptor; without it the device leaves the call again and says why.
//
// The window on a computer gets no group calls: its keys would have to leave the core's process (D-203).

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'group_call_keys.dart';

/// What [GroupCallEngine.connect] needs: the SFU, this join's token and identity, the relays.
final class GroupCallConnect {
  const GroupCallConnect(
      {required this.sfu, required this.token, required this.identity, required this.iceServers, required this.video});
  final String sfu;
  final String token;
  final String identity;
  final List<IceServer> iceServers;
  final bool video;
}

/// A group call's part outside the app (Android: the ongoing call notification with End, and the service that keeps
/// the microphone and the camera while the app is in the background, as for a 1:1 call); `null` where the system needs
/// none (the iPhone keeps a call's audio through its background audio mode).
abstract interface class GroupCallSystem {
  /// [onEnd] runs when the person ends the call outside the app (the notification's End).
  void listenGroupCall(void Function(String callId) onEnd);

  /// This device is in the group call [callId] of [groupName] from now on.
  Future<void> groupCallOngoing(String callId, String groupName, {required bool video});

  /// This device is no longer in it.
  Future<void> groupCallEnded(String callId);
}

/// The group call's media at the SFU: the signalling connection, the two peer connections and the frame cryptors.
abstract interface class GroupCallMedia implements FrameKeySink {
  /// Starts sending the microphone (and the camera): only once this device's own key is in the cryptor at the index
  /// it sends with; the host refuses otherwise ([GroupCallNotSecured]).
  Future<void> publish({required bool video});

  /// The SFU identities whose media arrives, with whether their video does; changes come on [changes].
  Map<String, bool> get remote;
  Stream<void> get changes;

  Future<void> setMuted(bool muted);
  Future<void> setCamera(bool on);
  Future<void> setSpeaker(bool on);
  Future<void> flipCamera();
  Future<void> close();
}

/// The app's WebRTC for group calls; `null` where there are none (the computer's window, Linux, tests without one).
abstract interface class GroupCallEngine {
  /// Connects to the SFU and makes the peer connections; nothing is published yet.
  Future<GroupCallMedia> connect(GroupCallConnect c);
}

/// A track would have gone out without its frame key: refused, nothing sent.
final class GroupCallNotSecured implements Exception {
  const GroupCallNotSecured();
}

/// Where this device's group call stands.
enum GroupCallStage { connecting, live, ended }

/// Why a group call ended for this device (the screen's words come from these).
enum GroupCallEnd { left, failed, noServer, full, notSecured, removed }

/// The group call this device is in.
final class GroupCallSession {
  GroupCallSession({required this.groupId, required this.info, required this.video});

  final String groupId;
  GroupCallInfo info;
  bool video;
  GroupCallStage stage = GroupCallStage.connecting;
  GroupCallEnd? end;
  bool muted = false;
  bool cameraOn = false;
  bool speakerOn = true;
  String? identity;
  GroupCallMedia? media;
  GroupCallKeyring? keyring;
  int? epoch;

  /// The group's members (their member ids) at [epoch]: one gone at the next epoch is a removal, whose previous keys
  /// go at once (GROUP-CALLS-READY §3 rule 3). `null`: not known, which counts as a removal.
  Set<String>? members;

  String get callId => info.callId;

  /// The others in the call, as the daemon lists them.
  List<GroupCallParticipant> get others => [for (final p in info.participants) if (!p.you) p];
}

mixin GroupCallMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();
  GroupInfo? groupById(String id);
  Future<void> refreshGroups();

  /// The host's WebRTC for group calls; `null`: none here.
  GroupCallEngine? groupCallEngine;

  /// A participant's frame key from the core in this process (`EmbeddedCore.groupCallKey`); `null`: no core here
  /// (the computer's window), so no group calls (D-203).
  Uint8List? Function(String group, {required int epoch, required int index, required int ctx})? groupCallKeySource;

  /// The system's part of a group call outside the app ([attachGroupCallSystem]); `null`: none here.
  GroupCallSystem? groupCallSystem;

  /// The person ends the group call from outside the app (the notification's End): this device leaves it.
  void attachGroupCallSystem(GroupCallSystem system) {
    groupCallSystem = system;
    system.listenGroupCall((callId) {
      final s = groupCall;
      if (s != null && s.callId == callId && s.stage != GroupCallStage.ended) unawaited(_end(s, GroupCallEnd.left));
    });
  }

  /// This node has an SFU for group calls (the daemon says so, `group_call_sfu`); read at start and after one is set.
  bool groupCallSfuReady = false;

  /// A private build's SFU (D-210): `<wss url>|<api key>|<api secret>` from `ANTENNA_GROUP_CALL_SFU`, passed with
  /// `--dart-define-from-file` (ios/archive.sh), set on the node once after unlock like the built-in relay. Empty in
  /// other builds: no group calls there until a server is set.
  String builtInGroupCallSfu = const String.fromEnvironment('ANTENNA_GROUP_CALL_SFU');

  /// Group calls are possible on this device: WebRTC and the core in this process, and an SFU set on the node.
  /// Without all three nothing of group calls shows (unreleased is invisible): no buttons, no bar, no ring.
  bool get groupCallsAvailable => groupCallEngine != null && groupCallKeySource != null && groupCallSfuReady;

  /// Asks the node whether it has an SFU (setting the build's own first, when it has one and the node has none).
  Future<void> refreshGroupCallSfu() async {
    if (groupCallEngine == null || groupCallKeySource == null) return;
    var ready = false;
    try {
      ready = await daemon.groupCallSfuSet();
      final parts = builtInGroupCallSfu.split('|');
      if (!ready && parts.length == 3) {
        ready = await daemon.groupCallSfu(url: parts[0], key: parts[1], secret: parts[2]);
      }
    } on XControlException {
      // A daemon before group calls: none here
    } on Object catch (e) {
      debugPrint('group call: the server was not read: ${e.runtimeType}');
    }
    if (ready != groupCallSfuReady) {
      groupCallSfuReady = ready;
      safeNotify();
    }
  }

  /// The running call of each group this device knows of (for the chat's banner), by group ID.
  final Map<String, GroupCallInfo> runningGroupCalls = {};

  /// The call this device is in or was in last (until the screen is closed).
  GroupCallSession? groupCall;

  /// A member's start that rings this device: (group, call). Cleared when answered, declined or over.
  GroupCallInfo? groupCallRinging;

  /// The `group` event `call`, `epoch` or `left` (the others are the groups' own).
  void onGroupCallEvent(GroupEvent e) {
    switch (e.change) {
      case 'call':
        final c = e.call;
        if (c == null) return;
        if (c.running) {
          runningGroupCalls[e.groupId] = c;
        } else if (runningGroupCalls[e.groupId]?.callId == c.callId) {
          runningGroupCalls.remove(e.groupId);
        }
        final s = groupCall;
        if (s != null && s.callId == c.callId && s.stage != GroupCallStage.ended) {
          s.info = c;
          unawaited(_rekey(s));
        }
        final step = e.callStep;
        // Rings only where this device can take part; elsewhere nothing shows (no server here, D-210)
        if (step != null && step.step == 'start' && !step.you && groupCallsAvailable && _idle) {
          groupCallRinging = c;
        }
        if (groupCallRinging?.callId == c.callId && (!c.running || c.includesYou)) groupCallRinging = null;
        safeNotify();
      case 'epoch':
        final s = groupCall;
        if (s != null && s.groupId == e.groupId && s.stage != GroupCallStage.ended && e.epoch != null) {
          unawaited(_newEpoch(s, e.epoch!));
        }
      case 'left':
        final s = groupCall;
        if (s != null && s.groupId == e.groupId && s.stage != GroupCallStage.ended) {
          unawaited(_end(s, GroupCallEnd.removed, tellDaemon: false));
        }
        runningGroupCalls.remove(e.groupId);
    }
  }

  bool get _idle => groupCall == null || groupCall!.stage == GroupCallStage.ended;

  /// Reads the group's running call (the chat opened, or after a restart).
  Future<void> refreshGroupCalls(String groupId) async {
    try {
      final calls = await daemon.groupCalls(groupId);
      final running = calls.where((c) => c.running).toList();
      if (running.isEmpty) {
        runningGroupCalls.remove(groupId);
      } else {
        runningGroupCalls[groupId] = running.first;
      }
      safeNotify();
    } on XControlException {
      // A daemon before group calls, or the group is gone
    }
  }

  /// Starts a call of the group.
  Future<void> startGroupCall(String groupId, {required bool video}) =>
      _enter(groupId, video, () => daemon.groupCallStart(groupId, video: video));

  /// Joins the group's running call (the banner, or the ring).
  Future<void> joinGroupCall(String groupId, String callId, {bool video = false}) {
    if (groupCallRinging?.callId == callId) groupCallRinging = null;
    return _enter(groupId, video, () => daemon.groupCallJoin(groupId, callId));
  }

  /// Not now: the ring stops on this device only.
  void declineGroupCall() {
    groupCallRinging = null;
    safeNotify();
  }

  /// Leaves the call.
  Future<void> leaveGroupCall() async {
    final s = groupCall;
    if (s == null || s.stage == GroupCallStage.ended) return;
    await _end(s, GroupCallEnd.left);
  }

  /// The ended call's screen is closed.
  void dismissGroupCall() {
    if (groupCall?.stage == GroupCallStage.ended) {
      groupCall = null;
      safeNotify();
    }
  }

  Future<void> toggleGroupMute() async {
    final s = groupCall;
    if (s?.media == null) return;
    s!.muted = !s.muted;
    await s.media!.setMuted(s.muted);
    safeNotify();
  }

  Future<void> toggleGroupCamera() async {
    final s = groupCall;
    if (s?.media == null) return;
    s!.cameraOn = !s.cameraOn;
    await s.media!.setCamera(s.cameraOn);
    safeNotify();
  }

  Future<void> toggleGroupSpeaker() async {
    final s = groupCall;
    if (s?.media == null) return;
    s!.speakerOn = !s.speakerOn;
    await s.media!.setSpeaker(s.speakerOn);
    safeNotify();
  }

  Future<void> flipGroupCamera() async => groupCall?.media?.flipCamera();

  Future<void> _enter(String groupId, bool video, Future<GroupCallJoinedReply> Function() ask) async {
    final engine = groupCallEngine;
    final keys = groupCallKeySource;
    if (engine == null || keys == null || !_idle) return;
    final GroupCallJoinedReply j;
    final pending = GroupCallSession(
        groupId: groupId,
        info: GroupCallInfo(groupId: groupId, callId: '', room: '', running: false),
        video: video);
    groupCall = pending;
    safeNotify();
    try {
      j = await ask();
    } on XControlException catch (e) {
      pending
        ..stage = GroupCallStage.ended
        ..end = switch (e.code) {
          XErrorCode.unavailable => GroupCallEnd.noServer,
          XErrorCode.busy => GroupCallEnd.full,
          _ => GroupCallEnd.failed,
        };
      safeNotify();
      // The node's server may have been removed meanwhile: read it again, so the buttons go if it is gone
      if (e.code == XErrorCode.unavailable) unawaited(refreshGroupCallSfu());
      return;
    }
    final s = pending
      ..info = j.call
      ..identity = j.identity
      ..cameraOn = video;
    runningGroupCalls[groupId] = j.call;
    safeNotify();
    // Outside the app from the start, while the app is in front: Android lets only a service started then keep the
    // microphone and the camera once the person leaves the app
    final system = groupCallSystem;
    if (system != null && s.callId.isNotEmpty) {
      try {
        await system.groupCallOngoing(s.callId, groupById(groupId)?.name ?? '', video: video);
      } on Object catch (e) {
        debugPrint('group call: no ongoing notification: ${e.runtimeType}');
      }
    }
    try {
      final sfu = j.call.sfu;
      if (sfu == null) throw const GroupCallNotSecured();
      final media = await engine.connect(GroupCallConnect(
          sfu: sfu, token: j.token, identity: j.identity, iceServers: j.iceServers, video: video));
      s.media = media;
      s.keyring = GroupCallKeyring(
          source: ({required int epoch, required int index, required int ctx}) =>
              keys(groupId, epoch: epoch, index: index, ctx: ctx),
          sink: media);
      await refreshGroups();
      final group = groupById(groupId);
      s.epoch = group?.epoch;
      s.members = group == null ? null : {for (final m in group.members) m.memberId};
      await _rekey(s);
      // Fail closed: this device's own key must be in the cryptor before a single frame can leave
      final epoch = s.epoch;
      if (epoch == null || !(s.keyring!.held.contains((j.identity, keyIndexOf(epoch))))) {
        throw const GroupCallNotSecured();
      }
      await media.publish(video: video);
      if (s.stage == GroupCallStage.ended) return;
      s.stage = GroupCallStage.live;
      safeNotify();
    } on GroupCallNotSecured {
      await _end(s, GroupCallEnd.notSecured);
    } on Object catch (e) {
      debugPrint('group call: could not connect: ${e.runtimeType}');
      await _end(s, GroupCallEnd.failed);
    }
  }

  List<CallKeyParticipant> _keyed(GroupCallSession s) => [
        for (final p in s.info.participants)
          if (p.index != null) CallKeyParticipant(sid: p.sid, index: p.index!, ctx: p.ctx, you: p.you),
      ];

  Future<void> _rekey(GroupCallSession s, {bool removal = false}) async {
    final ring = s.keyring;
    final epoch = s.epoch;
    if (ring == null || epoch == null) return;
    if (!await ring.apply(epoch, _keyed(s), removal: removal)) {
      // The group moved on meanwhile: the epoch event follows, and with it every key again
      debugPrint('group call: a key was not given; waiting for the epoch');
    }
  }

  Future<void> _newEpoch(GroupCallSession s, int epoch) async {
    s.epoch = epoch;
    // Who is in the group at this epoch. Someone gone since the previous one still holds its keys: they go at once.
    // A list that cannot be read, or one older than this epoch, counts as a removal (fail closed: a moment's gap in
    // sound and picture costs less than 2 s of a former member's frames)
    Set<String>? now;
    try {
      for (final g in await daemon.groupList()) {
        if (g.groupId == s.groupId && g.epoch >= epoch) now = {for (final m in g.members) m.memberId};
      }
    } on XControlException {
      // not known: a removal
    }
    final before = s.members;
    final removal = before == null || now == null || !now.containsAll(before);
    s.members = now;
    try {
      // The members' leaves may have changed with the commit: read the call again for their indices
      final calls = await daemon.groupCalls(s.groupId);
      for (final c in calls) {
        if (c.callId == s.callId) s.info = c;
      }
    } on XControlException {
      // keep what we have; the keys of the new epoch still go in for the known participants
    }
    await _rekey(s, removal: removal);
    safeNotify();
  }

  Future<void> _end(GroupCallSession s, GroupCallEnd why, {bool tellDaemon = true}) async {
    if (s.stage == GroupCallStage.ended) return;
    s
      ..stage = GroupCallStage.ended
      ..end = why;
    safeNotify();
    await s.keyring?.close();
    await s.media?.close();
    s.media = null;
    if (s.callId.isNotEmpty) {
      try {
        await groupCallSystem?.groupCallEnded(s.callId);
      } on Object catch (e) {
        debugPrint('group call: the ongoing notification stays: ${e.runtimeType}');
      }
    }
    if (tellDaemon && s.callId.isNotEmpty) {
      try {
        await daemon.groupCallLeave(s.groupId, s.callId);
      } on XControlException {
        // already out of it
      }
    }
    safeNotify();
  }
}

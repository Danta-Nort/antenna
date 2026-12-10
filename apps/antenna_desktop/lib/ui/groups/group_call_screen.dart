// SPDX-License-Identifier: AGPL-3.0-only
// The group call screen (D-210; experimental; the phone): up to four tiles, the 1:1 call screen's controls row and
// colours (call_controls.dart), Signal iOS's layout as the template: a dark stage, each person's picture filling its
// tile, their name at the tile's foot, the bar of round buttons at the bottom. Self-contained: it reuses the call
// controls and the group's words and restyles nothing shared. Also here: the ring of a member's start, and the bar in
// the group chat while a call of the group runs.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../host/group_call_webrtc.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/group_call.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../calls/call_controls.dart';
import 'group_text.dart';

String _endWords(AppLocalizations l, GroupCallEnd? end) => switch (end) {
      GroupCallEnd.noServer => l.groupCallEndNoServer,
      GroupCallEnd.full => l.groupCallEndFull,
      GroupCallEnd.notSecured => l.groupCallEndNotSecured,
      GroupCallEnd.failed => l.groupCallEndFailed,
      GroupCallEnd.removed => l.groupLeftNote,
      GroupCallEnd.left || null => l.callEnded,
    };

/// The call this device is in, over everything.
class GroupCallScreen extends StatelessWidget {
  const GroupCallScreen(this.session, {super.key});
  final GroupCallSession session;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final s = session;
    final group = m.groupById(s.groupId);
    final media = s.media;
    final rtc = media is WebRtcGroupCall ? media : null;
    final people = [
      for (final p in s.info.participants) if (p.you) p,
      for (final p in s.others) p,
    ].take(4).toList();
    final ended = s.stage == GroupCallStage.ended;
    return Material(
      color: Colors.black,
      child: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(children: [
              Text(group?.name ?? '',
                  key: const Key('group-call-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: XText.title.copyWith(color: Colors.white)),
              const SizedBox(height: 2),
              Text(
                ended
                    ? _endWords(l, s.end)
                    : s.stage == GroupCallStage.connecting
                        ? l.callConnecting
                        : s.others.isEmpty
                            ? l.groupCallWaiting
                            : l.groupMembersCount(s.info.participants.length),
                key: const Key('group-call-status'),
                textAlign: TextAlign.center,
                style: XText.bodyDim.copyWith(color: Colors.white70),
              ),
            ]),
          ),
          Expanded(
            child: ended
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: _Tiles([
                      for (final p in people)
                        _Tile(
                          key: Key('group-call-tile-${p.sid}'),
                          name: groupMemberName(l, you: p.you, contact: p.contact),
                          video: p.you
                              ? (s.cameraOn ? rtc?.localView : null)
                              : (rtc != null && (rtc.remote[p.sid] ?? false) ? rtc.views[p.sid] : null),
                          mirror: p.you,
                          muted: p.you && s.muted,
                        ),
                    ]),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: ended
                ? TextButton(
                    key: const Key('group-call-close'),
                    onPressed: m.dismissGroupCall,
                    child: Text(l.callReportClose, style: const TextStyle(color: Colors.white)),
                  )
                : CallControlRow(children: [
                    CallButton(
                        key: const Key('group-call-mute'),
                        icon: s.muted ? Icons.mic_off : Icons.mic,
                        label: s.muted ? l.callUnmute : l.callMute,
                        selected: s.muted,
                        onTap: () => unawaited(m.toggleGroupMute())),
                    CallButton(
                        key: const Key('group-call-camera'),
                        icon: s.cameraOn ? Icons.videocam : Icons.videocam_off,
                        label: s.cameraOn ? l.callCameraOff : l.callCameraOn,
                        selected: s.cameraOn,
                        onTap: () => unawaited(m.toggleGroupCamera())),
                    if (s.cameraOn)
                      CallButton(
                          key: const Key('group-call-flip'),
                          icon: Icons.cameraswitch,
                          label: l.callFlip,
                          onTap: () => unawaited(m.flipGroupCamera())),
                    CallButton(
                        key: const Key('group-call-speaker'),
                        icon: s.speakerOn ? Icons.volume_up : Icons.volume_down,
                        label: l.callSpeaker,
                        selected: s.speakerOn,
                        onTap: () => unawaited(m.toggleGroupSpeaker())),
                    CallButton(
                        key: const Key('group-call-end'),
                        icon: Icons.call_end,
                        label: l.callEnd,
                        color: callRed,
                        onTap: () => unawaited(m.leaveGroupCall())),
                  ]),
          ),
        ]),
      ),
    );
  }
}

/// One tile per person, two by two; one person fills the stage, two share it top and bottom.
class _Tiles extends StatelessWidget {
  const _Tiles(this.tiles);
  final List<Widget> tiles;

  @override
  Widget build(BuildContext context) {
    Widget pad(Widget w) => Expanded(child: Padding(padding: const EdgeInsets.all(4), child: w));
    final t = tiles;
    return switch (t.length) {
      0 => const SizedBox.shrink(),
      1 => Column(children: [pad(t[0])]),
      2 => Column(children: [pad(t[0]), pad(t[1])]),
      _ => Column(children: [
          pad(Row(children: [pad(t[0]), pad(t[1])])),
          pad(Row(children: [pad(t[2]), if (t.length > 3) pad(t[3]) else const Spacer()])),
        ]),
    };
  }
}

class _Tile extends StatelessWidget {
  const _Tile({super.key, required this.name, this.video, this.mirror = false, this.muted = false});
  final String name;
  final RTCVideoRenderer? video;
  final bool mirror;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final v = video;
    return ClipRRect(
      borderRadius: BorderRadius.circular(XRadius.l),
      child: ColoredBox(
        color: const Color(0xFF1C1C1E),
        child: Stack(fit: StackFit.expand, children: [
          if (v != null)
            RTCVideoView(v, mirror: mirror, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)
          else
            Center(
              child: CircleAvatar(
                radius: 32,
                backgroundColor: Colors.white24,
                child: Text(name.characters.firstOrNull?.toUpperCase() ?? '',
                    style: const TextStyle(color: Colors.white, fontSize: 28)),
              ),
            ),
          Positioned(
            left: 10,
            right: 10,
            bottom: 8,
            child: Row(children: [
              if (muted) const Padding(padding: EdgeInsets.only(right: 4), child: Icon(Icons.mic_off, size: 16, color: Colors.white)),
              Flexible(
                child: Text(name,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 14)),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// A member's start rings: the group, who calls, Decline and Join.
class GroupCallRing extends StatelessWidget {
  const GroupCallRing(this.call, {super.key});
  final GroupCallInfo call;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final group = m.groupById(call.groupId);
    final starter = call.participants.where((p) => p.memberId == call.startedBy).firstOrNull;
    final who = groupMemberName(l, you: false, contact: starter?.contact);
    Widget big(Key key, IconData icon, String label, Color color, VoidCallback onTap) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              button: true,
              label: label,
              excludeSemantics: true,
              child: Material(
                color: color,
                shape: const CircleBorder(),
                child: InkWell(
                  key: key,
                  customBorder: const CircleBorder(),
                  onTap: onTap,
                  child: SizedBox(width: 72, height: 72, child: Icon(icon, color: Colors.white, size: 32)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(label, style: const TextStyle(color: Colors.white)),
          ],
        );
    return Material(
      color: Colors.black,
      child: SafeArea(
        child: Column(children: [
          const Spacer(),
          Text(group?.name ?? '',
              textAlign: TextAlign.center, style: XText.title.copyWith(color: Colors.white, fontSize: 28)),
          const SizedBox(height: 8),
          Text(l.groupCallRinging(who),
              key: const Key('group-call-ringing'),
              textAlign: TextAlign.center,
              style: XText.bodyDim.copyWith(color: Colors.white70)),
          const Spacer(flex: 2),
          Padding(
            padding: const EdgeInsets.only(bottom: 48),
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
              big(const Key('group-call-decline'), Icons.call_end, l.callDecline, callRed, m.declineGroupCall),
              big(const Key('group-call-join'), call.video ? Icons.videocam : Icons.call, l.groupJoin, callGreen,
                  () => unawaited(m.joinGroupCall(call.groupId, call.callId, video: call.video))),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Over the app: this device's group call, or a member's start that rings.
class GroupCallLayer extends StatelessWidget {
  const GroupCallLayer({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final s = m.groupCall;
    if (s != null) return GroupCallScreen(s, key: const Key('group-call-screen'));
    final ring = m.groupCallRinging;
    if (ring != null) return GroupCallRing(ring, key: const Key('group-call-ring'));
    return const SizedBox.shrink();
  }
}

/// In the group chat while a call of the group runs that this device is not in: Join.
class GroupCallBar extends StatelessWidget {
  const GroupCallBar(this.groupId, {super.key});
  final String groupId;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final c = m.runningGroupCalls[groupId];
    if (c == null || !m.groupCallsAvailable || c.includesYou || m.groupCall?.groupId == groupId) {
      return const SizedBox.shrink();
    }
    return Material(
      key: const Key('group-call-bar'),
      color: callGreen.withValues(alpha: 0.12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(children: [
          Icon(c.video ? Icons.videocam : Icons.call, color: callGreen, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(l.groupCallRunning, style: XText.body)),
          Text('${c.participants.length}', style: XText.bodyDim),
          const SizedBox(width: 8),
          FilledButton(
            key: const Key('group-call-bar-join'),
            style: FilledButton.styleFrom(backgroundColor: callGreen),
            onPressed: () => unawaited(m.joinGroupCall(groupId, c.callId, video: c.video)),
            child: Text(l.groupJoin),
          ),
        ]),
      ),
    );
  }
}

/// The two call buttons of the group chat's header.
class GroupCallButtons extends StatelessWidget {
  const GroupCallButtons(this.group, {super.key});
  final GroupInfo group;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    if (!m.groupCallsAvailable || !group.isMember) return const SizedBox.shrink();
    return Row(mainAxisSize: MainAxisSize.min, children: [
      IconButton(
        key: const Key('group-call-voice'),
        tooltip: l.callVoice,
        icon: const Icon(Icons.call_outlined),
        onPressed: () => unawaited(m.startGroupCall(group.groupId, video: false)),
      ),
      IconButton(
        key: const Key('group-call-video'),
        tooltip: l.callVideo,
        icon: const Icon(Icons.videocam_outlined),
        onPressed: () => unawaited(m.startGroupCall(group.groupId, video: true)),
      ),
    ]);
  }
}

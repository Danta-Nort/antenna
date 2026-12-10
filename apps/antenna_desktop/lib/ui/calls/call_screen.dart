// SPDX-License-Identifier: AGPL-3.0-only
// The call screen (D-157): over everything while a call rings, runs or has just ended, in the window and on the
// phone. A video call shows the contact's picture full size and this device's camera in a tile that can be dragged to
// any corner; a voice call shows the contact's picture. The name and the time sit small at the top, the controls in one
// bar at the very bottom (call_controls.dart), as WhatsApp places them, and always there: in a video call a tap on the
// picture hides them for a clean view and any tap brings them back, but they never go on their own (people who do not
// know the gesture would lose them). An incoming call has Decline and Accept.

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../host/contact_share.dart';
import '../../host/webrtc_call.dart';
import '../../l10n/l10n.dart';
import '../../state/app_model.dart';
import '../../state/calls.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/group_call_screen.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import 'call_controls.dart';
import 'call_preview.dart';
import 'record_widgets.dart';

/// The name the call screen shows (D-185): the contact's name as the person sees it, never its placeholder label.
String callName(AppLocalizations l, AppModel m, ActiveCall c) => switch (m.contactById(c.linkId)) {
      final x? => contactName(l, x),
      null => c.contact,
    };

/// Shows the call screen above [child] while there is a call.
class CallLayer extends StatelessWidget {
  const CallLayer({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final ringing = m.activeCall;
    // While the system's call screen rings (CallKit, its banner over the open app), it is the only ring on screen
    final call = ringing != null && ringing.stage == CallStage.incoming && ringing.systemRings ? null : ringing;
    // After the call: send this device's recording or not (CONTROL §43), over the app once the call screen is gone
    final choice = ringing == null ? m.recordChoice : null;
    return Stack(fit: StackFit.expand, children: [
      child,
      if (call != null) Positioned.fill(child: CallScreen(call, key: const Key('call-screen'))),
      // A group call (D-210) or its ring: only while no 1:1 call is on screen
      if (call == null && (m.groupCall != null || m.groupCallRinging != null))
        const Positioned.fill(child: GroupCallLayer()),
      if (choice != null) Positioned.fill(child: RecordChoiceSheet(choice)),
    ]);
  }
}

class CallScreen extends StatefulWidget {
  const CallScreen(this.call, {super.key});
  final ActiveCall call;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  Timer? _tick;

  /// The controls of a video call are shown; a tap on the picture flips it, nothing else hides them.
  bool _shown = true;

  /// The two pictures are swapped: this side's fills the screen, the contact's is in the corner tile.
  bool _swapped = false;

  /// The camera was switching at the last build; the cover stays a moment after it ends.
  bool _flipped = false;
  Timer? _flipCover;

  /// The line under the call's 4 emoji shows (a tap on them).
  bool _emojiHint = false;

  /// The speaker was just turned off: "Hold the phone to your ear" for a few seconds.
  bool? _speaker;
  Timer? _earHint;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.call.connectedAt != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _earHint?.cancel();
    _flipCover?.cancel();
    super.dispose();
  }

  /// Only a video call that runs can hide its controls; a voice call, a ringing or an ended one keeps them.
  bool get _canHide {
    final c = widget.call;
    return c.video && !c.over && (c.stage == CallStage.connected || c.stage == CallStage.reconnecting);
  }

  void _toggle() {
    if (_canHide) setState(() => _shown = !_shown);
  }

  /// Shown and hidden together: the controls, the name and the time.
  Widget _fading(Key key, bool visible, Widget child) => IgnorePointer(
        ignoring: !visible,
        child: AnimatedOpacity(
          key: key,
          opacity: visible ? 1 : 0,
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          child: child,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final window = AppScope.of(context).callPip?.window;
    if (window == null) return _screen(context);
    return ValueListenableBuilder<bool>(
        valueListenable: window, builder: (context, small, _) => small ? _window(context) : _screen(context));
  }

  /// The app as Android's small window (CALLS.md §2.12): the contact's picture alone, or their photo while it is not
  /// there, as Meet and WhatsApp show it; no controls, which the window cannot take (a tap opens the app again).
  Widget _window(BuildContext context) {
    final m = AppScope.of(context);
    final c = widget.call;
    final peer = c.peer;
    final rtc = peer is WebRtcPeer ? peer : null;
    final remote = c.over ? null : c.remote;
    final remoteCamOff = remote != null && (!remote.camera || remote.paused);
    final avatar = Center(child: PersonAvatar.link(c.linkId, name: callName(context.l, m, c), size: 56));
    return Material(
      key: const Key('call-pip-window'),
      color: const Color(0xFF101418),
      child: c.video && rtc != null && !remoteCamOff
          ? ValueListenableBuilder<bool>(
              valueListenable: rtc.remoteVideo,
              builder: (_, has, _) => has
                  ? RTCVideoView(rtc.remoteView,
                      mirror: callMirror(mine: false, front: false),
                      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)
                  : avatar)
          : avatar,
    );
  }

  Widget _screen(BuildContext context) {
    final m = AppScope.of(context);
    final c = widget.call;
    final l = context.l;
    final peer = c.peer;
    final rtc = peer is WebRtcPeer ? peer : null;
    const fg = Colors.white;
    if (!_canHide) _shown = true;
    final visible = _shown || !_canHide;
    if (_speaker == true && !c.speakerOn && !c.over) {
      _earHint?.cancel();
      _earHint = Timer(const Duration(seconds: 4), () => mounted ? setState(() => _earHint = null) : null);
    } else if (c.speakerOn || c.over) {
      _earHint?.cancel();
      _earHint = null;
    }
    _speaker = c.speakerOn;
    if (c.flipping) {
      _flipCover?.cancel();
      _flipCover = null;
      _flipped = true;
    } else if (_flipped) {
      _flipped = false;
      _flipCover = Timer(const Duration(milliseconds: 350), () => mounted ? setState(() => _flipCover = null) : null);
    }
    final covered = c.flipping || _flipCover != null;
    // What the contact's side said inside the call; nothing from an older app, and then no indicator at all
    final remote = c.over ? null : c.remote;
    final remoteMicOff = remote != null && !remote.mic;
    // Their camera off, or stopped while their app is in the background: their picture instead of a frozen frame
    final remoteCamOff = c.video && remote != null && (!remote.camera || remote.paused);
    final live = c.stage == CallStage.connected || c.stage == CallStage.reconnecting;
    final notes = <(Key, String)>[
      if (live && c.bars == 1) (const Key('call-weak'), c.video ? l.callWeakVideo : l.callWeakVoice),
      if (remoteMicOff) (const Key('call-remote-mic-off'), l.callRemoteMicOff(callName(l, m, c))),
      if (remoteCamOff && remote.paused)
        (const Key('call-remote-paused'), l.callRemotePaused(callName(l, m, c)))
      else if (remoteCamOff)
        (const Key('call-remote-camera-off'), l.callRemoteCameraOff(callName(l, m, c))),
      if (_earHint != null) (const Key('call-ear-hint'), l.callEarHint),
      if (c.videoRefused) (const Key('call-video-refused'), l.callVideoUnsupported(c.contact)),
    ];
    // This side's picture and the contact's: the contact's fills the screen and this side's sits in the corner tile,
    // or the other way round after a tap on the tile. Either way the front camera is mirrored, as a mirror, and the
    // back one never; the contact's picture is never mirrored, and neither is what the contact receives.
    final Widget? own = c.video && c.hasCamera && rtc != null && !c.over
        ? Stack(key: const Key('call-own-video'), fit: StackFit.expand, children: [
            if (c.cameraOn) ...[
              // The front camera mirrored, as a mirror; the back one never. What the contact receives is
              // never mirrored (the renderer flips only this picture).
              RTCVideoView(rtc.localView,
                  mirror: callMirror(mine: true, front: c.frontCamera),
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
              // While the camera switches, and a moment after (its first frames), the picture is blurred over,
              // so no frame shows with the other camera's mirroring
              IgnorePointer(
                child: AnimatedOpacity(
                  key: const Key('call-flip-cover'),
                  opacity: covered ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: ClipRect(
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                      child: ColoredBox(color: Colors.black.withValues(alpha: 0.25)),
                    ),
                  ),
                ),
              ),
            ] else
              const ColoredBox(
                  color: Color(0xFF2A2F36), child: Center(child: Icon(Icons.videocam_off, color: fg, size: 28))),
            // This side muted: its own tile says so too, as the contact's screen does
            if (c.muted) const Positioned(left: 6, bottom: 6, child: _MicOff(key: Key('call-own-mic-badge'), size: 24)),
          ])
        : null;
    final Widget? theirs = c.video && rtc != null
        ? ValueListenableBuilder<bool>(
            valueListenable: rtc.remoteVideo,
            builder: (_, has, _) => has
                ? RTCVideoView(rtc.remoteView,
                    mirror: callMirror(mine: false, front: false),
                    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)
                : const SizedBox.shrink(),
          )
        : null;
    final canSwap = own != null && rtc != null && !remoteCamOff && c.cameraOn && rtc.remoteVideo.value;
    final swapped = _swapped && canSwap;
    return Material(
      color: const Color(0xFF101418),
      child: Stack(fit: StackFit.expand, children: [
        if (swapped)
          own
        else if (c.video && rtc != null && !remoteCamOff)
          theirs!,
        // A tap anywhere on the picture shows or hides the controls
        if (c.video)
          Positioned.fill(
              child: GestureDetector(key: const Key('call-video-area'), behavior: HitTestBehavior.opaque, onTap: _toggle)),
        SafeArea(
          child: Stack(fit: StackFit.expand, children: [
            if (!(c.video && c.stage == CallStage.connected) || remoteCamOff)
              Align(
                alignment: const Alignment(0, -0.3),
                child: IgnorePointer(
                  child: Stack(clipBehavior: Clip.none, children: [
                    PersonAvatar.link(c.linkId, name: callName(l, m, c), size: 112),
                    if (remoteMicOff)
                      const Positioned(right: -4, bottom: -4, child: _MicOff(key: Key('call-remote-mic-badge'))),
                  ]),
                ),
              )
            else if (remoteMicOff)
              // Their video fills the screen: the crossed microphone sits in its corner
              const Positioned(top: XSpace.m, left: XSpace.m, child: _MicOff(key: Key('call-remote-mic-badge'))),
            Positioned(
              top: XSpace.m,
              left: XSpace.l,
              right: XSpace.l,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // The recording's pill above the call's name, clear of the own camera's tile on the right; it stays
                // when the header fades, for as long as it records, on both sides (RECORDING §1.2)
                const RecordIndicator(),
                const RecordNotes(),
                _fading(
                  const Key('call-top'),
                  visible,
                  Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(callName(l, m, c),
                        key: const Key('call-name'),
                        style: const TextStyle(color: fg, fontSize: XType.h2, fontWeight: FontWeight.w600),
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: XSpace.xs),
                    Text(_status(l, c, callName(l, m, c)),
                        key: const Key('call-status'),
                        style: TextStyle(
                            color: fg.withValues(alpha: 0.8),
                            fontSize: XType.body,
                            fontFeatures: const [FontFeature.tabularFigures()])),
                    // The call's 4 emoji (PROTOCOL §26.10): the same on both phones when nobody is in the middle
                    if (c.emoji.length == 4 && !c.over) ...[
                      const SizedBox(height: XSpace.xs),
                      Semantics(
                        button: true,
                        label: l.callEmojiLabel(c.emoji.join(' ')),
                        excludeSemantics: true,
                        child: GestureDetector(
                          key: const Key('call-emoji'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _emojiHint = !_emojiHint),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: XSpace.s, vertical: 2),
                            child: Text(c.emoji.join(' '), style: const TextStyle(fontSize: XType.h3, letterSpacing: 2)),
                          ),
                        ),
                      ),
                      if (_emojiHint)
                        Padding(
                          padding: const EdgeInsets.only(top: XSpace.xs),
                          child: Text(l.callEmojiHint,
                              key: const Key('call-emoji-hint'),
                              textAlign: TextAlign.center,
                              style: TextStyle(color: fg.withValues(alpha: 0.85), fontSize: XType.caption)),
                        ),
                    ],
                    // How well each side receives the other (CALLS.md §2.10): this side's own measure and the one the
                    // contact's side tells; none from an older app
                    if (c.bars != null && live)
                      Padding(
                        padding: const EdgeInsets.only(top: XSpace.xs),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          _Quality(l.callQualityYou, c.bars!, key: const Key('call-bars-me')),
                          if (remote?.quality case final q?) ...[
                            const SizedBox(width: XSpace.l),
                            Flexible(child: _Quality(callName(l, m, c), q, key: const Key('call-bars-contact'))),
                          ],
                        ]),
                      ),
                  ]),
                ),
              ]),
            ),
            if (!c.over)
              const Positioned(
                  left: 16, right: 16, bottom: 120, child: Center(child: SizedBox(width: 420, child: RecordQuestion()))),
            if (notes.isNotEmpty)
              Positioned(
                left: XSpace.l,
                right: XSpace.l,
                bottom: 84,
                child: IgnorePointer(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final (k, text) in notes) _CallNote(text, key: k),
                  ]),
                ),
              ),
            if (own != null)
              Positioned.fill(
                child: CallPreview(
                  // A tap on the small picture swaps it with the big one, as FaceTime and WhatsApp do
                  onTap: canSwap ? () => setState(() => _swapped = !_swapped) : null,
                  child: swapped ? theirs! : own,
                ),
              ),
            Positioned(
              left: XSpace.m,
              right: XSpace.m,
              bottom: XSpace.s,
              child: _fading(const Key('call-controls'), visible, _controls(context, m, c)),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _controls(BuildContext context, AppModel m, ActiveCall c) {
    final l = context.l;
    if (c.over) {
      if (c.reportable) return const _ReportActions();
      if (c.hasQualityReport) {
        return SizedBox(
            height: 72,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const _QualityReportButton(),
              const SizedBox(width: XSpace.l),
              TextButton(
                key: const Key('call-quality-close'),
                style: TextButton.styleFrom(foregroundColor: Colors.white.withValues(alpha: 0.85)),
                onPressed: m.dismissCall,
                child: Text(l.callReportClose),
              ),
            ]));
      }
      return const SizedBox(height: 72);
    }
    if (c.stage == CallStage.incoming) {
      return Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        CallBigButton(
            key: const Key('call-decline'),
            icon: Icons.call_end,
            label: l.callDecline,
            color: callRed,
            onTap: () => m.declineCall()),
        CallBigButton(
            key: const Key('call-accept'),
            icon: c.video ? Icons.videocam : Icons.call,
            label: l.callAccept,
            color: callGreen,
            onTap: () => m.acceptCall()),
      ]);
    }
    final phone = Theme.of(context).platform == TargetPlatform.iOS;
    return CallControlRow(children: [
      CallButton(
          key: const Key('call-mute'),
          icon: c.muted ? Icons.mic_off : Icons.mic,
          label: c.muted ? l.callUnmute : l.callMute,
          selected: c.muted,
          onTap: () => m.toggleMute()),
      // In a voice call the camera turns it into a video call with one tap (CALLS.md §2.13)
      if (c.video || c.stage == CallStage.connected)
        CallButton(
            key: const Key('call-camera'),
            icon: !c.hasCamera || c.cameraOn ? Icons.videocam : Icons.videocam_off,
            label: c.hasCamera && c.cameraOn ? l.callCameraOff : l.callCameraOn,
            selected: c.hasCamera && !c.cameraOn,
            onTap: () => m.toggleCamera()),
      // Flip only while the own camera runs (a voice call, or one with only the contact's picture, has nothing to flip)
      if (c.hasCamera && c.cameraOn && phone)
        CallButton(key: const Key('call-flip'), icon: Icons.cameraswitch, label: l.callFlip, onTap: () => m.flipCamera()),
      if (phone)
        CallButton(
            key: const Key('call-speaker'),
            icon: c.speakerOn ? Icons.volume_up : Icons.volume_down,
            label: l.callSpeaker,
            selected: c.speakerOn,
            onTap: () => m.toggleSpeaker()),
      if (m.canAskRecording)
        CallButton(
            key: const Key('call-record'),
            icon: Icons.fiber_manual_record,
            label: l.recordStart,
            onTap: () => m.askRecording()),
      CallButton(
          key: const Key('call-hangup'), icon: Icons.call_end, label: l.callEnd, color: callRed, onTap: () => m.hangUp()),
    ]);
  }

  static String _status(AppLocalizations l, ActiveCall c, String name) {
    switch (c.stage) {
      case CallStage.preparing || CallStage.calling:
        return l.callCalling;
      case CallStage.ringing:
        return l.callRinging;
      case CallStage.incoming:
        return c.video ? l.callIncomingVideo : l.callIncomingVoice;
      case CallStage.connecting:
        return l.callConnecting;
      case CallStage.reconnecting:
        return l.callReconnecting;
      case CallStage.connected:
        final at = c.connectedAt;
        if (at == null) return l.callConnecting;
        final d = DateTime.now().difference(at);
        final mm = d.inMinutes.toString().padLeft(2, '0');
        final ss = (d.inSeconds % 60).toString().padLeft(2, '0');
        return d.inHours > 0 ? '${d.inHours}:$mm:$ss' : '$mm:$ss';
      case CallStage.ended:
        return switch (c.endReason) {
          'declined' => l.callEndDeclined,
          'busy' => l.callEndBusy,
          'no_answer' => l.callEndNoAnswer,
          'failed' => l.callEndFailed,
          'media_denied' => c.video ? l.callEndCameraDenied : l.callEndMicDenied,
          'unsupported' => l.callEndUnsupported(name),
          'no_relay' => l.callEndNoRelay,
          'error' => l.callEndError,
          _ => l.callEnded,
        };
    }
  }
}

/// One side's connection: its name and 4 bars, green when good, yellow in the middle, red when bad.
class _Quality extends StatelessWidget {
  const _Quality(this.who, this.bars, {super.key});
  final String who;
  final int bars;

  static const _green = Color(0xFF30A46C);
  static const _yellow = Color(0xFFF5B83D);

  @override
  Widget build(BuildContext context) {
    final color = bars >= 3 ? _green : (bars == 2 ? _yellow : callRed);
    return Semantics(
      label: context.l.callQualityLabel(who, bars),
      excludeSemantics: true,
      child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
        Flexible(
          child: Text(who,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: XType.caption)),
        ),
        const SizedBox(width: XSpace.xs),
        for (var i = 0; i < 4; i++)
          Container(
            margin: const EdgeInsets.only(left: 2),
            width: 3,
            height: 4.0 + 3 * i,
            decoration: BoxDecoration(
                color: i < bars ? color : Colors.white.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(1)),
          ),
      ]),
    );
  }
}

/// A crossed microphone on a dark circle: a microphone that is off, on the contact's picture or this side's tile.
class _MicOff extends StatelessWidget {
  const _MicOff({super.key, this.size = 32});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), shape: BoxShape.circle),
        child: Icon(Icons.mic_off, color: Colors.white, size: size * 0.6),
      );
}

/// A short line over the call (the ear hint, the contact's muted microphone, a weak connection): white on a dark pill,
/// readable over any picture, and read out by VoiceOver when it appears.
class _CallNote extends StatelessWidget {
  const _CallNote(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: XSpace.s),
        child: Semantics(
          liveRegion: true,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: XSpace.m, vertical: XSpace.s),
            decoration:
                BoxDecoration(color: Colors.black.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(XRadius.xl)),
            child: Text(text,
                textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: XType.body)),
          ),
        ),
      );
}

/// After a call that did not connect: Send call report (the system's share sheet, or a copy where there is none) and
/// Close (CALLS.md §2.9). The report holds only what the network did; the line under the button says so.
class _ReportActions extends StatefulWidget {
  const _ReportActions();

  @override
  State<_ReportActions> createState() => _ReportActionsState();
}

class _ReportActionsState extends State<_ReportActions> {
  bool _copied = false;
  bool _busy = false;

  Future<void> _send() async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() => _busy = true);
    final report = await m.callReportText();
    if (report == null || !mounted) return;
    final text = '${l.callReportTitle}\n$report';
    final shared = await TextSharer.instance?.share(text) ?? false;
    if (!shared) await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() {
      _busy = false;
      _copied = _copied || !shared;
    });
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    const fg = Colors.white;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(l.callReportHint,
            textAlign: TextAlign.center, style: TextStyle(color: fg.withValues(alpha: 0.75), fontSize: XType.caption)),
        const SizedBox(height: XSpace.m),
        Wrap(alignment: WrapAlignment.center, spacing: 20, runSpacing: 16, children: [
          CallBigButton(
              key: const Key('call-report'),
              icon: _copied ? Icons.check : Icons.ios_share,
              label: _copied ? l.callReportCopied : l.callReportSend,
              onTap: _busy ? () {} : () => unawaited(_send())),
          CallBigButton(key: const Key('call-close'), icon: Icons.close, label: l.callReportClose, onTap: m.dismissCall),
        ]),
      ]),
    );
  }
}

/// After a call that connected and ended normally: a small text button for its report (the quality numbers), shown
/// while the ended screen lingers; tapping it keeps the screen until the report is shared.
class _QualityReportButton extends StatelessWidget {
  const _QualityReportButton();

  Future<void> _send(BuildContext context) async {
    final m = AppScope.read(context);
    final l = context.l;
    m.keepEndedCall();
    final report = await m.callReportText();
    if (report != null) {
      final text = '${l.callReportTitle}\n$report';
      final shared = await TextSharer.instance?.share(text) ?? false;
      if (!shared) await Clipboard.setData(ClipboardData(text: text));
    }
    m.dismissCall();
  }

  @override
  Widget build(BuildContext context) => TextButton(
        key: const Key('call-quality-report'),
        style: TextButton.styleFrom(foregroundColor: Colors.white.withValues(alpha: 0.85)),
        onPressed: () => unawaited(_send(context)),
        child: Text(context.l.callReportShow),
      );
}

// SPDX-License-Identifier: AGPL-3.0-only
// 1:1 voice and video calls (CONTROL §35, PROTOCOL §26, D-157; experimental). The daemon carries the signalling and
// enforces the rules (levels 1–2 relay only, who may ring, one call per contact); this state runs the app's side:
// WebRTC through a [CallEngine] (the host's flutter_webrtc, a fake in tests), the offer and answer, trickle ICE in
// small batches, and what the call screen shows. The SDP and the candidates carry device addresses: they go to the
// daemon and WebRTC only, never to a log.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'call_inband.dart';
import 'call_log.dart';
import 'call_quality.dart';
import 'call_report.dart';

/// Where a call stands for the screen.
enum CallStage {
  /// Asking for the relays and the microphone (and camera), before the offer leaves.
  preparing,

  /// The offer is out; the contact's device has not said it rings (levels 1–2 never say).
  calling,

  /// The contact's device rings.
  ringing,

  /// A call to this device rings.
  incoming,

  /// Answered; the media path is being set up.
  connecting,

  /// Audio (and video) flows.
  connected,

  /// The path dropped mid-call: the caller restarts ICE, the call goes on for up to [CallsMixin.callReconnectLimit].
  reconnecting,

  /// Over: [ActiveCall.endReason] says how.
  ended,
}

/// The media path as WebRTC reports it (`RTCPeerConnectionState`).
enum CallPathState { connecting, connected, disconnected, failed, closed }

/// The app's WebRTC: one [CallPeer] per call. `null` on a platform without calls yet.
abstract interface class CallEngine {
  /// A peer connection with these relays, the microphone and, with [video], the front camera. Throws
  /// [CallMediaDenied] when the person did not allow the microphone or camera.
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video});
}

/// One call's WebRTC side.
abstract interface class CallPeer {
  /// Local ICE candidates as they are gathered; `null` at the end of gathering.
  Stream<CallCandidate?> get candidates;

  /// The media path's state.
  Stream<CallPathState> get pathStates;

  /// The caller's offer (set as the local description).
  Future<String> offer();

  /// The callee's answer to [offerSdp] (both descriptions set).
  Future<String> answer(String offerSdp);

  /// The caller takes the callee's answer.
  Future<void> accept(String answerSdp);

  /// A remote candidate; the peer holds it until the remote description is set.
  Future<void> addCandidate(CallCandidate c);

  Future<void> setMuted(bool muted);
  Future<void> setCamera(bool on);
  /// Switches between the front and the back camera; the result is whether the front one runs now (`null`: unknown).
  Future<bool?> flipCamera();
  Future<void> setSpeaker(bool on);
  Future<void> close();
}

/// A peer that can restart ICE mid-call (RFC 8445 §9): a new offer with fresh ICE credentials, so both sides gather
/// again (new relay allocations, the new network after a Wi-Fi to cellular switch) while the media keeps its DTLS
/// session. The answer to it comes back through [CallPeer.accept]; the other side answers it with [CallPeer.answer].
abstract interface class CallPeerRestart {
  Future<String> restartOffer();
}

/// A peer that can turn a voice call into a video call mid-call (CALLS.md §2.13): the camera joins, and a new offer
/// over the call's `renegotiate` step adds it; the other side answers it as it answers an ICE restart, and its screen
/// switches to video once the picture arrives.
abstract interface class CallPeerVideo {
  /// The camera joins the call (as a new track); `false` when there is none or it is not allowed.
  Future<bool> addCamera();

  /// The camera leaves again (the contact's app could not take it).
  Future<void> dropCamera();

  /// A new offer with what the call carries now (set as the local description).
  Future<String> renegotiateOffer();

  /// Drops this side's pending offer (no answer came, or both sides offered at once).
  Future<void> rollback();

  /// The contact's video started arriving.
  Stream<void> get remoteVideoStarts;
}

/// The system's own call screen (CallKit on the iPhone): it rings, answers and ends with the system, and hands the
/// audio session to WebRTC. The app's buttons go through it (`answer`, `end`), so both screens agree; what the person
/// does on the system's screen comes back through the callbacks of [listen]. `null` where the system has none.
abstract interface class CallSystem {
  void listen({
    required void Function(String id) onAnswer,
    required void Function(String id) onEnd,
    required void Function(String id, bool muted) onMute,
    required void Function() onReset,
  });

  /// A call rings here; `false` when the system refused it (Do Not Disturb, its own limits).
  Future<bool> incoming(String id, String name, {required bool video});
  Future<void> outgoing(String id, String name, {required bool video});
  Future<void> connected(String id);

  /// The app's Accept: the system answers and then calls `onAnswer`. `false`: it could not (answer directly).
  Future<bool> answer(String id);

  /// The app's Decline or End (no `onEnd` follows).
  Future<void> end(String id);

  /// The call ended elsewhere (the contact, the daemon, a failure).
  Future<void> ended(String id, String reason);
  Future<void> muted(String id, bool muted);

  /// The ringback tone of an outgoing call, in the call's audio session once the system activates it; off at the
  /// answer and at the end (CALLS.md §2.8).
  Future<void> ringback(String id, {required bool on});

  /// The device's facts for a call report: `build`, `os`, `device`, `network` ([safeDeviceFacts] keeps their shapes).
  Future<Map<String, String>> facts();

  /// The screen during a call: [keepOn] holds off Auto-Lock (a video call, a call on the speaker), [proximity] turns
  /// the screen off at the ear (a voice call through the earpiece). Both off at the end. The system side asserts them
  /// again whenever the app returns to the foreground or the audio route changes, since iOS can drop them there.
  Future<void> screen({required bool keepOn, required bool proximity});
}

/// Picture in Picture for a video call and the camera in the background (the iPhone and Android, CALLS.md §2.12): the
/// system shows the contact's video in a small window when the app goes to the background, and says when this side's
/// camera stops there (the contact is then told "paused"). `null` where there is none.
abstract interface class CallPip {
  void listen({required void Function(bool paused) onCameraPaused});

  /// The app itself is the small window (Android shrinks the app's own screen into it; the iPhone draws the window
  /// apart and keeps this false): the call screen then shows the contact's picture and nothing else.
  ValueListenable<bool> get window;

  /// Ready for [peer]'s video: the system starts the window by itself when the app leaves.
  Future<void> start(CallPeer peer);
  Future<void> stop();
}

/// The microphone or the camera is not allowed for the app.
class CallMediaDenied implements Exception {
  const CallMediaDenied(this.camera);

  /// The camera was refused (otherwise the microphone).
  final bool camera;

  @override
  String toString() => 'CallMediaDenied(camera: $camera)';
}

/// The call on this device: at most one at a time in the app (the daemon allows a few across contacts; a second
/// incoming call while one runs is answered busy).
class ActiveCall {
  ActiveCall({
    required this.linkId,
    required this.contact,
    required this.outgoing,
    required this.video,
    required this.stage,
    this.id,
    this.offerSdp,
    DateTime? startedAt,
  })  : cameraOn = video,
        speakerOn = video,
        hasCamera = video,
        _cameraUsed = video,
        startedAt = startedAt ?? DateTime.now();

  /// When the call started here (the history's time).
  final DateTime startedAt;

  final String linkId;
  final String contact;
  final bool outgoing;

  /// A video call: from the start, or since either side turned its camera on (CALLS.md §2.13).
  bool video;
  CallStage stage;

  /// The call's id (32 hex), known once the daemon took the offer.
  String? id;

  /// An incoming call's offer.
  String? offerSdp;

  /// How it ended: `ended`, `declined`, `busy`, `no_answer`, `canceled`, `failed`, or the app's own `media_denied`,
  /// `unsupported`, `no_relay`, `error`.
  String? endReason;
  DateTime? connectedAt;

  /// When this call began on this device (the error report's timings, D-183).
  final DateTime createdAt = DateTime.now();
  bool muted = false;
  bool cameraOn;

  /// This side's camera is part of the call (a video call from the start, or added mid-call).
  bool hasCamera;

  /// This side's camera took part in the call at some point: the history logs a video call only then. The contact's
  /// picture alone does not make this side's call a video call, and a camera the contact's app refused does not count.
  bool _cameraUsed;

  /// The system's call screen rings this incoming call (CallKit took it): the app's own ring screen stays hidden, so
  /// the two never show at once (the system's banner covered the name). `false` where there is no system screen or it
  /// refused the call (Do Not Disturb): then the app's screen rings.
  bool systemRings = false;

  /// The contact's app could not switch the call to video: a short note, then gone.
  bool videoRefused = false;

  /// This side's own offer (video added mid-call) waits for the contact's answer.
  bool _offerPending = false;

  /// The contact's picture has arrived: the screen stays the video one.
  bool _remoteVideo = false;
  Timer? _videoWait;
  Timer? _refusedNote;
  bool speakerOn;
  bool frontCamera = true;

  /// The camera is being switched: the own picture is covered until the new camera runs.
  bool flipping = false;

  /// This side's camera stopped because the app is in the background (the contact sees "paused").
  bool paused = false;
  bool _pip = false;
  CallPeer? peer;

  /// The contact relays only (levels 1–2).
  bool relayOnly = false;

  /// What the contact's side last said inside the call (call_inband.dart); `null`: it has said nothing (an older app,
  /// or not yet), and the screen shows no indicator about it.
  CallSideState? remote;

  /// The call's 4 emoji (PROTOCOL §26.10), from the daemon once the call is answered; empty before and from an older
  /// daemon (then the screen shows none).
  List<String> emoji = const [];

  /// What this side last told the contact, so it is told again only on a change.
  CallSideState? _told;

  /// How well this side receives the contact, 1–4 bars (call_quality.dart); `null` before the first measurement.
  int? bars;
  final CallQualityMeter _meter = CallQualityMeter();
  Timer? _measuring;

  /// The contact may be asked to record this call (CONTROL §43: its node takes recordings, level 3 or above).
  bool canRecord = false;

  /// What the call did, for the report after a failure (CALLS.md §2.9).
  final CallTrace trace = CallTrace();

  /// The offer reached the contact's device (`call_start` answered): from then on the caller hears the ringback.
  bool get offerReached => trace.offerReached ?? false;

  bool _ringback = false;

  /// What the screen was last told (`keepOn`, `proximity`), so it is told only on a change.
  (bool, bool) _screen = (false, false);

  final List<CallCandidate> _outQueue = [];
  bool _outEnd = false;
  bool _flushing = false;

  /// The daemon took the offer (`call_start` returned): only then may candidates leave. The `call` event can bring
  /// the id earlier, while the offer is still on its way; a candidate step sent then can overtake the offer, and the
  /// contact's node drops a step of a call it does not know yet, so the call later fails on the gap.
  bool _offerTaken = false;
  final List<CallCandidate> _inEarly = [];
  final List<StreamSubscription<Object?>> _subs = [];
  Timer? _clear;

  /// A dropped path: the next ICE restart, and the end of the wait for a path ([CallsMixin.callReconnectLimit]).
  Timer? _restartTimer;
  Timer? _giveUp;
  bool _restarting = false;

  /// An ICE restart's offer waits for its answer: no other goes meanwhile. The offer sits in the contact's mailbox
  /// until its node reads it (D-201), late but never lost; a second offer would be answered too, and the answer to the
  /// first would then meet the second (wrong ICE credentials: the path stays down until yet another restart).
  bool _restartUnanswered = false;

  /// The stats snapshot of a path that just connected, for the report.
  Timer? _snapTimer;

  /// A renegotiation step is on its way to the daemon: the new candidates wait, so none overtakes its offer or answer.
  bool _holdOut = false;

  void _stopTimers() {
    _snapTimer?.cancel();
    _snapTimer = null;
    _videoWait?.cancel();
    _refusedNote?.cancel();
    _stopReconnect();
  }

  void _stopReconnect() {
    _restartTimer?.cancel();
    _restartTimer = null;
    _giveUp?.cancel();
    _giveUp = null;
  }

  bool get over => stage == CallStage.ended;

  /// Ended in a way worth a report (the screen stays, with Send call report, until closed): the path or the setup
  /// failed, or nobody answered an outgoing call.
  /// Ended in a way that is a fault, not a person's choice or an unanswered ring: what [CallsMixin.onCallEndedBadly]
  /// hands over.
  bool get endedBadly => over && const {'failed', 'error', 'no_relay'}.contains(endReason);

  /// An ended call that connected and ended normally: its screen stays a few seconds longer with a small Call report
  /// button ([CallsMixin.keepEndedCall]), so the quality of good calls can be compared too. Not forwarded anywhere.
  bool get hasQualityReport => over && !reportable && connectedAt != null;

  bool get reportable =>
      over &&
      (const {'failed', 'error', 'no_relay'}.contains(endReason) || (outgoing && endReason == 'no_answer'));
}

mixin CallsMixin on ChangeNotifier {
  XDaemon get daemon;

  /// Notify the window (no error after dispose).
  void safeNotify();

  /// A contact's name for a link (the call screen's title).
  String callContactName(String linkId, String fallback);

  /// The call is over: the phone may park its node now if it went to the background meanwhile ([ParkMixin]).
  void callOver() {}

  /// The call needs the node now (an answer): the phone opens it again if it was parked or released meanwhile
  /// ([ParkMixin.coreForCall], T-32).
  Future<void> callNeedsCore() async {}

  /// A call ended: the call history keeps it ([CallLogMixin]).
  void recordCall(CallLogEntry e);

  /// "Now" for the history's entries.
  DateTime now();

  /// A call holds the node open (the phone does not park it in the background while one runs).
  bool get callHoldsNode => activeCall != null && !activeCall!.over;

  /// The platform's WebRTC; `null`: no calls on this platform yet (the call buttons are hidden).
  CallEngine? callEngine;

  /// The call on this device, if any; an ended one stays a few seconds for its last screen.
  ActiveCall? activeCall;

  bool get callsAvailable => callEngine != null;

  /// The system's call screen (CallKit on the iPhone); `null` elsewhere.
  CallSystem? callSystem;

  /// Picture in Picture and the camera in the background (the iPhone); `null` elsewhere.
  CallPip? callPip;

  /// Connects Picture in Picture: when the camera stops in the background, the contact is told "paused".
  void attachCallPip(CallPip pip) {
    callPip = pip;
    pip.listen(onCameraPaused: (paused) {
      final c = activeCall;
      if (c == null || c.over || !c.video || c.paused == paused) return;
      c.paused = paused;
      _tellState(c);
      safeNotify();
    });
  }

  /// Connects the system's call screen: its Answer, End and Mute act on the call here.
  void attachCallSystem(CallSystem system) {
    callSystem = system;
    system.listen(
      onAnswer: (id) {
        if (activeCall?.id == id) unawaited(_acceptNow());
      },
      onEnd: (id) {
        // Logged: a call the system ends (its End button, or CallKit on its own) must be told from one the app ends.
        debugPrint('call: the system ended the call (${activeCall?.id == id ? 'this call' : 'another call'})');
        if (activeCall?.id == id) unawaited(_hangUpNow(CallEndedBy.system));
      },
      onMute: (id, muted) {
        final c = activeCall;
        if (c?.id != id || c!.muted == muted) return;
        unawaited(_control((c, p) async {
          c.muted = muted;
          await p.setMuted(muted);
        }));
      },
      onReset: () {
        debugPrint('call: the system reset its calls');
        unawaited(_hangUpNow(CallEndedBy.system));
      },
    );
  }

  /// A relay this build carries (a private build, D-157): `id|url,url|secret` from
  /// `--dart-define-from-file`, empty in every other build. Added once as an own relay, so this phone's calls get
  /// tickets without anyone typing a secret.
  @visibleForTesting
  String builtInCallRelay = const String.fromEnvironment('ANTENNA_CALL_RELAY');

  /// After an unlock or a resume: the build's relay, and a call that rings while the app was away from its events.
  Future<void> refreshCalls() async {
    if (callEngine == null) return;
    await _ensureBuiltInRelay();
    try {
      for (final info in await daemon.calls()) {
        if (!info.outgoing && info.phase == CallPhase.incoming) onCallEvent(info);
      }
    } on Object catch (_) {
      // An older daemon without calls: nothing rings here.
    }
  }

  Future<void> _ensureBuiltInRelay() async {
    final parts = builtInCallRelay.split('|');
    if (parts.length != 3) return;
    final urls = parts[1].split(',').where((u) => u.isNotEmpty).toList();
    try {
      final have = await daemon.relayGrants();
      for (final g in have.own) {
        if (g.id == parts[0] && listEquals(g.urls, urls)) return;
      }
      await daemon.relayGrantAdd(parts[0], urls, parts[2]);
    } on Object catch (e) {
      debugPrint('call: the built-in relay was not added: ${e.runtimeType}');
    }
  }

  /// How long an ended call's screen stays.
  @visibleForTesting
  Duration callEndLinger = const Duration(seconds: 2);

  /// How long the ended screen of a call that connected stays, with its Call report button and Close (FaceTime keeps
  /// its ended screen a moment too; a few seconds were too short to read and tap on a phone).
  @visibleForTesting
  Duration callReportLinger = const Duration(seconds: 15);

  /// Calls [linkId]. The relays come from the daemon (`call_servers`); the offer goes with the daemon's tickets.
  Future<void> startCall(String linkId, {required bool video}) async {
    final engine = callEngine;
    if (engine == null || (activeCall != null && !activeCall!.over)) return;
    final c = ActiveCall(
      startedAt: now(),
      linkId: linkId,
      contact: callContactName(linkId, ''),
      outgoing: true,
      video: video,
      stage: CallStage.preparing,
    );
    _setCall(c);
    try {
      final servers = await daemon.callServers(linkId);
      c.relayOnly = servers.relayOnly;
      c.trace.setRelays(servers.servers);
      if (servers.relayOnly && servers.servers.isEmpty) {
        await _end(c, 'no_relay');
        return;
      }
      final peer = await _open(engine, c, servers);
      if (c.over) return;
      final sdp = await peer.offer();
      if (c.over) return;
      final info = await _startRetrying(linkId, video: video, sdp: sdp, isOver: () => c.over);
      if (c.over) {
        unawaited(_hangupQuietly(info.call, 'canceled'));
        return;
      }
      c.id = info.call;
      c._offerTaken = true;
      c.trace
        ..offerReached = true
        ..mark('offer_reached');
      if (c.stage == CallStage.preparing) c.stage = _stageOf(info) ?? CallStage.calling;
      safeNotify();
      unawaited(callSystem?.outgoing(info.call, c.contact, video: video).catchError((Object _) {}));
      _syncRingback(c);
      unawaited(_flushCandidates(c));
    } on CallMediaDenied {
      await _end(c, 'media_denied');
    } on XControlException catch (e) {
      c.trace
        ..offerReached = false
        ..startError = e.code;
      await _end(c, e.code == XErrorCode.unknownCommand ? 'unsupported' : (e.code == 'busy' ? 'busy' : 'error'));
    } on Object catch (e) {
      debugPrint('call: start failed: ${e.runtimeType}');
      c.trace.offerReached ??= false;
      await _end(c, 'error');
    }
  }

  /// How long `call_start` is retried while the daemon does not yet know the contact takes calls.
  @visibleForTesting
  Duration callFeatureWait = const Duration(seconds: 15);

  /// `call_start`; `unknown_command` right after pairing means the contact's features have not arrived yet (they come
  /// with the link's first connection), so it is asked again for a few seconds before the call is called unsupported.
  Future<CallInfo> _startRetrying(String linkId,
      {required bool video, required String sdp, required bool Function() isOver}) async {
    final sw = Stopwatch()..start();
    while (true) {
      try {
        return await daemon.callStart(linkId, video: video, sdp: sdp);
      } on XControlException catch (e) {
        if (e.code != XErrorCode.unknownCommand || sw.elapsed >= callFeatureWait || isOver()) rethrow;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  /// Answer the call that rings here (through the system's call screen where there is one).
  Future<void> acceptCall() async {
    final id = activeCall?.id;
    final system = callSystem;
    if (id != null && system != null && activeCall!.stage == CallStage.incoming) {
      try {
        if (await system.answer(id)) return; // the system calls back onAnswer
      } on Object catch (_) {}
    }
    await _acceptNow();
  }

  Future<void> _acceptNow() async {
    final c = activeCall;
    final engine = callEngine;
    if (c == null || c.stage != CallStage.incoming || c.id == null || engine == null) return;
    final offer = c.offerSdp;
    if (offer == null) {
      await _end(c, 'error');
      return;
    }
    c.stage = CallStage.connecting;
    c.trace.mark('answer');
    _syncScreen(c);
    safeNotify();
    try {
      await callNeedsCore();
      if (c.over) return;
      final servers = await daemon.callServers(c.linkId, call: c.id);
      c.relayOnly = servers.relayOnly;
      c.trace.setRelays(servers.servers);
      final peer = await _open(engine, c, servers);
      if (c.over) return;
      final sdp = await peer.answer(offer);
      for (final e in c._inEarly) {
        await peer.addCandidate(e);
      }
      c._inEarly.clear();
      if (c.over) return;
      if (_takeEmoji(c, await daemon.callAnswer(c.id!, sdp))) safeNotify();
      unawaited(_flushCandidates(c));
    } on CallMediaDenied {
      await _hangupQuietly(c.id!, 'failed');
      await _end(c, 'media_denied');
    } on Object catch (e) {
      debugPrint('call: answer failed: ${e.runtimeType}');
      await _hangupQuietly(c.id!, 'failed');
      await _end(c, 'error');
    }
  }

  /// Decline the call that rings here.
  Future<void> declineCall() async {
    final c = activeCall;
    if (c == null || c.stage != CallStage.incoming || c.id == null) return;
    unawaited(callSystem?.end(c.id!).catchError((Object _) {}));
    await _hangupQuietly(c.id!, 'declined');
    await _end(c, 'declined', by: CallEndedBy.person);
  }

  /// End the call (or stop calling).
  Future<void> hangUp() async {
    final id = activeCall?.id;
    if (id != null && !activeCall!.over) unawaited(callSystem?.end(id).catchError((Object _) {}));
    await _hangUpNow(CallEndedBy.person);
  }

  Future<void> _hangUpNow([CallEndedBy by = CallEndedBy.person]) async {
    final c = activeCall;
    if (c == null || c.over) return;
    final reason = switch (c.stage) {
      CallStage.incoming => 'declined',
      CallStage.preparing || CallStage.calling || CallStage.ringing => 'canceled',
      _ => 'ended',
    };
    if (c.id != null) await _hangupQuietly(c.id!, reason);
    await _end(c, reason, by: by);
  }

  Future<void> toggleMute() => _control((c, p) async {
        c.muted = !c.muted;
        await p.setMuted(c.muted);
        if (c.id != null) unawaited(callSystem?.muted(c.id!, c.muted).catchError((Object _) {}));
      });

  Future<void> toggleCamera() {
    final c = activeCall;
    // A voice call, or a call the contact turned into video: the camera joins with one tap
    if (c != null && !c.hasCamera) return _startVideo(c);
    return _toggleCameraOn();
  }

  Future<void> _toggleCameraOn() => _control((c, p) async {
        c.cameraOn = !c.cameraOn;
        await p.setCamera(c.cameraOn);
      });

  /// The camera switch takes a moment (the old camera stops, the new one starts): the screen covers the own picture
  /// meanwhile ([ActiveCall.flipping]) and mirrors it only once the front camera really runs, so no frame of one
  /// camera is shown with the other's mirroring.
  Future<void> flipCamera() => _control((c, p) async {
        if (c.flipping) return;
        c.flipping = true;
        safeNotify();
        try {
          final front = await p.flipCamera();
          c.frontCamera = front ?? !c.frontCamera;
        } finally {
          c.flipping = false;
        }
      });

  Future<void> toggleSpeaker() => _control((c, p) async {
        c.speakerOn = !c.speakerOn;
        await p.setSpeaker(c.speakerOn);
      });

  /// Facts of a call besides its phase (recording, CONTROL §43): a later mixin follows them.
  @protected
  void onCallInfo(CallInfo info) {}

  /// A `call` event: a new incoming call, the contact's device ringing, answered, ended.
  void onCallEvent(CallInfo info) {
    onCallInfo(info);
    final c = activeCall;
    if (c != null && !c.over && c.id == null && c.outgoing && info.outgoing && info.linkId == c.linkId) {
      c.id = info.call; // the event came before `call_start`'s reply
    }
    if (info.phase == CallPhase.ended && info.call.isNotEmpty && (c == null || c.id != info.call)) {
      // A call that ended without a screen here (it rang while another call ran, or before the app saw it)
      recordCall(CallLogEntry(
          id: info.call,
          linkId: info.linkId,
          outgoing: info.outgoing,
          video: info.video,
          atMs: info.startedMs > 0 ? info.startedMs : now().millisecondsSinceEpoch,
          answered: info.answeredMs != null,
          reason: info.reason));
    }
    if (c != null && c.id == info.call) {
      c.canRecord = info.canRecord;
      if (_takeEmoji(c, info)) safeNotify();
      if (info.phase == CallPhase.ended) {
        if (info.answeredMs != null) c.connectedAt ??= DateTime.fromMillisecondsSinceEpoch(info.answeredMs!);
        unawaited(_end(c, info.reason ?? 'ended', by: CallEndedBy.daemon));
        return;
      }
      if (info.phase == CallPhase.ringing) c.trace.mark('ringing');
      final s = _stageOf(info);
      if (s != null && _advances(c.stage, s)) {
        c.stage = s;
        _syncRingback(c);
        safeNotify();
      }
      return;
    }
    if (info.outgoing || info.phase != CallPhase.incoming) return;
    if (callEngine == null) return; // no calls here: the daemon's ring times out as no_answer
    if (c != null && !c.over) {
      unawaited(_hangupQuietly(info.call, 'busy'));
      return;
    }
    _setCall(ActiveCall(
      startedAt: info.startedMs > 0 ? DateTime.fromMillisecondsSinceEpoch(info.startedMs) : now(),
      linkId: info.linkId,
      contact: callContactName(info.linkId, info.contact),
      outgoing: false,
      video: info.video,
      stage: CallStage.incoming,
      id: info.call,
      offerSdp: info.offerSdp,
    )
      ..relayOnly = info.relayOnly
      ..systemRings = callSystem != null);
    final system = callSystem;
    if (system != null) {
      // The system rings (also over the lock screen, and as its banner over the open app, as WhatsApp's calls do);
      // the app's ring screen stays hidden meanwhile. Refused (Do Not Disturb), the app's own screen rings instead.
      final call = activeCall!;
      void refused() {
        if (call.over || !call.systemRings) return;
        call.systemRings = false;
        safeNotify();
      }

      unawaited(system.incoming(info.call, call.contact, video: info.video).then((ok) {
        if (!ok) refused();
      }, onError: (Object _) => refused()));
    }
  }

  /// A `call_signal` event: the answer, the contact's candidates, an ICE restart's offer or answer.
  void onCallSignal(CallSignalEvent e) {
    final c = activeCall;
    if (c == null || c.over || c.id != e.call) return;
    final peer = c.peer;
    final re = e.renegotiateSdp;
    if (re != null && peer != null) {
      if (e.renegotiateKind == 'offer' && c._offerPending) {
        // Both sides offered at once: the caller's offer wins; the callee drops its own and answers, then offers again
        if (!c.outgoing) unawaited(_answerOverOwnOffer(c, peer, re));
      } else if (e.renegotiateKind == 'offer') {
        // An ICE restart from the caller, or a camera added by either side
        unawaited(_answerRestart(c, peer, re));
      } else if (e.renegotiateKind == 'answer' && c._offerPending) {
        c._offerPending = false;
        c._videoWait?.cancel();
        c.trace.mark('video_answered');
        unawaited(peer.accept(re).catchError((Object err) {
          debugPrint('call: the video answer was not taken: ${err.runtimeType}');
        }));
      } else if (e.renegotiateKind == 'answer' && c.outgoing) {
        c.trace.mark('ice_restart_answered');
        c._restartUnanswered = false;
        // The path gets a moment to come back on the new credentials; still down, the next restart follows
        if (c.stage == CallStage.reconnecting) {
          c._restartTimer ??= Timer(callRestartAfterAnswer, () => unawaited(_restartIce(c)));
        }
        unawaited(peer.accept(re).catchError((Object err) {
          // Not fatal: the next restart (or the end of the wait) follows.
          debugPrint('call: the restart answer was not taken: ${err.runtimeType}');
        }));
      }
    }
    final answer = e.answerSdp;
    if (answer != null && c.outgoing && peer != null) {
      c.trace.mark('answer');
      if (_advances(c.stage, CallStage.connecting)) c.stage = CallStage.connecting;
      _syncRingback(c);
      safeNotify();
      unawaited(() async {
        try {
          await peer.accept(answer);
        } on Object catch (err) {
          debugPrint('call: the answer was not taken: ${err.runtimeType}');
          await hangUp();
        }
      }());
    }
    for (final cand in e.candidates) {
      c.trace.countReceived(cand);
      if (peer == null) {
        c._inEarly.add(cand);
      } else {
        unawaited(peer.addCandidate(cand).catchError((Object _) {}));
      }
    }
  }

  /// The model is going away or the session ended: drop the call without signalling.
  Future<void> clearCalls() async {
    final c = activeCall;
    activeCall = null;
    if (c != null) await _release(c);
  }

  Future<CallPeer> _open(CallEngine engine, ActiveCall c, CallServersReply servers) async {
    final peer = await engine.open(servers: servers.servers, relayOnly: servers.relayOnly, video: c.video);
    if (c.over) {
      await peer.close();
      return peer;
    }
    c.peer = peer;
    c._subs.add(peer.candidates.listen((cand) {
      if (cand == null) {
        c._outEnd = true;
        c.trace.mark('gathered');
      } else {
        c._outQueue.add(cand);
        c.trace.countSent(cand);
      }
      unawaited(_flushCandidates(c));
    }));
    c._subs.add(peer.pathStates.listen((s) => _onPath(c, s)));
    if (peer is CallPeerVideo) {
      c._subs.add((peer as CallPeerVideo).remoteVideoStarts.listen((_) => _remoteVideoStarted(c)));
    }
    if (peer is CallInBand) {
      c._subs.add((peer as CallInBand).remoteStates.listen((s) {
        if (c.over || activeCall != c || s == c.remote) return;
        c.remote = s;
        safeNotify();
      }));
    }
    return peer;
  }

  void _onPath(ActiveCall c, CallPathState s) {
    if (c.over || activeCall != c) return;
    c.trace.mark('path_${s.name}');
    switch (s) {
      case CallPathState.connected:
        if (c.connectedAt == null && c.outgoing && c.id != null) {
          unawaited(callSystem?.connected(c.id!).catchError((Object _) {}));
        }
        c.connectedAt ??= DateTime.now();
        c.stage = CallStage.connected;
        // The working path for the report, once ICE has settled on a pair.
        c._snapTimer?.cancel();
        c._snapTimer = Timer(const Duration(seconds: 1), () => unawaited(_snapshotPath(c)));
        _syncRingback(c);
        if (c._giveUp != null) c.trace.mark('reconnected');
        c._stopReconnect();
        _tellState(c);
        _startMeasuring(c);
        _syncPip(c);
      case CallPathState.disconnected:
        if (c.connectedAt == null) return; // the first path is still being set up
        unawaited(_snapshotPath(c)); // the pairs still exist now; libwebrtc deletes them once their checks time out
        _pathLost(c, failed: false);
      case CallPathState.failed:
        // A path that never worked ends the call; one that dropped mid-call (a relay restart, Wi-Fi to cellular) is
        // restarted, and the call ends only when no path comes back in time.
        if (c.connectedAt == null || c.id == null) {
          unawaited(() async {
            if (c.id != null) await _hangupQuietly(c.id!, 'failed');
            await _end(c, 'failed', by: CallEndedBy.path);
          }());
          return;
        }
        _pathLost(c, failed: true);
      case CallPathState.connecting || CallPathState.closed:
        return;
    }
    safeNotify();
  }

  Future<void> _snapshotPath(ActiveCall c) async {
    final p = c.peer;
    if (c.over || p is! CallPeerFacts) return;
    try {
      c.trace.keepPath(await (p as CallPeerFacts).pathFacts().timeout(const Duration(seconds: 1)));
    } on Object catch (e) {
      debugPrint('call: no path snapshot: ${e.runtimeType}');
    }
  }

  /// How long a call waits for a path after it dropped mid-call, before it ends as `failed` (FaceTime and WhatsApp
  /// keep "Reconnecting…" for about as long).
  @visibleForTesting
  Duration callReconnectLimit = const Duration(seconds: 30);

  /// `disconnected` often heals by itself within a second or two (a lost burst); after this the caller restarts ICE
  /// without waiting for `failed`, which libwebrtc reports only after about 10 s more.
  @visibleForTesting
  Duration callRestartDelay = const Duration(seconds: 2);

  /// Another ICE restart after one the daemon did not take (the call's step could not be sent).
  @visibleForTesting
  Duration callRestartEvery = const Duration(seconds: 8);

  /// Another ICE restart after one whose answer came but did not bring the path back (ICE checks take a second or
  /// two on a relay; the candidates of the new network may have been missing from the first).
  @visibleForTesting
  Duration callRestartAfterAnswer = const Duration(seconds: 3);

  /// The path dropped mid-call: "Reconnecting…", an ICE restart from the caller (one side offers, so the two never
  /// collide), and an end after [callReconnectLimit] without a path. A contact's older app that cannot restart simply
  /// ends the call on its side as before.
  void _pathLost(ActiveCall c, {required bool failed}) {
    c.stage = CallStage.reconnecting;
    c.trace.mark('reconnecting');
    if (c._giveUp == null) unawaited(_readServersAgain());
    c._giveUp ??= Timer(callReconnectLimit, () => _reconnectGaveUp(c));
    if (!c.outgoing) return; // the callee answers the caller's restart
    if (failed) {
      unawaited(_restartIce(c));
    } else {
      c._restartTimer ??= Timer(callRestartDelay, () => unawaited(_restartIce(c)));
    }
  }

  /// The network that broke the media most likely broke the node's server connections too, and the restart's offer
  /// and answer travel through the mailboxes (D-201): the node reads them again at once, on fresh connections
  /// (`mailbox_fetch`), instead of waiting up to 40 s for its long poll on the old network to time out.
  Future<void> _readServersAgain() async {
    try {
      await daemon.mailboxFetch(timeoutMs: 8000);
    } on Object catch (e) {
      // Locked meanwhile, or a core before mailbox_fetch: its own long poll reads them later
      debugPrint('call: mailbox_fetch: ${e.runtimeType}');
    }
  }

  Future<void> _restartIce(ActiveCall c) async {
    c._restartTimer?.cancel();
    c._restartTimer = null;
    final p = c.peer;
    final id = c.id;
    if (c.over || activeCall != c || c.stage != CallStage.reconnecting || c._restarting) return;
    if (c._restartUnanswered || p is! CallPeerRestart || id == null) return;
    c._restarting = true;
    c._restartUnanswered = true;
    c._holdOut = true;
    var sent = false;
    try {
      c.trace
        ..mark('ice_restart')
        ..iceRestarts += 1;
      final sdp = await (p as CallPeerRestart).restartOffer();
      if (c.over) return;
      await daemon.callRenegotiate(id, kind: 'offer', sdp: sdp);
      sent = true;
    } on Object catch (e) {
      debugPrint('call: ICE restart not sent: ${e.runtimeType}');
    } finally {
      c._restarting = false;
      c._holdOut = false;
      if (!sent) c._restartUnanswered = false;
      if (!c.over && activeCall == c) {
        unawaited(_flushCandidates(c));
        // Sent: the answer times the next one. Not sent: try again later.
        if (!sent && c.stage == CallStage.reconnecting) {
          c._restartTimer ??= Timer(callRestartEvery, () => unawaited(_restartIce(c)));
        }
      }
    }
  }

  /// The callee's side of an ICE restart: the caller's new offer answered over the call's signalling.
  Future<void> _answerRestart(ActiveCall c, CallPeer peer, String offer) async {
    c._holdOut = true;
    c.trace.mark('ice_restart_offered');
    try {
      final sdp = await peer.answer(offer);
      if (c.over) return;
      await daemon.callRenegotiate(c.id!, kind: 'answer', sdp: sdp);
    } on Object catch (e) {
      debugPrint('call: ICE restart not answered: ${e.runtimeType}');
    } finally {
      c._holdOut = false;
      if (!c.over) unawaited(_flushCandidates(c));
    }
  }

  /// How long a camera added mid-call waits for the contact's answer before the call stays voice only (an older app
  /// on the other side never answers an offer from the callee, or none at all).
  @visibleForTesting
  Duration callVideoWait = const Duration(seconds: 8);

  /// One tap on the camera in a voice call (FaceTime, WhatsApp): the camera joins, the screen switches to video, and
  /// a new offer over the call's `renegotiate` step carries it to the contact (CALLS.md §2.13).
  Future<void> _startVideo(ActiveCall c) async {
    final p = c.peer;
    if (p is! CallPeerVideo || c.id == null || c.over || c._offerPending || c.stage != CallStage.connected) return;
    final v = p as CallPeerVideo;
    if (!await v.addCamera()) return;
    if (c.over) return;
    c
      ..hasCamera = true
      ..cameraOn = true
      ..video = true
      .._cameraUsed = true
      ..speakerOn = true;
    _syncScreen(c);
    _syncPip(c);
    _tellState(c);
    safeNotify();
    await _offerVideo(c, v);
  }

  Future<void> _offerVideo(ActiveCall c, CallPeerVideo v) async {
    c._offerPending = true;
    c._holdOut = true;
    c.trace.mark('video_offer');
    try {
      final sdp = await v.renegotiateOffer();
      if (c.over) return;
      await daemon.callRenegotiate(c.id!, kind: 'offer', sdp: sdp);
    } on Object catch (e) {
      debugPrint('call: the video offer was not sent: ${e.runtimeType}');
    } finally {
      c._holdOut = false;
      if (!c.over) unawaited(_flushCandidates(c));
    }
    if (c.over || !c._offerPending) return;
    c._videoWait?.cancel();
    c._videoWait = Timer(callVideoWait, () => unawaited(_videoRefused(c, v)));
  }

  /// No answer to the camera's offer: the call goes on with voice only, and a short note says why.
  Future<void> _videoRefused(ActiveCall c, CallPeerVideo v) async {
    if (c.over || !c._offerPending) return;
    c._offerPending = false;
    c.trace.mark('video_refused');
    try {
      await v.rollback();
      await v.dropCamera();
    } on Object catch (e) {
      debugPrint('call: the camera was not taken back: ${e.runtimeType}');
    }
    if (c.over) return;
    c
      ..hasCamera = false
      ..cameraOn = false
      ..video = c._remoteVideo
      .._cameraUsed = false
      ..videoRefused = true;
    c._refusedNote?.cancel();
    c._refusedNote = Timer(const Duration(seconds: 5), () {
      c.videoRefused = false;
      safeNotify();
    });
    _syncScreen(c);
    _tellState(c);
    safeNotify();
  }

  /// The callee offered its camera while the caller's offer crossed it: the caller's wins; the callee's goes again.
  Future<void> _answerOverOwnOffer(ActiveCall c, CallPeer peer, String offer) async {
    c._offerPending = false;
    c._videoWait?.cancel();
    try {
      if (peer is CallPeerVideo) await (peer as CallPeerVideo).rollback();
    } on Object catch (e) {
      debugPrint('call: own offer not rolled back: ${e.runtimeType}');
    }
    await _answerRestart(c, peer, offer);
    if (!c.over && peer is CallPeerVideo && c.hasCamera) await _offerVideo(c, peer as CallPeerVideo);
  }

  /// Picture in Picture is ready once a video call is connected, and for a voice call once it becomes video
  /// (CALLS.md §2.12, §2.13).
  void _syncPip(ActiveCall c) {
    if (!c.video || c._pip || c.peer == null || c.over) return;
    if (c.stage != CallStage.connected && c.stage != CallStage.reconnecting) return;
    c._pip = true;
    unawaited(callPip?.start(c.peer!).catchError((Object e) => debugPrint('call: no pip: ${e.runtimeType}')));
  }

  /// The contact's picture arrived in a voice call (its first decoded frame, never a track alone): the screen shows
  /// it. The sound stays where it is: on the earpiece unless the person taps Speaker or turns the own camera on
  /// (WhatsApp asks before a voice call becomes video too), and the screen still darkens at the ear.
  void _remoteVideoStarted(ActiveCall c) {
    c._remoteVideo = true;
    if (c.over || c.video) return;
    c.video = true;
    _syncScreen(c);
    _syncPip(c);
    _tellState(c);
    safeNotify();
  }

  void _reconnectGaveUp(ActiveCall c) {
    c._giveUp = null;
    if (c.over || activeCall != c || c.stage != CallStage.reconnecting) return;
    c.trace.mark('reconnect_gave_up');
    unawaited(() async {
      if (c.id != null) await _hangupQuietly(c.id!, 'failed');
      await _end(c, 'failed', by: CallEndedBy.path);
    }());
  }

  /// Sends the gathered candidates in one `call_ice` once the call has an id; a batch at a time, in order.
  Future<void> _flushCandidates(ActiveCall c) async {
    if (c._flushing || c._holdOut || c.id == null || c.over || (c.outgoing && !c._offerTaken)) return;
    c._flushing = true;
    try {
      // Candidates come in a burst: a short wait sends them together.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      while (!c.over && !c._holdOut && (c._outQueue.isNotEmpty || c._outEnd)) {
        final batch = c._outQueue.take(64).toList();
        c._outQueue.removeRange(0, batch.length);
        final end = c._outEnd && c._outQueue.isEmpty;
        if (end) c._outEnd = false;
        try {
          await daemon.callIce(c.id!, batch, end: end);
        } on Object catch (e) {
          debugPrint('call: candidates not sent: ${e.runtimeType}');
        }
      }
    } finally {
      c._flushing = false;
    }
  }

  Future<void> _control(Future<void> Function(ActiveCall c, CallPeer p) op) async {
    final c = activeCall;
    final p = c?.peer;
    if (c == null || p == null || c.over) return;
    try {
      await op(c, p);
    } on Object catch (e) {
      debugPrint('call: control failed: ${e.runtimeType}');
    }
    _syncScreen(c);
    _tellState(c);
    safeNotify();
  }

  void _setCall(ActiveCall c) {
    final old = activeCall;
    if (old != null) {
      old._clear?.cancel();
      unawaited(_release(old));
    }
    activeCall = c;
    _syncScreen(c);
    safeNotify();
  }

  /// The daemon's 4 emoji of the call: exactly 4 short strings, or none.
  static bool _takeEmoji(ActiveCall c, CallInfo info) {
    final e = info.sasEmoji;
    if (e.length != 4 || !e.every((x) => x.isNotEmpty && x.length <= 8) || listEquals(e, c.emoji)) return false;
    c.emoji = List.unmodifiable(e);
    return true;
  }

  /// Tells the contact this side's microphone, camera and reception (call_inband.dart), only when it changed.
  void _tellState(ActiveCall c) {
    final p = c.peer;
    if (p is! CallInBand || c.over) return;
    final s = CallSideState(mic: !c.muted, camera: !c.video || c.cameraOn, quality: c.bars, paused: c.paused);
    if (s == c._told) return;
    c._told = s;
    unawaited((p as CallInBand).sendState(s).catchError((Object e) => debugPrint('call: state not sent: ${e.runtimeType}')));
  }

  /// How often each side scores what it receives and tells the other (CALLS.md §2.10).
  @visibleForTesting
  Duration callQualityEvery = const Duration(seconds: 2);

  void _startMeasuring(ActiveCall c) {
    if (c._measuring != null || c.peer is! CallInBand) return;
    var busy = false;
    c._measuring = Timer.periodic(callQualityEvery, (_) async {
      final p = c.peer;
      if (busy || p is! CallInBand || c.over || activeCall != c) return;
      busy = true;
      try {
        final n = await (p as CallInBand).statsCounters();
        if (n == null || c.over) return;
        final remote = c.remote;
        final b = c._meter.add(n, expectVideo: c.video && (remote == null || (remote.camera && !remote.paused)));
        if (b == c.bars) return;
        c.bars = b;
        _tellState(c);
        safeNotify();
      } on Object catch (e) {
        debugPrint('call: no statistics: ${e.runtimeType}');
      } finally {
        busy = false;
      }
    });
  }

  /// FaceTime and WhatsApp keep the screen on through a video call and a call on the speaker, and darken it at the
  /// ear through the earpiece (also while only the contact's picture shows: the phone may still be at the ear);
  /// nothing while a call only rings here, and both off once it is over.
  void _syncScreen(ActiveCall c) {
    final live = !c.over && c.stage != CallStage.incoming;
    final want = (live && (c.video || c.speakerOn), live && !c.hasCamera && !c.speakerOn);
    if (want == c._screen) return;
    c._screen = want;
    unawaited(callSystem?.screen(keepOn: want.$1, proximity: want.$2).catchError((Object _) {}));
  }

  /// Numbers the calls that ended before the daemon gave them an id (their history entries).
  int _localCalls = 0;

  Future<void> _end(ActiveCall c, String reason, {CallEndedBy by = CallEndedBy.app}) async {
    if (c.over) return;
    c.stage = CallStage.ended;
    c.endReason = reason;
    recordCall(CallLogEntry(
        id: c.id ?? 'local-${c.startedAt.millisecondsSinceEpoch}-${++_localCalls}',
        linkId: c.linkId,
        outgoing: c.outgoing,
        video: c._cameraUsed,
        atMs: c.startedAt.millisecondsSinceEpoch,
        answered: c.connectedAt != null,
        reason: reason,
        durationMs: c.connectedAt == null ? null : DateTime.now().difference(c.connectedAt!).inMilliseconds));
    c.trace
      ..mark('ended')
      ..endedBy ??= by;
    _syncRingback(c);
    _syncScreen(c);
    if (c._pip) unawaited(callPip?.stop().catchError((Object _) {}));
    onCallEnded(c, reason);
    if (c.id != null) unawaited(callSystem?.ended(c.id!, reason).catchError((Object _) {}));
    safeNotify();
    // The path's kinds and counts before the peer closes: what the report says about the network (CALLS.md §2.9).
    if (c.peer case final CallPeerFacts p when c.reportable || c.connectedAt != null) {
      try {
        c.trace.path =
            (await p.pathFacts().timeout(const Duration(seconds: 1))).withEarlier(c.trace.lastPath, c.trace.lastPathMs);
      } on Object catch (e) {
        debugPrint('call: no path facts: ${e.runtimeType}');
        c.trace.path = c.trace.lastPath;
      }
    }
    await _release(c);
    callOver();
    final badly = onCallEndedBadly;
    if (badly != null && c.endedBadly) {
      unawaited(() async {
        try {
          badly(await _reportOf(c));
        } on Object catch (e) {
          debugPrint('call: the report was not handed over: ${e.runtimeType}');
        }
      }());
    }
    // A failed call's screen stays until it is closed: the report is sent from it (FaceTime keeps "Call Failed" too).
    if (c.reportable) return;
    // A call that connected keeps its screen with its Call report button until Close or [callReportLinger].
    c._clear = Timer(c.connectedAt != null ? callReportLinger : callEndLinger, () {
      if (activeCall == c) {
        activeCall = null;
        safeNotify();
      }
    });
  }

  /// Keep an ended call's screen until [dismissCall] (the person opened its report).
  void keepEndedCall() {
    final c = activeCall;
    if (c == null || !c.over) return;
    c._clear?.cancel();
  }

  /// Close an ended call's screen (a failed call's stays until this).
  void dismissCall() {
    final c = activeCall;
    if (c == null || !c.over) return;
    c._clear?.cancel();
    activeCall = null;
    safeNotify();
  }

  /// The report of the ended call on the screen: technical lines with no address, name, key or message
  /// ([callReport]); `null` when there is no ended call.
  Future<String?> callReportText() async {
    final c = activeCall;
    if (c == null || !c.over) return null;
    return _reportOf(c);
  }

  /// Called once for every call that ends badly ([ActiveCall.endedBadly]: `failed`, `error`, `no_relay`, a dropped
  /// path included once its reconnect gave up), with the same report text as Send call report ([callReport]: kinds,
  /// counts and times only; no address, port, relay name, credential, contact name, link id or message). Set by
  /// whatever forwards reports (the Support contact, CALLS.md §2.9); `null`: nothing is forwarded. It runs after the
  /// call's media closed and must not throw into the call.
  void Function(String report)? onCallEndedBadly;

  Future<String> _reportOf(ActiveCall c) async {
    var device = computerFacts();
    try {
      final f = await callSystem?.facts().timeout(const Duration(seconds: 2));
      if (f != null) device = {...device, ...f};
    } on Object catch (e) {
      debugPrint('call: no device facts: ${e.runtimeType}');
    }
    return callReport(
        trace: c.trace,
        outgoing: c.outgoing,
        video: c.video,
        relayOnly: c.relayOnly,
        reason: c.endReason ?? 'ended',
        callId: c.id,
        device: device);
  }

  /// The ringback plays while an outgoing call whose offer reached the contact is not answered: in "Ringing…", and in
  /// "Calling…" when the contact's device does not say it rings (a contact that shares no presence, PROTOCOL §30.1).
  void _syncRingback(ActiveCall c) {
    final on = c.outgoing &&
        c.offerReached &&
        !c.over &&
        (c.stage == CallStage.calling || c.stage == CallStage.ringing);
    final id = c.id;
    if (on == c._ringback || id == null) return;
    c._ringback = on;
    unawaited(callSystem?.ringback(id, on: on).catchError((Object _) {}));
  }

  /// A call ended on this device, with [reason]: the model reports failures to Support (D-183).
  void onCallEnded(ActiveCall c, String reason) {}

  Future<void> _release(ActiveCall c) async {
    c._stopTimers();
    c._measuring?.cancel();
    c._measuring = null;
    for (final s in c._subs) {
      await s.cancel();
    }
    c._subs.clear();
    final p = c.peer;
    c.peer = null;
    if (p != null) {
      try {
        await p.close();
      } on Object catch (_) {}
    }
  }

  Future<void> _hangupQuietly(String id, String reason) async {
    try {
      await daemon.callHangup(id, reason);
    } on Object catch (_) {
      // The call is already over at the daemon (ended, timed out): nothing left to tell.
    }
  }

  static CallStage? _stageOf(CallInfo info) => switch (info.phase) {
        CallPhase.calling => CallStage.calling,
        CallPhase.ringing => CallStage.ringing,
        CallPhase.answered => CallStage.connecting,
        _ => null,
      };

  /// Stages only move forward (an event that arrives late does not take the screen back).
  static bool _advances(CallStage from, CallStage to) => to.index > from.index;
}

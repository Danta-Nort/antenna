// SPDX-License-Identifier: AGPL-3.0-only
// The app's WebRTC for calls (D-157, CALLS.md §2.1, §2.6): libwebrtc through flutter_webrtc on iOS, macOS and Android.
// One peer connection per call over the relays the daemon minted tickets for; relay-only when the daemon says so
// (levels 1–2). Quality as CALLS.md §2.6 asks: the microphone with libwebrtc's echo cancellation, noise suppression and
// gain control; Opus with in-band FEC (libwebrtc's default, kept); audio sent at high network priority, so congestion
// takes the picture first. Video as call_video.dart sets it: hardware H.264 High (HEVC only when a build asks); the
// front camera's 1080p at 30 fps; a 1 Mbit/s start and up to 3.5 Mbit/s on UDP, 360p and 500 kbit/s on a TCP/TLS relay;
// under a falling estimate frame rate and resolution give way together (`balanced`), never a slideshow. Nothing here
// logs an SDP or a candidate.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../protocol/x_control.dart';
import '../state/call_inband.dart';
import '../state/call_quality.dart';
import '../state/call_report.dart';
import '../state/calls.dart';
import '../state/remote_video.dart';
import 'call_video.dart';
import 'webrtc_inband.dart';

/// The platforms with calls: iOS, macOS and Android (the vendored plugin has only these, `third_party/flutter_webrtc`).
CallEngine? platformCallEngine() => !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.android)
    ? WebRtcEngine()
    : null;

class WebRtcEngine implements CallEngine {
  /// [forceRelay]: relay candidates only whatever the daemon allows (a live test proving the relay path; it can only
  /// narrow what the daemon allows, never widen it).
  WebRtcEngine({this.forceRelay = false});

  final bool forceRelay;

  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) async {
    final MediaStream local;
    try {
      local = await navigator.mediaDevices.getUserMedia({
        'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
        'video': video ? callCameraConstraints : false,
      });
    } on PlatformException catch (e) {
      debugPrint('call: media refused: ${e.code}');
      throw CallMediaDenied(video);
    }
    final pc = await createPeerConnection({
      'iceServers': [for (final s in servers) s.toWebRtc()],
      'iceTransportPolicy': relayOnly || forceRelay ? 'relay' : 'all',
      'bundlePolicy': 'max-bundle',
      'rtcpMuxPolicy': 'require',
      'sdpSemantics': 'unified-plan',
      // A phone that changes networks keeps gathering, so a new path can be found without a new offer.
      'continualGatheringPolicy': 'gather_continually',
    });
    final peer = WebRtcPeer._(pc, local, video);
    await peer._init();
    return peer;
  }
}

class WebRtcPeer implements CallPeer, CallPeerFacts, CallPeerRestart, CallInBand, CallPeerVideo {
  WebRtcPeer._(this._pc, this._local, this._video);

  final RTCPeerConnection _pc;
  final MediaStream _local;

  /// This side sends video: from the start, or since its camera joined mid-call ([addCamera]).
  bool _video;
  final _remoteVideoStarts = StreamController<void>.broadcast();
  final _candidates = StreamController<CallCandidate?>.broadcast();
  final _states = StreamController<CallPathState>.broadcast();
  final List<CallCandidate> _early = [];
  bool _remoteSet = false;
  bool _closed = false;

  /// Each side's microphone, camera and reception, inside the call (call_inband.dart).
  final _inBand = CallStateChannel();

  /// The renderers the call screen shows.
  final RTCVideoRenderer localView = RTCVideoRenderer();
  final RTCVideoRenderer remoteView = RTCVideoRenderer();

  /// The remote video arrived: its first frame was decoded (the screen shows it instead of the name).
  final ValueNotifier<bool> remoteVideo = ValueNotifier(false);

  /// A remote video track counts only once its frames arrive (remote_video.dart).
  late final RemoteVideoWatch _remoteFrames = RemoteVideoWatch(framesDecoded: _framesDecoded, onStarted: () {
    if (_closed) return;
    remoteVideo.value = true;
    if (!_remoteVideoStarts.isClosed) _remoteVideoStarts.add(null);
  });

  Future<int> _framesDecoded() async {
    if (_closed) return 0;
    var n = 0;
    for (final r in await _pc.getStats()) {
      if (r.type != 'inbound-rtp' || (r.values['kind'] ?? r.values['mediaType']) != 'video') continue;
      final f = r.values['framesDecoded'];
      if (f is num) n += f.toInt();
    }
    return n;
  }

  /// The contact's video track, for Picture in Picture (call_pip.dart).
  String? remoteVideoTrackId;

  Future<void> _init() async {
    await localView.initialize();
    await remoteView.initialize();
    remoteView.onFirstFrameRendered = _remoteFrames.frameRendered;
    if (_video) localView.srcObject = _local;
    _pc.onIceCandidate = (c) {
      final cand = c.candidate;
      if (cand == null || cand.isEmpty) return;
      _candidates.add(CallCandidate(candidate: cand, mid: c.sdpMid ?? '0', index: c.sdpMLineIndex));
    };
    _pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete) _candidates.add(null);
    };
    _pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected && _video) {
        _fitTimer?.cancel();
        _fitTimer = Timer(const Duration(seconds: 1), () => unawaited(_fitPath()));
      }
      if (_closed) return;
      _states.add(switch (s) {
          RTCPeerConnectionState.RTCPeerConnectionStateConnected => CallPathState.connected,
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected => CallPathState.disconnected,
          RTCPeerConnectionState.RTCPeerConnectionStateFailed => CallPathState.failed,
          RTCPeerConnectionState.RTCPeerConnectionStateClosed => CallPathState.closed,
          _ => CallPathState.connecting,
        });
    };
    _pc.onDataChannel = _inBand.take;
    _pc.onTrack = (e) {
      if (e.streams.isNotEmpty) remoteView.srcObject = e.streams.first;
      if (e.track.kind == 'video') {
        remoteVideoTrackId = e.track.id;
        _remoteFrames.trackArrived();
      }
    };
    for (final t in _local.getTracks()) {
      final sender = await _pc.addTrack(t, _local);
      if (t.kind == 'video') _videoSender = sender;
      await _tune(sender, t.kind == 'audio');
    }
    if (_video) await _preferCodecs();
    if (_video) await Helper.setSpeakerphoneOn(true);
  }

  RTCRtpSender? _videoSender;
  VideoLimits _limits = videoLimitsUdp;
  Timer? _fitTimer;

  /// HEVC only between iPhones: every iPhone that runs the app encodes and decodes it in hardware; a Mac may not.
  static bool get _hevcHere => callHevc && defaultTargetPlatform == TargetPlatform.iOS;

  /// The codec order of call_video.dart, set before the offer or the answer is made. Best effort: on an error the
  /// order without HEVC is tried, then libwebrtc's default stays.
  Future<void> _preferCodecs() async {
    try {
      final send = (await getRtpSenderCapabilities('video')).codecs ?? const [];
      final recv = (await getRtpReceiverCapabilities('video')).codecs ?? const [];
      final transceivers = await _pc.getTransceivers();
      final t = transceivers
          .where((t) => t.sender.senderId == _videoSender?.senderId || t.sender.track?.kind == 'video')
          .firstOrNull;
      if (t == null) return;
      for (final hevc in {_hevcHere, false}) {
        final order = preferredVideoCodecs(send, recv, (c) => (mimeType: c.mimeType, fmtp: c.sdpFmtpLine), hevc: hevc);
        if (order == null) return;
        try {
          await t.setCodecPreferences(order);
          debugPrint('call: video codecs ${order.take(2).map((c) => c.mimeType).join(', ')}');
          return;
        } on Object catch (e) {
          debugPrint('call: codec order refused (hevc $hevc): ${e.runtimeType}');
        }
      }
    } on Object catch (e) {
      debugPrint('call: codec order kept: ${e.runtimeType}');
    }
  }

  /// The encoder's limits for the path now in use: a TCP/TLS relay gets the low ones (CALLS.md §2.6). Checked a
  /// second after every connect, so a restart onto another path is followed.
  Future<void> _fitPath() async {
    final sender = _videoSender;
    if (sender == null || _closed) return;
    try {
      final reports = await _pc.getStats();
      final byId = {for (final r in reports) r.id: r};
      Object? pairId;
      for (final r in reports) {
        if (r.type == 'transport' && r.values['selectedCandidatePairId'] is String) {
          pairId = r.values['selectedCandidatePairId'];
        }
      }
      pairId ??= reports
          .where((r) => r.type == 'candidate-pair' && r.values['nominated'] == true && r.values['state'] == 'succeeded')
          .firstOrNull
          ?.id;
      final local = byId[byId[pairId]?.values['localCandidateId']]?.values;
      if (local == null) return;
      final limits = videoLimitsFor(protocol: local['protocol'], relayProtocol: local['relayProtocol']);
      if (limits == _limits) return;
      _limits = limits;
      await _tune(sender, false);
      debugPrint('call: video limits ${limits.maxBitrate} bit/s, scale ${limits.scaleDown}');
    } on Object catch (e) {
      debugPrint('call: video limits kept: ${e.runtimeType}');
    }
  }

  /// CALLS.md §2.6: audio first, the picture bends: video within [_limits], and under a falling estimate libwebrtc
  /// lowers frame rate and resolution together (`balanced`, as FaceTime: smooth, never a slideshow; the owner's word
  /// 2026-12-01). Best effort: an SDK without a field keeps its default.
  Future<void> _tune(RTCRtpSender sender, bool audio) async {
    try {
      final p = sender.parameters;
      final encodings = p.encodings;
      if (encodings != null) {
        for (final e in encodings) {
          if (audio) {
            e.networkPriority = RTCPriorityType.high;
            e.priority = RTCPriorityType.high;
          } else {
            e
              ..maxBitrate = _limits.maxBitrate
              ..scaleResolutionDownBy = _limits.scaleDown
              ..maxFramerate = _limits.maxFramerate;
          }
        }
      }
      if (!audio) p.degradationPreference = RTCDegradationPreference.BALANCED;
      await sender.setParameters(p);
    } on Object catch (e) {
      debugPrint('call: sender settings kept: ${e.runtimeType}');
    }
  }

  /// Packets received per kind (`inbound-rtp`): what a live test checks to know media arrived.
  Future<Map<String, int>> receivedPackets() async {
    final out = <String, int>{};
    for (final r in await _pc.getStats()) {
      if (r.type != 'inbound-rtp') continue;
      final kind = (r.values['kind'] ?? r.values['mediaType'])?.toString() ?? '?';
      final n = r.values['packetsReceived'];
      out[kind] = (out[kind] ?? 0) + (n is num ? n.toInt() : 0);
    }
    return out;
  }

  /// Packets sent per kind (`outbound-rtp`): what a live test logs to tell "not sent" from "lost on the way".
  Future<Map<String, int>> sentPackets() async {
    final out = <String, int>{};
    for (final r in await _pc.getStats()) {
      if (r.type != 'outbound-rtp') continue;
      final kind = (r.values['kind'] ?? r.values['mediaType'])?.toString() ?? '?';
      final n = r.values['packetsSent'];
      out[kind] = (out[kind] ?? 0) + (n is num ? n.toInt() : 0);
    }
    return out;
  }

  /// The type of this side's candidate on the path in use (`host`, `srflx`, `prflx`, `relay`), `null` before one.
  Future<String?> pathType() async {
    final reports = await _pc.getStats();
    final byId = {for (final r in reports) r.id: r};
    for (final r in reports) {
      if (r.type != 'candidate-pair' || r.values['state'] != 'succeeded' || r.values['nominated'] != true) continue;
      final local = byId[r.values['localCandidateId']];
      return local?.values['candidateType']?.toString();
    }
    return null;
  }

  /// The path's kinds and counts for a call report; [CallPathFacts.fromStats] keeps no address, port or relay name.
  @override
  Future<CallPathFacts> pathFacts() async {
    final reports = await _pc.getStats();
    return CallPathFacts.fromStats([for (final r in reports) (id: r.id, type: r.type, values: r.values)]);
  }

  @override
  Stream<CallCandidate?> get candidates => _candidates.stream;

  @override
  Stream<CallPathState> get pathStates => _states.stream;

  /// The SDP to send: tuned ([tuneSdp]), with a log line if a video codec lost its recovery feedback.
  static String _send(String sdp) {
    final weak = videoCodecsWithoutRecovery(sdp);
    if (weak.isNotEmpty) debugPrint('call: no NACK/PLI/transport-cc for ${weak.join(', ')}');
    return tuneSdp(sdp);
  }

  @override
  Stream<CallSideState> get remoteStates => _inBand.states;

  @override
  Future<void> sendState(CallSideState state) => _inBand.send(state);

  @override
  Future<CallStatsCounters?> statsCounters() async => _closed ? null : callStatsCounters(await _pc.getStats());

  @override
  Future<String> offer() async {
    await _inBand.open(_pc);
    final o = await _pc.createOffer();
    await _pc.setLocalDescription(o);
    return _send(o.sdp ?? '');
  }

  @override
  Stream<void> get remoteVideoStarts => _remoteVideoStarts.stream;

  /// The camera joins a voice call (CALLS.md §2.13): its track goes into the call's stream and the peer connection
  /// (reusing a video transceiver the contact's offer brought, if any) with the video settings of a video call.
  @override
  Future<bool> addCamera() async {
    if (_videoSender != null) return true;
    try {
      final cam = await navigator.mediaDevices.getUserMedia({'audio': false, 'video': callCameraConstraints});
      final track = cam.getVideoTracks().firstOrNull;
      if (track == null) return false;
      await _local.addTrack(track);
      final sender = await _pc.addTrack(track, _local);
      _videoSender = sender;
      _video = true;
      await _tune(sender, false);
      await _preferCodecs();
      localView.srcObject = _local;
      await Helper.setSpeakerphoneOn(true);
      return true;
    } on Object catch (e) {
      debugPrint('call: the camera did not join: ${e.runtimeType}');
      return false;
    }
  }

  @override
  Future<void> dropCamera() async {
    final sender = _videoSender;
    _videoSender = null;
    _video = false;
    for (final t in _local.getVideoTracks()) {
      await _local.removeTrack(t);
      await t.stop();
    }
    if (sender != null) {
      try {
        await _pc.removeTrack(sender);
      } on Object catch (e) {
        debugPrint('call: the camera track stays: ${e.runtimeType}');
      }
    }
  }

  @override
  Future<String> renegotiateOffer() async {
    final o = await _pc.createOffer();
    await _pc.setLocalDescription(o);
    return _send(o.sdp ?? '');
  }

  @override
  Future<void> rollback() => _pc.setLocalDescription(RTCSessionDescription('', 'rollback'));

  @override
  Future<String> restartOffer() async {
    // The contact's candidates for the new credentials wait for its answer, like the first ones did.
    _remoteSet = false;
    await _pc.restartIce();
    final o = await _pc.createOffer();
    await _pc.setLocalDescription(o);
    return _send(o.sdp ?? '');
  }

  @override
  Future<String> answer(String offerSdp) async {
    // Also the answer to an ICE restart: candidates that come meanwhile wait for the new remote description.
    _remoteSet = false;
    await _pc.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
    await _remoteReady();
    final a = await _pc.createAnswer();
    await _pc.setLocalDescription(a);
    return _send(a.sdp ?? '');
  }

  @override
  Future<void> accept(String answerSdp) async {
    await _pc.setRemoteDescription(RTCSessionDescription(answerSdp, 'answer'));
    await _remoteReady();
  }

  Future<void> _remoteReady() async {
    _remoteSet = true;
    for (final c in _early) {
      await _add(c);
    }
    _early.clear();
  }

  @override
  Future<void> addCandidate(CallCandidate c) async {
    if (!_remoteSet) {
      _early.add(c);
      return;
    }
    await _add(c);
  }

  Future<void> _add(CallCandidate c) => _pc.addCandidate(RTCIceCandidate(c.candidate, c.mid, c.index));

  @override
  Future<void> setMuted(bool muted) async {
    for (final t in _local.getAudioTracks()) {
      t.enabled = !muted;
    }
  }

  @override
  Future<void> setCamera(bool on) async {
    for (final t in _local.getVideoTracks()) {
      t.enabled = on;
    }
  }

  @override
  Future<bool?> flipCamera() async {
    final tracks = _local.getVideoTracks();
    // The plugin answers once the new camera has started: whether it is the front one.
    return tracks.isEmpty ? null : Helper.switchCamera(tracks.first);
  }

  @override
  Future<void> setSpeaker(bool on) => Helper.setSpeakerphoneOn(on);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _fitTimer?.cancel();
    _remoteFrames.close();
    for (final t in _local.getTracks()) {
      await t.stop();
    }
    await _local.dispose();
    await _inBand.close();
    await _remoteVideoStarts.close();
    await _pc.close();
    localView.srcObject = null;
    remoteView.srcObject = null;
    await localView.dispose();
    await remoteView.dispose();
    await _candidates.close();
    await _states.close();
  }
}

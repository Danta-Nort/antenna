// SPDX-License-Identifier: AGPL-3.0-only
// Group calls through the SFU with flutter_webrtc (D-210; experimental; the phone). One signalling connection
// (sfu_signal.dart) and two peer connections, as LiveKit has them: the publisher's (this device's microphone and
// camera, offered by this side) and the subscriber's (everyone else's, offered by the SFU). Every sender gets its frame
// cryptor before the offer that carries it, and nothing is published before this device's own key is in the cryptor
// at the index it sends with (fail closed). Receivers get their cryptor as soon as the participant they belong to is
// known. ICE: the SFU's own address directly, and the node's TURN relays (UDP and TLS 443) when UDP is blocked, as in
// 1:1 calls. Nothing here logs an SDP, a candidate, a token or a key.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../protocol/x_control.dart';
import '../state/group_call.dart';
import 'call_video.dart';
import 'group_call_crypto.dart';

/// The platforms with group calls: the phones, the iPhone and Android, with the same WebRTC SDK and its frame cryptor
/// (the computer's window gets no keys, D-203).
GroupCallEngine? platformGroupCallEngine() => !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android)
    ? WebRtcGroupCallEngine()
    : null;

class WebRtcGroupCallEngine implements GroupCallEngine {
  @override
  Future<GroupCallMedia> connect(GroupCallConnect c) async {
    final signal = await SfuSignal.connect(c.sfu, c.token);
    try {
      final crypto = await WebrtcGroupCallCrypto.create(c.identity);
      Future<RTCPeerConnection> pc() => createPeerConnection({
            'iceServers': [for (final s in c.iceServers) s.toWebRtc()],
            'iceTransportPolicy': 'all',
            'bundlePolicy': 'max-bundle',
            'rtcpMuxPolicy': 'require',
            'sdpSemantics': 'unified-plan',
            'continualGatheringPolicy': 'gather_continually',
          });
      final media = WebRtcGroupCall._(signal, crypto, await pc(), await pc(), c.identity);
      await media._init();
      return media;
    } on Object {
      await signal.close();
      rethrow;
    }
  }
}

/// One side's peer connection with the candidates that wait: this side's until its description has gone out (the SFU
/// matches a candidate to the description it knows), the SFU's until the remote description is set.
final class _Leg {
  _Leg(this.pc, this.target);
  final RTCPeerConnection pc;
  final SfuTarget target;
  bool described = false;
  bool remoteSet = false;
  final List<String> own = [];
  final List<RTCIceCandidate> theirs = [];
}

class WebRtcGroupCall implements GroupCallMedia {
  WebRtcGroupCall._(this._signal, this._crypto, RTCPeerConnection pub, RTCPeerConnection sub, this._identity)
      : _pub = _Leg(pub, SfuTarget.publisher),
        _sub = _Leg(sub, SfuTarget.subscriber);

  final SfuSignal _signal;
  final WebrtcGroupCallCrypto _crypto;
  final _Leg _pub;
  final _Leg _sub;
  final String _identity;
  StreamSubscription<SfuResponse>? _responses;
  MediaStream? _local;
  bool _closed = false;

  // The key indices this device's own key is at, and the index it sends with: publish() needs both to agree.
  final Set<int> _ownKeys = {};
  int? _sendIndex;

  // SFU participant ID (PA_…) → the identity of its join; receivers wait for it.
  final Map<String, String> _identities = {};
  final Map<String, List<RTCRtpReceiver>> _waiting = {};
  final Map<String, Completer<String>> _published = {};
  final Map<String, String> _trackSids = {};

  /// Each participant's video, by identity; the screen shows it.
  final Map<String, RTCVideoRenderer> views = {};
  final RTCVideoRenderer localView = RTCVideoRenderer();
  final Map<String, bool> _remote = {};

  /// The video receivers, each with the SFU participant ID it belongs to (for [decodedFrames]).
  final List<(String, RTCRtpReceiver)> _videoReceivers = [];
  final _changes = StreamController<void>.broadcast();

  @override
  Map<String, bool> get remote => Map.unmodifiable(_remote);

  @override
  Stream<void> get changes => _changes.stream;

  Future<void> _init() async {
    await localView.initialize();
    for (final leg in [_pub, _sub]) {
      leg.pc.onIceCandidate = (c) {
        final cand = c.candidate;
        if (cand == null || cand.isEmpty) return;
        final j = sfuCandidateJson(cand, c.sdpMid, c.sdpMLineIndex);
        if (leg.described) {
          _signal.trickle(j, leg.target);
        } else {
          leg.own.add(j);
        }
      };
    }
    _sub.pc.onTrack = (e) {
      if (e.streams.isEmpty) return;
      final stream = e.streams.first;
      // LiveKit names a subscribed stream "<participant ID>|<track ID>"
      final participant = stream.id.split('|').first;
      final identity = _identities[participant];
      if (identity == null) {
        (_waiting[participant] ??= []).add(e.receiver!);
      } else {
        unawaited(_crypto.protectReceiver(e.receiver!, identity));
      }
      if (e.track.kind == 'video') _videoReceivers.add((participant, e.receiver!));
      unawaited(_show(participant, stream, e.track));
    };
    for (final p in _signal.join.others) {
      _known(p);
    }
    _responses = _signal.responses.listen(_on);
  }

  /// The frames of each participant's video decoded here so far, by the identity of their join: a frame decodes only
  /// after its cryptor decrypted it, so this is how much of each picture this device could read (the live group call
  /// check on a device, `integration_test/group_call_live_test.dart`).
  Future<Map<String, int>> decodedFrames() async {
    final out = <String, int>{};
    for (final (participant, receiver) in _videoReceivers) {
      final identity = _identities[participant];
      if (identity == null) continue;
      for (final r in await receiver.getStats()) {
        if (r.type != 'inbound-rtp' || (r.values['kind'] ?? r.values['mediaType']) != 'video') continue;
        out[identity] = (out[identity] ?? 0) + ((r.values['framesDecoded'] as num?)?.toInt() ?? 0);
      }
    }
    return out;
  }

  Future<void> _show(String participant, MediaStream stream, MediaStreamTrack track) async {
    if (track.kind != 'video') return;
    final identity = _identities[participant];
    if (identity == null) return;
    final r = views[identity] ?? (views[identity] = RTCVideoRenderer());
    await r.initialize();
    r.srcObject = stream;
    _remote[identity] = true;
    _changes.add(null);
  }

  void _known(SfuParticipant p) {
    if (p.identity == _identity) return;
    if (p.disconnected) {
      _identities.remove(p.sid);
      _remote.remove(p.identity);
      unawaited(views.remove(p.identity)?.dispose());
      _changes.add(null);
      return;
    }
    _identities[p.sid] = p.identity;
    _remote.putIfAbsent(p.identity, () => false);
    for (final r in _waiting.remove(p.sid) ?? const <RTCRtpReceiver>[]) {
      unawaited(_crypto.protectReceiver(r, p.identity));
    }
    _changes.add(null);
  }

  void _on(SfuResponse r) {
    switch (r) {
      case SfuDescription(target: SfuTarget.subscriber, :final sdp, :final id):
        unawaited(_answerSubscriber(sdp, id));
      case SfuDescription(target: SfuTarget.publisher, :final sdp):
        unawaited(_setRemote(_pub, RTCSessionDescription(sdp, 'answer')));
      case SfuTrickle(:final candidateInit, :final target):
        final leg = target == SfuTarget.publisher ? _pub : _sub;
        final j = json.decode(candidateInit) as Map<String, Object?>;
        final c = RTCIceCandidate(j['candidate'] as String?, j['sdpMid'] as String?, (j['sdpMLineIndex'] as num?)?.toInt());
        if (leg.remoteSet) {
          unawaited(leg.pc.addCandidate(c));
        } else {
          leg.theirs.add(c);
        }
      case SfuUpdate(:final participants):
        participants.forEach(_known);
      case SfuTrackPublished(:final cid, :final trackSid):
        _trackSids[cid] = trackSid;
        _published.remove(cid)?.complete(trackSid);
      case SfuLeave():
        _changes.add(null);
      case SfuJoin() || SfuRefreshToken() || SfuOther():
        break;
    }
  }

  Future<void> _setRemote(_Leg leg, RTCSessionDescription d) async {
    await leg.pc.setRemoteDescription(d);
    leg.remoteSet = true;
    for (final c in leg.theirs) {
      await leg.pc.addCandidate(c);
    }
    leg.theirs.clear();
  }

  void _described(_Leg leg) {
    leg.described = true;
    for (final j in leg.own) {
      _signal.trickle(j, leg.target);
    }
    leg.own.clear();
  }

  Future<void> _answerSubscriber(String sdp, int id) async {
    await _setRemote(_sub, RTCSessionDescription(sdp, 'offer'));
    final a = await _sub.pc.createAnswer();
    await _sub.pc.setLocalDescription(a);
    _signal.answer(a.sdp ?? '', id);
    _described(_sub);
  }

  @override
  Future<void> setKey(String participantId, int keyIndex, Uint8List key) async {
    if (participantId == _identity) _ownKeys.add(keyIndex);
    await _crypto.setKey(participantId, keyIndex, key);
  }

  @override
  Future<void> setSenderKeyIndex(int keyIndex) async {
    _sendIndex = keyIndex;
    await _crypto.setSenderKeyIndex(keyIndex);
  }

  @override
  Future<void> publish({required bool video}) async {
    final index = _sendIndex;
    // Fail closed, here too: without this device's own key at the index it sends with, nothing is published
    if (index == null || !_ownKeys.contains(index)) throw const GroupCallNotSecured();
    final local = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
      'video': video ? callCameraConstraints : false,
    });
    _local = local;
    if (video) localView.srcObject = local;
    for (final t in local.getTracks()) {
      final tr = await _pub.pc.addTransceiver(
        track: t,
        kind: t.kind == 'video' ? RTCRtpMediaType.RTCRtpMediaTypeVideo : RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendOnly, streams: [local]),
      );
      // The cryptor is on the sender before the offer that carries the track
      await _crypto.protectSender(tr.sender);
      final id = t.id ?? '';
      final done = _published[id] = Completer<String>();
      _signal.addTrack(id, t.kind == 'video' ? SfuTrackType.video : SfuTrackType.audio);
      await done.future.timeout(const Duration(seconds: 10));
    }
    final offer = await _pub.pc.createOffer();
    await _pub.pc.setLocalDescription(offer);
    _signal.offer(offer.sdp ?? '');
    _described(_pub);
    if (video) await Helper.setSpeakerphoneOn(true);
  }

  @override
  Future<void> setMuted(bool muted) async {
    for (final t in _local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = !muted;
      final sid = _trackSids[t.id];
      if (sid != null) _signal.mute(sid, muted: muted);
    }
  }

  @override
  Future<void> setCamera(bool on) async {
    for (final t in _local?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = on;
      final sid = _trackSids[t.id];
      if (sid != null) _signal.mute(sid, muted: !on);
    }
  }

  @override
  Future<void> setSpeaker(bool on) => Helper.setSpeakerphoneOn(on);

  @override
  Future<void> flipCamera() async {
    final v = _local?.getVideoTracks() ?? const <MediaStreamTrack>[];
    if (v.isNotEmpty) await Helper.switchCamera(v.first);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _responses?.cancel();
    await _signal.close();
    await _crypto.dispose();
    for (final leg in [_pub, _sub]) {
      await leg.pc.close();
    }
    for (final t in _local?.getTracks() ?? const <MediaStreamTrack>[]) {
      await t.stop();
    }
    await _local?.dispose();
    for (final v in views.values) {
      await v.dispose();
    }
    await localView.dispose();
    await _changes.close();
  }
}

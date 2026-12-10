// SPDX-License-Identifier: AGPL-3.0-only
// The call's own data channel for each side's state (lib/state/call_inband.dart, CALLS.md §2.10): the caller opens
// it with the offer, the callee takes it from the offer; an older app on either side has none, and nothing is sent.
// Ordered and reliable: a few small texts a call, the latest state always arrives.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../state/call_inband.dart';
import '../state/call_quality.dart';

class CallStateChannel {
  /// The channel's label: a protocol label, so it keeps the historical `x/` prefix (D-57).
  static const label = 'x/call-state/1';

  RTCDataChannel? _ch;
  String? _pending;
  final _states = StreamController<CallSideState>.broadcast();

  Stream<CallSideState> get states => _states.stream;

  /// The caller: the channel goes into the offer.
  Future<void> open(RTCPeerConnection pc) async {
    if (_ch != null) return;
    try {
      _attach(await pc.createDataChannel(label, RTCDataChannelInit()..ordered = true));
    } on Object catch (e) {
      // No channel: the call goes on without the indicators.
      debugPrint('call: no state channel: ${e.runtimeType}');
    }
  }

  /// The callee: a channel the caller opened (`onDataChannel`); any other label is not ours and is left alone.
  void take(RTCDataChannel ch) {
    if (ch.label != label || _ch != null) return;
    _attach(ch);
  }

  void _attach(RTCDataChannel ch) {
    _ch = ch;
    ch.onDataChannelState = (s) {
      if (s == RTCDataChannelState.RTCDataChannelOpen) unawaited(_flush());
    };
    ch.onMessage = (m) {
      if (m.isBinary || _states.isClosed) return;
      final s = CallSideState.parse(m.text);
      if (s != null) _states.add(s);
    };
    unawaited(_flush());
  }

  Future<void> send(CallSideState s) async {
    _pending = s.encode();
    await _flush();
  }

  Future<void> _flush() async {
    final ch = _ch;
    final text = _pending;
    if (ch == null || text == null || ch.state != RTCDataChannelState.RTCDataChannelOpen) return;
    _pending = null;
    try {
      await ch.send(RTCDataChannelMessage(text));
    } on Object catch (e) {
      debugPrint('call: state not sent: ${e.runtimeType}');
    }
  }

  Future<void> close() async {
    final ch = _ch;
    _ch = null;
    await _states.close();
    if (ch != null) {
      try {
        await ch.close();
      } on Object catch (_) {}
    }
  }
}

/// What this side receives now, out of WebRTC's statistics (standard names): `inbound-rtp` per kind and the selected
/// candidate pair's round-trip time. Numbers only; the bars are computed in call_quality.dart.
CallStatsCounters callStatsCounters(List<StatsReport> reports) {
  num? n(Object? v) => v is num ? v : (v is String ? num.tryParse(v) : null);
  int i(Object? v) => n(v)?.toInt() ?? 0;
  double? rtt;
  var audioReceived = 0, audioLost = 0, videoReceived = 0, videoLost = 0;
  double? jitter, fps;
  int? height;
  for (final r in reports) {
    final v = r.values;
    if (r.type == 'inbound-rtp') {
      final kind = (v['kind'] ?? v['mediaType'])?.toString();
      if (kind == 'audio') {
        audioReceived += i(v['packetsReceived']);
        audioLost += i(v['packetsLost']);
        final j = n(v['jitter']);
        if (j != null) jitter = j * 1000;
      } else if (kind == 'video') {
        videoReceived += i(v['packetsReceived']);
        videoLost += i(v['packetsLost']);
        height = n(v['frameHeight'])?.toInt() ?? height;
        fps = n(v['framesPerSecond'])?.toDouble() ?? fps;
      }
    } else if (r.type == 'candidate-pair' && v['state'] == 'succeeded' && v['nominated'] == true) {
      final t = n(v['currentRoundTripTime']);
      if (t != null) rtt = t * 1000;
    }
  }
  return CallStatsCounters(
    rttMs: rtt,
    audioReceived: audioReceived,
    audioLost: audioLost < 0 ? 0 : audioLost,
    audioJitterMs: jitter,
    videoReceived: videoReceived,
    videoLost: videoLost < 0 ? 0 : videoLost,
    videoFrameHeight: height,
    videoFps: fps,
  );
}

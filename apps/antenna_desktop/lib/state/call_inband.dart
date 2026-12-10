// SPDX-License-Identifier: AGPL-3.0-only
// What each side of a call tells the other inside the call (D-157; CALLS.md §2.10, experimental): its microphone and
// camera, how well it receives the other side, and whether its camera is paused in the background. It travels as a
// small JSON text on a WebRTC data channel of the call itself, so it shares the call's DTLS (end to end, bound to the
// link, §2.2) and needs no new signalling step; the daemon never sees it. A side whose app has no such channel (an
// older release) never sends one, and the other side then shows no indicator rather than a guess.
//
// Everything here comes from the contact: it only sets what the screen shows about them, parsed strictly and small.

import 'dart:convert';

import 'call_quality.dart';

/// One side's state as it tells the other.
class CallSideState {
  const CallSideState({this.mic = true, this.camera = true, this.quality, this.paused = false});

  /// The microphone is on.
  final bool mic;

  /// The camera is on (a video call; a voice call says `true`).
  final bool camera;

  /// How well this side receives the other: 1 (bad) to 4 (good) bars, `null` before the first measurement.
  final int? quality;

  /// The camera stopped because the app is in the background (the call goes on).
  final bool paused;

  /// The longest message taken from a contact.
  static const maxBytes = 256;

  String encode() =>
      jsonEncode({'mic': mic, 'cam': camera, if (quality != null) 'q': quality, if (paused) 'paused': true});

  /// A contact's message, or `null` when it is not one: too long, not a JSON object, a field of the wrong type, bars
  /// out of 1–4. Unknown fields are ignored (a later release may add some).
  static CallSideState? parse(String text) {
    if (text.length > maxBytes) return null;
    final Object? v;
    try {
      v = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (v is! Map<String, Object?>) return null;
    final mic = v['mic'] ?? true;
    final cam = v['cam'] ?? true;
    final q = v['q'];
    final paused = v['paused'] ?? false;
    if (mic is! bool || cam is! bool || paused is! bool) return null;
    if (q != null && (q is! int || q < 1 || q > 4)) return null;
    return CallSideState(mic: mic, camera: cam, quality: q as int?, paused: paused);
  }

  @override
  bool operator ==(Object other) =>
      other is CallSideState &&
      other.mic == mic &&
      other.camera == camera &&
      other.quality == quality &&
      other.paused == paused;

  @override
  int get hashCode => Object.hash(mic, camera, quality, paused);
}

/// A call peer that carries [CallSideState] both ways (the app's WebRTC; the fakes of the tests).
abstract interface class CallInBand {
  /// The other side's state each time it says it; nothing from a side that does not.
  Stream<CallSideState> get remoteStates;

  /// Tells the other side this one's state (held until the channel opens; the latest wins).
  Future<void> sendState(CallSideState state);

  /// What this side receives now, for its bars (call_quality.dart); `null` when the statistics are not there.
  Future<CallStatsCounters?> statsCounters();
}

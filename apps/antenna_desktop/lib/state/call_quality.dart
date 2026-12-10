// SPDX-License-Identifier: AGPL-3.0-only
// How well a call comes through, as 1–4 bars for each side (CALLS.md §2.10): each side scores what it RECEIVES from
// WebRTC's statistics every 2 s and tells the other its score inside the call, so both screens show "You ▮▮▮▮" and
// "Emily ▮▮▮▯". Audio first, as the call itself (§2.6): packet loss, round-trip time and jitter of the sound decide the
// score, and a poor picture can lower it to the middle but never alone to the bottom. Pure: the host only reads the
// counters out of the statistics.

/// The cumulative counters of one moment of a call's statistics (`inbound-rtp` per kind, the selected candidate pair).
class CallStatsCounters {
  const CallStatsCounters({
    this.rttMs,
    this.audioReceived = 0,
    this.audioLost = 0,
    this.audioJitterMs,
    this.videoReceived = 0,
    this.videoLost = 0,
    this.videoFrameHeight,
    this.videoFps,
  });

  /// The selected path's current round-trip time.
  final double? rttMs;
  final int audioReceived;
  final int audioLost;
  final double? audioJitterMs;
  final int videoReceived;
  final int videoLost;

  /// The height and frame rate of the picture received now.
  final int? videoFrameHeight;
  final double? videoFps;
}

/// The bars (1 bad, 2 middling, 3–4 good) for packets received and lost over one interval and the path's figures.
/// [expectVideo]: the contact's camera is on, so a picture should arrive.
int callQualityBars({
  required int audioReceived,
  required int audioLost,
  double? rttMs,
  double? jitterMs,
  bool expectVideo = false,
  int videoReceived = 0,
  int videoLost = 0,
  int? frameHeight,
  double? fps,
}) {
  int step(double v, double good, double fair, double poor) => v < good ? 4 : (v < fair ? 3 : (v < poor ? 2 : 1));
  // No sound arrives at all (even a muted microphone sends packets): the worst.
  if (audioReceived <= 0) return 1;
  var audio = step(audioLost / (audioReceived + audioLost), 0.01, 0.03, 0.08);
  if (rttMs != null) audio = _min(audio, step(rttMs, 150, 300, 600));
  if (jitterMs != null) audio = _min(audio, step(jitterMs, 30, 60, 120));
  if (!expectVideo) return audio;
  var video = 1;
  if (videoReceived > 0) {
    final h = frameHeight ?? 0;
    final f = fps ?? 0;
    video = h >= 540 && f >= 20 ? 4 : (h >= 360 && f >= 15 ? 3 : (h >= 180 && f >= 8 ? 2 : 1));
    video = _min(video, step(videoLost / (videoReceived + videoLost), 0.02, 0.05, 0.12));
  }
  // The picture lowers the score to the middle at most: the sound decides whether the call is bad.
  return _min(audio, video < 2 ? 2 : video);
}

int _min(int a, int b) => a < b ? a : b;

/// The bars of a call over time: each [add] scores the interval since the previous counters.
class CallQualityMeter {
  CallStatsCounters? _last;

  int add(CallStatsCounters now, {required bool expectVideo}) {
    final last = _last;
    _last = now;
    int delta(int a, int? b) => b == null || a < b ? a : a - b;
    return callQualityBars(
      audioReceived: delta(now.audioReceived, last?.audioReceived),
      audioLost: delta(now.audioLost, last?.audioLost),
      rttMs: now.rttMs,
      jitterMs: now.audioJitterMs,
      expectVideo: expectVideo,
      videoReceived: delta(now.videoReceived, last?.videoReceived),
      videoLost: delta(now.videoLost, last?.videoLost),
      frameHeight: now.videoFrameHeight,
      fps: now.videoFps,
    );
  }
}

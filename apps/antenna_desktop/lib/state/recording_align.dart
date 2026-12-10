// SPDX-License-Identifier: AGPL-3.0-only
// TrackAlignment of the two halves of a call recording (docs/proposals/RECORDING.md §2, §4). Each device recorded only its
// own camera and microphone; after the exchange each device holds both tracks and must put them on one timeline to
// within one video frame (33 ms) before composing.
//
// Two steps. Coarse: from the clocks, the start wall clock of each recording plus the contact's clock as seen in the
// call's RTCP sender reports (an NTP-style offset estimate, good to roughly half the round-trip time). Fine: by
// cross-correlating the two microphone tracks around the coarse value, good to about a millisecond when both tracks
// hear the same sound. Pure Dart: the caller decodes, downmixes and resamples natively and passes mono PCM.
//
// Convention everywhere in this file: `deltaMs` is where B's recording starts on A's timeline, relative to A's start.
// A moment that is at t ms in B's recording is at t + deltaMs in A's, so b[n] ≈ a[n + lag] with lag = deltaMs.

import 'dart:math' as math;
import 'dart:typed_data';

/// One RTCP sender report from the contact, as this device saw it.
class ClockSample {
  /// A sample: [localMs] is this device's wall clock when the report arrived, [remoteMs] the contact's NTP time in the
  /// report (the contact's wall clock), [rttMs] the round-trip time at that moment, when known.
  const ClockSample({required this.localMs, required this.remoteMs, this.rttMs});

  /// This device's wall clock (Unix ms) when the sender report arrived.
  final double localMs;

  /// The contact's wall clock (Unix ms) carried in the sender report.
  final double remoteMs;

  /// The round-trip time when the report arrived; null when the call had no estimate yet.
  final double? rttMs;
}

/// The timing sidecar one device saved next to its own track.
class RecordingTiming {
  /// A sidecar: [startWallMs] is the device's own wall clock at the first captured frame, [samples] its view of the
  /// contact's clock during the call.
  const RecordingTiming({required this.startWallMs, this.samples = const <ClockSample>[]});

  /// The device's wall clock (Unix ms, its own clock) at the start of its recording.
  final int startWallMs;

  /// The contact's clock as this device saw it through RTCP sender reports.
  final List<ClockSample> samples;
}

/// An estimate of the contact's clock minus ours, with a bound on its error.
class ClockOffset {
  /// An offset estimate.
  const ClockOffset(this.offsetMs, this.uncertaintyMs);

  /// Contact's clock minus ours, in ms.
  final double offsetMs;

  /// A bound on the error of [offsetMs], in ms.
  final double uncertaintyMs;

  /// The same estimate seen from the other side (our clock minus the contact's).
  ClockOffset get negated => ClockOffset(-offsetMs, uncertaintyMs);
}

/// Where an [TrackAlignment] came from.
enum AlignmentSource {
  /// The two start wall clocks alone: no clock samples, no usable audio.
  wallClock,

  /// The start wall clocks corrected by the RTCP clock offset.
  coarse,

  /// Cross-correlation of the two microphone tracks.
  audio,
}

/// The placement of B's recording on A's timeline.
class TrackAlignment {
  /// An alignment.
  const TrackAlignment({required this.deltaMs, required this.source, required this.uncertaintyMs, this.confidence});

  /// Where B's recording starts relative to A's, on A's timeline, in ms.
  final double deltaMs;

  /// How [deltaMs] was found.
  final AlignmentSource source;

  /// A bound on the error of [deltaMs], in ms. For [AlignmentSource.audio] it is the resolution of the measurement; it
  /// does not include a difference in the two devices' capture latencies, which no recording here measures.
  final double uncertaintyMs;

  /// The audio peak's confidence (see [kMinConfidence]); null unless [source] is [AlignmentSource.audio].
  final double? confidence;
}

/// No clock estimate claims to be better than this: wall clocks are read with millisecond granularity and the sender
/// report's NTP time is stamped somewhat before the packet leaves.
const double kMinClockUncertaintyMs = 5;

/// The error bound when no sample carries an RTT: the estimate then still contains the whole one-way delay of the
/// report, which on a call is tens to hundreds of ms.
const double kNoRttUncertaintyMs = 500;

/// The error bound of two independent wall clocks (no RTCP samples at all). Phones and computers synchronised by NTP
/// are usually within tens of ms, but a clock that has not synced for a while drifts by seconds.
const double kWallClockUncertaintyMs = 2000;

/// Both sides start recording on the same consent, a round trip and a camera's start apart: seconds at most. A coarse
/// placement further apart comes from a clock that is far off, or from a contact's sidecar that is not telling the
/// truth, and is not believed ([coarseAlign]).
const double kMaxStartGapMs = 60000;

/// A coarse placement less certain than this is not believed either: it would widen the audio search (and its memory)
/// without bound ([coarseAlign]).
const double kMaxCoarseUncertaintyMs = 10000;

/// The share of samples with the lowest RTT that the offset estimate uses: the least queuing, so the least asymmetry
/// between the two directions, which is the only error NTP-style estimation cannot see.
const double kLowestRttFraction = 0.25;

/// Envelope hop of the fine alignment: a 1 ms grid, refined below it by interpolation and on the raw PCM.
const double kHopMs = 1;

/// The envelope is high-passed by subtracting a moving average over this span, so the slow syllable rhythm (a broad
/// correlation hump hundreds of ms wide) does not bury the sharp peak of the shared fine structure.
const double kHighPassMs = 25;

/// Searched beyond the coarse uncertainty on each side, so there is always a stretch of side lobes to judge the peak
/// against.
const double kSearchMarginMs = 250;

/// The longest stretch analysed: the most energetic window of this length. Keeps a one-hour call as fast as a minute.
const double kMaxSpanMs = 60000;

/// The stretch of raw PCM used for the sample-level refinement, the most energetic part of the analysed window.
const double kRefineSpanMs = 10000;

/// Lags within this distance of a peak are its main lobe, not side lobes (the high-pass leaves a negative lobe
/// about [kHighPassMs] / 2 away).
const double kPeakExclusionMs = 30;

/// Below this RMS (−80 dBFS) over the analysed span a track counts as silent: there is nothing to correlate.
const double kSilenceRms = 1e-4;

/// The fine result is used only at or above this peak-to-sidelobe ratio (peak minus the side lobes' median, in their
/// robust standard deviations). Two unrelated tracks give the largest of a few thousand roughly Gaussian side lobes,
/// about 3 to 4.5; matching tracks give tens (see the tests).
const double kMinConfidence = 8;

/// The sample-level refinement on raw PCM is kept only when its normalised correlation reaches this; codecs and
/// loudspeakers can scramble the waveform while keeping the envelope.
const double kMinRawCorrelation = 0.1;

/// The two-way search looks for one-way delays (mouth to the other side's loudspeaker) up to this.
const double kMaxOneWayDelayMs = 1500;

/// Two-way peaks closer than twice this cannot be told apart from one main lobe.
const double kMinOneWayDelayMs = 30;

const double _energyFloor = 1e-12;

double _median(List<double> values) {
  final sorted = List<double>.of(values)..sort();
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

/// The contact's clock minus ours from one side's sender report samples, NTP-style:
/// `remoteMs - (localMs - rttMs / 2)` per sample, then the median over the [kLowestRttFraction] of samples with the
/// lowest RTT. Queuing delays one direction more than the other and biases the per-sample estimate by half the
/// difference; the lowest-RTT samples had the least queuing. Samples without an RTT are used only when none has one
/// (RTT taken as 0, uncertainty [kNoRttUncertaintyMs]). Null when there is no usable sample.
///
/// The uncertainty is half the smallest RTT (the worst case of path asymmetry) plus half the spread of the chosen
/// samples, at least [kMinClockUncertaintyMs].
ClockOffset? estimateClockOffset(List<ClockSample> samples) {
  final usable = [for (final s in samples) if (s.localMs.isFinite && s.remoteMs.isFinite) s];
  if (usable.isEmpty) return null;
  final timed = <({double rtt, double offset})>[];
  for (final s in usable) {
    final rtt = s.rttMs;
    if (rtt != null && rtt.isFinite && rtt >= 0) timed.add((rtt: rtt, offset: s.remoteMs - (s.localMs - rtt / 2)));
  }
  if (timed.isEmpty) {
    final offsets = [for (final s in usable) s.remoteMs - s.localMs];
    final spread = (offsets.reduce(math.max) - offsets.reduce(math.min)) / 2;
    return ClockOffset(_median(offsets), kNoRttUncertaintyMs + spread);
  }
  timed.sort((x, y) => x.rtt.compareTo(y.rtt));
  final count = math.max(1, (timed.length * kLowestRttFraction).ceil());
  final chosen = [for (final t in timed.take(count)) t.offset];
  final spread = (chosen.reduce(math.max) - chosen.reduce(math.min)) / 2;
  return ClockOffset(_median(chosen), math.max(kMinClockUncertaintyMs, timed.first.rtt / 2 + spread));
}

/// Combines A's view of B's clock ([aViewOfB], B minus A) with B's view of A's ([bViewOfA], A minus B) into one
/// estimate of B minus A: the mean of `aViewOfB` and `-bViewOfA`.
///
/// Averaging halves the random part only: both directions see the same path asymmetry with the same sign, so the bias
/// stays. The uncertainty is therefore the mean of the two, and at least half their disagreement.
ClockOffset? combineClockOffsets(ClockOffset? aViewOfB, ClockOffset? bViewOfA) {
  if (aViewOfB == null) return bViewOfA?.negated;
  if (bViewOfA == null) return aViewOfB;
  final fromB = -bViewOfA.offsetMs;
  final uncertainty =
      math.max((aViewOfB.uncertaintyMs + bViewOfA.uncertaintyMs) / 2, (aViewOfB.offsetMs - fromB).abs() / 2);
  return ClockOffset((aViewOfB.offsetMs + fromB) / 2, math.max(kMinClockUncertaintyMs, uncertainty));
}

/// Where B's recording starts relative to A's on A's timeline, from the start wall clocks and the offset of B's clock
/// relative to A's (B minus A): B's start read on A's clock is `bStartWallMs - offsetAbMs`.
double coarseOffsetMs({required int aStartWallMs, required int bStartWallMs, required double offsetAbMs}) =>
    bStartWallMs - offsetAbMs - aStartWallMs;

/// The coarse alignment from the two sidecars: the RTCP clock offset from both sides' samples when there are any
/// ([AlignmentSource.coarse]), otherwise the wall clocks alone ([AlignmentSource.wallClock],
/// [kWallClockUncertaintyMs]).
///
/// One sidecar is the contact's: its numbers are their word. A placement more than [kMaxStartGapMs] apart, or less
/// certain than [kMaxCoarseUncertaintyMs], or not finite, is not believed: both starts count as the same moment, with
/// the wall clocks' uncertainty, and the microphones decide within that. So no sidecar can make the audio search, or the
/// composed video's gap, as long as it likes.
TrackAlignment coarseAlign(RecordingTiming a, RecordingTiming b) {
  final offset = combineClockOffsets(estimateClockOffset(a.samples), estimateClockOffset(b.samples));
  final TrackAlignment coarse;
  if (offset == null) {
    coarse = TrackAlignment(
      deltaMs: (b.startWallMs - a.startWallMs).toDouble(),
      source: AlignmentSource.wallClock,
      uncertaintyMs: kWallClockUncertaintyMs,
    );
  } else {
    coarse = TrackAlignment(
      deltaMs: coarseOffsetMs(aStartWallMs: a.startWallMs, bStartWallMs: b.startWallMs, offsetAbMs: offset.offsetMs),
      source: AlignmentSource.coarse,
      uncertaintyMs: offset.uncertaintyMs,
    );
  }
  final believable = coarse.deltaMs.isFinite &&
      coarse.uncertaintyMs.isFinite &&
      coarse.deltaMs.abs() <= kMaxStartGapMs &&
      coarse.uncertaintyMs <= kMaxCoarseUncertaintyMs;
  if (believable) return coarse;
  return const TrackAlignment(deltaMs: 0, source: AlignmentSource.wallClock, uncertaintyMs: kWallClockUncertaintyMs);
}

/// The short-time energy envelope of a track on a [kHopMs] grid.
class Envelope {
  Envelope._(this.level, this.detail, this.hopMs);

  /// An envelope from per-hop log energies ([level], natural log of the mean square), high-passed into [detail].
  factory Envelope.fromLevels(Float64List level, double hopMs) {
    final half = math.max(1, (kHighPassMs / 2 / hopMs).round());
    final prefix = Float64List(level.length + 1);
    for (var i = 0; i < level.length; i++) {
      prefix[i + 1] = prefix[i] + level[i];
    }
    final detail = Float64List(level.length);
    for (var i = 0; i < level.length; i++) {
      final lo = math.max(0, i - half);
      final hi = math.min(level.length, i + half + 1);
      detail[i] = level[i] - (prefix[hi] - prefix[lo]) / (hi - lo);
    }
    return Envelope._(level, detail, hopMs);
  }

  /// Log energy per hop: natural log of the mean square plus a floor, so silence is a finite constant. Log, not
  /// linear: the two microphones hear the same sound at different gains, which a log turns into a constant that the
  /// correlation's mean removal cancels.
  final Float64List level;

  /// [level] minus its moving average over [kHighPassMs].
  final Float64List detail;

  /// The hop in ms (exactly [kHopMs] when the sample rate is a multiple of 1000 Hz).
  final double hopMs;

  /// The number of hops.
  int get length => level.length;
}

/// Samples per envelope hop at [sampleRate].
int hopSamples(int sampleRate) => math.max(1, (sampleRate * kHopMs / 1000).round());

/// The envelope of mono [pcm] at [sampleRate] Hz.
Envelope envelopeOf(Float32List pcm, int sampleRate) {
  final hop = hopSamples(sampleRate);
  final n = pcm.length ~/ hop;
  final level = Float64List(n);
  for (var k = 0; k < n; k++) {
    var energy = 0.0;
    final start = k * hop;
    for (var i = start; i < start + hop; i++) {
      energy += pcm[i] * pcm[i];
    }
    level[k] = math.log(energy / hop + _energyFloor);
  }
  return Envelope.fromLevels(level, hop * 1000 / sampleRate);
}

/// The normalised cross-correlation of two envelopes over a range of lags: `r[i]` is the correlation of
/// `a.detail[k]` with `b.detail[k - lag]`, lag = [firstLag] + i hops, over the analysed window of A. NaN where the
/// overlap was too short to mean anything.
class LagCurve {
  LagCurve._(this.r, this.firstLag, this.hopMs, this.windowStart, this.windowLength);

  /// The correlation per lag.
  final Float64List r;

  /// The lag of `r[0]`, in hops.
  final int firstLag;

  /// The hop in ms.
  final double hopMs;

  /// The analysed window of A, in hops.
  final int windowStart;

  /// The analysed window's length, in hops.
  final int windowLength;

  /// The lag of index [i] (fractional: interpolated peaks), in ms.
  double lagMs(double i) => (firstLag + i) * hopMs;
}

/// The start of the length-[w] window in `[from, to - w]` of A's hops where A plus B (shifted by [lag]) are loudest:
/// the sum of both log levels, so a window where only one side is loud does not win.
int _loudestWindow(Envelope a, Envelope b, int lag, int from, int to, int w) {
  final floor = math.log(_energyFloor);
  double score(int k) {
    final j = k - lag;
    return a.level[k] + (j >= 0 && j < b.length ? b.level[j] : floor);
  }

  var sum = 0.0;
  for (var k = from; k < from + w; k++) {
    sum += score(k);
  }
  var best = sum;
  var bestStart = from;
  for (var s = from + 1; s + w <= to; s++) {
    sum += score(s + w - 1) - score(s - 1);
    if (sum > best) {
      best = sum;
      bestStart = s;
    }
  }
  return bestStart;
}

double _meanEnergy(Float64List level, int from, int to) {
  if (to <= from) return 0;
  var sum = 0.0;
  for (var k = from; k < to; k++) {
    sum += math.exp(level[k]);
  }
  return sum / (to - from);
}

Float64List _prefix(Float64List x, {bool squares = false}) {
  final p = Float64List(x.length + 1);
  for (var i = 0; i < x.length; i++) {
    p[i + 1] = p[i] + (squares ? x[i] * x[i] : x[i]);
  }
  return p;
}

/// The dot product of `x[i..i+n)` and `y[j..j+n)`. Four accumulators: one would chain every addition on the last,
/// and this loop is nearly all of the fine alignment's time (window hops × lags).
double _dot(Float64List x, int i, Float64List y, int j, int n) {
  var s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0;
  final shift = j - i;
  final end4 = i + (n & ~3);
  var k = i;
  for (; k < end4; k += 4) {
    s0 += x[k] * y[k + shift];
    s1 += x[k + 1] * y[k + 1 + shift];
    s2 += x[k + 2] * y[k + 2 + shift];
    s3 += x[k + 3] * y[k + 3 + shift];
  }
  for (; k < i + n; k++) {
    s0 += x[k] * y[k + shift];
  }
  return (s0 + s1) + (s2 + s3);
}

/// Correlates [a] against [b] at lags within [centerMs] ± [halfRangeMs], over the loudest window of at most
/// [kMaxSpanMs] (cost: window hops × lags, no FFT). Null when either side is silent there.
LagCurve? correlateEnvelopes(Envelope a, Envelope b, {required double centerMs, required double halfRangeMs}) {
  if (a.length == 0 || b.length == 0) return null;
  final hopMs = a.hopMs;
  final center = (centerMs / hopMs).round();
  final half = (halfRangeMs / hopMs).ceil();
  final firstLag = center - half;
  final lastLag = center + half;
  final w = math.min(a.length, (kMaxSpanMs / hopMs).round());
  final s0 = _loudestWindow(a, b, center, 0, a.length, w);
  final silence = kSilenceRms * kSilenceRms;
  if (_meanEnergy(a.level, s0, s0 + w) < silence) return null;
  final bFrom = math.max(0, s0 - lastLag);
  final bTo = math.min(b.length, s0 + w - firstLag);
  if (_meanEnergy(b.level, bFrom, bTo) < silence) return null;

  final da = a.detail;
  final db = b.detail;
  final pa = _prefix(da);
  final pa2 = _prefix(da, squares: true);
  final pb = _prefix(db);
  final pb2 = _prefix(db, squares: true);
  // A short overlap at the edge of the range correlates by chance as well as a long one does by cause.
  final minOverlap = math.max(math.min(w, (1000 / hopMs).round()), (math.min(w, b.length) * 0.5).floor());
  final r = Float64List(lastLag - firstLag + 1);
  for (var i = 0; i < r.length; i++) {
    final lag = firstLag + i;
    final kLo = math.max(s0, lag);
    final kHi = math.min(s0 + w, b.length + lag);
    final n = kHi - kLo;
    if (n < minOverlap || n < 2) {
      r[i] = double.nan;
      continue;
    }
    final dot = _dot(da, kLo, db, kLo - lag, n);
    final sa = pa[kHi] - pa[kLo];
    final sb = pb[kHi - lag] - pb[kLo - lag];
    final va = pa2[kHi] - pa2[kLo] - sa * sa / n;
    final vb = pb2[kHi - lag] - pb2[kLo - lag] - sb * sb / n;
    r[i] = va > 1e-12 && vb > 1e-12 ? (dot - sa * sb / n) / math.sqrt(va * vb) : double.nan;
  }
  return LagCurve._(r, firstLag, hopMs, s0, w);
}

/// A peak of a [LagCurve].
class CorrelationPeak {
  /// A peak.
  const CorrelationPeak({required this.index, required this.lagMs, required this.value, required this.confidence});

  /// Fractional index into [LagCurve.r] after parabolic interpolation.
  final double index;

  /// The lag in ms (B's start on A's timeline when this is the alignment peak).
  final double lagMs;

  /// The normalised correlation at the peak's grid point.
  final double value;

  /// Peak-to-sidelobe ratio: (peak − median of the side lobes) / their robust standard deviation (1.4826 × the
  /// median absolute deviation), with the main lobes of all the peaks found excluded from the side lobes.
  final double confidence;
}

double _at(Float64List r, int i) => i >= 0 && i < r.length && !r[i].isNaN ? r[i] : double.negativeInfinity;

/// Parabolic interpolation of the peak at [i]: the vertex of the parabola through the three grid points.
double _interpolate(Float64List r, int i) {
  final l = _at(r, i - 1);
  final m = r[i];
  final h = _at(r, i + 1);
  if (!l.isFinite || !h.isFinite) return i.toDouble();
  final denominator = l - 2 * m + h;
  if (denominator >= 0) return i.toDouble();
  return i + (0.5 * (l - h) / denominator).clamp(-0.5, 0.5);
}

/// The [count] strongest local maxima of [curve] at least [minSeparationMs] apart, strongest first, each with its
/// peak-to-sidelobe ratio. Fewer when the curve has fewer.
List<CorrelationPeak> strongestPeaks(LagCurve curve, {int count = 2, double minSeparationMs = 2 * kMinOneWayDelayMs}) {
  final r = curve.r;
  final maxima = <int>[
    for (var i = 0; i < r.length; i++)
      if (!r[i].isNaN && r[i] >= _at(r, i - 1) && r[i] > _at(r, i + 1)) i,
  ]..sort((x, y) => r[y].compareTo(r[x]));
  final separation = minSeparationMs / curve.hopMs;
  final chosen = <int>[];
  for (final i in maxima) {
    if (chosen.length == count) break;
    if (chosen.every((c) => (c - i).abs() >= separation)) chosen.add(i);
  }
  final exclusion = (kPeakExclusionMs / curve.hopMs).round();
  final side = <double>[
    for (var i = 0; i < r.length; i++)
      if (!r[i].isNaN && chosen.every((c) => (c - i).abs() > exclusion)) r[i],
  ];
  // Median and MAD rather than mean and standard deviation: a signal with a regular rhythm (a metronome, a repeated
  // sound) has a few strong periodic side lobes, which should not inflate the spread the peak is measured against.
  final centre = side.isEmpty ? 0.0 : _median(side);
  final spread = side.length < 2 ? 0.0 : 1.4826 * _median([for (final v in side) (v - centre).abs()]);
  return [
    for (final i in chosen)
      CorrelationPeak(
        index: _interpolate(r, i),
        lagMs: curve.lagMs(_interpolate(r, i)),
        value: r[i],
        confidence: spread > 0 ? (r[i] - centre) / spread : 0,
      ),
  ];
}

/// Refines [lagMs] on the raw PCM: the normalised cross-correlation at sample lags within ±2 hops, over the loudest
/// [kRefineSpanMs] of the analysed window, with parabolic interpolation on |r| (a loudspeaker or a microphone may
/// invert polarity). Null when the waveforms do not correlate ([kMinRawCorrelation]) or the peak is on the edge.
double? _refineOnPcm(Float32List a, Float32List b, int sampleRate, double lagMs, Envelope ea, Envelope eb,
    LagCurve curve) {
  final hop = hopSamples(sampleRate);
  final lagHops = (lagMs / curve.hopMs).round();
  final w = math.min(curve.windowLength, (kRefineSpanMs / curve.hopMs).round());
  final start = _loudestWindow(ea, eb, lagHops, curve.windowStart, curve.windowStart + curve.windowLength, w) * hop;
  final end = math.min(a.length, start + w * hop);
  final center = (lagMs * sampleRate / 1000).round();
  final values = Float64List(4 * hop + 1);
  for (var i = 0; i < values.length; i++) {
    final lag = center - 2 * hop + i;
    final lo = math.max(start, lag);
    final hi = math.min(end, b.length + lag);
    final n = hi - lo;
    if (n < sampleRate ~/ 10) return null;
    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0;
    for (var k = lo; k < hi; k++) {
      final x = a[k];
      final y = b[k - lag];
      sa += x;
      sb += y;
      saa += x * x;
      sbb += y * y;
      sab += x * y;
    }
    final va = saa - sa * sa / n;
    final vb = sbb - sb * sb / n;
    values[i] = va > 0 && vb > 0 ? ((sab - sa * sb / n) / math.sqrt(va * vb)).abs() : 0;
  }
  var best = 0;
  for (var i = 1; i < values.length; i++) {
    if (values[i] > values[best]) best = i;
  }
  if (values[best] < kMinRawCorrelation || best == 0 || best == values.length - 1) return null;
  return (center - 2 * hop + _interpolate(values, best)) * 1000 / sampleRate;
}

/// A fine alignment: B's start on A's timeline and how clear the correlation peak was.
class FineResult {
  /// A result.
  const FineResult(this.deltaMs, this.confidence);

  /// B's start relative to A's, on A's timeline, in ms.
  final double deltaMs;

  /// Peak-to-sidelobe ratio; use the result only at or above [kMinConfidence].
  final double confidence;
}

/// Fine alignment of two mono tracks at the same [sampleRate] around [coarseDeltaMs], searching
/// ± ([uncertaintyMs] + [kSearchMarginMs]). Valid when both microphones hear the same sound at the same moment (both
/// in one room, or a shared sound such as a clap); for a call where each microphone hears the other voice through
/// its loudspeaker, the single peak found here is one of the two echoes, off by the one-way delay: use
/// [fineAlignTwoWay]. Null when either track is silent; otherwise check [FineResult.confidence].
FineResult? fineAlign({
  required Float32List a,
  required Float32List b,
  required int sampleRate,
  required double coarseDeltaMs,
  required double uncertaintyMs,
}) {
  final ea = envelopeOf(a, sampleRate);
  final eb = envelopeOf(b, sampleRate);
  final curve =
      correlateEnvelopes(ea, eb, centerMs: coarseDeltaMs, halfRangeMs: uncertaintyMs + kSearchMarginMs);
  if (curve == null) return null;
  final peaks = strongestPeaks(curve, count: 1);
  if (peaks.isEmpty) return null;
  final peak = peaks.first;
  final refined = _refineOnPcm(a, b, sampleRate, peak.lagMs, ea, eb, curve);
  return FineResult(refined ?? peak.lagMs, peak.confidence);
}

/// The offset from the two echo peaks of a call: [lag1Ms] = offset + d (B's voice reaching A's loudspeaker after the
/// one-way delay d), [lag2Ms] = offset − d (A's voice reaching B's). Assumes the one-way delays are symmetric, mouth
/// to far loudspeaker to far microphone in both directions; an asymmetry of x ms moves the result by x / 2.
double twoWayOffsetMs(double lag1Ms, double lag2Ms) => (lag1Ms + lag2Ms) / 2;

/// The two echo peaks of a call recording; see [twoWayOffsetMs].
class TwoWayResult {
  /// A result with [lag1Ms] ≥ [lag2Ms].
  const TwoWayResult(this.lag1Ms, this.lag2Ms, this.confidence);

  /// offset + d.
  final double lag1Ms;

  /// offset − d.
  final double lag2Ms;

  /// The weaker peak's peak-to-sidelobe ratio.
  final double confidence;

  /// B's start relative to A's on A's timeline, assuming symmetric one-way delays.
  double get offsetMs => twoWayOffsetMs(lag1Ms, lag2Ms);

  /// The one-way delay d.
  double get oneWayDelayMs => (lag1Ms - lag2Ms) / 2;
}

/// Fine alignment of a call where each microphone also hears the other voice through its loudspeaker: the
/// correlation of A's and B's microphones then has two peaks, offset ± d, and their midpoint is the offset
/// ([twoWayOffsetMs]). Searches ± ([uncertaintyMs] + [maxOneWayDelayMs] + [kSearchMarginMs]) around
/// [coarseDeltaMs]; null when either track is silent, when there are not two peaks [kMinOneWayDelayMs] to
/// [maxOneWayDelayMs] apart (half-distance), or when their midpoint falls outside the coarse window.
TwoWayResult? fineAlignTwoWay({
  required Float32List a,
  required Float32List b,
  required int sampleRate,
  required double coarseDeltaMs,
  required double uncertaintyMs,
  double maxOneWayDelayMs = kMaxOneWayDelayMs,
}) {
  final ea = envelopeOf(a, sampleRate);
  final eb = envelopeOf(b, sampleRate);
  final curve = correlateEnvelopes(ea, eb,
      centerMs: coarseDeltaMs, halfRangeMs: uncertaintyMs + maxOneWayDelayMs + kSearchMarginMs);
  if (curve == null) return null;
  final peaks = strongestPeaks(curve, count: 2, minSeparationMs: 2 * kMinOneWayDelayMs);
  if (peaks.length < 2) return null;
  final lags = [
    for (final p in peaks) _refineOnPcm(a, b, sampleRate, p.lagMs, ea, eb, curve) ?? p.lagMs,
  ]..sort();
  final result = TwoWayResult(lags[1], lags[0], math.min(peaks[0].confidence, peaks[1].confidence));
  if (result.oneWayDelayMs > maxOneWayDelayMs) return null;
  if ((result.offsetMs - coarseDeltaMs).abs() > uncertaintyMs + kSearchMarginMs) return null;
  return result;
}

/// The alignment of B's recording on A's timeline: coarse from the sidecars ([coarseAlign]), then fine from the
/// microphone tracks when both are given and the peak reaches [kMinConfidence]; otherwise the coarse value stands.
/// [twoWay] selects [fineAlignTwoWay] (a call heard through loudspeakers) over [fineAlign] (the same sound at both
/// microphones).
TrackAlignment align({
  required RecordingTiming a,
  required RecordingTiming b,
  Float32List? pcmA,
  Float32List? pcmB,
  int sampleRate = 0,
  bool twoWay = false,
}) {
  final coarse = coarseAlign(a, b);
  if (pcmA == null || pcmB == null || sampleRate <= 0) return coarse;
  final double deltaMs;
  final double confidence;
  if (twoWay) {
    final fine = fineAlignTwoWay(
        a: pcmA, b: pcmB, sampleRate: sampleRate, coarseDeltaMs: coarse.deltaMs, uncertaintyMs: coarse.uncertaintyMs);
    if (fine == null) return coarse;
    deltaMs = fine.offsetMs;
    confidence = fine.confidence;
  } else {
    final fine = fineAlign(
        a: pcmA, b: pcmB, sampleRate: sampleRate, coarseDeltaMs: coarse.deltaMs, uncertaintyMs: coarse.uncertaintyMs);
    if (fine == null) return coarse;
    deltaMs = fine.deltaMs;
    confidence = fine.confidence;
  }
  if (confidence < kMinConfidence) return coarse;
  return TrackAlignment(
    deltaMs: deltaMs,
    source: AlignmentSource.audio,
    uncertaintyMs: hopSamples(sampleRate) * 1000 / sampleRate,
    confidence: confidence,
  );
}

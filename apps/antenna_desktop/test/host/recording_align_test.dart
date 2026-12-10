// SPDX-License-Identifier: AGPL-3.0-only
// TrackAlignment of the two halves of a call recording (docs/proposals/RECORDING.md §4) on synthetic signals with known
// offsets. Every random source is seeded, so the runs are deterministic.

import 'dart:math';
import 'dart:typed_data';

import 'package:antenna_desktop/state/recording_align.dart';
import 'package:flutter_test/flutter_test.dart';

const int _rate = 8000;

double _gauss(Random rng) {
  final u = 1 - rng.nextDouble();
  return sqrt(-2 * log(u)) * cos(2 * pi * rng.nextDouble());
}

/// Bursts of white noise (50–400 ms, random level) separated by silences (100–600 ms).
Float32List _whiteBursts(Random rng, int n) {
  final s = Float32List(n);
  var i = 0;
  while (i < n) {
    i += (_rate * (0.1 + 0.5 * rng.nextDouble())).round();
    final len = (_rate * (0.05 + 0.35 * rng.nextDouble())).round();
    final amp = 0.1 + 0.3 * rng.nextDouble();
    for (var k = i; k < min(n, i + len); k++) {
      s[k] = amp * _gauss(rng);
    }
    i += len;
  }
  return s;
}

/// Speech-like: low-passed noise (a one-pole filter, energy mostly below ~1 kHz) under raised-cosine syllables of
/// 120–250 ms, in phrases of 3–8 syllables separated by pauses of 200–800 ms.
Float32List _speechLike(Random rng, int n) {
  final s = Float32List(n);
  var i = 0;
  var y = 0.0;
  while (i < n) {
    i += (_rate * (0.2 + 0.6 * rng.nextDouble())).round();
    final syllables = 3 + rng.nextInt(6);
    for (var j = 0; j < syllables && i < n; j++) {
      final len = (_rate * (0.12 + 0.13 * rng.nextDouble())).round();
      final amp = 0.1 + 0.3 * rng.nextDouble();
      for (var k = 0; k < len && i + k < n; k++) {
        y = 0.6 * y + 0.4 * _gauss(rng);
        s[i + k] = amp * y * 0.5 * (1 - cos(2 * pi * k / len));
      }
      i += len;
    }
  }
  return s;
}

double _rms(Float32List x) {
  var sum = 0.0;
  for (final v in x) {
    sum += v * v;
  }
  return sqrt(sum / x.length);
}

/// [x] plus independent Gaussian noise at [snrDb] below the RMS of the whole signal (gaps included).
Float32List _noisy(Random rng, Float32List x, double snrDb) {
  final sd = _rms(x) / pow(10, snrDb / 20);
  return Float32List.fromList([for (final v in x) v + sd * _gauss(rng)]);
}

/// Two microphones hearing the same [source]: B's recording starts [deltaMs] after A's on A's timeline, so
/// b[n] = source at A's index n + delta. Each gets its own noise at [snrDb].
(Float32List, Float32List) _pair(Random rng, Float32List source, double deltaMs, int n, double snrDb) {
  final base = _rate; // 1 s of lead-in so a negative delta stays inside the source
  final lag = (deltaMs * _rate / 1000).round();
  final a = Float32List.sublistView(source, base, base + n);
  final b = Float32List.sublistView(source, base + lag, base + lag + n);
  return (_noisy(rng, a, snrDb), _noisy(rng, b, snrDb));
}

/// Sender reports B → A as A sees them: B's clock is [offsetMs] ahead of A's; each direction has a base delay of
/// 40 ms plus exponential jitter (mean 5 ms); [queuedEvery] > 0 adds 400 ms of queuing on B → A to every such sample.
List<ClockSample> _reports(Random rng, double offsetMs, {int count = 40, int queuedEvery = 0}) {
  double jitter() => -5 * log(1 - rng.nextDouble());
  return [
    for (var i = 0; i < count; i++)
      () {
        final remote = 1.8e12 + i * 1000.0;
        final toA = 40 + jitter() + (queuedEvery > 0 && i % queuedEvery == 0 ? 400 : 0);
        final toB = 40 + jitter();
        return ClockSample(localMs: remote - offsetMs + toA, remoteMs: remote, rttMs: toA + toB);
      }(),
  ];
}

void main() {
  group('coarse from clocks', () {
    test('the offset is within its uncertainty when RTT jitters', () {
      final est = estimateClockOffset(_reports(Random(1), 12345.6))!;
      expect((est.offsetMs - 12345.6).abs(), lessThanOrEqualTo(est.uncertaintyMs));
      expect(est.uncertaintyMs, inInclusiveRange(kMinClockUncertaintyMs, 60));
    });

    test('the lowest-RTT samples beat a plain mean when some reports queued', () {
      final samples = _reports(Random(2), -987.0, queuedEvery: 5);
      final est = estimateClockOffset(samples)!;
      final plain =
          samples.map((s) => s.remoteMs - (s.localMs - s.rttMs! / 2)).reduce((x, y) => x + y) / samples.length;
      expect((est.offsetMs + 987).abs(), lessThan(5));
      expect((est.offsetMs + 987).abs(), lessThanOrEqualTo(est.uncertaintyMs));
      expect((plain + 987).abs(), greaterThan(20), reason: 'a fifth of the samples carry 200 ms of bias each');
    });

    test('samples without RTT count only when none has one, with a large uncertainty', () {
      final withRtt = _reports(Random(3), 500);
      final bare = [for (final s in withRtt) ClockSample(localMs: s.localMs + 300, remoteMs: s.remoteMs)];
      final mixed = estimateClockOffset([...withRtt, ...bare])!;
      final timedOnly = estimateClockOffset(withRtt)!;
      expect(mixed.offsetMs, timedOnly.offsetMs);
      final untimed = estimateClockOffset(bare)!;
      expect(untimed.uncertaintyMs, greaterThanOrEqualTo(kNoRttUncertaintyMs));
      expect((untimed.offsetMs - 500).abs(), lessThanOrEqualTo(untimed.uncertaintyMs));
      expect(estimateClockOffset(const []), isNull);
    });

    test('both directions combine, and the delta follows the start clocks', () {
      const offset = 7777.0; // B's clock minus A's
      final aView = estimateClockOffset(_reports(Random(4), offset))!;
      final bView = estimateClockOffset(_reports(Random(5), -offset))!;
      final both = combineClockOffsets(aView, bView)!;
      expect((both.offsetMs - offset).abs(), lessThanOrEqualTo(both.uncertaintyMs));
      expect(combineClockOffsets(null, bView)!.offsetMs, -bView.offsetMs);
      expect(combineClockOffsets(aView, null)!.offsetMs, aView.offsetMs);
      expect(combineClockOffsets(null, null), isNull);

      // B started 1500 ms after A in real time; its clock reads 7777 ms ahead.
      const aStart = 1800000000000;
      final al = coarseAlign(
        RecordingTiming(startWallMs: aStart, samples: _reports(Random(4), offset)),
        RecordingTiming(startWallMs: aStart + 1500 + offset.round(), samples: _reports(Random(5), -offset)),
      );
      expect(al.source, AlignmentSource.coarse);
      expect((al.deltaMs - 1500).abs(), lessThanOrEqualTo(al.uncertaintyMs));
      expect(coarseOffsetMs(aStartWallMs: 1000, bStartWallMs: 9000, offsetAbMs: 7777), 223);
    });

    test('no samples on either side falls back to the wall clocks', () {
      final al = coarseAlign(const RecordingTiming(startWallMs: 1000), const RecordingTiming(startWallMs: 3500));
      expect(al.source, AlignmentSource.wallClock);
      expect(al.deltaMs, 2500);
      expect(al.uncertaintyMs, kWallClockUncertaintyMs);
    });
  });

  group("the contact's sidecar is their word", () {
    test('a start further apart than a minute is not believed: both starts count as one moment', () {
      for (final b in [1000 + kMaxStartGapMs.toInt() + 1, -9000000000000, 9000000000000000000]) {
        final al = coarseAlign(const RecordingTiming(startWallMs: 1000), RecordingTiming(startWallMs: b));
        expect(al.deltaMs, 0, reason: 'start $b');
        expect(al.uncertaintyMs, kWallClockUncertaintyMs);
      }
      // A minute apart is still believed
      final edge = coarseAlign(
          const RecordingTiming(startWallMs: 1000), RecordingTiming(startWallMs: 1000 + kMaxStartGapMs.toInt()));
      expect(edge.deltaMs, kMaxStartGapMs);
    });

    test('a round trip of a day makes no day-wide search: the placement is not believed', () {
      final huge = [ClockSample(localMs: 1000, remoteMs: 0, rttMs: 86400000)];
      final al = coarseAlign(RecordingTiming(startWallMs: 1000, samples: huge),
          RecordingTiming(startWallMs: 1500, samples: huge));
      expect(al.uncertaintyMs, kWallClockUncertaintyMs);
      expect(al.deltaMs, 0);
    });

    test('with a lying sidecar the microphones still place the tracks, and quickly', () {
      final rng = Random(31);
      const n = 20 * _rate;
      final (a, b) = _pair(rng, _speechLike(rng, n + 2 * _rate), 700, n, 6);
      final watch = Stopwatch()..start();
      final al = align(
        a: const RecordingTiming(startWallMs: 1000),
        b: const RecordingTiming(startWallMs: 9000000000000000000),
        pcmA: a,
        pcmB: b,
        sampleRate: _rate,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(al.source, AlignmentSource.audio);
      expect((al.deltaMs - 700).abs(), lessThanOrEqualTo(2));
    });
  });

  group('fine by audio', () {
    const n = 20 * _rate;
    for (final delta in [137.0, -480.0, 0.0]) {
      test('white-noise bursts shifted by $delta ms, SNR 6 dB, within 2 ms', () {
        final rng = Random(10 + delta.round());
        final (a, b) = _pair(rng, _whiteBursts(rng, n + 2 * _rate), delta, n, 6);
        // The coarse value is 60 ms off and only claims ±100 ms.
        final fine = fineAlign(a: a, b: b, sampleRate: _rate, coarseDeltaMs: delta + 60, uncertaintyMs: 100)!;
        expect((fine.deltaMs - delta).abs(), lessThanOrEqualTo(2));
        expect(fine.confidence, greaterThanOrEqualTo(kMinConfidence));
      });

      test('speech-like noise shifted by $delta ms, SNR 0 dB, within 2 ms from the wall clocks alone', () {
        final rng = Random(20 + delta.round());
        final (a, b) = _pair(rng, _speechLike(rng, n + 2 * _rate), delta, n, 0);
        final fine = fineAlign(
            a: a, b: b, sampleRate: _rate, coarseDeltaMs: delta - 900, uncertaintyMs: kWallClockUncertaintyMs)!;
        expect((fine.deltaMs - delta).abs(), lessThanOrEqualTo(2));
        expect(fine.confidence, greaterThanOrEqualTo(kMinConfidence));
      });
    }

    test('swapping the tracks negates the delta (negative control for the lag sign)', () {
      // Negative control: with the lag sign flipped (checked by passing `eb, ea` to correlateEnvelopes in fineAlign),
      // the first expectation fails: the peak comes back at −137 ms, an error of 274 ms.
      final rng = Random(30);
      final (a, b) = _pair(rng, _whiteBursts(rng, n + 2 * _rate), 137, n, 6);
      final ab = fineAlign(a: a, b: b, sampleRate: _rate, coarseDeltaMs: 137, uncertaintyMs: 100)!;
      final ba = fineAlign(a: b, b: a, sampleRate: _rate, coarseDeltaMs: -137, uncertaintyMs: 100)!;
      expect((ab.deltaMs - 137).abs(), lessThanOrEqualTo(2));
      expect((ba.deltaMs + ab.deltaMs).abs(), lessThanOrEqualTo(0.5));
    });

    test('a rhythmic signal (noise gated at 3 Hz) still gives a confident peak', () {
      // Periodic side lobes every 333 ms; the confidence measures the peak against the side lobes' median and MAD,
      // so a few strong periodic lobes do not hide it.
      final rng = Random(35);
      final source = Float32List(n + 2 * _rate);
      for (var i = 0; i < source.length; i++) {
        source[i] = 0.1 * _gauss(rng) * (sin(2 * pi * 3 * i / _rate) > 0 ? 1 : 0.05);
      }
      final (a, b) = _pair(rng, source, 250, n, 10);
      final fine =
          fineAlign(a: a, b: b, sampleRate: _rate, coarseDeltaMs: 0, uncertaintyMs: kWallClockUncertaintyMs)!;
      expect((fine.deltaMs - 250).abs(), lessThanOrEqualTo(2));
      expect(fine.confidence, greaterThanOrEqualTo(kMinConfidence));
    });

    test('two independent noises have no confident peak, and align keeps the coarse value', () {
      final rng = Random(40);
      final a = _noisy(rng, _speechLike(rng, n), 20);
      final b = _noisy(rng, _speechLike(rng, n), 20);
      final fine = fineAlign(a: a, b: b, sampleRate: _rate, coarseDeltaMs: 0, uncertaintyMs: kWallClockUncertaintyMs)!;
      expect(fine.confidence, lessThan(kMinConfidence));
      final al = align(
        a: const RecordingTiming(startWallMs: 1000),
        b: const RecordingTiming(startWallMs: 1200),
        pcmA: a,
        pcmB: b,
        sampleRate: _rate,
      );
      expect(al.source, AlignmentSource.wallClock);
      expect(al.deltaMs, 200);
    });

    test('silence gives no fine result, and align keeps the coarse value', () {
      final silent = Float32List(n);
      expect(fineAlign(a: silent, b: silent, sampleRate: _rate, coarseDeltaMs: 0, uncertaintyMs: 100), isNull);
      final speech = _speechLike(Random(50), n);
      expect(fineAlign(a: speech, b: silent, sampleRate: _rate, coarseDeltaMs: 0, uncertaintyMs: 100), isNull);
      final timing = RecordingTiming(startWallMs: 5000, samples: _reports(Random(51), 0));
      final al = align(a: timing, b: timing, pcmA: silent, pcmB: silent, sampleRate: _rate);
      expect(al.source, AlignmentSource.coarse);
    });

    test('align takes the audio value when the peak is confident', () {
      final rng = Random(60);
      final (a, b) = _pair(rng, _speechLike(rng, n + 2 * _rate), 313, n, 3);
      const aStart = 1800000000000;
      final al = align(
        a: RecordingTiming(startWallMs: aStart, samples: _reports(Random(61), 50)),
        b: RecordingTiming(startWallMs: aStart + 313 + 50, samples: _reports(Random(62), -50)),
        pcmA: a,
        pcmB: b,
        sampleRate: _rate,
      );
      expect(al.source, AlignmentSource.audio);
      expect((al.deltaMs - 313).abs(), lessThanOrEqualTo(2));
      expect(al.confidence, greaterThanOrEqualTo(kMinConfidence));
    });
  });

  group('two-way', () {
    test('the offset is the midpoint of the two echoes', () {
      expect(twoWayOffsetMs(370, 90), 230);
      expect(twoWayOffsetMs(90, 370), 230);
    });

    test('each microphone hears the other voice through its loudspeaker: offset ± d', () {
      // A's timeline. Turns alternate; each voice reaches the far loudspeaker d = 140 ms later at −10 dB. B's
      // recording starts 230 ms after A's.
      const delta = 230.0;
      const d = 140.0;
      const n = 30 * _rate;
      const base = 2 * _rate;
      final rng = Random(70);
      final voiceA = Float32List(n + 2 * base);
      final voiceB = Float32List(n + 2 * base);
      var i = 0;
      var aTalks = true;
      while (i < voiceA.length) {
        final turn = (_rate * (1.5 + 1.5 * rng.nextDouble())).round();
        final speech = _speechLike(rng, turn);
        final into = aTalks ? voiceA : voiceB;
        for (var k = 0; k < turn && i + k < into.length; k++) {
          into[i + k] = speech[k];
        }
        i += turn;
        aTalks = !aTalks;
      }
      final ds = (d * _rate / 1000).round();
      final lag = (delta * _rate / 1000).round();
      // A's mic at A-index t: A's voice + B's voice from d ago. B's mic at B-index m (A-time m + lag): B's voice +
      // A's voice from d ago.
      final micA = Float32List(n);
      final micB = Float32List(n);
      for (var t = 0; t < n; t++) {
        micA[t] = voiceA[base + t] + 0.3 * voiceB[base + t - ds];
        final at = base + t + lag;
        micB[t] = voiceB[at] + 0.3 * voiceA[at - ds];
      }
      final a = _noisy(rng, micA, 10);
      final b = _noisy(rng, micB, 10);
      final r = fineAlignTwoWay(a: a, b: b, sampleRate: _rate, coarseDeltaMs: delta + 40, uncertaintyMs: 80)!;
      expect((r.lag1Ms - (delta + d)).abs(), lessThanOrEqualTo(2));
      expect((r.lag2Ms - (delta - d)).abs(), lessThanOrEqualTo(2));
      expect((r.offsetMs - delta).abs(), lessThanOrEqualTo(2));
      expect((r.oneWayDelayMs - d).abs(), lessThanOrEqualTo(2));
      expect(r.confidence, greaterThanOrEqualTo(kMinConfidence));

      // The same tracks through align, with clock samples off by 40 ms.
      const aStart = 1800000000000;
      final al = align(
        a: RecordingTiming(startWallMs: aStart, samples: _reports(Random(71), 1000)),
        b: RecordingTiming(startWallMs: aStart + 270 + 1000, samples: _reports(Random(72), -1000)),
        pcmA: a,
        pcmB: b,
        sampleRate: _rate,
        twoWay: true,
      );
      expect(al.source, AlignmentSource.audio);
      expect((al.deltaMs - delta).abs(), lessThanOrEqualTo(2));
    });
  });

  test('a one-hour envelope searched over the wall-clock range finishes in under 2 s', () {
    // 3.6 million 1 ms hops per side; B is A shifted by 777 hops with its own noise. The search spans ±2.25 s
    // (4501 lags) over the loudest 60 s.
    const hops = 3600 * 1000;
    const shift = 777;
    final rng = Random(80);
    final la = Float64List(hops + shift);
    for (var k = 0; k < la.length; k++) {
      la[k] = log(0.01) + 2 * _gauss(rng);
    }
    final lb = Float64List(hops);
    for (var k = 0; k < hops; k++) {
      lb[k] = la[k + shift] + _gauss(rng);
    }
    final watch = Stopwatch()..start();
    final ea = Envelope.fromLevels(Float64List.sublistView(la, 0, hops), kHopMs);
    final eb = Envelope.fromLevels(lb, kHopMs);
    final curve = correlateEnvelopes(ea, eb, centerMs: 0, halfRangeMs: kWallClockUncertaintyMs + kSearchMarginMs)!;
    final peak = strongestPeaks(curve, count: 1).single;
    watch.stop();
    expect(peak.lagMs, closeTo(shift, 0.5));
    expect(peak.confidence, greaterThanOrEqualTo(kMinConfidence));
    expect(watch.elapsedMilliseconds, lessThan(2000));
  });
}

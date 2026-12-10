// SPDX-License-Identifier: AGPL-3.0-only
// The two halves of a call recording on one timeline (docs/proposals/RECORDING.md §2, §4), ported line for line from
// the Flutter app's lib/state/recording_align.dart so both apps compose the same video from the same files. Each device
// recorded only its own camera and microphone; after the exchange each holds both and places them to within one video
// frame (33 ms) before composing.
//
// Two steps. Coarse: from the clocks, each recording's start wall clock plus the contact's clock as the call saw it (an
// NTP-style offset, good to about half the round trip). Fine: the two microphones cross-correlated around the coarse
// value, good to about a millisecond when both hear the same sound. The caller passes mono PCM (the composer's `pcmOf`).
//
// Convention everywhere: `deltaMs` is where B's recording starts on A's timeline, relative to A's start; a moment at t ms
// in B's recording is at t + deltaMs in A's, so b[n] ≈ a[n + lag] with lag = deltaMs.

import Accelerate
import Foundation

enum RecordingAlign {
    /// One clock sample of the contact, as this device saw it: [localMs] this device's wall clock on arrival,
    /// [remoteMs] the contact's clock, [rttMs] the round trip then.
    struct ClockSample: Sendable {
        var localMs: Double
        var remoteMs: Double
        var rttMs: Double?
    }

    /// The timing sidecar one device saved next to its own track.
    struct Timing: Sendable {
        var startWallMs: Int64
        var samples: [ClockSample] = []
    }

    /// The contact's clock minus ours, with a bound on its error.
    struct ClockOffset: Sendable, Equatable {
        var offsetMs: Double
        var uncertaintyMs: Double
        var negated: ClockOffset { ClockOffset(offsetMs: -offsetMs, uncertaintyMs: uncertaintyMs) }
    }

    enum Source: Sendable { case wallClock, coarse, audio }

    /// The placement of B's recording on A's timeline.
    struct Alignment: Sendable {
        var deltaMs: Double
        var source: Source
        var uncertaintyMs: Double
        var confidence: Double?
    }

    static let minClockUncertaintyMs = 5.0
    static let noRttUncertaintyMs = 500.0
    static let wallClockUncertaintyMs = 2000.0
    static let maxStartGapMs = 60000.0
    static let maxCoarseUncertaintyMs = 10000.0
    static let lowestRttFraction = 0.25
    static let hopMs = 1.0
    static let highPassMs = 25.0
    static let searchMarginMs = 250.0
    static let maxSpanMs = 60000.0
    static let refineSpanMs = 10000.0
    static let peakExclusionMs = 30.0
    static let silenceRms = 1e-4
    static let minConfidence = 8.0
    static let minRawCorrelation = 0.1
    static let maxOneWayDelayMs = 1500.0
    static let minOneWayDelayMs = 30.0
    private static let energyFloor = 1e-12

    static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        let mid = s.count / 2
        return s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2
    }

    // MARK: coarse, from the clocks

    static func estimateClockOffset(_ samples: [ClockSample]) -> ClockOffset? {
        let usable = samples.filter { $0.localMs.isFinite && $0.remoteMs.isFinite }
        if usable.isEmpty { return nil }
        var timed: [(rtt: Double, offset: Double)] = []
        for s in usable {
            if let rtt = s.rttMs, rtt.isFinite, rtt >= 0 { timed.append((rtt, s.remoteMs - (s.localMs - rtt / 2))) }
        }
        if timed.isEmpty {
            let offsets = usable.map { $0.remoteMs - $0.localMs }
            let spread = (offsets.max()! - offsets.min()!) / 2
            return ClockOffset(offsetMs: median(offsets), uncertaintyMs: noRttUncertaintyMs + spread)
        }
        timed.sort { $0.rtt < $1.rtt }
        let count = max(1, Int((Double(timed.count) * lowestRttFraction).rounded(.up)))
        let chosen = timed.prefix(count).map(\.offset)
        let spread = (chosen.max()! - chosen.min()!) / 2
        return ClockOffset(offsetMs: median(chosen), uncertaintyMs: max(minClockUncertaintyMs, timed[0].rtt / 2 + spread))
    }

    static func combineClockOffsets(_ aViewOfB: ClockOffset?, _ bViewOfA: ClockOffset?) -> ClockOffset? {
        guard let a = aViewOfB else { return bViewOfA?.negated }
        guard let b = bViewOfA else { return a }
        let fromB = -b.offsetMs
        let u = max((a.uncertaintyMs + b.uncertaintyMs) / 2, abs(a.offsetMs - fromB) / 2)
        return ClockOffset(offsetMs: (a.offsetMs + fromB) / 2, uncertaintyMs: max(minClockUncertaintyMs, u))
    }

    static func coarseOffsetMs(aStartWallMs: Int64, bStartWallMs: Int64, offsetAbMs: Double) -> Double {
        Double(bStartWallMs) - offsetAbMs - Double(aStartWallMs)
    }

    static func coarseAlign(_ a: Timing, _ b: Timing) -> Alignment {
        let offset = combineClockOffsets(estimateClockOffset(a.samples), estimateClockOffset(b.samples))
        let coarse: Alignment
        if let offset {
            coarse = Alignment(deltaMs: coarseOffsetMs(aStartWallMs: a.startWallMs, bStartWallMs: b.startWallMs,
                                                       offsetAbMs: offset.offsetMs),
                               source: .coarse, uncertaintyMs: offset.uncertaintyMs)
        } else {
            // Int64 subtraction can overflow on a lying sidecar: in doubles
            coarse = Alignment(deltaMs: Double(b.startWallMs) - Double(a.startWallMs), source: .wallClock,
                               uncertaintyMs: wallClockUncertaintyMs)
        }
        let believable = coarse.deltaMs.isFinite && coarse.uncertaintyMs.isFinite && abs(coarse.deltaMs) <= maxStartGapMs
            && coarse.uncertaintyMs <= maxCoarseUncertaintyMs
        if believable { return coarse }
        return Alignment(deltaMs: 0, source: .wallClock, uncertaintyMs: wallClockUncertaintyMs)
    }

    // MARK: fine, from the microphones

    struct Envelope {
        var level: [Double]
        var detail: [Double]
        var hopMs: Double
        var count: Int { level.count }

        init(levels level: [Double], hopMs: Double) {
            let half = max(1, Int((RecordingAlign.highPassMs / 2 / hopMs).rounded()))
            var prefix = [Double](repeating: 0, count: level.count + 1)
            for i in 0..<level.count { prefix[i + 1] = prefix[i] + level[i] }
            var detail = [Double](repeating: 0, count: level.count)
            for i in 0..<level.count {
                let lo = max(0, i - half)
                let hi = min(level.count, i + half + 1)
                detail[i] = level[i] - (prefix[hi] - prefix[lo]) / Double(hi - lo)
            }
            self.level = level
            self.detail = detail
            self.hopMs = hopMs
        }
    }

    static func hopSamples(_ sampleRate: Int) -> Int { max(1, Int((Double(sampleRate) * hopMs / 1000).rounded())) }

    static func envelope(_ pcm: [Float], sampleRate: Int) -> Envelope {
        let hop = hopSamples(sampleRate)
        let n = pcm.count / hop
        var level = [Double](repeating: 0, count: n)
        pcm.withUnsafeBufferPointer { p in
            for k in 0..<n {
                var energy = 0.0
                let start = k * hop
                for i in start..<(start + hop) { energy += Double(p[i]) * Double(p[i]) }
                level[k] = log(energy / Double(hop) + energyFloor)
            }
        }
        return Envelope(levels: level, hopMs: Double(hop) * 1000 / Double(sampleRate))
    }

    struct LagCurve {
        var r: [Double]
        var firstLag: Int
        var hopMs: Double
        var windowStart: Int
        var windowLength: Int
        func lagMs(_ i: Double) -> Double { (Double(firstLag) + i) * hopMs }
    }

    private static func loudestWindow(_ a: Envelope, _ b: Envelope, lag: Int, from: Int, to: Int, w: Int) -> Int {
        let floor = log(energyFloor)
        func score(_ k: Int) -> Double {
            let j = k - lag
            return a.level[k] + (j >= 0 && j < b.count ? b.level[j] : floor)
        }
        var sum = 0.0
        for k in from..<(from + w) { sum += score(k) }
        var best = sum
        var bestStart = from
        var s = from + 1
        while s + w <= to {
            sum += score(s + w - 1) - score(s - 1)
            if sum > best {
                best = sum
                bestStart = s
            }
            s += 1
        }
        return bestStart
    }

    private static func meanEnergy(_ level: [Double], _ from: Int, _ to: Int) -> Double {
        if to <= from { return 0 }
        var sum = 0.0
        for k in from..<to { sum += exp(level[k]) }
        return sum / Double(to - from)
    }

    private static func prefix(_ x: [Double], squares: Bool = false) -> [Double] {
        var p = [Double](repeating: 0, count: x.count + 1)
        for i in 0..<x.count { p[i + 1] = p[i] + (squares ? x[i] * x[i] : x[i]) }
        return p
    }

    static func correlateEnvelopes(_ a: Envelope, _ b: Envelope, centerMs: Double, halfRangeMs: Double) -> LagCurve? {
        if a.count == 0 || b.count == 0 { return nil }
        let hopMs = a.hopMs
        let center = Int((centerMs / hopMs).rounded())
        let half = Int((halfRangeMs / hopMs).rounded(.up))
        let firstLag = center - half
        let lastLag = center + half
        let w = min(a.count, Int((maxSpanMs / hopMs).rounded()))
        let s0 = loudestWindow(a, b, lag: center, from: 0, to: a.count, w: w)
        let silence = silenceRms * silenceRms
        if meanEnergy(a.level, s0, s0 + w) < silence { return nil }
        let bFrom = max(0, s0 - lastLag)
        let bTo = min(b.count, s0 + w - firstLag)
        if meanEnergy(b.level, bFrom, bTo) < silence { return nil }
        let da = a.detail, db = b.detail
        let pa = prefix(da), pa2 = prefix(da, squares: true), pb = prefix(db), pb2 = prefix(db, squares: true)
        // A short overlap at the edge of the range correlates by chance as well as a long one does by cause
        let minOverlap = max(min(w, Int((1000 / hopMs).rounded())), Int((Double(min(w, b.count)) * 0.5).rounded(.down)))
        var r = [Double](repeating: .nan, count: lastLag - firstLag + 1)
        da.withUnsafeBufferPointer { x in
            db.withUnsafeBufferPointer { y in
                for i in 0..<r.count {
                    let lag = firstLag + i
                    let kLo = max(s0, lag)
                    let kHi = min(s0 + w, b.count + lag)
                    let n = kHi - kLo
                    if n < minOverlap || n < 2 { continue }
                    var dot = 0.0
                    vDSP_dotprD(x.baseAddress! + kLo, 1, y.baseAddress! + (kLo - lag), 1, &dot, vDSP_Length(n))
                    let sa = pa[kHi] - pa[kLo]
                    let sb = pb[kHi - lag] - pb[kLo - lag]
                    let va = pa2[kHi] - pa2[kLo] - sa * sa / Double(n)
                    let vb = pb2[kHi - lag] - pb2[kLo - lag] - sb * sb / Double(n)
                    r[i] = va > 1e-12 && vb > 1e-12 ? (dot - sa * sb / Double(n)) / (va * vb).squareRoot() : .nan
                }
            }
        }
        return LagCurve(r: r, firstLag: firstLag, hopMs: hopMs, windowStart: s0, windowLength: w)
    }

    struct Peak {
        var index: Double
        var lagMs: Double
        var value: Double
        var confidence: Double
    }

    private static func at(_ r: [Double], _ i: Int) -> Double {
        i >= 0 && i < r.count && !r[i].isNaN ? r[i] : -.infinity
    }

    private static func interpolate(_ r: [Double], _ i: Int) -> Double {
        let l = at(r, i - 1), m = r[i], h = at(r, i + 1)
        if !l.isFinite || !h.isFinite { return Double(i) }
        let den = l - 2 * m + h
        if den >= 0 { return Double(i) }
        return Double(i) + min(0.5, max(-0.5, 0.5 * (l - h) / den))
    }

    static func strongestPeaks(_ curve: LagCurve, count: Int = 2, minSeparationMs: Double = 2 * minOneWayDelayMs) -> [Peak] {
        let r = curve.r
        var maxima: [Int] = []
        for i in 0..<r.count where !r[i].isNaN && r[i] >= at(r, i - 1) && r[i] > at(r, i + 1) { maxima.append(i) }
        maxima.sort { r[$0] > r[$1] }
        let separation = minSeparationMs / curve.hopMs
        var chosen: [Int] = []
        for i in maxima {
            if chosen.count == count { break }
            if chosen.allSatisfy({ Double(abs($0 - i)) >= separation }) { chosen.append(i) }
        }
        let exclusion = Int((peakExclusionMs / curve.hopMs).rounded())
        var side: [Double] = []
        for i in 0..<r.count where !r[i].isNaN && chosen.allSatisfy({ abs($0 - i) > exclusion }) { side.append(r[i]) }
        // Median and MAD rather than mean and deviation: a regular rhythm's few strong side lobes do not inflate the
        // spread the peak is measured against
        let centre = side.isEmpty ? 0.0 : median(side)
        let spread = side.count < 2 ? 0.0 : 1.4826 * median(side.map { abs($0 - centre) })
        return chosen.map { i in
            let idx = interpolate(r, i)
            return Peak(index: idx, lagMs: curve.lagMs(idx), value: r[i],
                        confidence: spread > 0 ? (r[i] - centre) / spread : 0)
        }
    }

    private static func refineOnPcm(_ a: [Float], _ b: [Float], sampleRate: Int, lagMs: Double, _ ea: Envelope,
                                    _ eb: Envelope, _ curve: LagCurve) -> Double? {
        let hop = hopSamples(sampleRate)
        let lagHops = Int((lagMs / curve.hopMs).rounded())
        let w = min(curve.windowLength, Int((refineSpanMs / curve.hopMs).rounded()))
        let start = loudestWindow(ea, eb, lag: lagHops, from: curve.windowStart,
                                  to: curve.windowStart + curve.windowLength, w: w) * hop
        let end = min(a.count, start + w * hop)
        let center = Int((lagMs * Double(sampleRate) / 1000).rounded())
        var values = [Double](repeating: 0, count: 4 * hop + 1)
        let ok: Bool = a.withUnsafeBufferPointer { x in
            b.withUnsafeBufferPointer { y in
                for i in 0..<values.count {
                    let lag = center - 2 * hop + i
                    let lo = max(start, lag)
                    let hi = min(end, b.count + lag)
                    let n = hi - lo
                    if n < sampleRate / 10 { return false }
                    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                    for k in lo..<hi {
                        let p = Double(x[k]), q = Double(y[k - lag])
                        sa += p
                        sb += q
                        saa += p * p
                        sbb += q * q
                        sab += p * q
                    }
                    let va = saa - sa * sa / Double(n)
                    let vb = sbb - sb * sb / Double(n)
                    values[i] = va > 0 && vb > 0 ? abs((sab - sa * sb / Double(n)) / (va * vb).squareRoot()) : 0
                }
                return true
            }
        }
        if !ok { return nil }
        var best = 0
        for i in 1..<values.count where values[i] > values[best] { best = i }
        if values[best] < minRawCorrelation || best == 0 || best == values.count - 1 { return nil }
        return (Double(center - 2 * hop) + interpolate(values, best)) * 1000 / Double(sampleRate)
    }

    struct Fine {
        var deltaMs: Double
        var confidence: Double
    }

    static func fineAlign(a: [Float], b: [Float], sampleRate: Int, coarseDeltaMs: Double, uncertaintyMs: Double) -> Fine? {
        let ea = envelope(a, sampleRate: sampleRate), eb = envelope(b, sampleRate: sampleRate)
        guard let curve = correlateEnvelopes(ea, eb, centerMs: coarseDeltaMs, halfRangeMs: uncertaintyMs + searchMarginMs),
              let peak = strongestPeaks(curve, count: 1).first else { return nil }
        let refined = refineOnPcm(a, b, sampleRate: sampleRate, lagMs: peak.lagMs, ea, eb, curve)
        return Fine(deltaMs: refined ?? peak.lagMs, confidence: peak.confidence)
    }

    struct TwoWay {
        var lag1Ms: Double
        var lag2Ms: Double
        var confidence: Double
        var offsetMs: Double { (lag1Ms + lag2Ms) / 2 }
        var oneWayDelayMs: Double { (lag1Ms - lag2Ms) / 2 }
    }

    /// Each microphone also hears the other side's voice from its loudspeaker, one network delay later: two peaks, and
    /// the placement is halfway between them.
    static func fineAlignTwoWay(a: [Float], b: [Float], sampleRate: Int, coarseDeltaMs: Double, uncertaintyMs: Double,
                                maxOneWayDelayMs: Double = RecordingAlign.maxOneWayDelayMs) -> TwoWay? {
        let ea = envelope(a, sampleRate: sampleRate), eb = envelope(b, sampleRate: sampleRate)
        guard let curve = correlateEnvelopes(ea, eb, centerMs: coarseDeltaMs,
                                             halfRangeMs: uncertaintyMs + maxOneWayDelayMs + searchMarginMs)
        else { return nil }
        let peaks = strongestPeaks(curve, count: 2, minSeparationMs: 2 * minOneWayDelayMs)
        if peaks.count < 2 { return nil }
        let lags = peaks.map { refineOnPcm(a, b, sampleRate: sampleRate, lagMs: $0.lagMs, ea, eb, curve) ?? $0.lagMs }.sorted()
        let result = TwoWay(lag1Ms: lags[1], lag2Ms: lags[0], confidence: min(peaks[0].confidence, peaks[1].confidence))
        if result.oneWayDelayMs > maxOneWayDelayMs { return nil }
        if abs(result.offsetMs - coarseDeltaMs) > uncertaintyMs + searchMarginMs { return nil }
        return result
    }

    static func align(a: Timing, b: Timing, pcmA: [Float]? = nil, pcmB: [Float]? = nil, sampleRate: Int = 0,
                      twoWay: Bool = false) -> Alignment {
        let coarse = coarseAlign(a, b)
        guard let pcmA, let pcmB, sampleRate > 0 else { return coarse }
        let deltaMs: Double, confidence: Double
        if twoWay {
            guard let f = fineAlignTwoWay(a: pcmA, b: pcmB, sampleRate: sampleRate, coarseDeltaMs: coarse.deltaMs,
                                          uncertaintyMs: coarse.uncertaintyMs) else { return coarse }
            deltaMs = f.offsetMs
            confidence = f.confidence
        } else {
            guard let f = fineAlign(a: pcmA, b: pcmB, sampleRate: sampleRate, coarseDeltaMs: coarse.deltaMs,
                                    uncertaintyMs: coarse.uncertaintyMs) else { return coarse }
            deltaMs = f.deltaMs
            confidence = f.confidence
        }
        if confidence < minConfidence { return coarse }
        return Alignment(deltaMs: deltaMs, source: .audio,
                         uncertaintyMs: Double(hopSamples(sampleRate)) * 1000 / Double(sampleRate), confidence: confidence)
    }
}

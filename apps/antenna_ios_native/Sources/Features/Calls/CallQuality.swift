// SPDX-License-Identifier: AGPL-3.0-only
// How well a call comes through, as 1–4 bars for each side (CALLS.md §2.10; lib/state/call_quality.dart line for
// line): each side scores what it RECEIVES every 2 s and tells the other its score inside the call. Audio decides;
// a poor picture lowers the score to the middle at most.

import Foundation

/// The cumulative counters of one moment of a call's statistics.
struct CallStatsCounters: Equatable, Sendable {
    var rttMs: Double?
    var audioReceived = 0
    var audioLost = 0
    var audioJitterMs: Double?
    var videoReceived = 0
    var videoLost = 0
    var videoFrameHeight: Int?
    var videoFps: Double?
    /// Video frames decoded so far, audio and video bytes received (the live test's proof that media flows).
    var videoFramesDecoded = 0
    var audioBytes = 0
    var videoBytes = 0

    /// The counters of WebRTC's standard statistics (`inbound-rtp` per kind, the selected pair's round trip).
    static func from(_ reports: [(type: String, values: [String: Any])]) -> CallStatsCounters {
        func n(_ v: Any?) -> Double? {
            if let x = v as? NSNumber { return x.doubleValue }
            if let s = v as? String { return Double(s) }
            return nil
        }
        func i(_ v: Any?) -> Int { Int(n(v) ?? 0) }
        var out = CallStatsCounters()
        for r in reports {
            let v = r.values
            if r.type == "inbound-rtp" {
                let kind = (v["kind"] ?? v["mediaType"]) as? String
                if kind == "audio" {
                    out.audioReceived += i(v["packetsReceived"])
                    out.audioLost += i(v["packetsLost"])
                    out.audioBytes += i(v["bytesReceived"])
                    if let j = n(v["jitter"]) { out.audioJitterMs = j * 1000 }
                } else if kind == "video" {
                    out.videoReceived += i(v["packetsReceived"])
                    out.videoLost += i(v["packetsLost"])
                    out.videoBytes += i(v["bytesReceived"])
                    out.videoFramesDecoded += i(v["framesDecoded"])
                    out.videoFrameHeight = n(v["frameHeight"]).map { Int($0) } ?? out.videoFrameHeight
                    out.videoFps = n(v["framesPerSecond"]) ?? out.videoFps
                }
            } else if r.type == "candidate-pair", v["state"] as? String == "succeeded",
                      (v["nominated"] as? NSNumber)?.boolValue == true {
                if let t = n(v["currentRoundTripTime"]) { out.rttMs = t * 1000 }
            }
        }
        out.audioLost = max(0, out.audioLost)
        out.videoLost = max(0, out.videoLost)
        return out
    }
}

/// The bars (1 bad, 2 middling, 3–4 good) for packets received and lost over one interval and the path's figures.
func callQualityBars(audioReceived: Int, audioLost: Int, rttMs: Double? = nil, jitterMs: Double? = nil,
                     expectVideo: Bool = false, videoReceived: Int = 0, videoLost: Int = 0, frameHeight: Int? = nil,
                     fps: Double? = nil) -> Int {
    func step(_ v: Double, _ good: Double, _ fair: Double, _ poor: Double) -> Int {
        v < good ? 4 : (v < fair ? 3 : (v < poor ? 2 : 1))
    }
    // No sound arrives at all (even a muted microphone sends packets): the worst.
    if audioReceived <= 0 { return 1 }
    var audio = step(Double(audioLost) / Double(audioReceived + audioLost), 0.01, 0.03, 0.08)
    if let rttMs { audio = min(audio, step(rttMs, 150, 300, 600)) }
    if let jitterMs { audio = min(audio, step(jitterMs, 30, 60, 120)) }
    if !expectVideo { return audio }
    var video = 1
    if videoReceived > 0 {
        let h = frameHeight ?? 0
        let f = fps ?? 0
        video = h >= 540 && f >= 20 ? 4 : (h >= 360 && f >= 15 ? 3 : (h >= 180 && f >= 8 ? 2 : 1))
        video = min(video, step(Double(videoLost) / Double(videoReceived + videoLost), 0.02, 0.05, 0.12))
    }
    // The picture lowers the score to the middle at most: the sound decides whether the call is bad.
    return min(audio, video < 2 ? 2 : video)
}

/// The bars of a call over time: each `add` scores the interval since the previous counters.
struct CallQualityMeter {
    private var last: CallStatsCounters?

    mutating func add(_ now: CallStatsCounters, expectVideo: Bool) -> Int {
        let l = last
        last = now
        func delta(_ a: Int, _ b: Int?) -> Int { b == nil || a < b! ? a : a - b! }
        return callQualityBars(
            audioReceived: delta(now.audioReceived, l?.audioReceived), audioLost: delta(now.audioLost, l?.audioLost),
            rttMs: now.rttMs, jitterMs: now.audioJitterMs, expectVideo: expectVideo,
            videoReceived: delta(now.videoReceived, l?.videoReceived), videoLost: delta(now.videoLost, l?.videoLost),
            frameHeight: now.videoFrameHeight, fps: now.videoFps)
    }
}

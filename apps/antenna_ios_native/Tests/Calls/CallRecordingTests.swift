// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (CONTROL §43, D-176): the state against a scripted core and a fake recorder
// (the cases of the Flutter app's test/widget/recording_test.dart), the alignment of the two sides on synthetic signals
// with known offsets (test/host/recording_align_test.dart; every random source seeded), and this app's recorder
// writing real files from the taps' kinds of input, then the Flutter app's composer making the one video of them.

import AVFoundation
import WebRTC
import XCTest
@testable import AntennaNative

private func rec(_ phase: String, byMe: Bool = true, video: Bool = false, answered: Bool? = nil, reason: String? = nil,
                 dir: String? = "/tmp/rec", mine: String? = nil, complete: Bool = false, clock: Int64? = nil) -> RecordingInfo {
    RecordingInfo(call: callId, contact: "emily", linkId: emilyLink, byMe: byMe, kinds: video ? ["audio", "video"] : ["audio"],
                  phase: phase, answered: answered, askedMs: 1, startedMs: phase == "asking" ? nil : 1000,
                  stoppedMs: phase == "stopped" ? 61000 : nil, mine: mine, reason: reason,
                  dir: phase == "asking" || phase == "declined" ? nil : dir, clockInMs: clock, complete: complete)
}

private func recValue(_ r: RecordingInfo) -> CoreValue {
    var o: [String: CoreValue] = ["type": "recording", "call": .string(r.call), "contact": .string(r.contact),
                                  "link_id": .string(r.linkId), "by_me": .bool(r.byMe),
                                  "kinds": .array(r.kinds.map { .string($0) }), "phase": .string(r.phase), "asked_ms": 1]
    if let a = r.answered { o["answered"] = .bool(a) }
    if let d = r.dir { o["dir"] = .string(d) }
    if let m = r.mine { o["mine"] = .string(m) }
    if let x = r.reason { o["reason"] = .string(x) }
    return .object(o)
}

@MainActor
final class CallRecordingTests: XCTestCase {
    private func connected(video: Bool = false, canRecord: Bool = true) async -> (CallManager, ScriptedCore, FakeCallRecorder) {
        let core = ScriptedCore()
        let m = CallManager(core: core, engine: TestEngine(), log: CallLog(file: nil))
        m.endLinger = .zero
        m.reportLinger = .zero
        m.candidateBatchWait = .zero
        m.recordings.noticeFor = .seconds(30)
        let fake = FakeCallRecorder()
        m.recordings.recorder = fake
        await m.startCall(emilyLink, video: video)
        m.onCallSignal(CallSignalEvent(call: callId, contact: "Emily", answerSdp: answerSdp))
        await flush()
        (m.activeCall?.peer as? TestPeer)?.path(.connected)
        m.activeCall?.canRecord = canRecord
        return (m, core, fake)
    }

    func testRecordAsksThenRecordsWithTheIndicatorAndStopStopsAndFinishesTheFiles() async {
        let (m, core, fake) = await connected(video: true)
        XCTAssertTrue(m.canAskRecording)
        core.answers["record_ask"] = recValue(rec("asking", video: true))
        await m.askToRecord()
        XCTAssertEqual(core.last("record_ask")?["kinds"], .array(["audio", "video"]))
        XCTAssertEqual(m.liveRecording?.phase, "asking")
        XCTAssertFalse(m.canAskRecording)
        XCTAssertTrue(fake.log.isEmpty, "nothing records while the contact is asked")
        // Everyone agreed: the daemon says recording, and only then this device records itself
        m.onRecording(rec("recording", video: true))
        XCTAssertEqual(fake.log, ["start video"])
        XCTAssertNotNil(m.recordings.minutesLeft)
        core.answers["record_stop"] = recValue(rec("stopped", video: true))
        await m.stopRecording()
        XCTAssertNotNil(core.last("record_stop"))
        m.onRecording(rec("stopped", video: true, clock: 42))
        await m.recordings.finishing?.value
        XCTAssertEqual(fake.log, ["start video", "stop -"], "stopped once, on the reply")
        XCTAssertEqual(m.recordings.notice, .stoppedByContact)
    }

    func testCaptureNeverStartsWithoutTheDaemonAndStopsWhenTheRecordingEndsAnyWay() async {
        let (m, _, fake) = await connected()
        m.onRecording(rec("asking", byMe: false, answered: true))
        m.onRecording(rec("declined", byMe: false, reason: "withdrawn"))
        XCTAssertTrue(fake.log.isEmpty)
        m.onRecording(rec("recording"))
        m.onRecording(rec("recording"))
        XCTAssertEqual(fake.log, ["start audio"], "one start for one recording")
        m.onRecording(rec("stopped", clock: 7))
        await m.recordings.finishing?.value
        XCTAssertEqual(fake.log, ["start audio", "stop 7"], "the daemon's clock sample goes into timing.json")
    }

    func testNoSpaceNoAskAndTheIndicatorSaysHowLongIsLeft() async {
        let (m, core, fake) = await connected()
        fake.free = recordBytesPerSecondAudio * 60 // one minute
        await m.askToRecord()
        XCTAssertNil(core.last("record_ask"))
        XCTAssertEqual(m.recordings.notice, .noSpace)
        fake.free = recordBytesPerSecondAudio * 60 * 20
        core.answers["record_ask"] = recValue(rec("asking"))
        await m.askToRecord()
        XCTAssertEqual(m.recordings.minutesLeft, 20)
    }

    func testANearlyFullDeviceAndARecorderThatBreaksStopItForEveryone() async {
        let (m, core, fake) = await connected()
        m.recordings.spaceEvery = .milliseconds(20)
        core.answers["record_stop"] = recValue(rec("stopped"))
        m.onRecording(rec("recording"))
        fake.free = recordBytesPerSecondAudio * 30
        await flush(80)
        XCTAssertNotNil(core.last("record_stop"), "the device stops it for everyone while the files can be finished")
        XCTAssertEqual(m.recordings.notice, .full, "the own reason, not \"Recording stopped\"")
        XCTAssertEqual(fake.log.last, "stop -")

        let (m2, core2, fake2) = await connected()
        core2.answers["record_stop"] = recValue(rec("stopped"))
        m2.onRecording(rec("recording"))
        fake2.onFailed?()
        await flush()
        XCTAssertNotNil(core2.last("record_stop"))
        XCTAssertEqual(m2.recordings.notice, .broke)
        XCTAssertEqual(m2.liveRecording?.phase, "stopped")
    }

    func testTheAskedSideAllowsBothKindsOrNeitherAndWithoutRoomAnswersItCannot() async {
        let (m, core, fake) = await connected(video: true)
        m.onRecording(rec("asking", byMe: false, video: true))
        XCTAssertNotNil(m.recordQuestion)
        core.answers["record_consent"] = recValue(rec("asking", byMe: false, video: true, answered: true))
        await m.answerRecording(allow: true)
        let yes = core.last("record_consent")
        XCTAssertEqual(yes?["audio"], .bool(true))
        XCTAssertEqual(yes?["video"], .bool(true))
        XCTAssertNil(yes?["cannot"])
        XCTAssertNil(m.recordQuestion, "answered: waiting for the start")

        let (m2, core2, _) = await connected(video: true)
        m2.onRecording(rec("asking", byMe: false, video: true))
        await m2.answerRecording(allow: false)
        XCTAssertEqual(core2.last("record_consent")?["audio"], .bool(false))
        XCTAssertEqual(core2.last("record_consent")?["video"], .bool(false))

        let (m3, core3, fake3) = await connected()
        fake3.free = 1000
        m3.onRecording(rec("asking", byMe: false))
        await m3.answerRecording(allow: true)
        XCTAssertEqual(core3.last("record_consent")?["cannot"], .bool(true))
        XCTAssertEqual(core3.last("record_consent")?["audio"], .bool(false))
        XCTAssertEqual(m3.recordings.notice, .noSpace)
        _ = fake
    }

    func testADeviceThatCannotRecordAnswersForThePersonAndSaysWhy() async {
        let (m, core, _) = await connected()
        m.recordings.recorder = nil
        XCTAssertFalse(m.canAskRecording, "no Record without a recorder")
        m.onRecording(rec("asking", byMe: false))
        await flush()
        XCTAssertEqual(core.last("record_consent")?["cannot"], .bool(true))
        XCTAssertEqual(m.recordings.notice, .unavailableHere)
    }

    func testNotesANoADeviceThatCannotNoAnswer() async {
        let (m, _, _) = await connected()
        m.onRecording(rec("asking"))
        m.onRecording(rec("declined", reason: "contact_declined"))
        XCTAssertEqual(m.recordings.notice, .declined)
        m.onRecording(rec("asking"))
        m.onRecording(rec("declined", reason: "contact_cannot"))
        XCTAssertEqual(m.recordings.notice, .cannot)
        m.onRecording(rec("asking"))
        m.onRecording(rec("declined", reason: "no_answer"))
        XCTAssertEqual(m.recordings.notice, .noAnswer)
        XCTAssertTrue(m.canAskRecording, "after a no the person may ask again")
    }

    func testAfterTheCallTheChoiceSendWaitsForTheFilesAndCanBePutAside() async {
        let (m, core, _) = await connected()
        m.onRecording(rec("recording"))
        m.onRecording(rec("stopped"))
        XCTAssertNil(m.recordChoice, "never during a call")
        await m.hangUp()
        await flush()
        XCTAssertEqual(m.recordChoice?.call, callId)
        m.putRecordChoiceAside(callId)
        XCTAssertNil(m.recordChoice)
        m.bringRecordChoiceBack(callId)
        XCTAssertNotNil(m.recordChoice)
        core.answers["record_decide"] = recValue(rec("stopped", mine: "send"))
        await m.decideRecording(callId, send: true)
        XCTAssertEqual(core.last("record_decide")?["choice"], "send")
        XCTAssertNil(m.recordChoice)
        XCTAssertEqual(m.recordings.with(emilyLink).count, 1)
    }

    func testOnceEveryonesFilesAreHereTheOneVideoIsMadeByItself() async throws {
        let (m, _, fake) = await connected()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString)").path
        for side in ["mine", "theirs"] {
            try FileManager.default.createDirectory(atPath: dir + "/" + side, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dir + "/\(side)/audio.m4a", contents: Data([0]))
        }
        m.onRecording(rec("sending", dir: dir, mine: "send", complete: true))
        await flush(50)
        XCTAssertTrue(fake.log.contains("compose"))
        XCTAssertEqual(m.recordings.composed[callId], dir + "/call.m4a")
    }

    func testTheRecordingShapesDecodeAsTheCoreSendsThem() throws {
        let json = """
        {"call":"00","contact":"emily","link_id":"0b","by_me":false,"kinds":["audio","video"],"phase":"sending",
         "asked_ms":1,"dir":"/x","tracks":[{"side":"theirs","name":"video.mov","size":12,"here":true,"file":"ab"}],
         "clock_in_ms":-17,"complete":true}
        """
        let r = try JSONDecoder.core.decode(RecordingInfo.self, from: Data(json.utf8))
        XCTAssertTrue(r.video)
        XCTAssertEqual(r.tracks.first?.file, "ab")
        XCTAssertEqual(r.clockInMs, -17)
        XCTAssertTrue(r.complete)
        let short = try JSONDecoder.core.decode(RecordingInfo.self, from: Data(
            #"{"call":"00","contact":"e","link_id":"0b","by_me":true,"kinds":["audio"],"phase":"asking","asked_ms":1}"#.utf8))
        XCTAssertEqual(short.tracks, [])
        XCTAssertFalse(short.complete)
    }
}

// MARK: alignment

/// A seeded generator (SplitMix64), so every run is the same.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gauss() -> Double { (-2 * log(1 - unit())).squareRoot() * cos(2 * .pi * unit()) }
}

private let rate = 8000

/// Bursts of white noise (50–400 ms) separated by silences (100–600 ms).
private func whiteBursts(_ g: inout Seeded, _ n: Int) -> [Float] {
    var s = [Float](repeating: 0, count: n)
    var i = 0
    while i < n {
        i += Int((Double(rate) * (0.1 + 0.5 * g.unit())).rounded())
        let len = Int((Double(rate) * (0.05 + 0.35 * g.unit())).rounded())
        let amp = 0.1 + 0.3 * g.unit()
        var k = i
        while k < min(n, i + len) {
            s[k] = Float(amp * g.gauss())
            k += 1
        }
        i += len
    }
    return s
}

/// Speech-like: low-passed noise under raised-cosine syllables, in phrases with pauses.
private func speechLike(_ g: inout Seeded, _ n: Int) -> [Float] {
    var s = [Float](repeating: 0, count: n)
    var i = 0
    var y = 0.0
    while i < n {
        i += Int((Double(rate) * (0.2 + 0.6 * g.unit())).rounded())
        let syllables = 3 + Int(g.next() % 6)
        var j = 0
        while j < syllables && i < n {
            let len = Int((Double(rate) * (0.12 + 0.13 * g.unit())).rounded())
            let amp = 0.1 + 0.3 * g.unit()
            var k = 0
            while k < len && i + k < n {
                y = 0.6 * y + 0.4 * g.gauss()
                s[i + k] = Float(amp * y * 0.5 * (1 - cos(2 * .pi * Double(k) / Double(len))))
                k += 1
            }
            i += len
            j += 1
        }
    }
    return s
}

private func noisy(_ g: inout Seeded, _ x: [Float], snrDb: Double) -> [Float] {
    let rms = (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot()
    let sd = rms / pow(10, snrDb / 20)
    return x.map { $0 + Float(sd * g.gauss()) }
}

/// Two microphones hearing the same source: B's recording starts `deltaMs` after A's on A's timeline.
private func pair(_ g: inout Seeded, _ source: [Float], deltaMs: Double, n: Int, snrDb: Double) -> ([Float], [Float]) {
    let base = rate
    let lag = Int((deltaMs * Double(rate) / 1000).rounded())
    let a = Array(source[base..<(base + n)])
    let b = Array(source[(base + lag)..<(base + lag + n)])
    return (noisy(&g, a, snrDb: snrDb), noisy(&g, b, snrDb: snrDb))
}

/// Sender reports B → A as A sees them: B's clock `offsetMs` ahead; 40 ms each way plus jitter.
private func reports(_ g: inout Seeded, offsetMs: Double, count: Int = 40) -> [RecordingAlign.ClockSample] {
    (0..<count).map { i in
        let remote = 1.8e12 + Double(i) * 1000
        let toA = 40 - 5 * log(1 - g.unit())
        let toB = 40 - 5 * log(1 - g.unit())
        return .init(localMs: remote - offsetMs + toA, remoteMs: remote, rttMs: toA + toB)
    }
}

final class RecordingAlignTests: XCTestCase {
    func testTheClockOffsetIsWithinItsUncertaintyAndBothDirectionsCombine() {
        var g = Seeded(state: 1)
        let est = RecordingAlign.estimateClockOffset(reports(&g, offsetMs: 12345.6))!
        XCTAssertLessThanOrEqual(abs(est.offsetMs - 12345.6), est.uncertaintyMs)
        XCTAssertLessThanOrEqual(est.uncertaintyMs, 60)
        XCTAssertNil(RecordingAlign.estimateClockOffset([]))

        let offset = 7777.0
        var g4 = Seeded(state: 4), g5 = Seeded(state: 5)
        let aSamples = reports(&g4, offsetMs: offset), bSamples = reports(&g5, offsetMs: -offset)
        let aStart: Int64 = 1_800_000_000_000
        let al = RecordingAlign.coarseAlign(.init(startWallMs: aStart, samples: aSamples),
                                            .init(startWallMs: aStart + 1500 + Int64(offset), samples: bSamples))
        XCTAssertEqual(al.source, .coarse)
        XCTAssertLessThanOrEqual(abs(al.deltaMs - 1500), al.uncertaintyMs)
        XCTAssertEqual(RecordingAlign.coarseOffsetMs(aStartWallMs: 1000, bStartWallMs: 9000, offsetAbMs: 7777), 223)
    }

    func testWithoutSamplesTheWallClocksAndALyingSidecarIsNotBelieved() {
        let al = RecordingAlign.coarseAlign(.init(startWallMs: 1000), .init(startWallMs: 3500))
        XCTAssertEqual(al.source, .wallClock)
        XCTAssertEqual(al.deltaMs, 2500)
        for b: Int64 in [1000 + 60001, -9_000_000_000_000, 9_000_000_000_000_000_000] {
            let x = RecordingAlign.coarseAlign(.init(startWallMs: 1000), .init(startWallMs: b))
            XCTAssertEqual(x.deltaMs, 0)
            XCTAssertEqual(x.uncertaintyMs, RecordingAlign.wallClockUncertaintyMs)
        }
        let huge = [RecordingAlign.ClockSample(localMs: 1000, remoteMs: 0, rttMs: 86_400_000)]
        let day = RecordingAlign.coarseAlign(.init(startWallMs: 1000, samples: huge), .init(startWallMs: 1500, samples: huge))
        XCTAssertEqual(day.deltaMs, 0)
    }

    func testWhiteNoiseBurstsShiftedAreFoundWithinTwoMilliseconds() {
        let n = 20 * rate
        for delta in [137.0, -480.0, 0.0] {
            var g = Seeded(state: UInt64(10 + Int(delta) + 1000))
            let source = whiteBursts(&g, n + 2 * rate)
            let (a, b) = pair(&g, source, deltaMs: delta, n: n, snrDb: 6)
            let fine = RecordingAlign.fineAlign(a: a, b: b, sampleRate: rate, coarseDeltaMs: delta + 60, uncertaintyMs: 100)
            XCTAssertNotNil(fine, "delta \(delta)")
            XCTAssertLessThanOrEqual(abs((fine?.deltaMs ?? .infinity) - delta), 2, "delta \(delta)")
        }
    }

    func testWithALyingSidecarTheMicrophonesStillPlaceTheTracksQuickly() {
        var g = Seeded(state: 31)
        let n = 20 * rate
        let (a, b) = pair(&g, speechLike(&g, n + 2 * rate), deltaMs: 700, n: n, snrDb: 6)
        let t0 = Date()
        let al = RecordingAlign.align(a: .init(startWallMs: 1000), b: .init(startWallMs: 9_000_000_000_000_000_000),
                                      pcmA: a, pcmB: b, sampleRate: rate)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5)
        XCTAssertEqual(al.source, .audio)
        XCTAssertLessThanOrEqual(abs(al.deltaMs - 700), 2)
    }

    func testSilenceFallsBackToTheClocks() {
        let quiet = [Float](repeating: 0, count: 10 * rate)
        let al = RecordingAlign.align(a: .init(startWallMs: 1000), b: .init(startWallMs: 1400), pcmA: quiet, pcmB: quiet,
                                      sampleRate: rate, twoWay: true)
        XCTAssertEqual(al.source, .wallClock)
        XCTAssertEqual(al.deltaMs, 400)
    }
}

// MARK: the real recorder

@MainActor
final class LocalCallRecorderTests: XCTestCase {
    private func pixelBuffer(_ w: Int, _ h: Int, luma: UInt8) -> CVPixelBuffer {
        var px: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &px)
        CVPixelBufferLockBaseAddress(px!, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(px!, 0), Int32(luma), CVPixelBufferGetBytesPerRowOfPlane(px!, 0) * h)
        memset(CVPixelBufferGetBaseAddressOfPlane(px!, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(px!, 1) * h / 2)
        CVPixelBufferUnlockBaseAddress(px!, [])
        return px!
    }

    private func hostNs() -> Int64 {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Int64(mach_absolute_time() * UInt64(tb.numer) / UInt64(tb.denom))
    }

    /// 10 ms of a 440 Hz tone at 48 kHz, as the microphone tap hands it on.
    private func tone(_ k: Int) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 480)!
        b.frameLength = 480
        for i in 0..<480 { b.floatChannelData![0][i] = Float(0.3 * sin(2 * .pi * 440 * Double(k * 480 + i) / 48000)) }
        return b
    }

    /// The tracks the recorder asks whether the microphone and camera are on.
    private func liveTracks() -> (RTCAudioTrack, RTCVideoTrack) {
        let f = RTCPeerConnectionFactory()
        let audio = f.audioTrack(with: f.audioSource(with: nil), trackId: "a")
        let video = f.videoTrack(with: f.videoSource(), trackId: "v")
        CallLocalMedia.shared.set(audio: audio, video: video)
        return (audio, video)
    }

    func testAVideoRecordingWritesTheCameraAndTheMicrophoneAndTheTimingThenTheComposerMakesOneVideo() async throws {
        let (audio, video) = liveTracks()
        defer { CallLocalMedia.shared.clear(audio: audio) }
        let r = LocalCallRecorder()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString)").path
        try r.start(dir: dir, video: true)
        guard let w = RecorderWriter.current else { return XCTFail("no writer") }
        let start = hostNs()
        for k in 0..<60 {
            let px = pixelBuffer(640, 480, luma: UInt8(40 + k * 3))
            w.videoFrame(RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: px), rotation: ._0,
                                       timeStampNs: start + Int64(k) * 33_333_333))
            for j in 0..<3 { w.audio(tone(k * 3 + j)) }
            try await Task.sleep(for: .milliseconds(30))
        }
        // The camera switched off: black of the camera's size, the time goes on
        video.isEnabled = false
        for k in 60..<70 {
            w.videoFrame(RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer(640, 480, luma: 200)),
                                       rotation: ._0, timeStampNs: start + Int64(k) * 33_333_333))
            try await Task.sleep(for: .milliseconds(30))
        }
        await r.stop(clockInMs: 42)
        XCTAssertNil(RecorderWriter.current)

        let mov = dir + "/mine/video.mov"
        XCTAssertTrue(FileManager.default.fileExists(atPath: mov))
        let asset = AVURLAsset(url: URL(fileURLWithPath: mov))
        let vt = try await asset.loadTracks(withMediaType: .video)
        let at = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(vt.count, 1)
        XCTAssertEqual(at.count, 1, "the microphone in the same file")
        let size = try await vt[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 640, height: 480), "the capture size, not the call's")
        let seconds = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(seconds, 1.5)

        let timing = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/mine/timing.json")))
            as! [String: Any]
        XCTAssertEqual(timing["clock_in_ms"] as? Int, 42)
        // A real-time writer may skip a frame it is not ready for, as with a camera; the black ones count on
        let frames = (timing["frames_us"] as? [NSNumber])?.map(\.int64Value) ?? []
        XCTAssertGreaterThan(frames.count, 60)
        XCTAssertGreaterThan(frames.last ?? 0, 60 * 33_333, "the frames after the camera went off are written too")
        XCTAssertGreaterThanOrEqual(timing["audio_first_us"] as? Int ?? -1, 0)
        XCTAssertEqual(timing["audio_rate"] as? Double, 48000)

        // Both sides' files as they would be after the exchange: the one video, and the microphone for alignment
        try FileManager.default.createDirectory(atPath: dir + "/theirs", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: mov, toPath: dir + "/theirs/video.mov")
        let pcm = await r.pcm(mov, rate: 8000, seconds: 600)
        XCTAssertGreaterThan(pcm?.count ?? 0, 8000)
        let out = try await r.compose(dir: dir, left: mov, right: dir + "/theirs/video.mov", deltaMs: 120)
        XCTAssertEqual(out, dir + "/call.mov")
        let composed = try await AVURLAsset(url: URL(fileURLWithPath: out)).loadTracks(withMediaType: .video)
        let composedSize = try await composed.first?.load(.naturalSize)
        XCTAssertEqual(composedSize, CGSize(width: 1920, height: 1080))
        if let dest = ProcessInfo.processInfo.environment["RECORDING_PROOF_DIR"], !dest.isEmpty {
            try? FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true)
            for (src, name) in [(mov, "mine-video.mov"), (out, "call.mov"), (dir + "/mine/timing.json", "timing.json")] {
                try? FileManager.default.removeItem(atPath: dest + "/" + name)
                try? FileManager.default.copyItem(atPath: src, toPath: dest + "/" + name)
            }
        }
    }

    func testAVoiceRecordingWritesTheMicrophoneAloneAndSilenceWhileMuted() async throws {
        let (audio, _) = liveTracks()
        defer { CallLocalMedia.shared.clear(audio: audio) }
        let r = LocalCallRecorder()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString)").path
        try r.start(dir: dir, video: false)
        XCTAssertThrowsError(try r.start(dir: dir, video: false), "one recording at a time")
        let w = RecorderWriter.current!
        for k in 0..<100 {
            if k == 50 { audio.isEnabled = false }
            w.audio(tone(k))
            try await Task.sleep(for: .milliseconds(5))
        }
        await r.stop(clockInMs: nil)
        let m4a = dir + "/mine/audio.m4a"
        let asset = AVURLAsset(url: URL(fileURLWithPath: m4a))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let length = try await asset.load(.duration).seconds
        XCTAssertEqual(tracks.count, 1)
        XCTAssertGreaterThan(length, 0.5)
        // The second half is silence: the muted microphone is not recorded
        let pcm = await r.pcm(m4a, rate: 8000, seconds: 0) ?? []
        XCTAssertGreaterThan(pcm.count, 4000)
        let firstHalf = pcm.prefix(pcm.count / 3).map { abs($0) }.max() ?? 0
        let lastPart = pcm.suffix(pcm.count / 4).map { abs($0) }.max() ?? 1
        XCTAssertGreaterThan(firstHalf, 0.1)
        XCTAssertLessThan(lastPart, 0.02)
        let timing = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/mine/timing.json")))
            as! [String: Any]
        XCTAssertTrue(timing["clock_in_ms"] is NSNull)
    }

    func testAVideoRecordingWithoutACameraTrackDoesNotStart() {
        CallLocalMedia.shared.set(audio: nil, video: nil)
        XCTAssertThrowsError(try LocalCallRecorder().start(dir: NSTemporaryDirectory(), video: true))
        XCTAssertNil(RecorderWriter.current)
    }
}

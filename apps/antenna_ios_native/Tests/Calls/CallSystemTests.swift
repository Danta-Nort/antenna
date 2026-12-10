// SPDX-License-Identifier: AGPL-3.0-only
// What of CallKit, the family's ring and Picture in Picture runs without a phone: the shared CallKit code's call IDs
// and end reasons (AntennaCallKit.swift, the same the Flutter app's channel adapter uses), the alarm's id for a wake
// (AntennaAlarm.swift), the ring's state (lib/state/closeness.dart's rules: oldest first, 5 minutes at most, once per
// wake, Answer calls, Lower their level), and the small window's picture fed frame by frame. The system's own screens
// (a CallKit ring, an AlarmKit alarm, the Picture in Picture window) need a phone; none of these tests makes a sound.

import AVFoundation
import AVKit
import CallKit
import WebRTC
import XCTest
@testable import AntennaNative

@MainActor
final class CallKitIdTests: XCTestCase {
    func testACallIdIsItsCallKitUuidAndBack() {
        let id = "00112233445566778899aabbccddeeff"
        let u = AntennaCallKit.uuid(id)
        XCTAssertEqual(u?.uuidString, "00112233-4455-6677-8899-AABBCCDDEEFF")
        XCTAssertEqual(u.map(AntennaCallKit.hex), id)
        XCTAssertNil(AntennaCallKit.uuid("0011"), "not a call ID")
        XCTAssertNil(AntennaCallKit.uuid("zz112233445566778899aabbccddeeff"))
    }

    func testTheEndReasonsTheSystemShows() {
        XCTAssertEqual(AntennaCallKit.reason("no_answer"), .unanswered)
        XCTAssertEqual(AntennaCallKit.reason("failed"), .failed)
        XCTAssertEqual(AntennaCallKit.reason("error"), .failed)
        XCTAssertEqual(AntennaCallKit.reason("declined"), .declinedElsewhere)
        XCTAssertEqual(AntennaCallKit.reason("busy"), .declinedElsewhere)
        XCTAssertEqual(AntennaCallKit.reason("ended"), .remoteEnded)
        XCTAssertEqual(AntennaCallKit.reason(nil), .remoteEnded)
    }

    func testAWakesAlarmIdIsItsFirst128Bits() {
        let wake = String(repeating: "ab", count: 32)
        XCTAssertEqual(AntennaAlarmId.uuid(wake)?.uuidString, "ABABABAB-ABAB-ABAB-ABAB-ABABABABABAB")
        XCTAssertNil(AntennaAlarmId.uuid("abab"))
    }
}

@MainActor
private final class Alerts: RingAlerts {
    var log: [String] = []
    func start(id: String, title: String, body: String, stop: String, sos: Bool) {
        log.append("start \(id.prefix(2)) \(sos ? "sos" : "wake")")
    }
    func stop(id: String?) { log.append("stop \(id?.prefix(2) ?? "-")") }
}

@MainActor
final class RingManagerTests: XCTestCase {
    private func ring(_ id: String, kind: String = "wake", ageSeconds: Double = 0, now: Date) -> RingInfo {
        RingInfo(id: String(repeating: id, count: 32), contact: "mum", linkId: "0b", kind: kind,
                 ts: UInt64((now.timeIntervalSince1970 - ageSeconds) * 1000), receivedMs: nil)
    }

    func testWakesWaitOldestFirstEachOnceAndAnOldOneRingsNothing() {
        let now = Date()
        let m = RingManager(core: ScriptedCore())
        let alerts = Alerts()
        m.alerts = alerts
        m.now = { now }
        m.onRing(ring("aa", now: now))
        m.onRing(ring("bb", kind: "sos", now: now))
        m.onRing(ring("aa", now: now))
        m.onRing(ring("cc", ageSeconds: RingManager.lifetime + 1, now: now))
        XCTAssertEqual(m.ringing.map { String($0.id.prefix(2)) }, ["aa", "bb"])
        XCTAssertEqual(m.onScreen?.id.prefix(2), "aa")
        XCTAssertEqual(alerts.log, ["start aa wake", "start bb sos"])
        XCTAssertTrue(m.title(m.ringing[1]).contains("mum"))
    }

    func testAnswerCallsBackOkDismissesAndLowerMakesThemClose() async {
        let now = Date()
        let core = ScriptedCore()
        let m = RingManager(core: core)
        let alerts = Alerts()
        m.alerts = alerts
        m.now = { now }
        var called: [String] = []
        m.startCall = { called.append($0) }
        m.onRing(ring("aa", now: now))
        m.onRing(ring("bb", now: now))
        m.onRing(ring("cc", now: now))
        await m.answer(m.ringing[0], "answer")
        XCTAssertEqual(core.last("ring_answer")?["answer"], "answer")
        XCTAssertEqual(called, ["0b"], "Answer is a voice call to them")
        await m.answer(m.ringing[0], "ok")
        XCTAssertEqual(core.last("ring_answer")?["answer"], "ok")
        await m.lower(m.ringing[0])
        XCTAssertEqual(core.index("closeness_set").map { $0 < core.sent.count - 1 }, true,
                       "the level is lowered before the ring is dismissed")
        XCTAssertEqual(core.last("ring_answer")?["answer"], "dismiss")
        XCTAssertNil(m.onScreen)
        XCTAssertEqual(alerts.log.filter { $0.hasPrefix("stop") }, ["stop aa", "stop bb", "stop cc"])
    }
}

/// The small window's picture: the contact's frames go into the sample buffer layer as they come.
@MainActor
final class PipFrameTests: XCTestCase {
    func testTheContactsFramesReachTheWindowsLayer() async throws {
        let v = PipFrameView(frame: CGRect(x: 0, y: 0, width: 180, height: 320))
        v.layoutIfNeeded()
        var px: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &px)
        for k in 0..<5 {
            v.renderFrame(RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: px!), rotation: ._0, timeStampNs: Int64(k)))
        }
        v.renderFrame(nil)
        try await Task.sleep(for: .milliseconds(200))
        let display = v.layer.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first
        XCTAssertNotNil(display)
        XCTAssertNotEqual(display?.sampleBufferRenderer.status, .failed)
        XCTAssertEqual(display?.frame, v.bounds)
    }

    func testTheCameraKeepsRunningInTheBackgroundWhereTheSystemAllowsIt() {
        let s = AVCaptureSession()
        XCTAssertEqual(SystemCallPip.keepCamera(s), s.isMultitaskingCameraAccessSupported)
        if s.isMultitaskingCameraAccessSupported { XCTAssertTrue(s.isMultitaskingCameraAccessEnabled) }
    }

    func testTheSystemsPictureInPictureForACallIsThereOnThisDevice() throws {
        // The window itself opens only when the app leaves during a video call on a phone; a simulator has no
        // Picture in Picture at all
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            throw XCTSkip("no Picture in Picture on this device (a simulator): a phone test")
        }
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width: 1080, height: 1920)
        let source = UIView()
        let c = AVPictureInPictureController(contentSource: .init(activeVideoCallSourceView: source,
                                                                   contentViewController: content))
        c.canStartPictureInPictureAutomaticallyFromInline = true
        XCTAssertTrue(c.canStartPictureInPictureAutomaticallyFromInline)
        XCTAssertFalse(c.isPictureInPictureActive)
    }
}

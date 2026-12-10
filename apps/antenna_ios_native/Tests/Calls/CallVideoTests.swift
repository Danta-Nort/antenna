// SPDX-License-Identifier: AGPL-3.0-only
// What a video call sends, against the Flutter app's choices (lib/host/call_video.dart, test/host/call_video_test.dart,
// the vendored plugin's FlutterWebRTCPlugin.m and AntennaVideoEncoder.m): the codec order, the H.264 level, the
// quality-scaler thresholds, the path's limits, and the order as it comes out in a real offer of the linked SDK.

import WebRTC
import XCTest
@testable import AntennaNative

final class CallVideoTests: XCTestCase {
    private func c(_ mime: String, _ fmtp: String? = nil) -> CodecCap { CodecCap(mimeType: mime, fmtp: fmtp) }

    func testTheCodecOrderIsTheFlutterApps() {
        let h264Base = c("video/H264", "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f")
        let h264High = c("video/H264", "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c1f")
        let h264High0 = c("video/H264", "level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=640c1f")
        let send = [c("video/VP8"), c("video/rtx"), h264Base, c("video/AV1"), h264High0, c("video/H265"), h264High,
                    c("video/VP9", "profile-id=0"), c("video/red"), c("video/ulpfec")]
        let recv = send
        let order = preferredVideoCodecs(send, recv, { $0 }, hevc: false)!
        XCTAssertEqual(order, [h264High, h264High0, h264Base, c("video/VP8"), c("video/VP9", "profile-id=0"),
                               c("video/AV1"), c("video/rtx"), c("video/red"), c("video/ulpfec")],
                       "H.264 High mode 1 first, no HEVC unless asked, repair formats last")
        XCTAssertEqual(preferredVideoCodecs(send, recv, { $0 }, hevc: true)!.first, c("video/H265"))
        XCTAssertFalse(preferredVideoCodecs(send, recv.filter { $0.mimeType != "video/H265" }, { $0 }, hevc: true)!
            .contains(c("video/H265")), "HEVC only when this device also decodes it")
        XCTAssertFalse(preferredVideoCodecs(send, [h264Base], { $0 }, hevc: false)!.contains(h264High),
                       "only what the decoders have too")
        XCTAssertNil(preferredVideoCodecs([c("video/rtx")], [c("video/rtx")], { $0 }, hevc: false),
                     "nothing to send video with: libwebrtc's default stays")
    }

    func testThePathsLimits() {
        XCTAssertEqual(VideoLimits.forPath(protocol: "udp", relayProtocol: nil), .udp)
        XCTAssertEqual(VideoLimits.forPath(protocol: "udp", relayProtocol: "udp"), .udp)
        XCTAssertEqual(VideoLimits.forPath(protocol: "tcp", relayProtocol: nil), .tcp)
        XCTAssertEqual(VideoLimits.forPath(protocol: "udp", relayProtocol: "tls"), .tcp)
        XCTAssertEqual(VideoLimits.udp, VideoLimits(maxBitrate: 3_500_000, scaleDown: 1, maxFramerate: 30))
        XCTAssertEqual(VideoLimits.tcp, VideoLimits(maxBitrate: 500_000, scaleDown: 3, maxFramerate: 30))
    }

    func testH264IsRaisedToLevel51AndItsEncodersReportTheAntennaThresholds() {
        let low = RTCVideoCodecInfo(name: kRTCVideoCodecH264Name,
                                    parameters: ["profile-level-id": "42e01f", "packetization-mode": "1"])
        let high = RTCVideoCodecInfo(name: kRTCVideoCodecH264Name, parameters: ["profile-level-id": "640c34"])
        let vp8 = RTCVideoCodecInfo(name: kRTCVideoCodecVp8Name)
        let raised = raiseH264Level([low, high, vp8])
        XCTAssertEqual(raised[0].parameters["profile-level-id"], "42e033", "level 3.1 → 5.1, the profile kept")
        XCTAssertEqual(raised[0].parameters["packetization-mode"], "1")
        XCTAssertEqual(raised[1].parameters["profile-level-id"], "640c34", "5.2 stays")
        XCTAssertEqual(raised[2].name, kRTCVideoCodecVp8Name)

        let factory = AntennaEncoderFactory()
        let h264 = factory.supportedCodecs().first { $0.name == kRTCVideoCodecH264Name }!
        XCTAssertGreaterThanOrEqual(RTCH264ProfileLevelId(hexString: h264.parameters["profile-level-id"]!)!.level.rawValue,
                                    RTCH264Level.level5_1.rawValue)
        let encoder = factory.createEncoder(h264)
        XCTAssertTrue(encoder is AntennaThresholdEncoder)
        XCTAssertEqual(encoder?.scalingSettings()?.low, 24)
        XCTAssertEqual(encoder?.scalingSettings()?.high, 33)
        XCTAssertFalse(factory.createEncoder(RTCVideoCodecInfo(name: kRTCVideoCodecVp8Name)) is AntennaThresholdEncoder)
    }

    /// A real offer of the linked SDK, with the factory and the codec order the calls use: H.264 High leads the video.
    @MainActor
    func testAnOfferListsH264HighFirst() async throws {
        let f = WebRTCFactory.shared
        let pc = try XCTUnwrap(f.peerConnection(with: WebRTCFactory.configuration([], relayOnly: false),
                                                constraints: RTCMediaConstraints(mandatoryConstraints: nil,
                                                                                 optionalConstraints: nil),
                                                delegate: nil))
        defer { pc.close() }
        let track = f.videoTrack(with: f.videoSource(), trackId: "v0")
        XCTAssertNotNil(pc.add(track, streamIds: ["antenna"]))
        CallVideoSetup.preferCodecs(pc, factory: f)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { d, e in
                if let d { cont.resume(returning: d) } else { cont.resume(throwing: e ?? CoreError(code: "x", message: "")) }
            }
        }
        let lines = offer.sdp.components(separatedBy: "\r\n")
        let mline = try XCTUnwrap(lines.first { $0.hasPrefix("m=video") })
        let first = try XCTUnwrap(mline.split(separator: " ").dropFirst(3).first.map(String.init))
        XCTAssertTrue(lines.contains { $0.hasPrefix("a=rtpmap:\(first) H264/") }, mline)
        let fmtp = try XCTUnwrap(lines.first { $0.hasPrefix("a=fmtp:\(first) ") })
        XCTAssertTrue(fmtp.contains("profile-level-id=64"), fmtp)
        XCTAssertTrue(fmtp.contains("packetization-mode=1"), fmtp)
        let tuned = CallSDP.tune(offer.sdp)
        XCTAssertTrue(tuned.contains("a=fmtp:\(first) ") && tuned.contains("x-google-start-bitrate=1000"))
    }
}

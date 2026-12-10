// SPDX-License-Identifier: AGPL-3.0-only
// What a video call sends, as the Flutter app has it (CALLS.md §2.6), so the native app's picture equals today's:
// - the factory the vendored flutter_webrtc builds (third_party/flutter_webrtc/ios, FlutterWebRTCPlugin.m): H.264's
//   profile-level-id raised to level 5.1 in the encoder's and the decoder's codec lists, the simulcast factory around
//   the encoders, H.264 encoders that report quality-scaler thresholds 24/33 (AntennaVideoEncoder.m: the resolution
//   steps down before frames turn blocky; screen sharing keeps the SDK's), the AVAudioEngine audio device module on a
//   device, and the field trials (NWPathMonitor, the recovery probe, a frame QP cap of 37 where the SDK has it);
// - the codec order (lib/host/call_video.dart `preferredVideoCodecs`): H.264 High with packetization mode 1 first,
//   then the other H.264 profiles, VP8, VP9, AV1, the repair formats last; HEVC only when a build asks;
// - the encoder's limits for the path in use (`videoLimitsFor`): 3.5 Mbit/s at full resolution on UDP, 360p and
//   500 kbit/s on a TCP/TLS relay, `balanced` degradation.

import Foundation
import ObjectiveC
import WebRTC

// MARK: the codec order (pure, tested without a device)

/// A codec as the order reads it: its MIME type (`video/H264`) and fmtp line.
struct CodecCap: Equatable {
    var mimeType: String
    var fmtp: String?
}

/// libwebrtc's video codecs in the order this side prefers, for `setCodecPreferences`: from `send` (the encoders),
/// only those `recv` also has (the decoders). HEVC leads only when `hevc` and both sides of this device have it.
/// `nil` when nothing would be left to send video with: keep libwebrtc's default.
func preferredVideoCodecs<T>(_ send: [T], _ recv: [T], _ cap: (T) -> CodecCap, hevc: Bool) -> [T]? {
    func name(_ c: T) -> String { (cap(c).mimeType.split(separator: "/").last.map(String.init) ?? "").uppercased() }
    let recvKeys = Set(recv.map { "\(name($0)) \(cap($0).fmtp ?? "")" })
    let recvNames = Set(recv.map(name))
    let hevcBoth = hevc && send.contains { name($0) == "H265" } && recvNames.contains("H265")
    func rank(_ c: T) -> Int {
        let fmtp = cap(c).fmtp ?? ""
        let high = fmtp.range(of: "profile-level-id=64", options: .caseInsensitive) != nil
        let mode1 = fmtp.contains("packetization-mode=1")
        switch name(c) {
        case "H265": return 0
        case "H264" where high && mode1: return 1
        case "H264" where high: return 2
        case "H264" where mode1: return 3
        case "H264": return 4
        case "VP8": return 5
        case "VP9": return 6
        case "AV1": return 7
        case "RTX", "RED", "ULPFEC", "FLEXFEC-03": return 9
        default: return 8
        }
    }
    let kept = send.filter { c in
        name(c) == "H265" ? hevcBoth : recvKeys.contains("\(name(c)) \(cap(c).fmtp ?? "")")
    }
    if !kept.contains(where: { rank($0) <= 7 }) { return nil }
    return kept.enumerated().sorted { a, b in
        let ra = rank(a.element), rb = rank(b.element)
        return ra != rb ? ra < rb : a.offset < b.offset
    }.map(\.element)
}

/// The fmtp line of a codec capability, as an SDP writes it (keys in order).
func fmtpLine(_ parameters: [String: String]) -> String? {
    parameters.isEmpty ? nil : parameters.keys.sorted().map { "\($0)=\(parameters[$0]!)" }.joined(separator: ";")
}

/// The encoder's limits for the path in use.
struct VideoLimits: Equatable {
    var maxBitrate: Int
    var scaleDown: Double
    var maxFramerate: Int

    /// A UDP path (direct or a TURN relay over UDP): full resolution, up to 3.5 Mbit/s.
    static let udp = VideoLimits(maxBitrate: 3_500_000, scaleDown: 1, maxFramerate: 30)
    /// A TURN-over-TCP/TLS path: 360p from the 1080p camera and 500 kbit/s, so audio never waits behind video.
    static let tcp = VideoLimits(maxBitrate: 500_000, scaleDown: 3, maxFramerate: 30)

    /// The limits for a path whose local candidate has `protocol` and, for a relay, `relayProtocol` (WebRTC stats).
    static func forPath(protocol p: String?, relayProtocol r: String?) -> VideoLimits {
        p == "tcp" || r == "tcp" || r == "tls" ? .tcp : .udp
    }
}

/// HEVC first between two iPhones: off, as in the Flutter app (`ANTENNA_CALL_HEVC`), until a bench says otherwise.
let callHevc = false

// MARK: the factory, as the Flutter app's plugin builds it

/// H.264's profile-level-id raised to level 5.1 where it is lower (FlutterWebRTCPlugin.m `motifyH264ProfileLevelId`).
func raiseH264Level(_ codecs: [RTCVideoCodecInfo]) -> [RTCVideoCodecInfo] {
    codecs.map { info in
        guard info.name == kRTCVideoCodecH264Name, let hex = info.parameters["profile-level-id"] else { return info }
        guard let id = RTCH264ProfileLevelId(hexString: hex), id.level.rawValue < RTCH264Level.level5_1.rawValue else {
            return info
        }
        var p = info.parameters
        p["profile-level-id"] = RTCH264ProfileLevelId(profile: id.profile, level: .level5_1).hexString
        return RTCVideoCodecInfo(name: kRTCVideoCodecH264Name, parameters: p)
    }
}

/// The SDK's H.264 encoder reporting other quality-scaler thresholds; every other call goes to it unchanged.
final class AntennaThresholdEncoder: NSObject, RTCVideoEncoder {
    static let low = 24
    static let high = 33

    private let inner: RTCVideoEncoder
    private var screen = false

    init(_ inner: RTCVideoEncoder) { self.inner = inner }

    func setCallback(_ callback: RTCVideoEncoderCallback?) { inner.setCallback(callback) }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        screen = settings.mode == .screensharing
        return inner.startEncode(with: settings, numberOfCores: numberOfCores)
    }

    func release() -> Int { inner.release() }

    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?,
                frameTypes: [NSNumber]) -> Int {
        inner.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        inner.setBitrate(bitrateKbit, framerate: framerate)
    }

    func implementationName() -> String { inner.implementationName() }

    func scalingSettings() -> RTCVideoEncoderQpThresholds? {
        if screen { return inner.scalingSettings() }
        return RTCVideoEncoderQpThresholds(thresholdsLow: Self.low, high: Self.high)
    }

    var resolutionAlignment: Int { inner.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { inner.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { inner.supportsNativeHandle }
}

/// The default encoders with H.264 at level 5.1 and its encoders wrapped (AntennaVideoEncoderFactory).
final class AntennaEncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let inner = RTCDefaultVideoEncoderFactory()

    func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
        guard let e = inner.createEncoder(info) else { return nil }
        return e is RTCVideoEncoderH264 ? AntennaThresholdEncoder(e) : e
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] { raiseH264Level(inner.supportedCodecs()) }
}

/// The default decoders with H.264 at level 5.1.
final class AntennaDecoderFactory: RTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] { raiseH264Level(super.supportedCodecs()) }
}

enum CallVideoSetup {
    /// The field trials the Flutter app's plugin sets before the factory exists.
    static func fieldTrials() {
        RTCPeerConnectionFactory.configureFieldTrials(
            "\(kRTCFieldTrialUseNWPathMonitor)/\(kRTCFieldTrialEnabledValue)/Antenna-Bwe-RecoveryProbe/Enabled/")
        // Antenna's own WebRTC build caps each camera frame's QP at 37; the published SDK has no such method
        let sel = NSSelectorFromString("setMaxAllowedFrameQp:")
        let cls: AnyClass = RTCVideoEncoderH264.self
        if (cls as AnyObject).responds(to: sel), let m = class_getClassMethod(cls, sel) {
            typealias Fn = @convention(c) (AnyClass, Selector, Int32) -> Void
            unsafeBitCast(method_getImplementation(m), to: Fn.self)(cls, sel, 37)
        }
    }

    /// The audio processing module as the Flutter app's plugin makes it (AudioManager.m): the default one, with the
    /// capture post-processing tap a consented recording reads the processed microphone from (CallRecorder.swift).
    static let audioProcessing: RTCDefaultAudioProcessingModule = {
        RTCDefaultAudioProcessingModule(config: nil, capturePostProcessingDelegate: CallMicTap.shared,
                                        renderPreProcessingDelegate: nil)
    }()

    static func factory() -> RTCPeerConnectionFactory {
        fieldTrials()
        let encoders = AntennaEncoderFactory()
        let simulcast = RTCVideoEncoderFactorySimulcast(primary: encoders, fallback: encoders)
        #if targetEnvironment(simulator)
            // The AVAudioEngine module can expose a zero-rate input on the simulator
            let adm = RTCAudioDeviceModuleType.platformDefault
        #else
            let adm = RTCAudioDeviceModuleType.audioEngine
        #endif
        return RTCPeerConnectionFactory(audioDeviceModuleType: adm, bypassVoiceProcessing: false,
                                        encoderFactory: simulcast, decoderFactory: AntennaDecoderFactory(),
                                        audioProcessingModule: CallRecordingSwitch.on ? audioProcessing : nil)
    }

    /// The codec order of a video transceiver, set before the offer or the answer. Best effort: on a refusal the
    /// order without HEVC is tried, then libwebrtc's default stays.
    static func preferCodecs(_ pc: RTCPeerConnection, factory: RTCPeerConnectionFactory) {
        let send = factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        let recv = factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        guard let t = pc.transceivers.first(where: { $0.mediaType == .video }) else { return }
        for hevc in Array(Set([callHevc, false])).sorted(by: { a, _ in a }) {
            guard let order = preferredVideoCodecs(send, recv, { CodecCap(mimeType: $0.mimeType, fmtp: fmtpLine($0.parameters)) },
                                                   hevc: hevc) else { return }
            // The SDK also has a deprecated `setCodecPreferences:` without the error: Swift names this one `error: ()`
            if (try? t.setCodecPreferences(order, error: ())) != nil { return }
        }
    }
}

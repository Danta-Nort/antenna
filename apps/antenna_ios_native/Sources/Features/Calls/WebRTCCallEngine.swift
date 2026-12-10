// SPDX-License-Identifier: AGPL-3.0-only
// The app's WebRTC for 1:1 calls (D-157, CALLS.md §2.1, §2.6; lib/host/webrtc_call.dart, webrtc_inband.dart): the
// WebRTC SDK the Flutter app ships (WebRTC-SDK 150.7871.04), linked directly. One peer connection per call over the
// relays the daemon minted tickets for; relay-only when the daemon says so (levels 1–2); unified plan, max-bundle,
// gathering continually so a phone that changes networks finds a new path. The microphone with libwebrtc's voice
// processing (echo cancellation, noise suppression, gain control); Opus with in-band FEC; the front camera at 1080p and
// 30 fps, up to 3.5 Mbit/s with `balanced` degradation. Each side's state travels on the call's own data channel
// `x/call-state/1`. Nothing here logs an SDP or a candidate. Under UI tests (`-UITestsMuted YES`) the contact's sound
// plays at volume 0.

import AVFoundation
import Foundation
import UIKit
import WebRTC

/// The one factory of the app: SSL once, the default H.264-first codec factories.
@MainActor
enum WebRTCFactory {
    /// The Flutter app's factory (CallVideoTuning.swift): H.264 at level 5.1, its quality-scaler thresholds, the
    /// simulcast wrapper, the AVAudioEngine module, the field trials.
    static let shared: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return CallVideoSetup.factory()
    }()

    static var testsMuted: Bool {
        UserDefaults.standard.bool(forKey: "UITestsMuted") || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
    }

    static func configuration(_ servers: [IceServer], relayOnly: Bool) -> RTCConfiguration {
        let c = RTCConfiguration()
        c.iceServers = servers.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
        c.iceTransportPolicy = relayOnly ? .relay : .all
        c.bundlePolicy = .maxBundle
        c.rtcpMuxPolicy = .require
        c.sdpSemantics = .unifiedPlan
        c.continualGatheringPolicy = .gatherContinually
        return c
    }

    /// The microphone, asked for once; `false` when not allowed.
    static func microphone() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    static func camera() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// The camera at `position`: its format closest to 1920×1080, at most 30 fps.
    static func device(_ position: AVCaptureDevice.Position) -> (AVCaptureDevice, AVCaptureDevice.Format, Int)? {
        guard let d = RTCCameraVideoCapturer.captureDevices().first(where: { $0.position == position })
            ?? RTCCameraVideoCapturer.captureDevices().first else { return nil }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: d)
        let best = formats.min { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(Int(da.width) - 1920) + abs(Int(da.height) - 1080) < abs(Int(db.width) - 1920) + abs(Int(db.height) - 1080)
        }
        guard let f = best else { return nil }
        let maxFps = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        return (d, f, Int(min(30, maxFps)))
    }
}

@MainActor
final class WebRTCCallEngine: CallEngine {
    func open(servers: [IceServer], relayOnly: Bool, video: Bool) async throws -> CallPeer {
        guard await WebRTCFactory.microphone() else { throw CallMediaDenied(camera: false) }
        if video, !(await WebRTCFactory.camera()) { throw CallMediaDenied(camera: true) }
        let peer = WebRTCPeer(video: video)
        try peer.start(WebRTCFactory.configuration(servers, relayOnly: relayOnly))
        return peer
    }
}

/// The peer connection's callbacks come on WebRTC's signalling thread: each hops to the main actor.
private final class PeerDelegate: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, RTCVideoViewDelegate {
    weak var peer: WebRTCPeer?

    private func main(_ f: @escaping @MainActor (WebRTCPeer) -> Void) {
        Task { @MainActor [weak self] in if let p = self?.peer { f(p) } }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}

    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { main { $0.handlers.candidate(nil) } }
    }

    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let c = CallCandidate(candidate: candidate.sdp, mid: candidate.sdpMid ?? "0", index: Int(candidate.sdpMLineIndex))
        if c.candidate.isEmpty { return }
        main { $0.handlers.candidate(c) }
    }

    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let s: CallPathState
        switch newState {
        case .connected: s = .connected
        case .disconnected: s = .disconnected
        case .failed: s = .failed
        case .closed: s = .closed
        default: s = .connecting
        }
        main { $0.pathChanged(s) }
    }

    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        main { $0.take(dataChannel) }
    }

    func peerConnection(_ pc: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        let track = rtpReceiver.track
        main { $0.remoteTrack(track) }
    }

    // The state channel
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .open { main { $0.flushState() } }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8),
              let s = CallSideState.parse(text) else { return }
        main { $0.handlers.remoteState(s) }
    }

    // The contact's picture: its first decoded frame gives the view a size
    func videoView(_ videoView: RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        if size.width > 0 && size.height > 0 { main { $0.remoteFrame() } }
    }
}

@MainActor
final class WebRTCPeer: CallPeerRestart, CallPeerVideo, CallInBand, CallPeerFacts, CallVideoViews {
    var handlers = CallPeerHandlers()
    private var pc: RTCPeerConnection?
    private let delegate = PeerDelegate()
    private var video: Bool
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var videoSender: RTCRtpSender?
    private var capturer: RTCCameraVideoCapturer?
    /// The camera's video source: each capturer (a new one at each flip) feeds it, directly or through `captureTap`.
    private var videoSource: RTCVideoSource?
    /// The capture path's tap for a consented recording (CallRecorder.swift); the capturer holds its delegate weakly.
    private var captureTap: CallCaptureTap?
    private var front = true
    private var early: [CallCandidate] = []
    private var remoteSet = false
    private var closed = false
    private var channel: RTCDataChannel?
    private var pendingState: String?
    private var remoteVideoTrack: RTCVideoTrack?
    private var remoteSeen = false

    /// What the call screen shows.
    let localView = RTCMTLVideoView()
    let remoteView = RTCMTLVideoView()
    var localVideoView: UIView? { videoTrack == nil ? nil : localView }
    var remoteVideoView: UIView? { remoteVideoTrack == nil ? nil : remoteView }
    /// The contact's video track, for Picture in Picture.
    var remoteVideo: RTCVideoTrack? { remoteVideoTrack }
    /// The camera's capture session, for the camera in the background (CallPip.swift).
    var cameraSession: AVCaptureSession? { capturer?.captureSession }

    init(video: Bool) {
        self.video = video
        localView.videoContentMode = .scaleAspectFill
        remoteView.videoContentMode = .scaleAspectFill
    }

    func start(_ config: RTCConfiguration) throws {
        delegate.peer = self
        let f = WebRTCFactory.shared
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = f.peerConnection(with: config, constraints: constraints, delegate: delegate) else {
            throw CoreError(code: "webrtc", message: "no peer connection")
        }
        self.pc = pc
        remoteView.delegate = delegate
        CallAudio.prepare(video: video)
        let audio = f.audioTrack(with: f.audioSource(with: constraints), trackId: "audio0")
        audioTrack = audio
        CallLocalMedia.shared.set(audio: audio, video: nil)
        if let s = pc.add(audio, streamIds: ["antenna"]) { tune(s, audio: true) }
        if video { _ = startCamera() }
    }

    private func startCamera() -> Bool {
        guard let pc, let (device, format, fps) = WebRTCFactory.device(front ? .front : .back) else { return false }
        let f = WebRTCFactory.shared
        let source = f.videoSource()
        videoSource = source
        let tap = CallRecordingSwitch.on ? CallCaptureTap(source: source) : nil
        captureTap = tap
        let cap = RTCCameraVideoCapturer(delegate: tap ?? source)
        cap.startCapture(with: device, format: format, fps: fps, completionHandler: nil)
        capturer = cap
        let track = f.videoTrack(with: source, trackId: "video0")
        videoTrack = track
        CallLocalMedia.shared.set(audio: audioTrack, video: track)
        track.add(localView)
        if let s = pc.add(track, streamIds: ["antenna"]) {
            videoSender = s
            tune(s, audio: false)
        }
        CallVideoSetup.preferCodecs(pc, factory: WebRTCFactory.shared)
        // A video call: the video-chat mode, on the speaker (FaceTime)
        CallAudio.prepare(video: true)
        setSpeakerNow(true)
        return true
    }

    /// Audio first, the picture bends (CALLS.md §2.6). Best effort.
    /// The encoder's limits for the path in use (a TCP/TLS relay gets the low ones), checked a second after a connect.
    private var limits = VideoLimits.udp
    private var fitting: Task<Void, Never>?

    private func fitPath() async {
        guard let sender = videoSender, !closed else { return }
        let reports = await stats()
        var byId: [String: [String: Any]] = [:]
        for r in reports { byId[r.id] = r.values }
        var pair: String?
        for r in reports where r.type == "transport" { pair = r.values["selectedCandidatePairId"] as? String ?? pair }
        if pair == nil {
            pair = reports.first { $0.type == "candidate-pair" && ($0.values["nominated"] as? NSNumber)?.boolValue == true
                && $0.values["state"] as? String == "succeeded" }?.id
        }
        guard let p = pair, let localId = byId[p]?["localCandidateId"] as? String, let local = byId[localId] else { return }
        let l = VideoLimits.forPath(protocol: local["protocol"] as? String, relayProtocol: local["relayProtocol"] as? String)
        if l == limits { return }
        limits = l
        tune(sender, audio: false)
    }

    private func tune(_ sender: RTCRtpSender, audio: Bool) {
        let p = sender.parameters
        for e in p.encodings {
            if audio {
                e.networkPriority = .high
                e.bitratePriority = 4
            } else {
                e.maxBitrateBps = NSNumber(value: limits.maxBitrate)
                e.scaleResolutionDownBy = NSNumber(value: limits.scaleDown)
                e.maxFramerate = NSNumber(value: limits.maxFramerate)
            }
        }
        if !audio { p.degradationPreference = NSNumber(value: RTCDegradationPreference.balanced.rawValue) }
        sender.parameters = p
    }

    // MARK: descriptions

    private func describe(_ make: (RTCMediaConstraints, @escaping (RTCSessionDescription?, Error?) -> Void) -> Void)
        async throws -> String
    {
        let c = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let sdp: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            make(c) { d, e in
                if let d { cont.resume(returning: d) } else { cont.resume(throwing: e ?? CoreError(code: "webrtc", message: "sdp")) }
            }
        }
        try await setLocal(sdp)
        return CallSDP.tune(sdp.sdp)
    }

    private func setLocal(_ d: RTCSessionDescription) async throws {
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(d) { @Sendable e in if let e { cont.resume(throwing: e) } else { cont.resume() } }
        }
    }

    private func setRemote(_ d: RTCSessionDescription) async throws {
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(d) { @Sendable e in if let e { cont.resume(throwing: e) } else { cont.resume() } }
        }
    }

    func offer() async throws -> String {
        openChannel()
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        return try await describe { pc.offer(for: $0, completionHandler: $1) }
    }

    func answer(_ offerSdp: String) async throws -> String {
        // Also the answer to an ICE restart: candidates that come meanwhile wait for the new remote description.
        remoteSet = false
        try await setRemote(RTCSessionDescription(type: .offer, sdp: offerSdp))
        await remoteReady()
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        // The contact's offer made the video transceiver: this side's codec order before the answer
        CallVideoSetup.preferCodecs(pc, factory: WebRTCFactory.shared)
        return try await describe { pc.answer(for: $0, completionHandler: $1) }
    }

    func accept(_ answerSdp: String) async throws {
        try await setRemote(RTCSessionDescription(type: .answer, sdp: answerSdp))
        await remoteReady()
    }

    func restartOffer() async throws -> String {
        remoteSet = false
        pc?.restartIce()
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        return try await describe { pc.offer(for: $0, completionHandler: $1) }
    }

    func renegotiateOffer() async throws -> String {
        guard let pc else { throw CoreError(code: "webrtc", message: "closed") }
        return try await describe { pc.offer(for: $0, completionHandler: $1) }
    }

    func rollback() async throws {
        try await setLocal(RTCSessionDescription(type: .rollback, sdp: ""))
    }

    private func remoteReady() async {
        remoteSet = true
        let list = early
        early.removeAll()
        for c in list { try? await add(c) }
    }

    func addCandidate(_ c: CallCandidate) async throws {
        if !remoteSet {
            early.append(c)
            return
        }
        try await add(c)
    }

    private func add(_ c: CallCandidate) async throws {
        guard let pc else { return }
        let ice = RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: Int32(c.index ?? 0), sdpMid: c.mid)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.add(ice) { @Sendable e in if let e { cont.resume(throwing: e) } else { cont.resume() } }
        }
    }

    // MARK: media

    func setMuted(_ muted: Bool) async { audioTrack?.isEnabled = !muted }
    func setCamera(_ on: Bool) async { videoTrack?.isEnabled = on }

    func flipCamera() async -> Bool? {
        guard let old = capturer, let source = videoSource else { return nil }
        let want: AVCaptureDevice.Position = front ? .back : .front
        guard let (device, format, fps) = WebRTCFactory.device(want), device.position == want else { return front }
        // A running capturer cannot take the other camera: its multi-camera session adds a second connection to the
        // same video output, and AVFoundation throws on WebRTC's capture queue (the crash of build 264450000 on the
        // first flip). The old capturer stops, and a new one, with a session of its own, starts on the other camera.
        // The completions come on the capturer's queue: @Sendable, so no actor is checked there.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            old.stopCapture { @Sendable in cont.resume() }
        }
        if closed || capturer !== old || videoSource !== source { return front }
        let cap = RTCCameraVideoCapturer(delegate: captureTap ?? source)
        capturer = cap
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            cap.startCapture(with: device, format: format, fps: fps) { @Sendable _ in cont.resume() }
        }
        // The camera in the background, as the first session had it (CallPip.swift), behind the same switch
        if CallRecordingSwitch.on { SystemCallPip.keepCamera(cap.captureSession) }
        front = want == .front
        return front
    }

    func setSpeaker(_ on: Bool) async { setSpeakerNow(on) }

    private func setSpeakerNow(_ on: Bool) { CallAudio.setSpeaker(on) }

    func addCamera() async -> Bool {
        if videoTrack != nil { return true }
        guard await WebRTCFactory.camera() else { return false }
        video = true
        return startCamera()
    }

    func dropCamera() async {
        capturer?.stopCapture(completionHandler: nil)
        capturer = nil
        videoSource = nil
        captureTap = nil
        videoTrack?.remove(localView)
        videoTrack = nil
        CallLocalMedia.shared.set(audio: audioTrack, video: nil)
        video = false
        if let s = videoSender { pc?.removeTrack(s) }
        videoSender = nil
    }

    fileprivate func remoteTrack(_ track: RTCMediaStreamTrack?) {
        if let a = track as? RTCAudioTrack, WebRTCFactory.testsMuted { a.source.volume = 0 }
        if let v = track as? RTCVideoTrack {
            remoteVideoTrack = v
            v.add(remoteView)
        }
    }

    fileprivate func remoteFrame() {
        if remoteSeen || closed { return }
        remoteSeen = true
        handlers.remoteVideoStarted()
    }

    fileprivate func pathChanged(_ s: CallPathState) {
        if closed { return }
        if s == .connected, videoSender != nil {
            fitting?.cancel()
            fitting = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await self?.fitPath() }
            }
        }
        handlers.path(s)
    }

    // MARK: the state channel (x/call-state/1)

    private func openChannel() {
        guard channel == nil, let pc else { return }
        let c = RTCDataChannelConfiguration()
        c.isOrdered = true
        if let ch = pc.dataChannel(forLabel: CallSideState.channelLabel, configuration: c) { attach(ch) }
    }

    fileprivate func take(_ ch: RTCDataChannel) {
        guard ch.label == CallSideState.channelLabel, channel == nil else { return }
        attach(ch)
    }

    private func attach(_ ch: RTCDataChannel) {
        channel = ch
        ch.delegate = delegate
        flushState()
    }

    func sendState(_ s: CallSideState) async {
        pendingState = s.encode()
        flushState()
    }

    fileprivate func flushState() {
        guard let ch = channel, let text = pendingState, ch.readyState == .open, let data = text.data(using: .utf8) else {
            return
        }
        pendingState = nil
        ch.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    // MARK: statistics

    private func stats() async -> [(id: String, type: String, values: [String: Any])] {
        guard let pc else { return [] }
        return await withCheckedContinuation { cont in
            pc.statistics { report in
                cont.resume(returning: report.statistics.values.map { s in
                    (id: s.id, type: s.type, values: s.values as [String: Any])
                })
            }
        }
    }

    func statsCounters() async -> CallStatsCounters? {
        if closed { return nil }
        return CallStatsCounters.from(await stats().map { (type: $0.type, values: $0.values) })
    }

    func pathFacts() async -> CallPathFacts { CallPathFacts.from(await stats()) }

    func close() async {
        if closed { return }
        closed = true
        CallLocalMedia.shared.clear(audio: audioTrack)
        capturer?.stopCapture(completionHandler: nil)
        videoTrack?.remove(localView)
        remoteVideoTrack?.remove(remoteView)
        channel?.close()
        pc?.close()
        pc = nil
    }
}

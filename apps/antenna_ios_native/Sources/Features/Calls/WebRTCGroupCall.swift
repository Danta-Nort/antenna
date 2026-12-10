// SPDX-License-Identifier: AGPL-3.0-only
// Group calls through the SFU (D-210; experimental), ported from lib/host/group_call_webrtc.dart and
// group_call_crypto.dart over the same WebRTC SDK: one signalling connection (SfuSignal.swift) and two peer
// connections, as LiveKit has them: the publisher's (this device's microphone and camera, offered by this side) and the
// subscriber's (everyone else's, offered by the SFU). Frame encryption is the SDK's frame cryptor (RTCFrameCryptor,
// AES-GCM) with one key provider of `GroupCallCryptorOptions` — the Flutter app's options — and keys per participant
// (its SFU identity) at key index `epoch % 16`, so frames interoperate with the Flutter app's. Every sender gets its
// cryptor, enabled, before the offer that carries it (a cryptor that is not enabled passes frames in the clear), and
// nothing is published before this device's own key is in the cryptor at the index it sends with (fail closed).
// Receivers get their cryptor as soon as the participant they belong to is known. Nothing here logs an SDP, a
// candidate, a token or a key.

import AVFoundation
import Foundation
import UIKit
import WebRTC

@MainActor
final class WebRTCGroupCallEngine: GroupCallEngine {
    func connect(_ c: GroupCallConnect) async throws -> GroupCallMedia {
        guard await WebRTCFactory.microphone() else { throw CallMediaDenied(camera: false) }
        let signal = try await SfuSignal.connect(c.sfu, token: c.token)
        do {
            let media = try WebRTCGroupCall(signal: signal, connect: c)
            return media
        } catch {
            signal.close()
            throw error
        }
    }
}

/// One side's peer connection with the candidates that wait.
@MainActor
private final class Leg {
    let target: SfuTarget
    var pc: RTCPeerConnection!
    var described = false
    var remoteSet = false
    var own: [String] = []
    var theirs: [RTCIceCandidate] = []
    init(_ target: SfuTarget) { self.target = target }
}

private final class GroupDelegate: NSObject, RTCPeerConnectionDelegate {
    weak var call: WebRTCGroupCall?
    let target: SfuTarget
    init(_ target: SfuTarget) { self.target = target }

    private func main(_ f: @escaping @MainActor (WebRTCGroupCall) -> Void) {
        Task { @MainActor [weak self] in if let c = self?.call { f(c) } }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let j = sfuCandidateJSON(candidate.sdp, mid: candidate.sdpMid, index: candidate.sdpMLineIndex)
        let t = target
        main { $0.ownCandidate(j, t) }
    }

    func peerConnection(_ pc: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        guard target == .subscriber, let stream = streams.first else { return }
        let id = stream.streamId
        main { $0.track(rtpReceiver, streamId: id) }
    }
}

@MainActor
final class WebRTCGroupCall: GroupCallMedia, GroupCallVideoViews {
    var onChange: () -> Void = {}
    private let signal: SfuSignal
    private let identity: String
    private let pub = Leg(.publisher)
    private let sub = Leg(.subscriber)
    private let pubDelegate = GroupDelegate(.publisher)
    private let subDelegate = GroupDelegate(.subscriber)
    private let provider: RTCFrameCryptorKeyProvider
    private var senders: [RTCFrameCryptor] = []
    private var receivers: [RTCFrameCryptor] = []
    private var closed = false
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var capturer: RTCCameraVideoCapturer?
    private var front = true

    // The key indices this device's own key is at, and the index it sends with: publish() needs both to agree.
    private var ownKeys = Set<Int>()
    private var sendIndex: Int?

    // SFU participant ID → the identity of its join; receivers wait for it.
    private var identities: [String: String] = [:]
    private var waitingReceivers: [String: [RTCRtpReceiver]] = [:]
    private var published: [String: CheckedContinuation<String, Error>] = [:]
    private var trackSids: [String: String] = [:]
    private var views: [String: SampleBufferVideoView] = [:]
    /// The contacts' video tracks, held: a track object that goes away takes its renderers with it (RTCVideoTrack's
    /// dealloc removes every sink it added), which left the tiles without a single frame while the decoder ran.
    private var remoteTracks: [String: RTCVideoTrack] = [:]
    /// The video receivers with the SFU participant each belongs to (decodedFrames).
    private var videoReceivers: [(String, RTCRtpReceiver)] = []
    private var drawn: DrawnCamera?
    let localView = SampleBufferVideoView()
    private(set) var remote: [String: Bool] = [:]

    var localVideoView: UIView? { videoTrack == nil ? nil : localView }
    func videoView(for identity: String) -> UIView? { views[identity] }
    /// Frames each tile drew, by participant (`you`: this device's own picture), for the live tests.
    func framesDrawn() -> [String: Int] {
        var d = views.mapValues(\.framesDrawn)
        d["you"] = localView.framesDrawn
        return d
    }

    /// The tiles' views as the live tests see them: who, frames drawn, size, on screen; and the video tracks known.
    func tileFacts() -> [String: Any] {
        var tiles: [String: Any] = [:]
        for (who, v) in views.merging(["you": localView], uniquingKeysWith: { a, _ in a }) {
            tiles[who] = ["drawn": v.framesDrawn, "w": Int(v.bounds.width), "h": Int(v.bounds.height),
                          "window": v.window != nil]
        }
        return ["tiles": tiles, "remote": remote, "receivers": videoReceivers.map { $0.0 },
                "identities": identities]
    }

    init(signal: SfuSignal, connect c: GroupCallConnect) throws {
        self.signal = signal
        identity = c.identity
        provider = RTCFrameCryptorKeyProvider(
            ratchetSalt: Data(GroupCallCryptorOptions.ratchetSalt),
            ratchetWindowSize: GroupCallCryptorOptions.ratchetWindowSize,
            sharedKeyMode: GroupCallCryptorOptions.sharedKey,
            uncryptedMagicBytes: nil,
            failureTolerance: GroupCallCryptorOptions.failureTolerance,
            keyRingSize: GroupCallCryptorOptions.keyRingSize,
            discardFrameWhenCryptorNotReady: GroupCallCryptorOptions.discardFrameWhenCryptorNotReady,
            keyDerivationAlgorithm: .HKDF)
        let config = WebRTCFactory.configuration(c.iceServers, relayOnly: false)
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let f = WebRTCFactory.shared
        guard let p = f.peerConnection(with: config, constraints: constraints, delegate: pubDelegate),
              let s = f.peerConnection(with: config, constraints: constraints, delegate: subDelegate) else {
            throw CoreError(code: "webrtc", message: "no peer connection")
        }
        pub.pc = p
        sub.pc = s
        pubDelegate.call = self
        subDelegate.call = self
        if case .join(_, let others, _, _)? = signal.joined { others.forEach(known) }
        signal.onResponse = { [weak self] r in self?.on(r) }
    }

    // MARK: the SFU's side

    private func on(_ r: SfuResponse) {
        switch r {
        case .description(.subscriber, _, let sdp, let id):
            Task { await answerSubscriber(sdp, id) }
        case .description(.publisher, _, let sdp, _):
            Task { try? await setRemote(pub, RTCSessionDescription(type: .answer, sdp: sdp)) }
        case .trickle(let initJSON, let target):
            let leg = target == .publisher ? pub : sub
            guard let d = initJSON.data(using: .utf8),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let cand = j["candidate"] as? String else { return }
            let c = RTCIceCandidate(sdp: cand, sdpMLineIndex: (j["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0,
                                    sdpMid: j["sdpMid"] as? String)
            if leg.remoteSet { leg.pc.add(c) { @Sendable _ in } } else { leg.theirs.append(c) }
        case .update(let ps):
            ps.forEach(known)
        case .trackPublished(let cid, let sid):
            trackSids[cid] = sid
            published.removeValue(forKey: cid)?.resume(returning: sid)
        case .leave:
            onChange()
        default:
            break
        }
    }

    private func known(_ p: SfuParticipant) {
        if p.identity == identity { return }
        if p.disconnected {
            identities[p.sid] = nil
            remote[p.identity] = nil
            views.removeValue(forKey: p.identity)
            remoteTracks.removeValue(forKey: p.identity)
            onChange()
            return
        }
        identities[p.sid] = p.identity
        if remote[p.identity] == nil { remote[p.identity] = false }
        for r in waitingReceivers.removeValue(forKey: p.sid) ?? [] { protectReceiver(r, p.identity) }
        // A picture that arrived before its participant was known gets its view now
        for (participant, r) in videoReceivers where participant == p.sid && views[p.identity] == nil {
            guard let v = r.track as? RTCVideoTrack else { continue }
            let view = SampleBufferVideoView()
            views[p.identity] = view
            remoteTracks[p.identity] = v
            v.add(view)
            remote[p.identity] = true
        }
        onChange()
    }

    fileprivate func track(_ receiver: RTCRtpReceiver, streamId: String) {
        // LiveKit names a subscribed stream "<participant ID>|<track ID>"
        let participant = String(streamId.split(separator: "|").first ?? "")
        if let identity = identities[participant] {
            protectReceiver(receiver, identity)
        } else {
            waitingReceivers[participant, default: []].append(receiver)
        }
        if let a = receiver.track as? RTCAudioTrack, WebRTCFactory.testsMuted { a.source.volume = 0 }
        if receiver.track is RTCVideoTrack { videoReceivers.append((participant, receiver)) }
        if let v = receiver.track as? RTCVideoTrack, let identity = identities[participant] {
            let view = views[identity] ?? SampleBufferVideoView()
            views[identity] = view
            remoteTracks[identity] = v
            v.add(view)
            remote[identity] = true
            onChange()
        }
    }

    fileprivate func ownCandidate(_ j: String, _ target: SfuTarget) {
        let leg = target == .publisher ? pub : sub
        if leg.described { signal.trickle(j, target) } else { leg.own.append(j) }
    }

    private func setRemote(_ leg: Leg, _ d: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            leg.pc.setRemoteDescription(d) { @Sendable e in if let e { cont.resume(throwing: e) } else { cont.resume() } }
        }
        leg.remoteSet = true
        for c in leg.theirs { leg.pc.add(c) { @Sendable _ in } }
        leg.theirs.removeAll()
    }

    private func described(_ leg: Leg) {
        leg.described = true
        for j in leg.own { signal.trickle(j, leg.target) }
        leg.own.removeAll()
    }

    private func local(_ leg: Leg, offer: Bool) async throws -> String {
        let c = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let d: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            let done: (RTCSessionDescription?, Error?) -> Void = { d, e in
                if let d { cont.resume(returning: d) } else { cont.resume(throwing: e ?? CoreError(code: "webrtc", message: "sdp")) }
            }
            if offer { leg.pc.offer(for: c, completionHandler: done) } else { leg.pc.answer(for: c, completionHandler: done) }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            leg.pc.setLocalDescription(d) { @Sendable e in if let e { cont.resume(throwing: e) } else { cont.resume() } }
        }
        return d.sdp
    }

    private func answerSubscriber(_ sdp: String, _ id: Int64) async {
        do {
            try await setRemote(sub, RTCSessionDescription(type: .offer, sdp: sdp))
            let a = try await local(sub, offer: false)
            signal.answer(a, id: id)
            described(sub)
        } catch {
            NSLog("antenna group call: the subscriber offer was not answered")
        }
    }

    // MARK: the frame cryptor

    private func protectReceiver(_ r: RTCRtpReceiver, _ identity: String) {
        guard let c = RTCFrameCryptor(factory: WebRTCFactory.shared, rtpReceiver: r, participantId: identity,
                                      algorithm: .aesGcm, keyProvider: provider) else { return }
        c.enabled = true
        receivers.append(c)
    }

    func setKey(_ participantId: String, index: Int, key: [UInt8]) async {
        if participantId == identity { ownKeys.insert(index) }
        provider.setKey(Data(key), with: Int32(index), forParticipant: participantId)
    }

    func setSenderKeyIndex(_ index: Int) async {
        sendIndex = index
        for c in senders { c.keyIndex = Int32(index) }
    }

    // MARK: publishing

    func publish(video: Bool) async throws {
        // Fail closed, here too: without this device's own key at the index it sends with, nothing is published
        guard let index = sendIndex, ownKeys.contains(index) else { throw GroupCallNotSecured() }
        let f = WebRTCFactory.shared
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        var tracks: [RTCMediaStreamTrack] = []
        CallAudio.prepare(video: video)
        let audio = f.audioTrack(with: f.audioSource(with: constraints), trackId: "mic-\(UUID().uuidString.prefix(8))")
        // The live tests: the microphone starts off, so nothing of the room is sent
        if ProcessInfo.processInfo.arguments.contains("-live-calls") { audio.isEnabled = false }
        audioTrack = audio
        tracks.append(audio)
        if video, await WebRTCFactory.camera(), let (device, format, fps) = WebRTCFactory.device(.front) {
            let source = f.videoSource()
            let cap = RTCCameraVideoCapturer(delegate: source)
            cap.startCapture(with: device, format: format, fps: fps, completionHandler: nil)
            capturer = cap
            let v = f.videoTrack(with: source, trackId: "cam-\(UUID().uuidString.prefix(8))")
            v.add(localView)
            videoTrack = v
            tracks.append(v)
        } else if video, ProcessInfo.processInfo.arguments.contains("-live-sim-camera") {
            // No camera (a simulator in the rig): a drawn moving pattern into the same kind of source and track
            let source = f.videoSource()
            let cam = DrawnCamera(delegate: source)
            cam.start()
            drawn = cam
            let v = f.videoTrack(with: source, trackId: "cam-\(UUID().uuidString.prefix(8))")
            v.add(localView)
            videoTrack = v
            tracks.append(v)
        }
        for t in tracks {
            let initial = RTCRtpTransceiverInit()
            initial.direction = .sendOnly
            initial.streamIds = ["antenna"]
            guard let tr = pub.pc.addTransceiver(with: t, init: initial) else { throw GroupCallNotSecured() }
            // The cryptor is on the sender, enabled, before the offer that carries the track
            guard let c = RTCFrameCryptor(factory: f, rtpSender: tr.sender, participantId: identity, algorithm: .aesGcm,
                                          keyProvider: provider) else { throw GroupCallNotSecured() }
            c.keyIndex = Int32(index)
            c.enabled = true
            senders.append(c)
            let cid = t.trackId
            let isVideo = t.kind == kRTCMediaStreamTrackKindVideo
            _ = try await withThrowingTaskGroup(of: String.self) { g in
                g.addTask { @MainActor in
                    try await withCheckedThrowingContinuation { cont in
                        self.published[cid] = cont
                        self.signal.addTrack(cid, isVideo ? .video : .audio)
                    }
                }
                g.addTask {
                    try await Task.sleep(for: .seconds(10))
                    throw CoreError(code: "timeout", message: "track not published")
                }
                let r = try await g.next()!
                g.cancelAll()
                return r
            }
        }
        let offer = try await local(pub, offer: true)
        signal.offer(offer)
        described(pub)
        if video { await setSpeaker(true) }
    }

    /// The frames of each participant's video decoded here so far, by the identity of their join (a frame decodes
    /// only after its cryptor decrypted it): what the group call rig reads.
    func decodedFrames() async -> [String: Int] {
        var out: [String: Int] = [:]
        for (participant, receiver) in videoReceivers {
            guard let identity = identities[participant] else { continue }
            let pc = sub.pc!
            let n: Int = await withCheckedContinuation { cont in
                pc.statistics(for: receiver) { report in
                    var n = 0
                    for s in report.statistics.values where s.type == "inbound-rtp" {
                        if let f = s.values["framesDecoded"] as? NSNumber { n += f.intValue }
                    }
                    cont.resume(returning: n)
                }
            }
            out[identity, default: 0] += n
        }
        return out
    }

    func setMuted(_ muted: Bool) async {
        guard let a = audioTrack else { return }
        a.isEnabled = !muted
        if let sid = trackSids[a.trackId] { signal.mute(sid, muted: muted) }
    }

    func setCamera(_ on: Bool) async {
        guard let v = videoTrack else { return }
        v.isEnabled = on
        if let sid = trackSids[v.trackId] { signal.mute(sid, muted: !on) }
    }

    func setSpeaker(_ on: Bool) async { CallAudio.setSpeaker(on) }

    func flipCamera() async {
        guard let cap = capturer else { return }
        let want: AVCaptureDevice.Position = front ? .back : .front
        guard let (device, format, fps) = WebRTCFactory.device(want), device.position == want else { return }
        cap.startCapture(with: device, format: format, fps: fps, completionHandler: nil)
        front = want == .front
    }

    func close() async {
        if closed { return }
        closed = true
        for (_, c) in published { c.resume(throwing: GroupCallNotSecured()) }
        published.removeAll()
        signal.close()
        for c in senders + receivers { c.enabled = false }
        senders.removeAll()
        receivers.removeAll()
        capturer?.stopCapture(completionHandler: nil)
        drawn?.stop()
        videoTrack?.remove(localView)
        for (who, t) in remoteTracks { if let v = views[who] { t.remove(v) } }
        remoteTracks.removeAll()
        pub.pc.close()
        sub.pc.close()
    }
}

/// A camera for a device without one (the rig's simulator): 320x240 at 15 frames a second, moving bars, as NV12.
final class DrawnCamera: RTCVideoCapturer {
    private var timer: DispatchSourceTimer?
    private var n = 0

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "antenna.drawn-camera"))
        t.schedule(deadline: .now(), repeating: .milliseconds(66))
        t.setEventHandler { [weak self] in self?.frame() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func frame() {
        let w = 320, h = 240
        var made: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs, &made)
            == kCVReturnSuccess, let pb = made else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        let shift = n % w
        if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for r in 0..<h {
                for c in 0..<w { y[r * stride + c] = ((c + shift) / 20) % 2 == 0 ? UInt8(40 + r / 2) : 200 }
            }
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for r in 0..<(h / 2) {
                for c in 0..<w { uv[r * stride + c] = c % 2 == 0 ? UInt8(90 + shift % 80) : UInt8(170 - shift % 80) }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        n += 1
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb), rotation: ._0,
                                  timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        delegate?.capturer(self, didCapture: frame)
    }
}

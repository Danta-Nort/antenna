// SPDX-License-Identifier: AGPL-3.0-only
// The seams of a 1:1 call, as the Flutter app has them (lib/state/calls.dart, call_inband.dart): the app's WebRTC
// (`CallEngine`, one `CallPeer` per call; WebRTCCallEngine.swift, a fake in tests), the system's call screen
// (`CallSystem`: CallKit, CallKitSystem.swift) and Picture in Picture (`CallPip`, CallPip.swift). The state machine
// (CallManager.swift) speaks only to these, so it runs the same over the real stack and over fakes.

import Foundation

/// The media path as WebRTC reports it (`RTCPeerConnectionState`).
enum CallPathState: String, Sendable { case connecting, connected, disconnected, failed, closed }

/// What a peer tells the call as it happens, always on the main actor.
struct CallPeerHandlers {
    /// A local ICE candidate; `nil` at the end of gathering.
    var candidate: (CallCandidate?) -> Void = { _ in }
    var path: (CallPathState) -> Void = { _ in }
    /// The contact's video started arriving (its first decoded frame, never a track alone).
    var remoteVideoStarted: () -> Void = {}
    /// What the contact's side said inside the call (call_inband).
    var remoteState: (CallSideState) -> Void = { _ in }
}

/// The app's WebRTC: one peer per call.
@MainActor
protocol CallEngine: AnyObject {
    /// A peer connection with these relays, the microphone and, with `video`, the front camera. Throws
    /// `CallMediaDenied` when the person did not allow the microphone or camera.
    func open(servers: [IceServer], relayOnly: Bool, video: Bool) async throws -> CallPeer
}

/// One call's WebRTC side.
@MainActor
protocol CallPeer: AnyObject {
    var handlers: CallPeerHandlers { get set }
    /// The caller's offer (set as the local description).
    func offer() async throws -> String
    /// The callee's answer to `offerSdp` (both descriptions set); also the answer to an ICE restart or a renegotiation.
    func answer(_ offerSdp: String) async throws -> String
    /// The caller takes the callee's answer.
    func accept(_ answerSdp: String) async throws
    /// A remote candidate; the peer holds it until the remote description is set.
    func addCandidate(_ c: CallCandidate) async throws
    func setMuted(_ muted: Bool) async
    func setCamera(_ on: Bool) async
    /// Switches between the front and the back camera; whether the front one runs now (`nil`: unknown).
    func flipCamera() async -> Bool?
    func setSpeaker(_ on: Bool) async
    func close() async
}

/// A peer that can restart ICE mid-call (RFC 8445 §9).
@MainActor
protocol CallPeerRestart: CallPeer {
    func restartOffer() async throws -> String
}

/// A peer that can turn a voice call into a video call mid-call (CALLS.md §2.13).
@MainActor
protocol CallPeerVideo: CallPeer {
    /// The camera joins the call; `false` when there is none or it is not allowed.
    func addCamera() async -> Bool
    func dropCamera() async
    func renegotiateOffer() async throws -> String
    func rollback() async throws
}

/// A peer that carries each side's state inside the call (call_inband.dart) and its statistics.
@MainActor
protocol CallInBand: CallPeer {
    func sendState(_ s: CallSideState) async
    /// What this side receives now, for its bars; `nil` when the statistics are not there.
    func statsCounters() async -> CallStatsCounters?
}

/// A peer that reports its path for a call report.
@MainActor
protocol CallPeerFacts: CallPeer {
    func pathFacts() async -> CallPathFacts
}

/// The system's own call screen (CallKit): it rings, answers and ends with the system and hands the audio session to
/// WebRTC. The app's buttons go through it, so both screens agree; what the person does on the system's screen comes
/// back through `listen`.
@MainActor
protocol CallSystem: AnyObject {
    func listen(onAnswer: @escaping (String) -> Void, onEnd: @escaping (String) -> Void,
                onMute: @escaping (String, Bool) -> Void, onReset: @escaping () -> Void)
    /// A call rings here; `false` when the system refused it (Do Not Disturb, its own limits).
    func incoming(_ id: String, name: String, video: Bool) async -> Bool
    func outgoing(_ id: String, name: String, video: Bool) async
    func connected(_ id: String) async
    /// The app's Accept: the system answers and then calls `onAnswer`. `false`: answer directly.
    func answer(_ id: String) async -> Bool
    /// The app's Decline or End (no `onEnd` follows).
    func end(_ id: String) async
    /// The call ended elsewhere (the contact, the daemon, a failure).
    func ended(_ id: String, reason: String) async
    func muted(_ id: String, _ muted: Bool) async
    /// The ringback tone of an outgoing call (CALLS.md §2.8).
    func ringback(_ id: String, on: Bool) async
    /// `build`, `os`, `device`, `network` for a call report (`safeDeviceFacts` keeps their shapes).
    func facts() async -> [String: String]
    /// Auto-Lock held off (video, speaker) and the proximity sensor at the ear (a voice call on the earpiece).
    func screen(keepOn: Bool, proximity: Bool) async
}

/// Picture in Picture for a video call (CALLS.md §2.12).
@MainActor
protocol CallPip: AnyObject {
    func listen(onCameraPaused: @escaping (Bool) -> Void)
    /// Ready for `peer`'s video: the system starts the window by itself when the app leaves.
    func start(_ peer: CallPeer) async
    func stop() async
}

/// The microphone or the camera is not allowed for the app.
struct CallMediaDenied: Error, Equatable {
    /// The camera was refused (otherwise the microphone).
    var camera: Bool
}

/// One side's state as it tells the other inside the call (CALLS.md §2.10): a small JSON text on the call's own data
/// channel `x/call-state/1`, parsed strictly (the same rules as call_inband.dart).
struct CallSideState: Equatable, Sendable {
    var mic = true
    var camera = true
    /// 1 (bad) to 4 (good) bars of what this side receives; `nil` before the first measurement.
    var quality: Int?
    var paused = false

    static let maxBytes = 256
    static let channelLabel = "x/call-state/1"

    func encode() -> String {
        var parts = ["\"mic\":\(mic)", "\"cam\":\(camera)"]
        if let quality { parts.append("\"q\":\(quality)") }
        if paused { parts.append("\"paused\":true") }
        return "{" + parts.joined(separator: ",") + "}"
    }

    /// A contact's message, or `nil` when it is not one: too long, not a JSON object, a field of the wrong type, bars
    /// out of 1–4. Unknown fields are ignored.
    static func parse(_ text: String) -> CallSideState? {
        guard text.utf16.count <= maxBytes, let data = text.data(using: .utf8),
              let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func bool(_ k: String, _ d: Bool) -> Bool? {
            guard let x = v[k] else { return d }
            guard let n = x as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue
        }
        guard let mic = bool("mic", true), let cam = bool("cam", true), let paused = bool("paused", false) else {
            return nil
        }
        var q: Int?
        if let x = v["q"], !(x is NSNull) {
            guard let n = x as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == Double(n.intValue),
                  (1...4).contains(n.intValue) else { return nil }
            q = n.intValue
        }
        return CallSideState(mic: mic, camera: cam, quality: q, paused: paused)
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The calls' requests and events in the exact shapes of crates/antenna-proto (control/calls.rs, control/groups.rs,
// control/recording.rs, control.rs `Ring`): 1:1 calls (CONTROL §35, PROTOCOL §26, D-157), group calls (D-210),
// recording with everyone's consent (CONTROL §43, D-176) and the family's wake and SOS (CONTROL §42, D-174). The SDP
// and the candidates carry device addresses: they go to the core and WebRTC only, never to a log (their
// `description`s print nothing of them).

import Foundation

// MARK: 1:1 calls

/// An ICE server for WebRTC (`RelayTicket`): TURN credentials minted for one call.
struct IceServer: Decodable, Equatable, Sendable, CustomStringConvertible {
    var urls: [String]
    var username: String
    var credential: String
    /// Unix seconds.
    var expires: Int64

    init(urls: [String], username: String = "", credential: String = "", expires: Int64 = 0) {
        self.urls = urls
        self.username = username
        self.credential = credential
        self.expires = expires
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        credential = try c.decodeIfPresent(String.self, forKey: .credential) ?? ""
        expires = try c.decodeIfPresent(Int64.self, forKey: .expires) ?? 0
    }

    private enum K: String, CodingKey { case urls, username, credential, expires }

    // The credential never reaches a log.
    var description: String { "IceServer(\(urls.count) urls, until \(expires))" }
}

/// `call_servers`: the ICE servers and the transport policy for one call.
struct CallServers: Decodable, Equatable, Sendable {
    var servers: [IceServer]
    /// `all` or `relay`; anything unknown is taken as `relay`, the safe one.
    var policy: String

    var relayOnly: Bool { policy != "all" }

    init(servers: [IceServer], policy: String) {
        self.servers = servers
        self.policy = policy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        servers = try c.decodeIfPresent([IceServer].self, forKey: .servers) ?? []
        policy = try c.decodeIfPresent(String.self, forKey: .policy) ?? "relay"
    }

    private enum K: String, CodingKey { case servers, policy }
}

/// One ICE candidate as WebRTC hands it over (`RTCIceCandidateInit`).
struct CallCandidate: Decodable, Equatable, Sendable, CustomStringConvertible {
    var candidate: String
    var mid: String
    var index: Int?

    var coreValue: CoreValue {
        var o: [String: CoreValue] = ["candidate": .string(candidate), "mid": .string(mid)]
        if let index { o["index"] = .int(Int64(index)) }
        return .object(o)
    }

    var description: String { "CallCandidate(..)" }
}

/// Where a call stands, as the daemon knows it (`phase`).
enum CallPhase {
    static let calling = "calling"
    static let ringing = "ringing"
    static let incoming = "incoming"
    static let answered = "answered"
    static let ended = "ended"
}

/// A call (`call` reply and event, an item of `calls`).
struct CallInfo: Decodable, Equatable, Sendable, CustomStringConvertible {
    var call: String
    var contact: String = ""
    var linkId: String = ""
    var outgoing: Bool = false
    var video: Bool = false
    var phase: String = CallPhase.ended
    var relayOnly: Bool = true
    var startedMs: Int64 = 0
    var answeredMs: Int64?
    var offerSdp: String?
    var reason: String?
    var canRecord: Bool = false
    var contactScreenCaptured: Bool = false
    var sasEmoji: [String] = []

    init(call: String, contact: String = "", linkId: String = "", outgoing: Bool = false, video: Bool = false,
         phase: String, relayOnly: Bool = false, startedMs: Int64 = 0, answeredMs: Int64? = nil,
         offerSdp: String? = nil, reason: String? = nil, canRecord: Bool = false, sasEmoji: [String] = []) {
        self.call = call
        self.contact = contact
        self.linkId = linkId
        self.outgoing = outgoing
        self.video = video
        self.phase = phase
        self.relayOnly = relayOnly
        self.startedMs = startedMs
        self.answeredMs = answeredMs
        self.offerSdp = offerSdp
        self.reason = reason
        self.canRecord = canRecord
        self.sasEmoji = sasEmoji
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        call = try c.decode(String.self, forKey: .call)
        contact = try c.decodeIfPresent(String.self, forKey: .contact) ?? ""
        linkId = try c.decodeIfPresent(String.self, forKey: .linkId) ?? ""
        outgoing = try c.decodeIfPresent(String.self, forKey: .direction) == "outgoing"
        video = try c.decodeIfPresent(String.self, forKey: .media) == "video"
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? CallPhase.ended
        relayOnly = try c.decodeIfPresent(Bool.self, forKey: .relayOnly) ?? true
        startedMs = try c.decodeIfPresent(Int64.self, forKey: .startedMs) ?? 0
        answeredMs = try c.decodeIfPresent(Int64.self, forKey: .answeredMs)
        offerSdp = try c.decodeIfPresent(String.self, forKey: .offerSdp)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        canRecord = try c.decodeIfPresent(Bool.self, forKey: .canRecord) ?? false
        contactScreenCaptured = try c.decodeIfPresent(Bool.self, forKey: .contactScreenCaptured) ?? false
        sasEmoji = try c.decodeIfPresent([String].self, forKey: .sasEmoji) ?? []
    }

    private enum K: String, CodingKey {
        case call, contact, linkId, direction, media, phase, relayOnly, startedMs, answeredMs, offerSdp, reason,
            canRecord, contactScreenCaptured, sasEmoji
    }

    var description: String { "CallInfo(\(phase), outgoing: \(outgoing))" }
}

struct CallsReply: Decodable, Sendable {
    var calls: [CallInfo]
}

/// What the contact's side sent (`call_signal` event): exactly one of the answer, candidates, a renegotiation.
struct CallSignalEvent: Decodable, Sendable {
    var call: String
    var contact: String
    var answerSdp: String?
    var candidates: [CallCandidate] = []
    var candidatesEnd = false
    /// `offer` or `answer`.
    var renegotiateKind: String?
    var renegotiateSdp: String?

    init(call: String, contact: String = "", answerSdp: String? = nil, candidates: [CallCandidate] = [],
         candidatesEnd: Bool = false, renegotiateKind: String? = nil, renegotiateSdp: String? = nil) {
        self.call = call
        self.contact = contact
        self.answerSdp = answerSdp
        self.candidates = candidates
        self.candidatesEnd = candidatesEnd
        self.renegotiateKind = renegotiateKind
        self.renegotiateSdp = renegotiateSdp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        call = try c.decode(String.self, forKey: .call)
        contact = try c.decodeIfPresent(String.self, forKey: .contact) ?? ""
        let s = try c.decodeIfPresent(Signal.self, forKey: .signal)
        answerSdp = s?.answer?.sdp
        candidates = s?.ice?.candidates ?? []
        candidatesEnd = s?.ice?.end ?? false
        renegotiateKind = s?.renegotiate?.kind
        renegotiateSdp = s?.renegotiate?.sdp
    }

    private enum K: String, CodingKey { case call, contact, signal }
    private struct Signal: Decodable {
        struct Sdp: Decodable { var sdp: String }
        struct Ice: Decodable { var candidates: [CallCandidate]?; var end: Bool? }
        struct Re: Decodable { var kind: String; var sdp: String }
        var answer: Sdp?
        var ice: Ice?
        var renegotiate: Re?
    }
}

struct RelayGrantInfo: Decodable, Sendable {
    var id: String
    var urls: [String]
}

struct RelayGrants: Decodable, Sendable {
    var own: [RelayGrantInfo]
    var received: [RelayGrantInfo]
}

// MARK: group calls (D-210)

struct GroupCallParticipant: Decodable, Equatable, Sendable {
    var memberId: String
    var contact: String?
    var linkId: String?
    var you: Bool
    var sid: String
    var ctx: UInt64
    var index: UInt32?
    var joinedAt: UInt64
}

struct GroupCallView: Decodable, Equatable, Sendable {
    var groupId: String
    var callId: String
    var startedBy: String?
    var startedAt: UInt64
    var video: Bool
    var sfu: String?
    var room: String
    var running: Bool
    var participants: [GroupCallParticipant]

    var includesYou: Bool { participants.contains { $0.you } }

    static func pending(_ group: String) -> GroupCallView {
        GroupCallView(groupId: group, callId: "", startedBy: nil, startedAt: 0, video: false, sfu: nil, room: "",
                      running: false, participants: [])
    }
}

struct GroupCallStepView: Decodable, Equatable, Sendable {
    var step: String
    var memberId: String
    var contact: String?
    var you: Bool
}

/// Reply `group_call` to `group_call_start` and `group_call_join`. The token is a bearer credential: never logged.
struct GroupCallJoined: Decodable, Sendable, CustomStringConvertible {
    var call: GroupCallView
    var identity: String
    var ctx: UInt64
    var token: String
    var tokenExpires: UInt64
    var iceServers: [IceServer]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        call = try c.decode(GroupCallView.self, forKey: .call)
        identity = try c.decode(String.self, forKey: .identity)
        ctx = try c.decode(UInt64.self, forKey: .ctx)
        token = try c.decode(String.self, forKey: .token)
        tokenExpires = try c.decodeIfPresent(UInt64.self, forKey: .tokenExpires) ?? 0
        iceServers = try c.decodeIfPresent([IceServer].self, forKey: .iceServers) ?? []
    }

    private enum K: String, CodingKey { case call, identity, ctx, token, tokenExpires, iceServers }

    var description: String { "GroupCallJoined(\(call.callId), ctx \(ctx), token: \(token.count) bytes)" }
}

struct GroupCallsReply: Decodable, Sendable {
    var groupId: String
    var calls: [GroupCallView]
}

/// Event `group` with the parts calls read (`call`, `epoch`, `left`).
struct GroupEvent: Decodable, Sendable {
    var groupId: String
    var change: String
    var epoch: UInt64?
    var call: GroupCallView?
    var callStep: GroupCallStepView?
}

/// The parts of `group_list` a group call reads: the epoch and who is in the group at it.
struct GroupListReply: Decodable, Sendable {
    struct Member: Decodable, Sendable { var memberId: String }
    struct Group: Decodable, Sendable {
        var groupId: String
        var name: String?
        var epoch: UInt64?
        var members: [Member]?
    }
    var groups: [Group]
}

// MARK: recording (CONTROL §43)

struct RecordingInfo: Decodable, Equatable, Sendable {
    var call: String
    var contact: String
    var linkId: String
    var byMe: Bool
    var kinds: [String]
    /// `asking`, `recording`, `stopped`, `sending`, `discarded`, `declined`.
    var phase: String
    var answered: Bool?
    var askedMs: UInt64
    var startedMs: UInt64?
    var stoppedMs: UInt64?
    var untilMs: UInt64?
    var mine: String?
    var theirs: String?
    var reason: String?
    var dir: String?
    /// The files: this side's once it chose to send, the contact's once announced.
    var tracks: [RecordTrackInfo] = []
    /// The call's clock sample (CONTROL §43), for alignment.
    var clockInMs: Int64?
    /// Everyone sent and every file is here.
    var complete: Bool = false

    init(call: String, contact: String, linkId: String, byMe: Bool, kinds: [String], phase: String,
         answered: Bool? = nil, askedMs: UInt64, startedMs: UInt64? = nil, stoppedMs: UInt64? = nil,
         untilMs: UInt64? = nil, mine: String? = nil, theirs: String? = nil, reason: String? = nil,
         dir: String? = nil, tracks: [RecordTrackInfo] = [], clockInMs: Int64? = nil, complete: Bool = false) {
        self.call = call
        self.contact = contact
        self.linkId = linkId
        self.byMe = byMe
        self.kinds = kinds
        self.phase = phase
        self.answered = answered
        self.askedMs = askedMs
        self.startedMs = startedMs
        self.stoppedMs = stoppedMs
        self.untilMs = untilMs
        self.mine = mine
        self.theirs = theirs
        self.reason = reason
        self.dir = dir
        self.tracks = tracks
        self.clockInMs = clockInMs
        self.complete = complete
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        call = try c.decode(String.self, forKey: .call)
        contact = try c.decode(String.self, forKey: .contact)
        linkId = try c.decode(String.self, forKey: .linkId)
        byMe = try c.decode(Bool.self, forKey: .byMe)
        kinds = try c.decode([String].self, forKey: .kinds)
        phase = try c.decode(String.self, forKey: .phase)
        answered = try c.decodeIfPresent(Bool.self, forKey: .answered)
        askedMs = try c.decode(UInt64.self, forKey: .askedMs)
        startedMs = try c.decodeIfPresent(UInt64.self, forKey: .startedMs)
        stoppedMs = try c.decodeIfPresent(UInt64.self, forKey: .stoppedMs)
        untilMs = try c.decodeIfPresent(UInt64.self, forKey: .untilMs)
        mine = try c.decodeIfPresent(String.self, forKey: .mine)
        theirs = try c.decodeIfPresent(String.self, forKey: .theirs)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        dir = try c.decodeIfPresent(String.self, forKey: .dir)
        tracks = try c.decodeIfPresent([RecordTrackInfo].self, forKey: .tracks) ?? []
        clockInMs = try c.decodeIfPresent(Int64.self, forKey: .clockInMs)
        complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case call, contact, linkId, byMe, kinds, phase, answered, askedMs, startedMs, stoppedMs, untilMs, mine, theirs,
             reason, dir, tracks, clockInMs, complete
    }

    /// The camera is recorded too.
    var video: Bool { kinds.contains("video") }
    /// The only phase in which this device captures.
    var capturing: Bool { phase == "recording" }
}

/// A file of a recording (`RecordTrackInfo`).
struct RecordTrackInfo: Decodable, Equatable, Sendable {
    /// `mine` or `theirs`.
    var side: String
    /// `audio.m4a`, `video.mov` or `timing.json`.
    var name: String
    var size: UInt64
    var here: Bool
    /// The file offer that carried it.
    var file: String?
}

struct RecordingsReply: Decodable, Sendable {
    var recordings: [RecordingInfo]
}

// MARK: the family's wake and SOS (CONTROL §42)

struct RingInfo: Decodable, Equatable, Sendable, Identifiable {
    /// The wake's message ID (hex): what `ring_answer` takes.
    var id: String
    var contact: String
    var linkId: String
    /// `wake` or `sos`.
    var kind: String
    var ts: UInt64
    var receivedMs: UInt64?

    var isSos: Bool { kind == "sos" }
}

struct RingEvent: Decodable, Sendable {
    var ring: RingInfo
}

// MARK: the requests

extension CoreCalling {
    func callServers(contact: String, call: String? = nil) async throws -> CallServers {
        var a: [String: CoreValue] = ["contact": .string(contact)]
        if let call { a["call"] = .string(call) }
        return try await self.call("call_servers", a, as: CallServers.self)
    }

    func callStart(contact: String, video: Bool, sdp: String) async throws -> CallInfo {
        try await call("call_start", ["contact": .string(contact), "media": video ? "video" : "audio", "sdp": .string(sdp)],
                       as: CallInfo.self)
    }

    func callAnswer(call id: String, sdp: String) async throws -> CallInfo {
        try await call("call_answer", ["call": .string(id), "sdp": .string(sdp)], as: CallInfo.self)
    }

    func callIce(call id: String, candidates: [CallCandidate], end: Bool) async throws {
        var a: [String: CoreValue] = ["call": .string(id), "candidates": .array(candidates.map(\.coreValue))]
        if end { a["end"] = true }
        _ = try await call("call_ice", a)
    }

    func callRenegotiate(call id: String, kind: String, sdp: String) async throws {
        _ = try await call("call_renegotiate", ["call": .string(id), "kind": .string(kind), "sdp": .string(sdp)])
    }

    @discardableResult
    func callHangup(call id: String, reason: String) async throws -> CoreValue {
        try await call("call_hangup", ["call": .string(id), "reason": .string(reason)])
    }

    func calls() async throws -> [CallInfo] {
        try await call("calls", [:], as: CallsReply.self).calls
    }

    func relayGrants() async throws -> RelayGrants {
        try await call("relay_grants", [:], as: RelayGrants.self)
    }

    func relayGrantAdd(id: String, urls: [String], secret: String) async throws {
        _ = try await call("relay_grant_add",
                           ["id": .string(id), "urls": .array(urls.map { .string($0) }), "secret": .string(secret)])
    }

    func mailboxFetch(timeoutMs: Int64) async throws {
        _ = try await call("mailbox_fetch", ["timeout_ms": .int(timeoutMs)])
    }

    // Group calls

    func groupCallStart(group: String, video: Bool) async throws -> GroupCallJoined {
        var a: [String: CoreValue] = ["group": .string(group)]
        if video { a["video"] = true }
        return try await call("group_call_start", a, as: GroupCallJoined.self)
    }

    func groupCallJoin(group: String, call id: String) async throws -> GroupCallJoined {
        try await call("group_call_join", ["group": .string(group), "call": .string(id)], as: GroupCallJoined.self)
    }

    func groupCallLeave(group: String, call id: String) async throws {
        _ = try await call("group_call_leave", ["group": .string(group), "call": .string(id)])
    }

    func groupCalls(group: String) async throws -> [GroupCallView] {
        try await call("group_calls", ["group": .string(group)], as: GroupCallsReply.self).calls
    }

    /// Whether the node has an SFU (`group_call_sfu` with nothing set).
    func groupCallSfuSet() async throws -> Bool {
        if case .bool(let b)? = try await call("group_call_sfu", [:])["sfu"] { return b }
        return false
    }

    func callsGroupList() async throws -> [GroupListReply.Group] {
        try await call("group_list", [:], as: GroupListReply.self).groups
    }

    // Recording

    func recordAsk(call id: String, video: Bool) async throws -> RecordingInfo {
        let kinds: CoreValue = video ? ["audio", "video"] : ["audio"]
        return try await call("record_ask", ["call": .string(id), "kinds": kinds], as: RecordingInfo.self)
    }

    func recordConsent(call id: String, allow: Bool, video: Bool?, cannot: Bool = false) async throws -> RecordingInfo {
        var a: [String: CoreValue] = ["call": .string(id), "audio": .bool(allow)]
        if let video { a["video"] = .bool(video) }
        if cannot { a["cannot"] = true }
        return try await call("record_consent", a, as: RecordingInfo.self)
    }

    func recordStop(call id: String) async throws -> RecordingInfo {
        try await call("record_stop", ["call": .string(id)], as: RecordingInfo.self)
    }

    func recordDecide(call id: String, send: Bool) async throws -> RecordingInfo {
        try await call("record_decide", ["call": .string(id), "choice": send ? "send" : "discard"],
                       as: RecordingInfo.self)
    }

    /// Deletes a finished recording on this device; the recordings left.
    func recordDelete(call id: String) async throws -> [RecordingInfo] {
        try await call("record_delete", ["call": .string(id)], as: RecordingsReply.self).recordings
    }

    /// The recordings this node keeps, newest first.
    func recordings() async throws -> [RecordingInfo] {
        try await call("recordings", [:], as: RecordingsReply.self).recordings
    }

    /// This device's screen is (or no longer is) being captured during the call.
    func recordScreen(call id: String, captured: Bool) async throws {
        _ = try await call("record_screen", ["call": .string(id), "captured": .bool(captured)])
    }

    // The wake and SOS

    func ringAnswer(contact: String, id: String, answer: String) async throws {
        _ = try await call("ring_answer", ["contact": .string(contact), "id": .string(id), "answer": .string(answer)])
    }

    func callsClosenessSet(contact: String, level: String) async throws {
        _ = try await call("closeness_set", ["contact": .string(contact), "level": .string(level)])
    }
}

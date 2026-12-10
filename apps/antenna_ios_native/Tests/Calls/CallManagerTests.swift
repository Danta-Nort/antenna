// SPDX-License-Identifier: AGPL-3.0-only
// The 1:1 call's state machine against a scripted core and a fake WebRTC, the same cases and expectations as the
// Flutter app's test/widget/calls_test.dart (and test/protocol/calls_test.dart for the shapes): the order of the
// offer, the candidates and the answer on the wire, the stages, ICE restarts after a dropped path, busy and declined,
// relay only, CallKit's answer, end and mute, the feature wait after pairing, the ringback, the screen at the ear.

import XCTest
@testable import AntennaNative

let callId = "00112233445566778899aabbccddeeff"
let emilyLink = "0b"
let offerSdp = "v=0 offer"
let answerSdp = "v=0 answer"

/// A core that records the requests and answers each command from a script.
final class ScriptedCore: CoreCalling, @unchecked Sendable {
    /// Requests come from several tasks at once (a group call's join refreshes the SFU while it publishes): the
    /// record is behind a lock, or two appends race and the test host crashes (10.12.2026, GroupCallTests).
    private let lock = NSLock()
    private var record: [(cmd: String, args: [String: CoreValue])] = []
    var sent: [(cmd: String, args: [String: CoreValue])] { lock.withLock { record } }
    var servers: CoreValue = ["servers": [["urls": ["turns:relay.example.com:443?transport=tcp"], "username": "u",
                                           "credential": "c", "expires": 1]], "policy": "all"]
    var unknownStarts = 0
    var startGate: CheckedContinuation<Void, Never>?
    var gateStart = false
    var mailboxFetches = 0
    var answers: [String: CoreValue] = [:]
    var failures: [String: CoreError] = [:]

    func info(_ phase: String, outgoing: Bool = true, video: Bool = false, offer: String? = nil,
              reason: String? = nil) -> CoreValue {
        var o: [String: CoreValue] = [
            "type": "call", "call": .string(callId), "contact": "emily", "link_id": .string(emilyLink),
            "direction": outgoing ? "outgoing" : "incoming", "media": video ? "video" : "audio",
            "phase": .string(phase), "relay_only": false, "started_ms": 1,
        ]
        if let offer { o["offer_sdp"] = .string(offer) }
        if let reason { o["reason"] = .string(reason) }
        return .object(o)
    }

    func infoEvent(_ phase: String, outgoing: Bool = true, video: Bool = false, offer: String? = nil,
                   reason: String? = nil) -> CallInfo {
        try! JSONDecoder.core.decode(CallInfo.self, from: JSONEncoder().encode(info(phase, outgoing: outgoing, video: video,
                                                                                     offer: offer, reason: reason)))
    }

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        lock.withLock { record.append((cmd, args)) }
        if let e = failures[cmd] { throw e }
        switch cmd {
        case "call_servers": return servers
        case "call_start":
            if gateStart { await withCheckedContinuation { startGate = $0 } }
            if unknownStarts > 0 {
                unknownStarts -= 1
                throw CoreError(code: "unknown_command", message: "")
            }
            return info("calling")
        case "call_answer": return info("answered", outgoing: false)
        case "call_hangup": return info("ended", reason: args["reason"]?.string)
        case "mailbox_fetch":
            lock.withLock { mailboxFetches += 1 }
            return ["type": "done"]
        default:
            return answers[cmd] ?? ["type": "done"]
        }
    }

    func events() -> AsyncStream<CoreEventLine> { AsyncStream { _ in } }

    func all(_ cmd: String) -> [[String: CoreValue]] { sent.filter { $0.cmd == cmd }.map(\.args) }
    func last(_ cmd: String) -> [String: CoreValue]? { all(cmd).last }
    func index(_ cmd: String) -> Int? { sent.firstIndex { $0.cmd == cmd } }
}

@MainActor
final class TestPeer: CallPeerRestart, CallPeerVideo, CallInBand {
    var handlers = CallPeerHandlers()
    var accepted: String?
    var answeredOffer: String?
    var added: [CallCandidate] = []
    var muted = false
    var speaker = false
    var closed = false
    var restarts = 0
    var states: [CallSideState] = []

    func offer() async throws -> String { offerSdp }
    func answer(_ o: String) async throws -> String {
        answeredOffer = o
        return answerSdp
    }
    func accept(_ a: String) async throws { accepted = a }
    func addCandidate(_ c: CallCandidate) async throws { added.append(c) }
    func setMuted(_ m: Bool) async { muted = m }
    func setCamera(_ on: Bool) async {}
    func flipCamera() async -> Bool? { false }
    func setSpeaker(_ on: Bool) async { speaker = on }
    func close() async { closed = true }
    func restartOffer() async throws -> String {
        restarts += 1
        return "v=0 restart \(restarts)"
    }
    func addCamera() async -> Bool { true }
    func dropCamera() async {}
    func renegotiateOffer() async throws -> String { "v=0 video" }
    func rollback() async throws {}
    func sendState(_ s: CallSideState) async { states.append(s) }
    func statsCounters() async -> CallStatsCounters? { nil }

    func cand(_ c: CallCandidate?) { handlers.candidate(c) }
    func path(_ s: CallPathState) { handlers.path(s) }
}

@MainActor
final class TestEngine: CallEngine {
    var peer = TestPeer()
    var opened: (servers: [IceServer], relayOnly: Bool, video: Bool)?
    var deny = false

    func open(servers: [IceServer], relayOnly: Bool, video: Bool) async throws -> CallPeer {
        if deny { throw CallMediaDenied(camera: video) }
        opened = (servers, relayOnly, video)
        peer = TestPeer()
        return peer
    }
}

@MainActor
final class TestSystem: CallSystem {
    var log: [String] = []
    var answers = true
    var userAnswers: (String) -> Void = { _ in }
    var userEnds: (String) -> Void = { _ in }
    var userMutes: (String, Bool) -> Void = { _, _ in }
    var screens: [(Bool, Bool)] = []

    func listen(onAnswer: @escaping (String) -> Void, onEnd: @escaping (String) -> Void,
                onMute: @escaping (String, Bool) -> Void, onReset: @escaping () -> Void) {
        userAnswers = onAnswer
        userEnds = onEnd
        userMutes = onMute
    }
    func incoming(_ id: String, name: String, video: Bool) async -> Bool {
        log.append("incoming \(name) video=\(video)")
        return true
    }
    func outgoing(_ id: String, name: String, video: Bool) async { log.append("outgoing \(name)") }
    func connected(_ id: String) async { log.append("connected") }
    func answer(_ id: String) async -> Bool {
        log.append("answer")
        return answers
    }
    func end(_ id: String) async { log.append("end") }
    func ended(_ id: String, reason: String) async { log.append("ended \(reason)") }
    func muted(_ id: String, _ m: Bool) async { log.append("muted \(m)") }
    func ringback(_ id: String, on: Bool) async { log.append("ringback \(on)") }
    func facts() async -> [String: String] { ["os": "iOS 26.2", "device": "iPhone18,1", "network": "wifi", "build": "7"] }
    func screen(keepOn: Bool, proximity: Bool) async { screens.append((keepOn, proximity)) }
}

/// Lets the tasks the manager started run.
@MainActor
func flush(_ ms: Int = 30) async {
    for _ in 0..<30 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(ms))
    for _ in 0..<30 { await Task.yield() }
}

@MainActor
final class CallManagerTests: XCTestCase {
    private func model() -> (CallManager, ScriptedCore, TestEngine) {
        let core = ScriptedCore()
        let engine = TestEngine()
        let m = CallManager(core: core, engine: engine, log: CallLog(file: nil))
        m.names[emilyLink] = "Emily Carter"
        m.endLinger = .zero
        m.reportLinger = .zero
        m.candidateBatchWait = .zero
        m.featureRetry = .milliseconds(5)
        return (m, core, engine)
    }

    func testACallOutTheOfferWithTheRelaysCandidatesInOneBatchAfterItTheAnswerConnectedHangUp() async {
        let (m, d, e) = model()
        await m.startCall(emilyLink, video: true)
        XCTAssertEqual(d.last("call_servers")?["contact"]?.string, emilyLink)
        XCTAssertEqual(e.opened?.video, true)
        XCTAssertEqual(e.opened?.relayOnly, false)
        XCTAssertTrue(e.opened?.servers.first?.urls.first?.hasPrefix("turns:") ?? false)
        let start = d.last("call_start")
        XCTAssertEqual(start?["contact"]?.string, emilyLink)
        XCTAssertEqual(start?["media"]?.string, "video")
        XCTAssertEqual(start?["sdp"]?.string, offerSdp)
        XCTAssertEqual(m.activeCall?.id, callId)
        XCTAssertEqual(m.activeCall?.stage, .calling)
        XCTAssertTrue(m.holdsNode, "the phone keeps its node open while a call runs")

        e.peer.cand(CallCandidate(candidate: "candidate:1 1 udp 1 203.0.113.5 5000 typ host", mid: "0", index: 0))
        await flush()
        let ice = d.all("call_ice")
        XCTAssertEqual(ice.count, 1)
        XCTAssertEqual(ice.first?["call"]?.string, callId)
        XCTAssertNil(ice.first?["end"])
        e.peer.cand(nil) // gathering complete
        await flush()
        XCTAssertEqual(d.last("call_ice")?["end"], .bool(true))

        m.onCallEvent(d.infoEvent(CallPhase.ringing))
        XCTAssertEqual(m.activeCall?.stage, .ringing)
        m.onCallSignal(CallSignalEvent(call: callId, contact: "Emily", answerSdp: answerSdp))
        await flush()
        XCTAssertEqual(e.peer.accepted, answerSdp)
        XCTAssertEqual(m.activeCall?.stage, .connecting)
        m.onCallEvent(d.infoEvent(CallPhase.ringing)) // late: the screen does not go back
        XCTAssertEqual(m.activeCall?.stage, .connecting)
        e.peer.path(.connected)
        XCTAssertEqual(m.activeCall?.stage, .connected)
        XCTAssertNotNil(m.activeCall?.connectedAt)

        await m.toggleMute()
        XCTAssertTrue(e.peer.muted)
        await m.hangUp()
        XCTAssertEqual(d.last("call_hangup")?["reason"]?.string, "ended")
        XCTAssertTrue(e.peer.closed)
        await flush()
        XCTAssertNil(m.activeCall)
        XCTAssertFalse(m.holdsNode)
        XCTAssertEqual(m.log.entries.first?.id, callId)
        XCTAssertEqual(m.log.entries.first?.answered, true)
        XCTAssertEqual(m.log.entries.first?.video, true)
    }

    func testAPathThatDropsMidCallRestartsIceAndEndsOnlyAfterTheLimit() async {
        let (m, d, e) = model()
        m.restartDelay = .milliseconds(30)
        m.restartEvery = .milliseconds(200)
        m.restartAfterAnswer = .milliseconds(100)
        // The limit runs from the drop: everything up to "connected" below must fit in it, also on a loaded machine
        // (at 1.2 s an overloaded build Mac ended the call before the test said the path was back)
        m.reconnectLimit = .milliseconds(3000)
        var forwarded: [String] = []
        m.onCallEndedBadly = { forwarded.append($0) }
        await m.startCall(emilyLink, video: true)
        m.onCallSignal(CallSignalEvent(call: callId, answerSdp: answerSdp))
        await flush()
        e.peer.path(.connected)
        XCTAssertEqual(m.activeCall?.stage, .connected)

        XCTAssertEqual(d.mailboxFetches, 0)
        e.peer.path(.disconnected)
        XCTAssertEqual(m.activeCall?.stage, .reconnecting)
        e.peer.path(.failed)
        await flush()
        XCTAssertEqual(m.activeCall?.over, false, "a dropped path does not end the call")
        XCTAssertEqual(d.mailboxFetches, 1, "the mailboxes are read again once per drop")
        let re = d.last("call_renegotiate")
        XCTAssertEqual(re?["kind"]?.string, "offer")
        XCTAssertEqual(re?["sdp"]?.string, "v=0 restart 1")
        // The new candidates go after the restart offer.
        e.peer.cand(CallCandidate(candidate: "candidate:3 1 udp 1 203.0.113.7 5002 typ relay", mid: "0"))
        await flush()
        let reAt = d.sent.lastIndex { $0.cmd == "call_renegotiate" }!
        let iceAt = d.sent.lastIndex { $0.cmd == "call_ice" }!
        XCTAssertLessThan(reAt, iceAt)
        m.onCallSignal(CallSignalEvent(call: callId, renegotiateKind: "answer", renegotiateSdp: "v=0 restart answer"))
        await flush()
        XCTAssertEqual(e.peer.accepted, "v=0 restart answer")
        e.peer.path(.connected)
        XCTAssertEqual(m.activeCall?.stage, .connected)
        try? await Task.sleep(for: .milliseconds(3100))
        XCTAssertEqual(m.activeCall?.over, false, "the path came back: no end after the limit")
        XCTAssertTrue(d.all("call_hangup").isEmpty)

        // Down again and never back: one restart at a time, the next only after the last was answered.
        e.peer.path(.failed)
        await flush()
        XCTAssertEqual(d.mailboxFetches, 2)
        XCTAssertEqual(e.peer.restarts, 2)
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(e.peer.restarts, 2, "no new offer while one waits for its answer")
        m.onCallSignal(CallSignalEvent(call: callId, renegotiateKind: "answer", renegotiateSdp: "v=0 restart answer 2"))
        // The next restart follows 100 ms after the answer (polled: a loaded machine runs timers late)
        for _ in 0..<40 where e.peer.restarts < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(e.peer.restarts, 3, "answered, and the path is still down: the next restart")
        XCTAssertEqual(m.activeCall?.over, false)
        for _ in 0..<600 where m.activeCall?.over != true { try? await Task.sleep(for: .milliseconds(10)) }
        await flush()
        XCTAssertEqual(m.activeCall?.over, true)
        XCTAssertEqual(m.activeCall?.endReason, "failed")
        XCTAssertEqual(d.last("call_hangup")?["reason"]?.string, "failed")
        let report = await m.reportText() ?? ""
        XCTAssertTrue(report.contains("reconnect_gave_up"), report)
        XCTAssertTrue(report.contains("ice restarts: "), report)
        XCTAssertFalse(report.contains("203.0.113"), "no address in a report")
        XCTAssertEqual(forwarded, [report], "the same report goes to onCallEndedBadly, once")
    }

    func testTheCalleeAnswersTheCallersIceRestart() async {
        let (m, d, e) = model()
        m.reconnectLimit = .milliseconds(300)
        m.onCallEvent(d.infoEvent(CallPhase.incoming, outgoing: false, video: true, offer: offerSdp))
        await m.accept()
        e.peer.path(.connected)
        e.peer.path(.failed)
        await flush()
        XCTAssertEqual(m.activeCall?.stage, .reconnecting)
        XCTAssertEqual(e.peer.restarts, 0, "only the caller offers")
        XCTAssertEqual(d.mailboxFetches, 1)
        m.onCallSignal(CallSignalEvent(call: callId, renegotiateKind: "offer", renegotiateSdp: "v=0 restart 1"))
        await flush()
        XCTAssertEqual(e.peer.answeredOffer, "v=0 restart 1")
        XCTAssertEqual(d.last("call_renegotiate")?["kind"]?.string, "answer")
        XCTAssertEqual(d.last("call_renegotiate")?["sdp"]?.string, answerSdp)
        e.peer.path(.connected)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(m.activeCall?.stage, .connected)
    }

    func testNoCandidatesLeaveBeforeCallStartReturns() async {
        let (m, d, e) = model()
        d.gateStart = true
        let started = Task { await m.startCall(emilyLink, video: false) }
        await flush()
        m.onCallEvent(d.infoEvent(CallPhase.calling))
        XCTAssertEqual(m.activeCall?.id, callId)
        e.peer.cand(CallCandidate(candidate: "candidate:2 1 udp 1 203.0.113.6 5001 typ host", mid: "0"))
        await flush()
        XCTAssertTrue(d.all("call_ice").isEmpty, "the offer has not been taken yet")
        e.peer.cand(CallCandidate(candidate: "candidate:3 1 udp 1 203.0.113.6 5002 typ host", mid: "0"))
        d.startGate?.resume()
        await started.value
        await flush()
        let ice = d.all("call_ice")
        XCTAssertEqual(ice.count, 1)
        if case .array(let c)? = ice.first?["candidates"] { XCTAssertEqual(c.count, 2) } else { XCTFail("no candidates") }
        XCTAssertLessThan(d.index("call_start")!, d.index("call_ice")!)
    }

    func testACallInRingsIsAnsweredWithItsOwnRelaysAndTheEarlyCandidatesFollowTheAnswer() async {
        let (m, d, e) = model()
        m.onCallEvent(d.infoEvent(CallPhase.incoming, outgoing: false, video: true, offer: offerSdp))
        XCTAssertEqual(m.activeCall?.stage, .incoming)
        XCTAssertEqual(m.activeCall?.contact, "Emily Carter")
        XCTAssertTrue(d.sent.isEmpty, "nothing leaves before the owner answers")
        let early = CallCandidate(candidate: "candidate:2 1 udp 1 203.0.113.9 6000 typ srflx", mid: "0")
        m.onCallSignal(CallSignalEvent(call: callId, candidates: [early]))

        await m.accept()
        XCTAssertEqual(d.last("call_servers")?["call"]?.string, callId)
        XCTAssertEqual(e.peer.answeredOffer, offerSdp)
        XCTAssertEqual(e.peer.added.first?.candidate, early.candidate)
        XCTAssertEqual(d.last("call_answer")?["call"]?.string, callId)
        XCTAssertEqual(d.last("call_answer")?["sdp"]?.string, answerSdp)
        XCTAssertEqual(m.activeCall?.stage, .connecting)

        m.onCallEvent(d.infoEvent(CallPhase.ended, outgoing: false, reason: "ended"))
        await flush()
        XCTAssertTrue(e.peer.closed)
        XCTAssertNil(m.activeCall)
    }

    func testASecondCallWhileOneRunsIsAnsweredBusyDecliningSaysDeclined() async {
        let (m, d, _) = model()
        m.onCallEvent(d.infoEvent(CallPhase.incoming, outgoing: false, offer: offerSdp))
        let other = "ffffffffffffffffffffffffffffffff"
        m.onCallEvent(CallInfo(call: other, contact: "Jordan", linkId: "17", phase: CallPhase.incoming, startedMs: 2,
                               offerSdp: offerSdp))
        await flush()
        XCTAssertEqual(d.last("call_hangup")?["call"]?.string, other)
        XCTAssertEqual(d.last("call_hangup")?["reason"]?.string, "busy")
        XCTAssertEqual(m.activeCall?.id, callId)
        await m.decline()
        XCTAssertEqual(d.last("call_hangup")?["call"]?.string, callId)
        XCTAssertEqual(d.last("call_hangup")?["reason"]?.string, "declined")
        XCTAssertEqual(m.log.entries.first?.missed, true, "a declined call is a missed one in the history")
    }

    func testRelayOnlyWithNoRelayNoOfferLeavesARefusedMicrophoneNeither() async {
        let (m, d, e) = model()
        d.servers = ["servers": [], "policy": "relay"]
        await m.startCall(emilyLink, video: false)
        XCTAssertTrue(d.all("call_start").isEmpty)
        XCTAssertNil(e.opened)
        XCTAssertEqual(m.activeCall?.endReason, "no_relay")
        await flush()

        d.servers = ["servers": [["urls": ["turn:relay.example.com:3478?transport=udp"], "username": "u",
                                  "credential": "c", "expires": 1]], "policy": "relay"]
        e.deny = true
        await m.startCall(emilyLink, video: true)
        XCTAssertTrue(d.all("call_start").isEmpty)
        XCTAssertEqual(m.activeCall?.endReason, "media_denied")
        await flush()

        e.deny = false
        await m.startCall(emilyLink, video: false)
        XCTAssertEqual(e.opened?.relayOnly, true, "the daemon said relay: relay candidates only")
    }

    func testTheSystemCallScreenRingsTheAppsAcceptGoesThroughItItsEndAndMuteActHere() async {
        let (m, d, e) = model()
        let sys = TestSystem()
        m.attachSystem(sys)
        m.onCallEvent(d.infoEvent(CallPhase.incoming, outgoing: false, video: true, offer: offerSdp))
        await flush()
        XCTAssertEqual(sys.log, ["incoming Emily Carter video=true"])
        XCTAssertTrue(m.activeCall?.systemRings ?? false, "the app's own ring screen stays hidden")

        await m.accept()
        XCTAssertEqual(sys.log.last, "answer")
        XCTAssertTrue(d.all("call_answer").isEmpty, "the system answers first, then calls back")
        sys.userAnswers(callId)
        await flush()
        XCTAssertEqual(d.all("call_answer").count, 1)

        sys.userMutes(callId, true)
        await flush()
        XCTAssertEqual(m.activeCall?.muted, true)
        XCTAssertTrue(e.peer.muted)
        XCTAssertTrue(sys.log.filter { $0.hasPrefix("muted") }.isEmpty, "a mute from the system is not sent back")

        sys.userEnds(callId)
        await flush()
        XCTAssertEqual(d.last("call_hangup")?["reason"]?.string, "ended")
        XCTAssertTrue(e.peer.closed)
        XCTAssertFalse(sys.log.contains("end"), "the system ended it: the app does not ask again")

        // A system that cannot answer: the app answers itself. The contact ends: the system is told.
        sys.answers = false
        m.onCallEvent(d.infoEvent(CallPhase.incoming, outgoing: false, offer: offerSdp))
        await m.accept()
        XCTAssertEqual(d.all("call_answer").count, 2)
        m.onCallEvent(d.infoEvent(CallPhase.ended, outgoing: false, reason: "ended"))
        await flush()
        XCTAssertEqual(sys.log.last, "ended ended")

        // A call out: reported once it has an id, connected once the path is up; the app's End goes to the system.
        await m.startCall(emilyLink, video: false)
        await flush()
        XCTAssertEqual(Array(sys.log.suffix(2)), ["outgoing Emily Carter", "ringback true"])
        e.peer.path(.connected)
        await flush()
        XCTAssertEqual(Array(sys.log.suffix(2)), ["connected", "ringback false"])
        await m.hangUp()
        await flush()
        let tail = sys.log.drop { $0 != "connected" }
        XCTAssertEqual(Array(tail.filter { ["connected", "end", "ended ended"].contains($0) }),
                       ["connected", "end", "ended ended"])
    }

    func testAfterPairingTheCallIsAskedAgainUntilTheFeaturesArriveThenItIsUnsupported() async {
        let (m, d, _) = model()
        d.unknownStarts = 2
        await m.startCall(emilyLink, video: false)
        XCTAssertEqual(d.all("call_start").count, 3)
        XCTAssertEqual(m.activeCall?.stage, .calling)
        await m.hangUp()
        await flush()

        m.featureWait = .zero
        d.unknownStarts = 5
        await m.startCall(emilyLink, video: false)
        XCTAssertEqual(m.activeCall?.endReason, "unsupported")
    }

    func testTheBuildRelayIsAddedOnce() async {
        let (m, d, _) = model()
        d.answers["relay_grants"] = ["own": [], "received": []]
        m.builtInCallRelay = "family|turns:relay.example.com:443?transport=tcp,turn:relay.example.com:3478|" +
            String(repeating: "ab", count: 16)
        await m.refresh()
        let add = d.last("relay_grant_add")
        XCTAssertEqual(add?["id"]?.string, "family")
        if case .array(let u)? = add?["urls"] { XCTAssertEqual(u.count, 2) } else { XCTFail("urls") }
        d.answers["relay_grants"] = ["own": [["id": "family", "urls": ["turns:relay.example.com:443?transport=tcp",
                                                                        "turn:relay.example.com:3478"]]], "received": []]
        await m.refresh()
        XCTAssertEqual(d.all("relay_grant_add").count, 1)
    }

    func testTheScreenAtTheEarInAVoiceCallKeptOnOnTheSpeakerAndInAVideoCallReleasedAtTheEnd() async {
        let (m, d, e) = model()
        let sys = TestSystem()
        m.attachSystem(sys)
        await m.startCall(emilyLink, video: false)
        XCTAssertEqual(sys.screens.last.map { [$0.0, $0.1] }, [false, true], "a voice call: dark at the ear")
        m.onCallSignal(CallSignalEvent(call: callId, answerSdp: answerSdp))
        await flush()
        e.peer.path(.connected)
        await m.toggleSpeaker()
        XCTAssertTrue(e.peer.speaker)
        await flush()
        XCTAssertEqual(sys.screens.last.map { [$0.0, $0.1] }, [true, false], "on the speaker: kept on")
        await m.hangUp()
        await flush()
        XCTAssertEqual(sys.screens.last.map { [$0.0, $0.1] }, [false, false], "released at the end")
        _ = d
    }

    /// Owner, build 264450000: the speaker button was white while the sound went to the receiver. The button shows the
    /// route once the system has activated the call's session; a video call asks for the speaker (FaceTime).
    func testTheSpeakerButtonMirrorsTheRealRoute() async {
        let (m, d, e) = model()
        m.attachSystem(TestSystem())
        await m.startCall(emilyLink, video: true)
        m.onCallSignal(CallSignalEvent(call: callId, answerSdp: answerSdp))
        await flush()
        e.peer.path(.connected)
        await flush()
        XCTAssertEqual(m.activeCall?.speakerOn, true, "a video call asks for the speaker")
        m.routeChanged(active: false, speaker: false)
        XCTAssertEqual(m.activeCall?.speakerOn, true, "before the system activates the session the route says nothing")
        m.routeChanged(active: true, speaker: false)
        XCTAssertEqual(m.activeCall?.speakerOn, false, "the receiver: the button is off")
        m.routeChanged(active: true, speaker: true)
        XCTAssertEqual(m.activeCall?.speakerOn, true, "the speaker: on")
        await m.hangUp()
        _ = d
    }

    func testACallsAudioSessionPlaysAndRecordsAVideoCallOnTheSpeaker() {
        XCTAssertEqual(CallAudio.mode(video: true), .videoChat)
        XCTAssertEqual(CallAudio.mode(video: false), .voiceChat)
        XCTAssertTrue(CallAudio.options(video: true).contains(.defaultToSpeaker))
        XCTAssertFalse(CallAudio.options(video: false).contains(.defaultToSpeaker))
        for video in [true, false] {
            XCTAssertTrue(CallAudio.options(video: video).isSuperset(of: [.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]))
        }
    }

    func testTheContactsStateAndThisSidesAreToldInsideTheCall() async {
        let (m, d, e) = model()
        await m.startCall(emilyLink, video: false)
        m.onCallSignal(CallSignalEvent(call: callId, answerSdp: answerSdp))
        await flush()
        e.peer.path(.connected)
        await flush()
        XCTAssertEqual(e.peer.states.last, CallSideState(mic: true, camera: true, quality: nil, paused: false))
        await m.toggleMute()
        await flush()
        XCTAssertEqual(e.peer.states.last?.mic, false)
        e.peer.handlers.remoteState(CallSideState(mic: false, camera: true, quality: 3))
        XCTAssertEqual(m.activeCall?.remote?.mic, false)
        XCTAssertEqual(m.activeCall?.remote?.quality, 3)
        m.onCallEvent(CallInfo(call: callId, linkId: emilyLink, outgoing: true, phase: CallPhase.answered,
                               sasEmoji: ["🐬", "🌵", "🎈", "🦊"]))
        XCTAssertEqual(m.activeCall?.emoji.count, 4)
        m.onCallEvent(CallInfo(call: callId, linkId: emilyLink, outgoing: true, phase: CallPhase.answered,
                               sasEmoji: ["a", "b"]))
        XCTAssertEqual(m.activeCall?.emoji.count, 4, "not exactly 4: kept as it was")
        _ = d
    }
}

final class CallPartsTests: XCTestCase {
    func testAContactsStateMessageIsParsedStrictly() {
        XCTAssertEqual(CallSideState.parse(#"{"mic":false,"cam":true,"q":3}"#),
                       CallSideState(mic: false, camera: true, quality: 3))
        XCTAssertEqual(CallSideState.parse(#"{"paused":true,"x":1}"#), CallSideState(paused: true))
        XCTAssertNil(CallSideState.parse(#"{"mic":"no"}"#))
        XCTAssertNil(CallSideState.parse(#"{"q":5}"#))
        XCTAssertNil(CallSideState.parse(#"{"q":true}"#))
        XCTAssertNil(CallSideState.parse("[1]"))
        XCTAssertNil(CallSideState.parse("not json"))
        XCTAssertNil(CallSideState.parse("{\"mic\":true,\"pad\":\"" + String(repeating: "x", count: 300) + "\"}"))
        // What this side writes, the Flutter app reads (and the other way round)
        let s = CallSideState(mic: false, camera: true, quality: 2, paused: true)
        XCTAssertEqual(CallSideState.parse(s.encode()), s)
        XCTAssertEqual(CallSideState(mic: true, camera: false).encode(), #"{"mic":true,"cam":false}"#)
    }

    func testTheBarsAudioDecidesAPoorPictureLowersToTheMiddleAtMostNothingArrivingIsTheWorst() {
        XCTAssertEqual(callQualityBars(audioReceived: 0, audioLost: 0), 1)
        XCTAssertEqual(callQualityBars(audioReceived: 100, audioLost: 0, rttMs: 40, jitterMs: 5), 4)
        XCTAssertEqual(callQualityBars(audioReceived: 98, audioLost: 2), 3)
        XCTAssertEqual(callQualityBars(audioReceived: 95, audioLost: 5), 2)
        XCTAssertEqual(callQualityBars(audioReceived: 90, audioLost: 10), 1)
        XCTAssertEqual(callQualityBars(audioReceived: 100, audioLost: 0, rttMs: 700), 1)
        XCTAssertEqual(callQualityBars(audioReceived: 100, audioLost: 0, expectVideo: true), 2,
                       "no picture arriving lowers to the middle, never alone to the bottom")
        XCTAssertEqual(callQualityBars(audioReceived: 100, audioLost: 0, expectVideo: true, videoReceived: 100,
                                       frameHeight: 720, fps: 30), 4)
        var meter = CallQualityMeter()
        XCTAssertEqual(meter.add(CallStatsCounters(audioReceived: 100), expectVideo: false), 4)
        XCTAssertEqual(meter.add(CallStatsCounters(audioReceived: 150, audioLost: 10), expectVideo: false), 1,
                       "the interval since the last counters decides")
    }

    func testTheReportSaysKindsNotAddresses() {
        XCTAssertEqual(candidateKind("candidate:1 1 udp 2122260223 192.168.1.20 54400 typ host"), "host/udp")
        XCTAssertEqual(candidateKind("candidate:9 1 TCP 1 203.0.113.7 443 typ relay"), "relay/tcp")
        XCTAssertEqual(candidateKind("garbage"), "other/other")
        XCTAssertEqual(relayKind("turns:relay.example.net:443?transport=tcp"), "turns/tcp")
        XCTAssertEqual(relayKind("turn:relay.example.net:3478"), "turn/udp")
        XCTAssertEqual(safeDeviceFacts(["os": "iOS 26.2", "device": "iPhone18,1", "network": "wifi", "build": "7",
                                        "name": "Anna's iPhone"]),
                       ["os": "iOS 26.2", "device": "iPhone18,1", "network": "wifi", "build": "7"])
        XCTAssertEqual(safeDeviceFacts(["os": "iOS 26.2 (Anna)", "network": "10.0.0.1"]), [:])
    }

    func testTheSdpAsksForFecDtxAndTheVideoStart() {
        let sdp = ["v=0", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=rtpmap:111 opus/48000/2", "a=fmtp:111 minptime=10",
                   "m=video 9 UDP/TLS/RTP/SAVPF 96 97", "a=rtpmap:96 H264/90000",
                   "a=fmtp:96 profile-level-id=640c1f;packetization-mode=1", "a=rtpmap:97 rtx/90000",
                   "a=fmtp:97 apt=96", "a=fingerprint:sha-256 AB:CD", ""].joined(separator: "\r\n")
        let t = CallSDP.tune(sdp)
        XCTAssertTrue(t.contains("a=fmtp:111 minptime=10;useinbandfec=1;usedtx=1\r\n"))
        XCTAssertTrue(t.contains("a=fmtp:96 profile-level-id=640c1f;packetization-mode=1;x-google-start-bitrate=1000\r\n"))
        XCTAssertTrue(t.contains("a=fmtp:97 apt=96\r\n"), "RTX is not a video codec")
        XCTAssertTrue(t.contains("a=fingerprint:sha-256 AB:CD"))
        XCTAssertEqual(CallSDP.tune(t), t, "tuning twice changes nothing")
    }

    @MainActor
    func testTheHistoryMergesAndKeepsTheFlutterAppsFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = CallLog.file(in: dir)
        let log = CallLog(file: file)
        log.record(CallLogEntry(id: "a", linkId: "0b", outgoing: false, video: false, atMs: 10, answered: false,
                                reason: "no_answer"))
        log.record(CallLogEntry(id: "b", linkId: "17", outgoing: true, video: true, atMs: 20, answered: true,
                                durationMs: 5000))
        log.record(CallLogEntry(id: "a", linkId: "0b", outgoing: false, video: false, atMs: 10, answered: true))
        XCTAssertEqual(log.entries.map(\.id), ["b", "a"], "newest first")
        XCTAssertEqual(log.entries[1].answered, true, "answered once stays answered")
        XCTAssertEqual(log.entries[1].reason, "no_answer", "the first reason stays")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
        XCTAssertEqual(json?.first?["link_id"] as? String, "17")
        XCTAssertEqual(json?.first?["at_ms"] as? Int, 20)
        XCTAssertEqual(json?.first?["duration_ms"] as? Int, 5000)
        XCTAssertEqual(file.path.hasSuffix("call-history/call_log.json"), true)
        XCTAssertEqual(CallLog(file: file).entries.count, 2, "read back")
    }

    func testEveryCallIsALineInTheChat() {
        func e(_ out: Bool, _ video: Bool, _ answered: Bool, _ reason: String?, _ ms: Int64? = nil) -> String {
            CallLogEntry(id: "x", linkId: "0b", outgoing: out, video: video, atMs: 1, answered: answered, reason: reason,
                         durationMs: ms).lineText
        }
        // tr() shows the key while no catalog is in the bundle, the arguments filled in where the key has them
        XCTAssertEqual(e(true, false, true, "ended", 754_000), tr("callLineVoice", ["duration": tr("callDurationMin", ["n": 12])]))
        XCTAssertEqual(e(false, true, true, "ended", 42_000), tr("callLineVideo", ["duration": tr("callDurationSec", ["n": 42])]))
        XCTAssertEqual(e(false, false, false, "no_answer"), tr("callLineMissed"))
        XCTAssertEqual(e(false, true, false, "no_answer"), tr("callLineMissedVideo"))
        XCTAssertEqual(e(false, false, false, "declined"), tr("callLineDeclined"))
        XCTAssertEqual(e(true, false, false, "no_answer"), tr("callEndNoAnswer"))
        XCTAssertEqual(e(true, false, false, "canceled"), tr("callLineCanceled"))
        XCTAssertEqual(e(true, false, false, "no_relay"), tr("callEndFailed"))
    }

    func testTheCallsShapesDecodeAsTheCoreSendsThem() throws {
        let j = #"{"type":"call","call":"00112233445566778899aabbccddeeff","contact":"bob","link_id":"ab","direction":"incoming","media":"video","phase":"incoming","relay_only":false,"started_ms":1,"offer_sdp":"v=0","can_record":true,"sas_emoji":["a","b","c","d"]}"#
        let i = try JSONDecoder.core.decode(CallInfo.self, from: Data(j.utf8))
        XCTAssertEqual(i.outgoing, false)
        XCTAssertEqual(i.video, true)
        XCTAssertEqual(i.offerSdp, "v=0")
        XCTAssertEqual(i.canRecord, true)
        XCTAssertEqual(i.sasEmoji.count, 4)
        let s = #"{"kind":"call_signal","call":"00","contact":"bob","signal":{"ice":{"candidates":[{"candidate":"candidate:1 1 udp 1 203.0.113.7 3478 typ host","mid":"0","index":0}],"end":true}}}"#
        let e = try JSONDecoder.core.decode(CallSignalEvent.self, from: Data(s.utf8))
        XCTAssertEqual(e.candidates.first?.index, 0)
        XCTAssertTrue(e.candidatesEnd)
        XCTAssertFalse("\(e.candidates)".contains("203.0.113.7"), "candidates print no address")
        let r = #"{"kind":"call_signal","call":"00","contact":"bob","signal":{"renegotiate":{"kind":"offer","sdp":"v=0"}}}"#
        let re = try JSONDecoder.core.decode(CallSignalEvent.self, from: Data(r.utf8))
        XCTAssertEqual(re.renegotiateKind, "offer")
        let servers = try JSONDecoder.core.decode(CallServers.self, from: Data(#"{"servers":[],"policy":"weird"}"#.utf8))
        XCTAssertTrue(servers.relayOnly, "anything unknown is relay, the safe one")
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Calls over the fake core (`-core fake`: previews, screenshots, UI tests): a WebRTC stand-in whose peer makes no
// media and connects a moment after the answer, and the demo history and calls of `Fixtures/call-demo.json` (the
// protocol's shapes: `CallInfo` of an incoming call, the app's own history file). `-calls-demo incoming` rings an
// incoming call, `-calls-demo outgoing` calls Emily and has her answer, `-calls-demo ring` rings a family wake,
// `-calls-demo record` calls Emily, who then asks to record the call (a recorder that writes nothing).

import Foundation

@MainActor
final class FakeCallEngine: CallEngine {
    /// The other side answers an outgoing call after this long (`nil`: never).
    var answerAfter: Duration? = .milliseconds(1500)
    weak var manager: CallManager?

    func open(servers: [IceServer], relayOnly: Bool, video: Bool) async throws -> CallPeer {
        FakeCallPeer(engine: self)
    }
}

@MainActor
final class FakeCallPeer: CallPeerRestart, CallPeerVideo, CallInBand {
    var handlers = CallPeerHandlers()
    private weak var engine: FakeCallEngine?
    private(set) var closed = false
    private(set) var muted = false
    private(set) var speaker = false
    private(set) var sentStates: [CallSideState] = []

    init(engine: FakeCallEngine?) { self.engine = engine }

    private func connectSoon() {
        callTimer(.milliseconds(500)) { [weak self] in
            guard let self, !self.closed else { return }
            self.handlers.path(.connecting)
            self.handlers.path(.connected)
            self.handlers.remoteState(CallSideState(mic: true, camera: true, quality: 4))
        }
    }

    func offer() async throws -> String {
        if let e = engine, let after = e.answerAfter, let m = e.manager {
            callTimer(after) { [weak self, weak m] in
                guard let self, !self.closed, let m, let id = m.activeCall?.id else { return }
                m.onCallSignal(CallSignalEvent(call: id, answerSdp: "v=0\r\n"))
            }
        }
        return "v=0\r\n"
    }

    func answer(_ offerSdp: String) async throws -> String {
        connectSoon()
        return "v=0\r\n"
    }

    func accept(_ answerSdp: String) async throws { connectSoon() }
    func addCandidate(_ c: CallCandidate) async throws {}
    func setMuted(_ muted: Bool) async { self.muted = muted }
    func setCamera(_ on: Bool) async {}
    func flipCamera() async -> Bool? { nil }
    func setSpeaker(_ on: Bool) async { speaker = on }
    func close() async { closed = true }
    func restartOffer() async throws -> String { "v=0\r\n" }
    func addCamera() async -> Bool { false }
    func dropCamera() async {}
    func renegotiateOffer() async throws -> String { "v=0\r\n" }
    func rollback() async throws {}
    func sendState(_ s: CallSideState) async { sentStates.append(s) }
    private var received = 0

    /// A clean line: 100 packets more each time, none lost.
    func statsCounters() async -> CallStatsCounters? {
        received += 100
        return CallStatsCounters(rttMs: 40, audioReceived: received, audioLost: 0, audioJitterMs: 5)
    }
}

/// `Fixtures/call-demo.json`.
struct CallDemo {
    var names: [String: String]
    var log: [CallLogEntry]
    var incoming: CallInfo
    var ring: RingInfo

    /// The history keeps its own file's keys; the call and the ring are in the protocol's shapes.
    private struct File: Decodable {
        var names: [String: String]
        var log: [CallLogEntry]
        var incoming: CoreValue
        var ring: CoreValue
    }

    static func load(_ bundle: Bundle = .main) -> CallDemo? {
        guard let url = bundle.url(forResource: "call-demo", withExtension: "json", subdirectory: "Fixtures"),
              let data = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(File.self, from: data),
              let incoming = try? JSONDecoder.core.decode(CallInfo.self, from: JSONEncoder().encode(f.incoming)),
              let ring = try? JSONDecoder.core.decode(RingInfo.self, from: JSONEncoder().encode(f.ring)) else { return nil }
        return CallDemo(names: f.names, log: f.log, incoming: incoming, ring: ring)
    }
}

extension CallManager {
    /// The calls of the fake core: the stand-in engine, the demo history and names, and what `-calls-demo` asks for.
    func startDemo(core: any CoreCalling, arguments: [String] = ProcessInfo.processInfo.arguments) {
        let engine = FakeCallEngine()
        engine.manager = self
        configure(core: core, engine: engine, system: nil, pip: nil, groupEngine: nil, groupKeys: nil)
        endLinger = .seconds(4)
        guard let demo = CallDemo.load() else { return }
        names.merge(demo.names) { a, _ in a }
        rings.nameOf = { [weak self] in self?.names[$0] }
        for e in demo.log.reversed() where !log.entries.contains(where: { $0.id == e.id }) { log.record(e) }
        guard let i = arguments.firstIndex(of: "-calls-demo"), i + 1 < arguments.count else { return }
        switch arguments[i + 1] {
        case "incoming":
            var info = demo.incoming
            info.startedMs = Int64(Date().timeIntervalSince1970 * 1000)
            callTimer(.milliseconds(800)) { [weak self] in self?.onCallEvent(info) }
        case "outgoing":
            callTimer(.milliseconds(800)) { [weak self] in
                Task { await self?.start(contactID: demo.incoming.linkId, video: false) }
            }
        case "record":
            let fake = FakeCallRecorder()
            recordings.recorder = fake
            callTimer(.milliseconds(800)) { [weak self] in
                Task { await self?.start(contactID: demo.incoming.linkId, video: false) }
            }
            Task { [weak self] in await self?.demoRecording() }
        case "ring":
            var r = demo.ring
            r.receivedMs = UInt64(Date().timeIntervalSince1970 * 1000)
            callTimer(.milliseconds(800)) { [weak self] in self?.rings.onRing(r) }
        default: break
        }
    }
}

extension CallManager {
    /// `-calls-demo record`: once the call runs, Emily asks to record it; after this side's yes the daemon's
    /// `recording` follows (a folder of the demo's own), as the real core says it once everyone agreed.
    private func demoRecording() async {
        let link = "0b3f9a1c5d7e2f4a6b8c0d1e2f3a4b5c"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recording-demo").path
        var asked = false
        for _ in 0..<400 {
            try? await Task.sleep(for: .milliseconds(250))
            guard let c = activeCall, let id = c.id, !c.over, c.stage == .connected else { continue }
            let now = UInt64(Date().timeIntervalSince1970 * 1000)
            if !asked {
                asked = true
                try? await Task.sleep(for: .seconds(1))
                onRecording(RecordingInfo(call: id, contact: c.contact, linkId: link, byMe: false, kinds: ["audio"],
                                          phase: "asking", askedMs: now, untilMs: now + 60_000))
            } else if let r = recordings.byCall[id], r.phase == "asking", r.answered == true {
                try? await Task.sleep(for: .milliseconds(600))
                onRecording(RecordingInfo(call: id, contact: c.contact, linkId: link, byMe: false, kinds: ["audio"],
                                          phase: "recording", answered: true, askedMs: r.askedMs, startedMs: now,
                                          dir: dir, clockInMs: 42))
                return
            }
        }
    }
}

/// A recorder that writes nothing (the fake core's demo and tests): what it was asked to do, in order.
@MainActor
final class FakeCallRecorder: CallRecorder {
    var free: Int64? = 64 * 1000 * 1000 * 1000
    var failStart = false
    private(set) var log: [String] = []
    var screenCaptured = false
    var onScreen: ((Bool) -> Void)?
    var onFailed: (() -> Void)?

    func freeBytes() -> Int64? { free }

    func start(dir: String, video: Bool) throws {
        if failStart { throw RecorderError(what: "no camera") }
        log.append("start \(video ? "video" : "audio")")
    }

    func stop(clockInMs: Int64?) async { log.append("stop \(clockInMs.map(String.init) ?? "-")") }

    func compose(dir: String, left: String, right: String, deltaMs: Double) async throws -> String {
        log.append("compose")
        return (dir as NSString).appendingPathComponent("call.m4a")
    }

    func pcm(_ path: String, rate: Int, seconds: Int) async -> [Float]? { nil }
    func share(_ paths: [String]) { log.append("share \(paths.count)") }
}

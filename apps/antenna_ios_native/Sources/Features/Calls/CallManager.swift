// SPDX-License-Identifier: AGPL-3.0-only
// 1:1 voice and video calls (CONTROL §35, PROTOCOL §26, D-157; experimental), ported line for line from the Flutter
// app's state (lib/state/calls.dart) so a native iPhone and a Flutter phone or computer behave the same on the wire.
// The daemon carries the signalling and enforces the rules (levels 1–2 relay only, who may ring, one call per
// contact); this side runs WebRTC through a `CallEngine`, the offer and answer, trickle ICE in small batches, ICE
// restarts after a dropped path, a camera added mid-call, each side's state inside the call, the bars, the ringback,
// the screen at the ear, CallKit and Picture in Picture, and what the call screen shows. The SDP and the candidates
// carry device addresses: they go to the core and WebRTC only, never to a log.
//
// Entry points: `CallManager.shared.start(contactID:video:)` (the chat header's buttons) and `startGroup(groupID:)`.

import AVFoundation
import Foundation
import Observation

/// Where a call stands for the screen. Stages only move forward (an event that arrives late does not take the screen
/// back), except `reconnecting` ↔ `connected`.
enum CallStage: Int, Comparable, Sendable {
    /// Asking for the relays and the microphone (and camera), before the offer leaves.
    case preparing
    /// The offer is out; the contact's device has not said it rings (levels 1–2 never say).
    case calling
    /// The contact's device rings.
    case ringing
    /// A call to this device rings.
    case incoming
    /// Answered; the media path is being set up.
    case connecting
    /// Audio (and video) flows.
    case connected
    /// The path dropped mid-call: the caller restarts ICE, the call goes on for up to `reconnectLimit`.
    case reconnecting
    /// Over: `endReason` says how.
    case ended

    static func < (a: CallStage, b: CallStage) -> Bool { a.rawValue < b.rawValue }
}

/// A one-shot timer on the main actor: cancelled with its task.
@MainActor
@discardableResult
func callTimer(_ d: Duration, _ f: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task { @MainActor in
        try? await Task.sleep(for: d)
        if !Task.isCancelled { f() }
    }
}

/// The call on this device: at most one at a time in the app.
@MainActor
@Observable
final class ActiveCall {
    let startedAt: Date
    let linkId: String
    let contact: String
    let outgoing: Bool
    /// A video call: from the start, or since either side turned its camera on (CALLS.md §2.13).
    var video: Bool
    var stage: CallStage
    /// The call's id (32 hex), known once the daemon took the offer.
    var id: String?
    var offerSdp: String?
    /// `ended`, `declined`, `busy`, `no_answer`, `canceled`, `failed`, or the app's own `media_denied`, `unsupported`,
    /// `no_relay`, `error`.
    var endReason: String?
    var connectedAt: Date?
    var muted = false
    var cameraOn: Bool
    /// This side's camera is part of the call.
    var hasCamera: Bool
    var speakerOn: Bool
    var frontCamera = true
    /// The camera is being switched: the own picture is covered until the new camera runs.
    var flipping = false
    /// This side's camera stopped because the app is in the background (the contact sees "paused").
    var paused = false
    /// The system's call screen rings this incoming call: the app's own ring screen stays hidden.
    var systemRings = false
    /// The contact's app could not switch the call to video: a short note, then gone.
    var videoRefused = false
    var relayOnly = false
    /// What the contact's side last said inside the call; `nil`: nothing yet (an older app).
    var remote: CallSideState?
    /// The call's 4 emoji (PROTOCOL §26.10), once answered.
    var emoji: [String] = []
    /// How well this side receives the contact, 1–4 bars.
    var bars: Int?
    /// The contact may be asked to record this call (CONTROL §43).
    var canRecord = false
    /// The contact's device says its screen is being captured.
    var contactCapturesScreen = false
    /// The call's recording, as the daemon last said (CONTROL §43).
    var recording: RecordingInfo?
    var peer: CallPeer?
    /// The contact's picture has arrived.
    var remoteVideo = false

    let trace = CallTrace()
    let createdAt = Date()
    @ObservationIgnored var cameraUsed: Bool
    @ObservationIgnored var offerPending = false
    @ObservationIgnored var videoWait: Task<Void, Never>?
    @ObservationIgnored var refusedNote: Task<Void, Never>?
    @ObservationIgnored var pip = false
    @ObservationIgnored var told: CallSideState?
    @ObservationIgnored var meter = CallQualityMeter()
    @ObservationIgnored var measuring: Task<Void, Never>?
    @ObservationIgnored var ringbackOn = false
    @ObservationIgnored var screenState: (Bool, Bool) = (false, false)
    @ObservationIgnored var outQueue: [CallCandidate] = []
    @ObservationIgnored var outEnd = false
    @ObservationIgnored var flushing = false
    /// The daemon took the offer (`call_start` returned): only then may candidates leave.
    @ObservationIgnored var offerTaken = false
    @ObservationIgnored var inEarly: [CallCandidate] = []
    @ObservationIgnored var clear: Task<Void, Never>?
    @ObservationIgnored var restartTimer: Task<Void, Never>?
    @ObservationIgnored var giveUp: Task<Void, Never>?
    @ObservationIgnored var restarting = false
    @ObservationIgnored var restartUnanswered = false
    @ObservationIgnored var snapTimer: Task<Void, Never>?
    /// A renegotiation step is on its way: new candidates wait, so none overtakes its offer or answer.
    @ObservationIgnored var holdOut = false

    init(linkId: String, contact: String, outgoing: Bool, video: Bool, stage: CallStage, id: String? = nil,
         offerSdp: String? = nil, startedAt: Date = Date()) {
        self.linkId = linkId
        self.contact = contact
        self.outgoing = outgoing
        self.video = video
        self.stage = stage
        self.id = id
        self.offerSdp = offerSdp
        self.startedAt = startedAt
        cameraOn = video
        speakerOn = video
        hasCamera = video
        cameraUsed = video
    }

    var over: Bool { stage == .ended }
    var offerReached: Bool { trace.offerReached ?? false }

    /// Ended in a way that is a fault, not a person's choice or an unanswered ring.
    var endedBadly: Bool { over && ["failed", "error", "no_relay"].contains(endReason ?? "") }

    /// Its screen stays with Send call report until closed.
    var reportable: Bool {
        over && (["failed", "error", "no_relay"].contains(endReason ?? "") || (outgoing && endReason == "no_answer"))
    }

    /// Connected and ended normally: its screen stays a while with a small Call report button.
    var hasQualityReport: Bool { over && !reportable && connectedAt != nil }

    func stopTimers() {
        snapTimer?.cancel()
        snapTimer = nil
        videoWait?.cancel()
        refusedNote?.cancel()
        stopReconnect()
    }

    func stopReconnect() {
        restartTimer?.cancel()
        restartTimer = nil
        giveUp?.cancel()
        giveUp = nil
    }
}

@MainActor
@Observable
final class CallManager {
    /// The one the app's screens use; the app's start sets its core, engine and system (`configure`).
    static let shared = CallManager(core: FakeCore(), log: CallLog(file: CallManager.historyFile()))

    /// The history's file in the app's data folder; none over the fake core (`-core fake`), so tests start empty.
    static func historyFile() -> URL? {
        if ProcessInfo.processInfo.arguments.contains("fake") { return nil }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return CallLog.file(in: support.appendingPathComponent("Antenna", isDirectory: true))
    }

    @ObservationIgnored var core: any CoreCalling
    /// The platform's WebRTC; `nil`: no calls here (the call buttons are hidden).
    @ObservationIgnored var engine: CallEngine?
    @ObservationIgnored private(set) var system: CallSystem?
    @ObservationIgnored private(set) var pip: CallPip?

    let log: CallLog
    /// The call on this device, if any; an ended one stays a few seconds for its last screen.
    var activeCall: ActiveCall?
    /// Contact names by link ID, for the history and the screens (the contacts area fills it; `call` events too).
    var names: [String: String] = [:]
    let group: GroupCallManager
    let rings: RingManager
    /// Recording with everyone's consent (CallRecordings.swift).
    let recordings = CallRecordings()
    /// The contacts' names and pictures (the contacts area's book), for the call screens and the history.
    let book = ContactsBook()

    /// The call needs the node now (an answer): the phone opens it again if it was parked meanwhile.
    @ObservationIgnored var callNeedsCore: () async -> Void = {}
    /// The call is over: the phone may park its node now if it went to the background meanwhile.
    @ObservationIgnored var callOver: () -> Void = {}
    /// Every call that ends badly, with its report (Support forwards it; `nil`: nothing is forwarded).
    @ObservationIgnored var onCallEndedBadly: ((String) -> Void)?
    /// "Now" for the history.
    @ObservationIgnored var now: () -> Date = Date.init
    /// A relay this build carries: `id|url,url|secret` (`ANTENNA_CALL_RELAY` in Info.plist), empty elsewhere.
    @ObservationIgnored var builtInCallRelay: String =
        Bundle.main.object(forInfoDictionaryKey: "AntennaCallRelay") as? String ?? ""
    @ObservationIgnored var appVersion: String =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    // Timings (the Flutter app's; tests shorten them).
    @ObservationIgnored var endLinger: Duration = .seconds(2)
    @ObservationIgnored var reportLinger: Duration = .seconds(15)
    @ObservationIgnored var featureWait: Duration = .seconds(15)
    @ObservationIgnored var featureRetry: Duration = .seconds(1)
    @ObservationIgnored var reconnectLimit: Duration = .seconds(30)
    @ObservationIgnored var restartDelay: Duration = .seconds(2)
    @ObservationIgnored var restartEvery: Duration = .seconds(8)
    @ObservationIgnored var restartAfterAnswer: Duration = .seconds(3)
    @ObservationIgnored var videoWait: Duration = .seconds(8)
    @ObservationIgnored var qualityEvery: Duration = .seconds(2)
    @ObservationIgnored var candidateBatchWait: Duration = .milliseconds(50)

    /// The live test (`-live-call-stats`): each measurement and each stage change go to the log as `antenna live:` lines.
    @ObservationIgnored var logStats = false
    /// The live test (`-live-call-muted`): every call starts with the microphone off, so nothing of the room is sent.
    @ObservationIgnored var startMuted = false
    @ObservationIgnored private var listening: Task<Void, Never>?
    /// The chat header's call buttons (CallsApp.swift).
    @ObservationIgnored var chatObserver: NSObjectProtocol?
    @ObservationIgnored private var localCalls = 0

    init(core: any CoreCalling, engine: CallEngine? = nil, log: CallLog) {
        self.core = core
        self.engine = engine
        self.log = log
        group = GroupCallManager(core: core)
        rings = RingManager(core: core)
        rings.startCall = { [weak self] link in await self?.start(contactID: link, video: false) }
    }

    /// Sets the app's core, WebRTC, CallKit and Picture in Picture, and starts following the core's events.
    func configure(core: any CoreCalling, engine: CallEngine?, system: CallSystem?, pip: CallPip?,
                   groupEngine: GroupCallEngine?, groupKeys: GroupCallKeySource?) {
        self.core = core
        self.engine = engine
        group.core = core
        group.engine = groupEngine
        group.keySource = groupKeys
        rings.core = core
        if let system { attachSystem(system) }
        if let pip { attachPip(pip) }
        listen()
    }

    var available: Bool { engine != nil }

    /// A call holds the node open (the phone does not park it while one runs).
    var holdsNode: Bool { (activeCall.map { !$0.over } ?? false) || group.inCall }

    func name(_ linkId: String, fallback: String = "") -> String {
        if let c = book.contact(linkId), let n = c.shownName { return n }
        return names[linkId] ?? (fallback.isEmpty ? linkId.prefix(8).description : fallback)
    }

    /// Follows the core's events: `call`, `call_signal`, `recording`, `group`, `ring`.
    func listen() {
        listening?.cancel()
        let stream = core.events()
        listening = Task { @MainActor [weak self] in
            for await line in stream {
                guard let self else { return }
                switch line.kind {
                case "call": if let i = try? line.decode(CallInfo.self) { self.onCallEvent(i) }
                case "call_signal": if let e = try? line.decode(CallSignalEvent.self) { self.onCallSignal(e) }
                case "recording": if let r = try? line.decode(RecordingInfo.self) { self.onRecording(r) }
                case "group": if let g = try? line.decode(GroupEvent.self) { self.group.onEvent(g) }
                case "ring": if let r = try? line.decode(RingEvent.self) { self.rings.onRing(r.ring) }
                default: break
                }
            }
        }
    }

    // MARK: entry points

    /// Calls a contact (the chat header's phone and camera buttons, the history's rows).
    func start(contactID: String, video: Bool) async {
        await startCall(contactID, video: video)
    }

    /// Starts a call of a group (D-210).
    func startGroup(groupID: String, video: Bool = false) async {
        await group.start(groupID, video: video)
    }

    // MARK: the system's screen and Picture in Picture

    func attachSystem(_ s: CallSystem) {
        system = s
        if s is CallKitSystem { followRoute() }
        s.listen(
            onAnswer: { [weak self] id in
                guard let self, self.activeCall?.id == id else { return }
                Task { await self.acceptNow() }
            },
            onEnd: { [weak self] id in
                guard let self, self.activeCall?.id == id else { return }
                Task { await self.hangUpNow(.system) }
            },
            onMute: { [weak self] id, muted in
                guard let self, let c = self.activeCall, c.id == id, c.muted != muted else { return }
                Task {
                    await self.control { c, p in
                        c.muted = muted
                        await p.setMuted(muted)
                    }
                }
            },
            onReset: { [weak self] in
                guard let self else { return }
                Task { await self.hangUpNow(.system) }
            })
    }

    func attachPip(_ p: CallPip) {
        pip = p
        p.listen { [weak self] paused in
            guard let self, let c = self.activeCall, !c.over, c.video, c.paused != paused else { return }
            c.paused = paused
            self.tellState(c)
        }
    }

    /// After an unlock or a resume: the build's relay, and a call that rings while the app was away from its events.
    func refresh() async {
        guard engine != nil else { return }
        await ensureBuiltInRelay()
        if let list = try? await core.calls() {
            for info in list where !info.outgoing && info.phase == CallPhase.incoming { onCallEvent(info) }
        }
        await group.refreshSfu()
        await refreshRecordings()
    }

    /// A call that rings while the app was away from its events (a VoIP push, a calls-only session): the list alone,
    /// with nothing that waits for the owner's gate.
    func refreshRinging() async {
        guard engine != nil, let list = try? await core.calls() else { return }
        for info in list where !info.outgoing && info.phase == CallPhase.incoming { onCallEvent(info) }
    }

    /// The build's relay is in the node (added, or found there).
    @ObservationIgnored private var relayEnsured = false

    private func ensureBuiltInRelay() async {
        let parts = builtInCallRelay.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !relayEnsured else { return }
        let urls = parts[1].split(separator: ",").map(String.init).filter { !$0.isEmpty }
        do {
            let have = try await core.relayGrants()
            if have.own.contains(where: { $0.id == parts[0] && $0.urls == urls }) {
                relayEnsured = true
                return
            }
            try await core.relayGrantAdd(id: parts[0], urls: urls, secret: parts[2])
            relayEnsured = true
        } catch {
            NSLog("antenna calls: the built-in relay was not added")
        }
    }

    // MARK: calling out

    func startCall(_ linkId: String, video: Bool) async {
        guard let engine, activeCall.map({ $0.over }) ?? true else { return }
        let c = ActiveCall(linkId: linkId, contact: name(linkId), outgoing: true, video: video, stage: .preparing,
                           startedAt: now())
        setCall(c)
        // The build's relay, if the node was locked when the app started
        await ensureBuiltInRelay()
        do {
            let servers = try await core.callServers(contact: linkId)
            c.relayOnly = servers.relayOnly
            c.trace.setRelays(servers.servers)
            if servers.relayOnly && servers.servers.isEmpty {
                await end(c, "no_relay")
                return
            }
            let peer = try await open(engine, c, servers)
            if c.over { return }
            let sdp = try await peer.offer()
            if c.over { return }
            let info = try await startRetrying(linkId, video: video, sdp: sdp, isOver: { c.over })
            if c.over {
                await hangupQuietly(info.call, "canceled")
                return
            }
            c.id = info.call
            c.offerTaken = true
            c.trace.offerReached = true
            c.trace.mark("offer_reached")
            if c.stage == .preparing { c.stage = Self.stage(of: info) ?? .calling }
            if let s = system { Task { await s.outgoing(info.call, name: c.contact, video: video) } }
            syncRingback(c)
            Task { await flushCandidates(c) }
        } catch let e as CallMediaDenied {
            _ = e
            await end(c, "media_denied")
        } catch let e as CoreError {
            c.trace.offerReached = false
            c.trace.startError = e.code
            await end(c, e.code == "unknown_command" ? "unsupported" : (e.code == "busy" ? "busy" : "error"))
        } catch {
            NSLog("antenna calls: start failed")
            if c.trace.offerReached == nil { c.trace.offerReached = false }
            await end(c, "error")
        }
    }

    /// `call_start`, asked again for a few seconds while the contact's features have not arrived after pairing.
    private func startRetrying(_ linkId: String, video: Bool, sdp: String, isOver: () -> Bool) async throws -> CallInfo {
        let clock = ContinuousClock()
        let began = clock.now
        while true {
            do {
                return try await core.callStart(contact: linkId, video: video, sdp: sdp)
            } catch let e as CoreError {
                if e.code != "unknown_command" || clock.now - began >= featureWait || isOver() { throw e }
            }
            try? await Task.sleep(for: featureRetry)
        }
    }

    // MARK: answering

    /// Answer the call that rings here (through the system's call screen where there is one).
    func accept() async {
        if let c = activeCall, let id = c.id, let system, c.stage == .incoming {
            if await system.answer(id) { return } // the system calls back onAnswer
        }
        await acceptNow()
    }

    private func acceptNow() async {
        guard let c = activeCall, c.stage == .incoming, let id = c.id, let engine else { return }
        guard let offer = c.offerSdp else {
            await end(c, "error")
            return
        }
        c.stage = .connecting
        c.trace.mark("answer")
        syncScreen(c)
        do {
            await callNeedsCore()
            if c.over { return }
            await ensureBuiltInRelay()
            let servers = try await core.callServers(contact: c.linkId, call: id)
            c.relayOnly = servers.relayOnly
            c.trace.setRelays(servers.servers)
            let peer = try await open(engine, c, servers)
            if c.over { return }
            let sdp = try await peer.answer(offer)
            for e in c.inEarly { try? await peer.addCandidate(e) }
            c.inEarly.removeAll()
            if c.over { return }
            let info = try await core.callAnswer(call: id, sdp: sdp)
            takeEmoji(c, info)
            Task { await flushCandidates(c) }
        } catch is CallMediaDenied {
            await hangupQuietly(id, "failed")
            await end(c, "media_denied")
        } catch {
            NSLog("antenna calls: answer failed")
            await hangupQuietly(id, "failed")
            await end(c, "error")
        }
    }

    /// Decline the call that rings here.
    func decline() async {
        guard let c = activeCall, c.stage == .incoming, let id = c.id else { return }
        if let s = system { Task { await s.end(id) } }
        await hangupQuietly(id, "declined")
        await end(c, "declined", by: .person)
    }

    /// End the call (or stop calling).
    func hangUp() async {
        if let c = activeCall, let id = c.id, !c.over, let s = system { Task { await s.end(id) } }
        await hangUpNow(.person)
    }

    private func hangUpNow(_ by: CallEndedBy) async {
        guard let c = activeCall, !c.over else { return }
        let reason: String
        switch c.stage {
        case .incoming: reason = "declined"
        case .preparing, .calling, .ringing: reason = "canceled"
        default: reason = "ended"
        }
        // Who ended it is known now: the daemon's `ended` event may come back before the hangup's reply
        if c.trace.endedBy == nil { c.trace.endedBy = by }
        if let id = c.id { await hangupQuietly(id, reason) }
        await end(c, reason, by: by)
    }

    // MARK: the controls

    func toggleMute() async {
        await control { [weak self] c, p in
            c.muted.toggle()
            await p.setMuted(c.muted)
            if let id = c.id, let s = self?.system { Task { await s.muted(id, c.muted) } }
        }
    }

    func toggleCamera() async {
        // A voice call, or one the contact turned into video: the camera joins with one tap
        if let c = activeCall, !c.hasCamera {
            await startVideo(c)
            return
        }
        await control { c, p in
            c.cameraOn.toggle()
            await p.setCamera(c.cameraOn)
        }
    }

    /// The own picture is covered while the camera switches, and mirrored only once the front camera really runs.
    func flipCamera() async {
        await control { c, p in
            if c.flipping { return }
            c.flipping = true
            let front = await p.flipCamera()
            c.frontCamera = front ?? !c.frontCamera
            c.flipping = false
        }
    }

    func toggleSpeaker() async {
        await control { c, p in
            c.speakerOn.toggle()
            await p.setSpeaker(c.speakerOn)
            if CallAudio.active { c.speakerOn = CallAudio.speakerIsOutput }
        }
    }

    @ObservationIgnored private var routeObserver: NSObjectProtocol?

    /// The speaker button shows where the sound really goes: the built-in speaker or not, read from the session's
    /// route whenever it changes (the system activating the call, a headset, the button), once the system has
    /// activated the call's session. Before that the route says nothing of the call and the button shows the wish.
    private func followRoute() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.routeChanged(active: CallAudio.active, speaker: CallAudio.speakerIsOutput)
                if self.logStats {
                    NSLog("antenna live: audio route %@ speaker button %@", CallAudio.describeRoute(),
                          self.activeCall.map { $0.speakerOn ? "on" : "off" } ?? "-")
                }
            }
        }
    }

    func routeChanged(active: Bool, speaker: Bool) {
        guard active, let c = activeCall, !c.over else { return }
        guard c.speakerOn != speaker else { return }
        c.speakerOn = speaker
        syncScreen(c)
    }

    private func control(_ op: (ActiveCall, CallPeer) async -> Void) async {
        guard let c = activeCall, let p = c.peer, !c.over else { return }
        await op(c, p)
        syncScreen(c)
        tellState(c)
    }

    // MARK: events

    func onCallEvent(_ info: CallInfo) {
        if !info.contact.isEmpty, !info.linkId.isEmpty, names[info.linkId] == nil { names[info.linkId] = info.contact }
        let c = activeCall
        if let c, !c.over, c.id == nil, c.outgoing, info.outgoing, info.linkId == c.linkId {
            c.id = info.call // the event came before `call_start`'s reply
        }
        if info.phase == CallPhase.ended, !info.call.isEmpty, c == nil || c?.id != info.call {
            // A call that ended without a screen here (it rang while another ran, or before the app saw it)
            log.record(CallLogEntry(id: info.call, linkId: info.linkId, outgoing: info.outgoing, video: info.video,
                                    atMs: info.startedMs > 0 ? info.startedMs : Int64(now().timeIntervalSince1970 * 1000),
                                    answered: info.answeredMs != nil, reason: info.reason))
        }
        if let c, c.id == info.call {
            c.canRecord = info.canRecord
            c.contactCapturesScreen = info.contactScreenCaptured
            takeEmoji(c, info)
            if info.phase == CallPhase.ended {
                if let a = info.answeredMs, c.connectedAt == nil {
                    c.connectedAt = Date(timeIntervalSince1970: Double(a) / 1000)
                }
                Task { await end(c, info.reason ?? "ended", by: .daemon) }
                return
            }
            if info.phase == CallPhase.ringing { c.trace.mark("ringing") }
            if let s = Self.stage(of: info), s > c.stage {
                c.stage = s
                syncRingback(c)
            }
            return
        }
        guard !info.outgoing, info.phase == CallPhase.incoming else { return }
        guard engine != nil else { return } // no calls here: the daemon's ring times out as no_answer
        if let c, !c.over {
            Task { await hangupQuietly(info.call, "busy") }
            return
        }
        let call = ActiveCall(linkId: info.linkId, contact: name(info.linkId, fallback: info.contact), outgoing: false,
                              video: info.video, stage: .incoming, id: info.call, offerSdp: info.offerSdp,
                              startedAt: info.startedMs > 0 ? Date(timeIntervalSince1970: Double(info.startedMs) / 1000) : now())
        call.relayOnly = info.relayOnly
        call.systemRings = system != nil
        setCall(call)
        if let system {
            // The system rings (also over the lock screen); refused (Do Not Disturb), the app's own screen rings.
            Task {
                let ok = await system.incoming(info.call, name: call.contact, video: info.video)
                if !ok, !call.over, call.systemRings { call.systemRings = false }
            }
        }
    }

    /// A `call_signal` event: the answer, the contact's candidates, an ICE restart's offer or answer.
    func onCallSignal(_ e: CallSignalEvent) {
        guard let c = activeCall, !c.over, c.id == e.call else { return }
        let peer = c.peer
        if let re = e.renegotiateSdp, let peer {
            if e.renegotiateKind == "offer" && c.offerPending {
                // Both sides offered at once: the caller's offer wins; the callee drops its own and answers
                if !c.outgoing { Task { await answerOverOwnOffer(c, peer, re) } }
            } else if e.renegotiateKind == "offer" {
                Task { await answerRestart(c, peer, re) }
            } else if e.renegotiateKind == "answer" && c.offerPending {
                c.offerPending = false
                c.videoWait?.cancel()
                c.trace.mark("video_answered")
                Task { try? await peer.accept(re) }
            } else if e.renegotiateKind == "answer" && c.outgoing {
                c.trace.mark("ice_restart_answered")
                c.restartUnanswered = false
                if c.stage == .reconnecting, c.restartTimer == nil {
                    c.restartTimer = callTimer(restartAfterAnswer) { [weak self] in
                        Task { await self?.restartIce(c) }
                    }
                }
                Task { try? await peer.accept(re) }
            }
        }
        if let answer = e.answerSdp, c.outgoing, let peer {
            c.trace.mark("answer")
            if CallStage.connecting > c.stage { c.stage = .connecting }
            syncRingback(c)
            Task {
                do {
                    try await peer.accept(answer)
                } catch {
                    NSLog("antenna calls: the answer was not taken")
                    await self.hangUp()
                }
            }
        }
        for cand in e.candidates {
            c.trace.countReceived(cand)
            if let peer {
                Task { try? await peer.addCandidate(cand) }
            } else {
                c.inEarly.append(cand)
            }
        }
    }

    /// The session ended: drop the call without signalling.
    func clearCalls() async {
        let c = activeCall
        activeCall = nil
        if let c { await release(c) }
    }

    // MARK: the media path

    private func open(_ engine: CallEngine, _ c: ActiveCall, _ servers: CallServers) async throws -> CallPeer {
        let peer = try await engine.open(servers: servers.servers, relayOnly: servers.relayOnly, video: c.video)
        if c.over {
            await peer.close()
            return peer
        }
        c.peer = peer
        // No camera on this device (a simulator, or one the system took): the call goes on without one
        if c.video, let v = peer as? CallVideoViews, v.localVideoView == nil {
            c.hasCamera = false
            c.cameraOn = false
            c.cameraUsed = false
        }
        if startMuted {
            c.muted = true
            await peer.setMuted(true)
        }
        peer.handlers = CallPeerHandlers(
            candidate: { [weak self, weak c] cand in
                guard let self, let c else { return }
                if let cand {
                    c.outQueue.append(cand)
                    c.trace.countSent(cand)
                } else {
                    c.outEnd = true
                    c.trace.mark("gathered")
                }
                Task { await self.flushCandidates(c) }
            },
            path: { [weak self, weak c] s in
                guard let self, let c else { return }
                self.onPath(c, s)
            },
            remoteVideoStarted: { [weak self, weak c] in
                guard let self, let c else { return }
                self.remoteVideoStarted(c)
            },
            remoteState: { [weak self, weak c] s in
                guard let self, let c, !c.over, self.activeCall === c, s != c.remote else { return }
                c.remote = s
            })
        return peer
    }

    func onPath(_ c: ActiveCall, _ s: CallPathState) {
        guard !c.over, activeCall === c else { return }
        if logStats { NSLog("antenna live: call path %@ (%@)", s.rawValue, c.outgoing ? "outgoing" : "incoming") }
        c.trace.mark("path_\(s.rawValue)")
        switch s {
        case .connected:
            if c.connectedAt == nil, c.outgoing, let id = c.id, let sys = system { Task { await sys.connected(id) } }
            if c.connectedAt == nil { c.connectedAt = Date() }
            c.stage = .connected
            c.snapTimer?.cancel()
            c.snapTimer = callTimer(.seconds(1)) { [weak self] in Task { await self?.snapshotPath(c) } }
            syncRingback(c)
            if c.giveUp != nil { c.trace.mark("reconnected") }
            c.stopReconnect()
            tellState(c)
            startMeasuring(c)
            syncPip(c)
        case .disconnected:
            if c.connectedAt == nil { return } // the first path is still being set up
            Task { await snapshotPath(c) }
            pathLost(c, failed: false)
        case .failed:
            // A path that never worked ends the call; one that dropped mid-call is restarted
            if c.connectedAt == nil || c.id == nil {
                Task {
                    if let id = c.id { await hangupQuietly(id, "failed") }
                    await end(c, "failed", by: .path)
                }
                return
            }
            pathLost(c, failed: true)
        case .connecting, .closed:
            return
        }
    }

    private func snapshotPath(_ c: ActiveCall) async {
        guard !c.over, let p = c.peer as? CallPeerFacts else { return }
        c.trace.keepPath(await p.pathFacts())
    }

    /// "Reconnecting…", an ICE restart from the caller (one side offers, so the two never collide), and an end after
    /// `reconnectLimit` without a path.
    private func pathLost(_ c: ActiveCall, failed: Bool) {
        c.stage = .reconnecting
        c.trace.mark("reconnecting")
        if c.giveUp == nil {
            Task { await readServersAgain() }
            c.giveUp = callTimer(reconnectLimit) { [weak self] in self?.reconnectGaveUp(c) }
        }
        if !c.outgoing { return } // the callee answers the caller's restart
        if failed {
            Task { await restartIce(c) }
        } else if c.restartTimer == nil {
            c.restartTimer = callTimer(restartDelay) { [weak self] in Task { await self?.restartIce(c) } }
        }
    }

    /// The restart's offer and answer travel through the mailboxes (D-201): read them at once on fresh connections.
    private func readServersAgain() async {
        try? await core.mailboxFetch(timeoutMs: 8000)
    }

    func restartIce(_ c: ActiveCall) async {
        c.restartTimer?.cancel()
        c.restartTimer = nil
        guard !c.over, activeCall === c, c.stage == .reconnecting, !c.restarting, !c.restartUnanswered,
              let p = c.peer as? CallPeerRestart, let id = c.id else { return }
        c.restarting = true
        c.restartUnanswered = true
        c.holdOut = true
        var sent = false
        c.trace.mark("ice_restart")
        c.trace.iceRestarts += 1
        do {
            let sdp = try await p.restartOffer()
            if !c.over {
                try await core.callRenegotiate(call: id, kind: "offer", sdp: sdp)
                sent = true
            }
        } catch {
            NSLog("antenna calls: ICE restart not sent")
        }
        c.restarting = false
        c.holdOut = false
        if !sent { c.restartUnanswered = false }
        if !c.over, activeCall === c {
            Task { await flushCandidates(c) }
            if !sent, c.stage == .reconnecting, c.restartTimer == nil {
                c.restartTimer = callTimer(restartEvery) { [weak self] in Task { await self?.restartIce(c) } }
            }
        }
    }

    /// The callee's side of an ICE restart or a renegotiation: the new offer answered over the call's signalling.
    private func answerRestart(_ c: ActiveCall, _ peer: CallPeer, _ offer: String) async {
        c.holdOut = true
        c.trace.mark("ice_restart_offered")
        do {
            let sdp = try await peer.answer(offer)
            if !c.over, let id = c.id { try await core.callRenegotiate(call: id, kind: "answer", sdp: sdp) }
        } catch {
            NSLog("antenna calls: ICE restart not answered")
        }
        c.holdOut = false
        if !c.over { Task { await flushCandidates(c) } }
    }

    // MARK: video added mid-call (CALLS.md §2.13)

    private func startVideo(_ c: ActiveCall) async {
        guard let v = c.peer as? CallPeerVideo, c.id != nil, !c.over, !c.offerPending, c.stage == .connected else { return }
        if await !v.addCamera() { return }
        if c.over { return }
        c.hasCamera = true
        c.cameraOn = true
        c.video = true
        c.cameraUsed = true
        c.speakerOn = true
        syncScreen(c)
        syncPip(c)
        tellState(c)
        await offerVideo(c, v)
    }

    private func offerVideo(_ c: ActiveCall, _ v: CallPeerVideo) async {
        c.offerPending = true
        c.holdOut = true
        c.trace.mark("video_offer")
        do {
            let sdp = try await v.renegotiateOffer()
            if !c.over, let id = c.id { try await core.callRenegotiate(call: id, kind: "offer", sdp: sdp) }
        } catch {
            NSLog("antenna calls: the video offer was not sent")
        }
        c.holdOut = false
        if !c.over { Task { await flushCandidates(c) } }
        guard !c.over, c.offerPending else { return }
        c.videoWait?.cancel()
        c.videoWait = callTimer(videoWait) { [weak self] in Task { await self?.videoRefused(c, v) } }
    }

    /// No answer to the camera's offer: the call goes on with voice only, and a short note says why.
    private func videoRefused(_ c: ActiveCall, _ v: CallPeerVideo) async {
        guard !c.over, c.offerPending else { return }
        c.offerPending = false
        c.trace.mark("video_refused")
        try? await v.rollback()
        await v.dropCamera()
        if c.over { return }
        c.hasCamera = false
        c.cameraOn = false
        c.video = c.remoteVideo
        c.cameraUsed = false
        c.videoRefused = true
        c.refusedNote?.cancel()
        c.refusedNote = callTimer(.seconds(5)) { c.videoRefused = false }
        syncScreen(c)
        tellState(c)
    }

    private func answerOverOwnOffer(_ c: ActiveCall, _ peer: CallPeer, _ offer: String) async {
        c.offerPending = false
        c.videoWait?.cancel()
        if let v = peer as? CallPeerVideo { try? await v.rollback() }
        await answerRestart(c, peer, offer)
        if !c.over, let v = peer as? CallPeerVideo, c.hasCamera { await offerVideo(c, v) }
    }

    /// Picture in Picture is ready once a video call is connected, and for a voice call once it becomes video.
    private func syncPip(_ c: ActiveCall) {
        guard c.video, !c.pip, let peer = c.peer, !c.over, c.stage == .connected || c.stage == .reconnecting else { return }
        c.pip = true
        if let pip { Task { await pip.start(peer) } }
    }

    /// The contact's picture arrived in a voice call: the screen shows it; the sound stays where it is.
    private func remoteVideoStarted(_ c: ActiveCall) {
        c.remoteVideo = true
        if c.over || c.video { return }
        c.video = true
        syncScreen(c)
        syncPip(c)
        tellState(c)
    }

    private func reconnectGaveUp(_ c: ActiveCall) {
        c.giveUp = nil
        guard !c.over, activeCall === c, c.stage == .reconnecting else { return }
        c.trace.mark("reconnect_gave_up")
        Task {
            if let id = c.id { await hangupQuietly(id, "failed") }
            await end(c, "failed", by: .path)
        }
    }

    /// Sends the gathered candidates in one `call_ice` once the call has an id; a batch at a time, in order.
    func flushCandidates(_ c: ActiveCall) async {
        guard !c.flushing, !c.holdOut, let id = c.id, !c.over, !(c.outgoing && !c.offerTaken) else { return }
        c.flushing = true
        defer { c.flushing = false }
        // Candidates come in a burst: a short wait sends them together.
        try? await Task.sleep(for: candidateBatchWait)
        while !c.over, !c.holdOut, !c.outQueue.isEmpty || c.outEnd {
            let batch = Array(c.outQueue.prefix(64))
            c.outQueue.removeFirst(batch.count)
            let end = c.outEnd && c.outQueue.isEmpty
            if end { c.outEnd = false }
            do {
                try await core.callIce(call: id, candidates: batch, end: end)
            } catch {
                NSLog("antenna calls: candidates not sent")
            }
        }
    }

    private func setCall(_ c: ActiveCall) {
        if let old = activeCall {
            old.clear?.cancel()
            Task { await release(old) }
        }
        activeCall = c
        syncScreen(c)
    }

    /// The daemon's 4 emoji of the call: exactly 4 short strings, or none.
    private func takeEmoji(_ c: ActiveCall, _ info: CallInfo) {
        let e = info.sasEmoji
        guard e.count == 4, e.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 8 }), e != c.emoji else { return }
        c.emoji = e
    }

    /// Tells the contact this side's microphone, camera and reception, only when it changed.
    private func tellState(_ c: ActiveCall) {
        guard let p = c.peer as? CallInBand, !c.over else { return }
        let s = CallSideState(mic: !c.muted, camera: !c.video || c.cameraOn, quality: c.bars, paused: c.paused)
        if s == c.told { return }
        c.told = s
        Task { await p.sendState(s) }
    }

    private func startMeasuring(_ c: ActiveCall) {
        guard c.measuring == nil, c.peer is CallInBand else { return }
        let every = qualityEvery
        c.measuring = Task { @MainActor [weak self, weak c] in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard let self, let c, !c.over, self.activeCall === c, let p = c.peer as? CallInBand else { return }
                guard let n = await p.statsCounters(), !c.over else { continue }
                if self.logStats {
                    NSLog("antenna live: call rx audio packets %d bytes %d lost %d, video packets %d bytes %d frames %d %dp",
                          n.audioReceived, n.audioBytes, n.audioLost, n.videoReceived, n.videoBytes, n.videoFramesDecoded,
                          n.videoFrameHeight ?? 0)
                }
                let expectVideo = c.video && (c.remote.map { $0.camera && !$0.paused } ?? true)
                let b = c.meter.add(n, expectVideo: expectVideo)
                if b == c.bars { continue }
                c.bars = b
                self.tellState(c)
            }
        }
    }

    /// The screen kept on through a video call and a call on the speaker, dark at the ear through the earpiece.
    private func syncScreen(_ c: ActiveCall) {
        let live = !c.over && c.stage != .incoming
        let want = (live && (c.video || c.speakerOn), live && !c.hasCamera && !c.speakerOn)
        if want == c.screenState { return }
        c.screenState = want
        if let s = system { Task { await s.screen(keepOn: want.0, proximity: want.1) } }
    }

    // MARK: the end

    func end(_ c: ActiveCall, _ reason: String, by: CallEndedBy = .app) async {
        if c.over { return }
        if logStats { NSLog("antenna live: call ended %@ by %@", reason, (c.trace.endedBy ?? by).rawValue) }
        c.stage = .ended
        c.endReason = reason
        log.record(CallLogEntry(
            id: c.id ?? "local-\(Int64(c.startedAt.timeIntervalSince1970 * 1000))-\(localCalls + 1)",
            linkId: c.linkId, outgoing: c.outgoing, video: c.cameraUsed,
            atMs: Int64(c.startedAt.timeIntervalSince1970 * 1000), answered: c.connectedAt != nil, reason: reason,
            durationMs: c.connectedAt.map { Int64(Date().timeIntervalSince($0) * 1000) }))
        if c.id == nil { localCalls += 1 }
        c.trace.mark("ended")
        if c.trace.endedBy == nil { c.trace.endedBy = by }
        syncRingback(c)
        syncScreen(c)
        if c.pip, let pip { Task { await pip.stop() } }
        if let id = c.id, let s = system { Task { await s.ended(id, reason: reason) } }
        if let p = c.peer as? CallPeerFacts, c.reportable || c.connectedAt != nil {
            let f = await p.pathFacts()
            c.trace.path = f.pairs.isEmpty ? (c.trace.lastPath ?? f) : f
        }
        await release(c)
        callOver()
        if let badly = onCallEndedBadly, c.endedBadly {
            let text = await reportOf(c)
            badly(text)
        }
        // A failed call's screen stays until it is closed: the report is sent from it.
        if c.reportable { return }
        c.clear = callTimer(c.connectedAt != nil ? reportLinger : endLinger) { [weak self] in
            if self?.activeCall === c { self?.activeCall = nil }
        }
    }

    /// Keep an ended call's screen until `dismiss` (the person opened its report).
    func keepEnded() {
        guard let c = activeCall, c.over else { return }
        c.clear?.cancel()
    }

    /// Close an ended call's screen.
    func dismiss() {
        guard let c = activeCall, c.over else { return }
        c.clear?.cancel()
        activeCall = nil
    }

    /// The report of the ended call on the screen; `nil` when there is none.
    func reportText() async -> String? {
        guard let c = activeCall, c.over else { return nil }
        return await reportOf(c)
    }

    private func reportOf(_ c: ActiveCall) async -> String {
        let device = await system?.facts() ?? ["os": "iOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)"]
        return callReport(trace: c.trace, outgoing: c.outgoing, video: c.video, relayOnly: c.relayOnly,
                          reason: c.endReason ?? "ended", callId: c.id, device: device, appVersion: appVersion)
    }

    /// The ringback plays while an outgoing call whose offer reached the contact is not answered.
    private func syncRingback(_ c: ActiveCall) {
        let on = c.outgoing && c.offerReached && !c.over && (c.stage == .calling || c.stage == .ringing)
        guard on != c.ringbackOn, let id = c.id else { return }
        c.ringbackOn = on
        if let s = system { Task { await s.ringback(id, on: on) } }
    }

    private func release(_ c: ActiveCall) async {
        c.stopTimers()
        c.measuring?.cancel()
        c.measuring = nil
        let p = c.peer
        c.peer = nil
        if let p { await p.close() }
    }

    private func hangupQuietly(_ id: String, _ reason: String) async {
        // The call may already be over at the daemon (ended, timed out): nothing left to tell.
        _ = try? await core.callHangup(call: id, reason: reason)
    }

    static func stage(of info: CallInfo) -> CallStage? {
        switch info.phase {
        case CallPhase.calling: return .calling
        case CallPhase.ringing: return .ringing
        case CallPhase.answered: return .connecting
        default: return nil
        }
    }
}

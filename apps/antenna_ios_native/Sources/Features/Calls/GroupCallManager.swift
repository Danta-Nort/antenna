// SPDX-License-Identifier: AGPL-3.0-only
// Group calls on the phone (D-210, PROTOCOL §28.11, CONTROL §40; experimental), ported from lib/state/group_call.dart.
// The daemon carries the call inside the group (start, join, leave) and mints this device's SFU token; this state
// connects to the SFU through a `GroupCallEngine` (WebRTCGroupCall.swift, a fake in tests), keys the frame cryptor with
// `GroupCallKeyring` and keeps what the group call screen shows. Fail closed: nothing is published before this device's
// own frame key is in the cryptor; without it the device leaves the call again and says why. Unreleased is invisible:
// nothing shows unless WebRTC, the core's keys and an SFU set on the node are all there.

import Foundation
import Observation

struct GroupCallConnect: Sendable {
    var sfu: String
    var token: String
    var identity: String
    var iceServers: [IceServer]
    var video: Bool
}

/// The group call's media at the SFU: the signalling connection, the two peer connections and the frame cryptors.
@MainActor
protocol GroupCallMedia: FrameKeySink {
    /// Starts sending; only once this device's own key is in the cryptor at the index it sends with
    /// (`GroupCallNotSecured` otherwise).
    func publish(video: Bool) async throws
    /// The SFU identities whose media arrives, with whether their video does.
    var remote: [String: Bool] { get }
    var onChange: () -> Void { get set }
    func setMuted(_ muted: Bool) async
    func setCamera(_ on: Bool) async
    func setSpeaker(_ on: Bool) async
    func flipCamera() async
    func close() async
}

@MainActor
protocol GroupCallEngine: AnyObject {
    func connect(_ c: GroupCallConnect) async throws -> GroupCallMedia
}

/// A track would have gone out without its frame key: refused, nothing sent.
struct GroupCallNotSecured: Error {}

enum GroupCallStage: Sendable { case connecting, live, ended }

/// Why a group call ended for this device.
enum GroupCallEnd: Sendable { case left, failed, noServer, full, notSecured, removed }

@MainActor
@Observable
final class GroupCallSession {
    let groupId: String
    var info: GroupCallView
    var video: Bool
    var stage: GroupCallStage = .connecting
    var end: GroupCallEnd?
    var muted = false
    var cameraOn = false
    var speakerOn = true
    var identity: String?
    var remote: [String: Bool] = [:]
    @ObservationIgnored var media: GroupCallMedia?
    @ObservationIgnored var keyring: GroupCallKeyring?
    @ObservationIgnored var epoch: UInt64?
    /// The group's members at `epoch`: one gone at the next epoch is a removal. `nil` counts as a removal.
    @ObservationIgnored var members: Set<String>?

    init(groupId: String, info: GroupCallView, video: Bool) {
        self.groupId = groupId
        self.info = info
        self.video = video
    }

    var callId: String { info.callId }
    var others: [GroupCallParticipant] { info.participants.filter { !$0.you } }
}

@MainActor
@Observable
final class GroupCallManager {
    @ObservationIgnored var core: any CoreCalling
    @ObservationIgnored var engine: GroupCallEngine?
    @ObservationIgnored var keySource: GroupCallKeySource?
    /// A group's name for the ring and the screen (the groups area fills it).
    var groupNames: [String: String] = [:]

    /// This node has an SFU for group calls.
    var sfuReady = false
    /// The running call of each group this device knows of (the chat's bar), by group ID.
    var running: [String: GroupCallView] = [:]
    /// The call this device is in or was in last (until the screen is closed).
    var session: GroupCallSession?
    /// A member's start that rings this device.
    var ringing: GroupCallView?

    init(core: any CoreCalling) { self.core = core }

    /// Group calls are possible here: WebRTC, the core's keys in this process, and an SFU on the node.
    var available: Bool { engine != nil && keySource != nil && sfuReady }
    var inCall: Bool { session.map { $0.stage != .ended } ?? false }
    private var idle: Bool { session == nil || session?.stage == .ended }

    func refreshSfu() async {
        guard engine != nil, keySource != nil else { return }
        let ready = (try? await core.groupCallSfuSet()) ?? false
        if ready != sfuReady { sfuReady = ready }
    }

    /// The `group` event `call`, `epoch` or `left`.
    func onEvent(_ e: GroupEvent) {
        switch e.change {
        case "call":
            guard let c = e.call else { return }
            if c.running {
                running[e.groupId] = c
            } else if running[e.groupId]?.callId == c.callId {
                running[e.groupId] = nil
            }
            if let s = session, s.callId == c.callId, s.stage != .ended {
                s.info = c
                Task { await rekey(s) }
            }
            if let step = e.callStep, step.step == "start", !step.you, available, idle { ringing = c }
            if let r = ringing, r.callId == c.callId, !c.running || c.includesYou { ringing = nil }
        case "epoch":
            if let s = session, s.groupId == e.groupId, s.stage != .ended, let epoch = e.epoch {
                Task { await newEpoch(s, epoch) }
            }
        case "left":
            if let s = session, s.groupId == e.groupId, s.stage != .ended {
                Task { await end(s, .removed, tellDaemon: false) }
            }
            running[e.groupId] = nil
        default: break
        }
    }

    /// Reads the group's running call (the chat opened, or after a restart).
    func refresh(_ groupId: String) async {
        guard let calls = try? await core.groupCalls(group: groupId) else { return }
        running[groupId] = calls.first { $0.running }
    }

    func start(_ groupId: String, video: Bool) async {
        let core = self.core
        await enter(groupId, video) { try await core.groupCallStart(group: groupId, video: video) }
    }

    func join(_ groupId: String, callId: String, video: Bool = false) async {
        if ringing?.callId == callId { ringing = nil }
        let core = self.core
        await enter(groupId, video) { try await core.groupCallJoin(group: groupId, call: callId) }
    }

    /// Not now: the ring stops on this device only.
    func decline() { ringing = nil }

    func leave() async {
        guard let s = session, s.stage != .ended else { return }
        await end(s, .left)
    }

    func dismiss() { if session?.stage == .ended { session = nil } }

    func toggleMute() async {
        guard let s = session, let m = s.media else { return }
        s.muted.toggle()
        await m.setMuted(s.muted)
    }

    func toggleCamera() async {
        guard let s = session, let m = s.media else { return }
        s.cameraOn.toggle()
        await m.setCamera(s.cameraOn)
    }

    func toggleSpeaker() async {
        guard let s = session, let m = s.media else { return }
        s.speakerOn.toggle()
        await m.setSpeaker(s.speakerOn)
    }

    func flipCamera() async { await session?.media?.flipCamera() }

    private func enter(_ groupId: String, _ video: Bool, _ ask: () async throws -> GroupCallJoined) async {
        guard let engine, let keys = keySource, idle else { return }
        let s = GroupCallSession(groupId: groupId, info: .pending(groupId), video: video)
        session = s
        let j: GroupCallJoined
        do {
            j = try await ask()
        } catch {
            let code = (error as? CoreError)?.code
            s.stage = .ended
            s.end = code == "unavailable" ? .noServer : (code == "busy" ? .full : .failed)
            if code == "unavailable" { Task { await refreshSfu() } }
            return
        }
        s.info = j.call
        s.identity = j.identity
        s.cameraOn = video
        running[groupId] = j.call
        do {
            guard let sfu = j.call.sfu else { throw GroupCallNotSecured() }
            let media = try await engine.connect(GroupCallConnect(sfu: sfu, token: j.token, identity: j.identity,
                                                                  iceServers: j.iceServers, video: video))
            s.media = media
            media.onChange = { [weak s, weak media] in
                guard let s, let media else { return }
                s.remote = media.remote
            }
            s.keyring = GroupCallKeyring(source: { epoch, index, ctx in
                keys.key(group: groupId, epoch: epoch, index: index, ctx: ctx)
            }, sink: media)
            let group = (try? await core.callsGroupList())?.first { $0.groupId == groupId }
            s.epoch = group?.epoch
            s.members = group?.members.map { Set($0.map(\.memberId)) }
            await rekey(s)
            // Fail closed: this device's own key must be in the cryptor before a single frame can leave
            guard let epoch = s.epoch,
                  s.keyring?.held.contains(.init(sid: j.identity, index: keyIndexOf(epoch))) == true else {
                throw GroupCallNotSecured()
            }
            try await media.publish(video: video)
            // The live tests publish with the microphone off (WebRTCGroupCall): the switch says so
            if ProcessInfo.processInfo.arguments.contains("-live-calls") { s.muted = true }
            if s.stage == .ended { return }
            s.stage = .live
        } catch is GroupCallNotSecured {
            await end(s, .notSecured)
        } catch {
            NSLog("antenna group call: could not connect")
            await end(s, .failed)
        }
    }

    private func keyed(_ s: GroupCallSession) -> [CallKeyParticipant] {
        s.info.participants.compactMap { p in
            p.index.map { CallKeyParticipant(sid: p.sid, index: $0, ctx: p.ctx, you: p.you) }
        }
    }

    private func rekey(_ s: GroupCallSession, removal: Bool = false) async {
        guard let ring = s.keyring, let epoch = s.epoch else { return }
        if await !ring.apply(epoch, keyed(s), removal: removal) {
            NSLog("antenna group call: a key was not given; waiting for the epoch")
        }
    }

    private func newEpoch(_ s: GroupCallSession, _ epoch: UInt64) async {
        s.epoch = epoch
        var now: Set<String>?
        if let groups = try? await core.callsGroupList() {
            for g in groups where g.groupId == s.groupId && (g.epoch ?? 0) >= epoch {
                now = Set((g.members ?? []).map(\.memberId))
            }
        }
        let before = s.members
        let removal = before == nil || now == nil || !now!.isSuperset(of: before!)
        s.members = now
        if let calls = try? await core.groupCalls(group: s.groupId) {
            for c in calls where c.callId == s.callId { s.info = c }
        }
        await rekey(s, removal: removal)
    }

    private func end(_ s: GroupCallSession, _ why: GroupCallEnd, tellDaemon: Bool = true) async {
        if s.stage == .ended { return }
        s.stage = .ended
        s.end = why
        await s.keyring?.close()
        await s.media?.close()
        s.media = nil
        if tellDaemon, !s.callId.isEmpty { try? await core.groupCallLeave(group: s.groupId, call: s.callId) }
    }
}

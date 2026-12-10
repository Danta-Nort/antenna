// SPDX-License-Identifier: AGPL-3.0-only
// Group calls (D-210), as the Flutter app's test/widget/group_call_test.dart and test/protocol/sfu_signal_test.dart
// check them: fail closed (nothing is published without this device's own key at the index it sends with), a ring only
// where this device can take part, the keys rotated on an epoch, the SFU's signalling frames by hand.

import XCTest
@testable import AntennaNative

@MainActor
private final class FakeMedia: GroupCallMedia {
    var onChange: () -> Void = {}
    var remote: [String: Bool] = [:]
    var keys: [String: Int] = [:]
    var senderIndex: Int?
    var published = false
    var closed = false

    func setKey(_ participantId: String, index: Int, key: [UInt8]) async { keys["\(participantId)#\(index)"] = Int(key[0]) }
    func setSenderKeyIndex(_ index: Int) async { senderIndex = index }
    func publish(video: Bool) async throws { published = true }
    func setMuted(_ muted: Bool) async {}
    func setCamera(_ on: Bool) async {}
    func setSpeaker(_ on: Bool) async {}
    func flipCamera() async {}
    func close() async { closed = true }
}

@MainActor
private final class FakeGroupEngine: GroupCallEngine {
    var media = FakeMedia()
    var connected: GroupCallConnect?
    func connect(_ c: GroupCallConnect) async throws -> GroupCallMedia {
        connected = c
        media = FakeMedia()
        return media
    }
}

private final class Keys: GroupCallKeySource {
    var refuse = false
    var asked: [(UInt64, UInt32, UInt64)] = []
    func key(group: String, epoch: UInt64, index: UInt32, ctx: UInt64) -> [UInt8]? {
        asked.append((epoch, index, ctx))
        return refuse ? nil : [UInt8(epoch % 200)] + [UInt8](repeating: 7, count: 15)
    }
}

private let group = "9a9a9a9a9a9a9a9a"
private let gcall = "77777777777777777777777777777777"

private func view(_ participants: [CoreValue], running: Bool = true) -> CoreValue {
    ["group_id": .string(group), "call_id": .string(gcall), "started_by": "m2", "started_at": 1, "video": false,
     "sfu": "wss://sfu.example.net", "room": .string(gcall), "running": .bool(running), "participants": .array(participants)]
}

private func participant(_ member: String, sid: String, ctx: Int64, index: Int64, you: Bool) -> CoreValue {
    ["member_id": .string(member), "you": .bool(you), "sid": .string(sid), "ctx": .int(ctx), "index": .int(index),
     "joined_at": 1]
}

@MainActor
final class GroupCallTests: XCTestCase {
    private func model() -> (GroupCallManager, ScriptedCore, FakeGroupEngine, Keys) {
        let core = ScriptedCore()
        let m = GroupCallManager(core: core)
        let e = FakeGroupEngine()
        let k = Keys()
        m.engine = e
        m.keySource = k
        m.sfuReady = true
        let me = participant("m1", sid: "PA_me", ctx: 11, index: 0, you: true)
        let bob = participant("m2", sid: "PA_bob", ctx: 22, index: 1, you: false)
        core.answers["group_call_start"] = ["type": "group_call", "call": view([me, bob]), "identity": "PA_me", "ctx": 11,
                                            "token": "jwt", "token_expires": 1]
        core.answers["group_list"] = ["type": "groups", "groups": [["group_id": .string(group), "epoch": 5,
                                                                     "members": [["member_id": "m1"], ["member_id": "m2"]]]]]
        return (m, core, e, k)
    }

    func testAJoinPublishesOnlyOnceItsOwnKeyIsInTheCryptor() async {
        let (m, d, e, k) = model()
        await m.start(group, video: false)
        XCTAssertEqual(d.last("group_call_start")?["group"]?.string, group)
        XCTAssertEqual(e.connected?.identity, "PA_me")
        XCTAssertEqual(e.connected?.sfu, "wss://sfu.example.net")
        XCTAssertEqual(e.media.senderIndex, 5)
        XCTAssertNotNil(e.media.keys["PA_me#5"])
        XCTAssertNotNil(e.media.keys["PA_bob#5"])
        XCTAssertTrue(e.media.published)
        XCTAssertEqual(m.session?.stage, .live)
        XCTAssertEqual(k.asked.count, 2)
    }

    func testWithoutItsOwnKeyNothingIsPublishedAndTheDeviceLeaves() async {
        let (m, d, e, k) = model()
        k.refuse = true
        await m.start(group, video: false)
        XCTAssertFalse(e.media.published, "fail closed: no frame leaves without the key")
        XCTAssertEqual(m.session?.stage, .ended)
        XCTAssertEqual(m.session?.end, .notSecured)
        XCTAssertTrue(e.media.closed)
        XCTAssertEqual(d.last("group_call_leave")?["call"]?.string, gcall)
    }

    func testANodeWithoutAnSfuSaysSoAndAFullCallIsFull() async {
        let (m, d, _, _) = model()
        d.failures["group_call_start"] = CoreError(code: "unavailable", message: "")
        await m.start(group, video: false)
        XCTAssertEqual(m.session?.end, .noServer)
        m.dismiss()
        d.failures["group_call_start"] = CoreError(code: "busy", message: "")
        await m.start(group, video: false)
        XCTAssertEqual(m.session?.end, .full)
    }

    func testAMembersStartRingsOnlyWhereThisDeviceCanTakePart() throws {
        let (m, _, _, _) = model()
        let bob = participant("m2", sid: "PA_bob", ctx: 22, index: 1, you: false)
        let event: CoreValue = ["kind": "group", "group_id": .string(group), "change": "call", "call": view([bob]),
                                "call_step": ["step": "start", "member_id": "m2", "you": false]]
        let e = try JSONDecoder.core.decode(GroupEvent.self, from: JSONEncoder().encode(event))
        m.sfuReady = false
        m.onEvent(e)
        XCTAssertNil(m.ringing, "no server here: nothing rings (unreleased is invisible)")
        XCTAssertEqual(m.running[group]?.callId, gcall, "the chat's bar still knows the call runs")
        m.sfuReady = true
        m.onEvent(e)
        XCTAssertEqual(m.ringing?.callId, gcall)
        let over: CoreValue = ["kind": "group", "group_id": .string(group), "change": "call",
                               "call": view([], running: false)]
        m.onEvent(try JSONDecoder.core.decode(GroupEvent.self, from: JSONEncoder().encode(over)))
        XCTAssertNil(m.ringing)
        XCTAssertNil(m.running[group])
    }

    func testTheSfuFramesAreLiveKitsProtobuf() throws {
        // A join: participant (sid, identity) and one other, ping interval 5
        var me = PbWriter()
        me.string(1, "PA_me")
        me.string(2, "id-me")
        var other = PbWriter()
        other.string(1, "PA_bob")
        other.string(2, "id-bob")
        var join = PbWriter()
        join.message(2, me)
        join.message(3, other)
        join.int64(11, 5)
        var resp = PbWriter()
        resp.message(1, join)
        guard case .join(let p, let others, _, let ping) = try SfuResponse.decode(resp.bytes) else {
            return XCTFail("not a join")
        }
        XCTAssertEqual(p.identity, "id-me")
        XCTAssertEqual(others.map(\.identity), ["id-bob"])
        XCTAssertEqual(ping, 5)

        // The offer: SignalRequest field 1, SessionDescription {type 1, sdp 2}
        XCTAssertEqual(SfuRequest.offer("v=0"), [0x0a, 0x0c, 0x0a, 0x05] + Array("offer".utf8) + [0x12, 0x03] + Array("v=0".utf8))
        // An audio track marked encrypted: AddTrackRequest field 4 with encryption (14) = GCM (1)
        let add = try PbMessage(SfuRequest.addTrack(cid: "mic", type: .audio)).message(4)
        XCTAssertEqual(add?.string(1), "mic")
        XCTAssertEqual(add?.string(2), "microphone")
        XCTAssertEqual(add?.int64(14), 1)
        XCTAssertEqual(add?.int64(8), 2)
        // A subscriber offer and a trickle for it
        var o = PbWriter()
        o.string(1, "offer")
        o.string(2, "v=0 sub")
        o.int64(3, 4)
        var r = PbWriter()
        r.message(3, o)
        guard case .description(.subscriber, "offer", "v=0 sub", 4) = try SfuResponse.decode(r.bytes) else {
            return XCTFail("not the subscriber offer")
        }
        var t = PbWriter()
        t.string(1, sfuCandidateJSON("candidate:1", mid: "0", index: 0))
        t.int64(2, 1)
        var tr = PbWriter()
        tr.message(4, t)
        guard case .trickle(let j, .subscriber) = try SfuResponse.decode(tr.bytes) else { return XCTFail("trickle") }
        let init_ = try JSONSerialization.jsonObject(with: Data(j.utf8)) as? NSDictionary
        XCTAssertEqual(init_, ["candidate": "candidate:1", "sdpMid": "0", "sdpMLineIndex": 0] as NSDictionary,
                       "RTCIceCandidateInit as LiveKit reads it")
        XCTAssertThrowsError(try PbMessage([0x0a, 0x05, 0x01]), "a truncated field is refused")
        XCTAssertEqual(sfuJoinURL("wss://sfu.example.net/", token: "t")?.absoluteString,
                       "wss://sfu.example.net/rtc?access_token=t&auto_subscribe=1&protocol=16&sdk=antenna")
    }
}

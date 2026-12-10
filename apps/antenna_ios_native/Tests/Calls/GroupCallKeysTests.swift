// SPDX-License-Identifier: AGPL-3.0-only
// The keys a group call's frame cryptor holds and when (D-210, GROUP-CALLS-READY §3), the same cases as the Flutter
// app's test/host/group_call_keys_test.dart, against a fake cryptor and a fake core; the KIDs against the Rust vectors
// of crates/antenna-groups (RFC 9605 §5.2); the cryptor's options against the Flutter app's group_call_crypto.dart.

import XCTest
@testable import AntennaNative

@MainActor
private final class Sink: FrameKeySink {
    /// (participant, index) -> the key's first byte; random (dropped) keys are recorded as -1.
    var keys: [String: Int] = [:]
    var senderIndex: Int?
    var issued: Set<[UInt8]> = []

    func setKey(_ participantId: String, index: Int, key: [UInt8]) async {
        keys["\(participantId)#\(index)"] = issued.contains(key) ? Int(key[0]) : -1
    }

    func setSenderKeyIndex(_ index: Int) async { senderIndex = index }

    func key(_ sid: String, _ index: Int) -> Int? { keys["\(sid)#\(index)"] }
}

@MainActor
private final class Timers {
    var pending: [(Task<Void, Never>, () -> Void)] = []
    var fired = Set<Int>()

    func make(_ d: Duration, _ f: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let t = Task<Void, Never> { try? await Task.sleep(for: .seconds(3600)) }
        pending.append((t, f))
        return t
    }

    func fireAll() {
        for (t, f) in pending where !t.isCancelled { f() }
        pending.removeAll()
    }
}

/// RFC 9605 Figure 9 (E = 4, S = 6), as crates/antenna-groups/src/calls_tests.rs checks it.
private let kidVectors: [(context: UInt64, index: UInt32, epoch: UInt64, bits: UInt32, kid: UInt64)] = [
    (0, 3, 14, 6, 0x3e), (0, 7, 14, 6, 0x7e), (0, 20, 14, 6, 0x14e), (0, 3, 15, 6, 0x3f), (0, 5, 15, 6, 0x5f),
    (2, 2, 16, 6, 0x820), (3, 2, 16, 6, 0xc20), (0, 33, 17, 6, 0x211), (0, 51, 17, 6, 0x331),
]

private let alice = CallKeyParticipant(sid: "aaaaaaaaaaaaaaaa", index: 0, ctx: 11, you: true)
private let bob = CallKeyParticipant(sid: "bbbbbbbbbbbbbbbb", index: 1, ctx: 22)
private let carol = CallKeyParticipant(sid: "cccccccccccccccc", index: 2, ctx: 33)

@MainActor
final class GroupCallKeysTests: XCTestCase {
    private var sink = Sink()
    private var timers = Timers()
    private var asked: [(UInt64, UInt32, UInt64)] = []
    private var refuseEpoch: UInt64?
    private var counter: UInt8 = 0

    override func setUp() async throws {
        sink = Sink()
        timers = Timers()
        asked = []
        refuseEpoch = nil
    }

    private func code(_ epoch: UInt64, _ p: CallKeyParticipant) -> Int {
        Int((epoch * 16 + UInt64(p.index) + p.ctx) % 251)
    }

    /// A key's first byte names its epoch, leaf and context, so the test reads which key sits where.
    private func ring() -> GroupCallKeyring {
        GroupCallKeyring(source: { [unowned self] epoch, index, ctx in
            asked.append((epoch, index, ctx))
            if epoch == refuseEpoch { return nil }
            counter &+= 1
            var k = [UInt8](repeating: 0, count: 16)
            k[0] = UInt8((epoch * 16 + UInt64(index) + ctx) % 251)
            k[15] = counter // unique, so a random key never matches an issued one
            sink.issued.insert(k)
            return k
        }, sink: sink, timer: { [unowned self] d, f in timers.make(d, f) },
        random: { (0..<16).map { _ in UInt8.random(in: 0...255) } })
    }

    private func settle() async { for _ in 0..<5 { await Task.yield() } }

    func testEveryParticipantIsKeyedAtTheEpochIndexAndThisDeviceSendsWithIt() async {
        let r = ring()
        let ok = await r.apply(5, [alice, bob])
        XCTAssertTrue(ok)
        XCTAssertEqual(sink.senderIndex, 5)
        XCTAssertEqual(sink.key(alice.sid, 5), code(5, alice))
        XCTAssertEqual(sink.key(bob.sid, 5), code(5, bob))
        // Carol joins: only her key is asked for
        asked = []
        await r.apply(5, [alice, bob, carol])
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.0, 5)
        XCTAssertEqual(asked.first?.1, carol.index)
        XCTAssertEqual(asked.first?.2, carol.ctx)
        // Bob rejoins with a new context: his new key replaces the old one in the same slot
        let bob2 = CallKeyParticipant(sid: bob.sid, index: bob.index, ctx: 99)
        await r.apply(5, [alice, bob2, carol])
        XCTAssertEqual(sink.key(bob.sid, 5), code(5, bob2))
    }

    func testANewEpochRotatesAtOnceAndKeepsThePreviousOneOnlyForTheOverlap() async {
        let r = ring()
        await r.apply(5, [alice, bob, carol])
        await r.apply(6, [alice, bob])
        XCTAssertEqual(sink.senderIndex, 6, "send with the newest epoch at once")
        XCTAssertEqual(sink.key(bob.sid, 6), code(6, bob))
        XCTAssertEqual(sink.key(bob.sid, 5), code(5, bob), "still decrypts what was sent just before")
        XCTAssertEqual(sink.key(carol.sid, 5), code(5, carol))
        timers.fireAll()
        await settle()
        for p in [alice, bob, carol] { XCTAssertEqual(sink.key(p.sid, 5), -1, "\(p.sid): epoch 5 is gone") }
        XCTAssertEqual(sink.key(bob.sid, 6), code(6, bob))
        XCTAssertEqual(r.held, [.init(sid: alice.sid, index: 6), .init(sid: bob.sid, index: 6)])
    }

    func testAfterARemovalAFrameSealedUnderThePreviousEpochIsRefusedAtOnce() async {
        let r = ring()
        await r.apply(5, [alice, bob, carol])
        await r.apply(6, [alice, bob], removal: true)
        for p in [alice, bob, carol] {
            XCTAssertNotEqual(sink.key(p.sid, keyIndexOf(5)), code(5, p), "\(p.sid): an epoch 5 frame is refused")
        }
        XCTAssertEqual(sink.key(bob.sid, keyIndexOf(6)), code(6, bob))
        XCTAssertEqual(sink.senderIndex, 6)
        XCTAssertTrue(timers.pending.isEmpty, "nothing of epoch 5 waits for a timer")
        XCTAssertEqual(r.held, [.init(sid: alice.sid, index: 6), .init(sid: bob.sid, index: 6)])
    }

    func testTwoRotationsInARowDropTheOldestAtOnce() async {
        let r = ring()
        await r.apply(5, [alice, bob])
        await r.apply(6, [alice, bob])
        await r.apply(7, [alice, bob])
        XCTAssertEqual(sink.key(bob.sid, 5), -1, "epoch 5 went with epoch 7, before its timer")
        XCTAssertEqual(sink.key(bob.sid, 6), code(6, bob))
        XCTAssertEqual(r.held, [.init(sid: alice.sid, index: 6), .init(sid: bob.sid, index: 6),
                                .init(sid: alice.sid, index: 7), .init(sid: bob.sid, index: 7)])
    }

    func testAnEpochWhoseLowBitsComeRoundOverwritesItsSlot() async {
        let r = ring()
        await r.apply(3, [alice, bob])
        await r.apply(19, [alice, bob])
        XCTAssertEqual(keyIndexOf(19), 3)
        XCTAssertEqual(sink.senderIndex, 3)
        XCTAssertEqual(sink.key(bob.sid, 3), code(19, bob))
        timers.fireAll()
        await settle()
        XCTAssertEqual(sink.key(bob.sid, 3), code(19, bob), "dropping epoch 3 keeps the slot epoch 19 holds")
    }

    func testAKeyTheCoreRefusesIsReportedAndAnOlderEpochNeverComesBack() async {
        let r = ring()
        refuseEpoch = 8
        let refused = await r.apply(8, [alice, bob])
        XCTAssertFalse(refused)
        refuseEpoch = nil
        await r.apply(9, [alice, bob])
        asked = []
        let older = await r.apply(8, [alice, bob])
        XCTAssertTrue(older)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(sink.senderIndex, 9)
    }

    func testLeavingDropsEveryKey() async {
        let r = ring()
        await r.apply(5, [alice, bob])
        await r.apply(6, [alice, bob, carol])
        await r.close()
        XCTAssertTrue(sink.keys.values.allSatisfy { $0 == -1 }, "\(sink.keys)")
        XCTAssertTrue(r.held.isEmpty)
        let after = await r.apply(7, [alice])
        XCTAssertFalse(after)
    }

    /// RFC 9605 §5.2 KIDs, the vectors of crates/antenna-groups/src/calls_tests.rs.
    func testKidsMatchTheRustVectors() {
        XCTAssertNil(SframeKid.kid(context: 0, index: 64, epoch: 1, indexBits: 6), "index 64 needs 7 bits")
        XCTAssertNotNil(SframeKid.kid(context: 0, index: 63, epoch: 1, indexBits: 6))
        XCTAssertNotNil(SframeKid.kid(context: (1 << 54) - 1, index: 0, epoch: 1, indexBits: 6))
        XCTAssertNil(SframeKid.kid(context: 1 << 54, index: 0, epoch: 1, indexBits: 6))
        XCTAssertNil(SframeKid.kid(context: 0, index: 1, epoch: 1, indexBits: 0), "a group of one has only index 0")
        XCTAssertNil(SframeKid.kid(context: 0, index: 0, epoch: 1, indexBits: 33))
        for v in kidVectors {
            let k = SframeKid.kid(context: v.context, index: v.index, epoch: v.epoch, indexBits: v.bits)
            XCTAssertEqual(k, v.kid, "context \(v.context), index \(v.index), epoch \(v.epoch)")
            let parts = SframeKid.split(v.kid, indexBits: v.bits)
            XCTAssertEqual(parts?.context, v.context)
            XCTAssertEqual(parts?.index, v.index)
            XCTAssertEqual(parts?.epochLow, v.epoch & 15)
        }
    }

    /// The key provider's options are the Flutter app's (group_call_crypto.dart), byte for byte.
    func testCryptorOptionsMatchTheFlutterApp() {
        XCTAssertEqual(GroupCallCryptorOptions.ratchetSalt,
                       [0x61, 0x6e, 0x74, 0x65, 0x6e, 0x6e, 0x61, 0x2f, 0x73, 0x66, 0x72, 0x61, 0x6d, 0x65, 0x2f, 0x30,
                        0x20, 0x6c, 0x69, 0x62, 0x77, 0x65, 0x62, 0x72, 0x74, 0x63])
        XCTAssertEqual(GroupCallCryptorOptions.ratchetWindowSize, 0)
        XCTAssertEqual(GroupCallCryptorOptions.failureTolerance, -1)
        XCTAssertEqual(GroupCallCryptorOptions.keyRingSize, 16)
        XCTAssertFalse(GroupCallCryptorOptions.sharedKey)
        XCTAssertTrue(GroupCallCryptorOptions.discardFrameWhenCryptorNotReady)
    }
}

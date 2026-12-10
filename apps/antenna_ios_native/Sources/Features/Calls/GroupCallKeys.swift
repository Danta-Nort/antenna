// SPDX-License-Identifier: AGPL-3.0-only
// The keys of one group call for the frame cryptor (D-202, D-203, D-210; experimental), ported from
// lib/state/group_call_keys.dart with the same rotation rules (GROUP-CALLS-READY §3):
//
// 1. Every epoch change rotates: all participants' keys of the new epoch go in at key index `epoch % 16`, and this
//    device's senders switch to that index at once.
// 2. The previous epoch stays for decryption only, for `overlap` (2 s) and never past the next epoch; after a removal
//    not even that.
// 4. An index that comes round again (epoch + 16) is simply overwritten.
// 5. Leaving or the end of the call drops every key.
//
// A dropped key is overwritten with random bytes: the cryptor has no "remove", and a random key decrypts nothing.
// The key of each participant comes from the core in this process (`antenna_mobile_group_call_key`, D-203); the
// cryptor's options are `GroupCallCryptorOptions`, the same as the Flutter app's (group_call_crypto.dart), so a native
// iPhone and a Flutter phone read each other's frames.

import Foundation
import Security

/// One participant of the call: its SFU identity, leaf index and KID context.
struct CallKeyParticipant: Hashable, Sendable {
    var sid: String
    var index: UInt32
    var ctx: UInt64
    var you = false
}

/// Where a participant's key comes from: the core, in process. `nil` when the core refuses it (the group moved past
/// `epoch`, the leaf is nobody's, the node is out or locked).
protocol GroupCallKeySource: AnyObject {
    func key(group: String, epoch: UInt64, index: UInt32, ctx: UInt64) -> [UInt8]?
}

/// The core's C function (ffi.rs `antenna_mobile_group_call_key`), handed in by whoever links the core.
final class EmbeddedGroupCallKeys: GroupCallKeySource {
    typealias Fn = @convention(c) (UnsafePointer<CChar>?, UInt64, UInt32, UInt64, UnsafeMutablePointer<UInt8>?, Int64)
        -> Int64
    private let fn: Fn

    init(_ fn: Fn) { self.fn = fn }

    func key(group: String, epoch: UInt64, index: UInt32, ctx: UInt64) -> [UInt8]? {
        let cap = 64
        var out = [UInt8](repeating: 0, count: cap)
        defer { for i in out.indices { out[i] = 0 } }
        let n = group.withCString { g in out.withUnsafeMutableBufferPointer { fn(g, epoch, index, ctx, $0.baseAddress, Int64(cap)) } }
        guard n > 0, n <= cap else { return nil }
        return Array(out.prefix(Int(n)))
    }
}

/// The frame cryptor's side: keys per participant and index, and the index this device's senders encrypt with.
@MainActor
protocol FrameKeySink: AnyObject {
    func setKey(_ participantId: String, index: Int, key: [UInt8]) async
    func setSenderKeyIndex(_ index: Int) async
}

/// The key provider's options for group calls, exactly the Flutter app's (`groupCallKeyOptions`): per-participant
/// keys, 16 indices (an epoch's low 4 bits), HKDF-SHA256 with this salt, no ratchet, frames discarded without a key.
enum GroupCallCryptorOptions {
    static let ratchetSalt = Array("antenna/sframe/0 libwebrtc".utf8)
    static let ratchetWindowSize: Int32 = 0
    static let sharedKey = false
    static let failureTolerance: Int32 = -1
    static let keyRingSize: Int32 = 16
    static let discardFrameWhenCryptorNotReady = true
}

/// RFC 9605 §5.2 as D-202 uses it: `KID = (ctx << (S + E)) + (index << E) + (epoch % 16)` with E = 4 (the Rust
/// `antenna_groups::calls::kid`; the same refusals of an index or a context that does not fit).
enum SframeKid {
    static let epochBits: UInt32 = 4

    static func kid(context: UInt64, index: UInt32, epoch: UInt64, indexBits: UInt32) -> UInt64? {
        guard indexBits <= 32 else { return nil }
        if UInt64(index) >> UInt64(indexBits) != 0 { return nil }
        let shift = UInt64(indexBits + epochBits)
        if context >> (64 - shift) != 0 { return nil }
        return (context << shift) | (UInt64(index) << UInt64(epochBits)) | (epoch & ((1 << UInt64(epochBits)) - 1))
    }

    static func split(_ kid: UInt64, indexBits: UInt32) -> (context: UInt64, index: UInt32, epochLow: UInt64)? {
        guard indexBits <= 32 else { return nil }
        let e = UInt64(epochBits)
        let index = (kid >> e) & ((UInt64(1) << UInt64(indexBits)) - 1)
        return (kid >> (UInt64(indexBits) + e), UInt32(index), kid & ((1 << e) - 1))
    }
}

/// The key index of an epoch: its low 4 bits, as in the KID.
func keyIndexOf(_ epoch: UInt64) -> Int { Int(epoch % 16) }

@MainActor
final class GroupCallKeyring {
    typealias Source = (_ epoch: UInt64, _ index: UInt32, _ ctx: UInt64) -> [UInt8]?
    struct Slot: Hashable { var sid: String; var index: Int }

    private let source: Source
    private let sink: FrameKeySink
    private let overlap: Duration
    private let timer: (Duration, @escaping @MainActor () -> Void) -> Task<Void, Never>
    private let random: () -> [UInt8]

    private(set) var epoch: UInt64?
    private var slots: [UInt64: Set<Slot>] = [:]
    private var drops: [UInt64: Task<Void, Never>] = [:]
    private var keyed: [String: CallKeyParticipant] = [:]
    private var closed = false

    init(source: @escaping Source, sink: FrameKeySink, overlap: Duration = .seconds(2),
         timer: ((Duration, @escaping @MainActor () -> Void) -> Task<Void, Never>)? = nil,
         random: @escaping () -> [UInt8] = GroupCallKeyring.randomKey) {
        self.source = source
        self.sink = sink
        self.overlap = overlap
        self.timer = timer ?? { callTimer($0, $1) }
        self.random = random
    }

    nonisolated static func randomKey() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b
    }

    /// Every key now held, as (participant, key index).
    var held: Set<Slot> { slots.values.reduce(into: Set<Slot>()) { $0.formUnion($1) } }

    /// The call as it is in `epoch`: keys for every participant not keyed yet, and on a new epoch a full rotation.
    /// `removal`: the previous epoch's keys go at once. `false` when a key could not be had.
    @discardableResult
    func apply(_ epoch: UInt64, _ participants: [CallKeyParticipant], removal: Bool = false) async -> Bool {
        if closed { return false }
        let previous = self.epoch
        if let previous, epoch < previous { return true }
        let rotating = previous != epoch
        let index = keyIndexOf(epoch)
        if rotating {
            keyed.removeAll()
            for e in Array(slots.keys) where e != previous { await drop(e) }
        }
        var complete = true
        for p in participants {
            if keyed[p.sid] == p { continue }
            guard var key = source(epoch, p.index, p.ctx) else {
                complete = false
                continue
            }
            await sink.setKey(p.sid, index: index, key: key)
            for i in key.indices { key[i] = 0 }
            keyed[p.sid] = p
            slots[epoch, default: []].insert(Slot(sid: p.sid, index: index))
        }
        if rotating {
            self.epoch = epoch
            await sink.setSenderKeyIndex(index)
            if let previous {
                drops.removeValue(forKey: previous)?.cancel()
                if removal {
                    await drop(previous)
                } else {
                    drops[previous] = timer(overlap) { [weak self] in Task { await self?.drop(previous) } }
                }
            }
        }
        return complete
    }

    /// This device left the group or the call ended: every key goes.
    func close() async {
        if closed { return }
        closed = true
        for t in drops.values { t.cancel() }
        drops.removeAll()
        for e in Array(slots.keys) { await drop(e) }
        keyed.removeAll()
    }

    func drop(_ epoch: UInt64) async {
        drops.removeValue(forKey: epoch)?.cancel()
        guard let s = slots.removeValue(forKey: epoch) else { return }
        for slot in s {
            // Unless the same slot already holds a newer epoch's key
            if slots.values.contains(where: { $0.contains(slot) }) { continue }
            await sink.setKey(slot.sid, index: slot.index, key: random())
        }
    }
}

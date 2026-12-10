// SPDX-License-Identifier: AGPL-3.0-only
// The signalling connection to a group call's SFU (LiveKit, protocol 16; D-210), ported from the Flutter app's
// lib/protocol/src/sfu_signal.dart and sfu_proto.dart: one WebSocket per join, protobuf frames written and read by hand
// each way. The subset a group call needs: the join, the publisher's offer and the SFU's answer, the SFU's offer for
// the subscriber connection and its answer, trickle ICE for both, adding a track (marked end-to-end encrypted), muting
// it, the pings that keep the connection, the token the SFU renews, and leaving.
//
// What goes to the SFU: the join token (one room, one random identity), SDPs, ICE candidates, track IDs and kinds. No
// name, no member ID, no key: the frames are encrypted before they leave the device (D-202, D-210).

import Foundation

/// LiveKit's signalling protocol version this client speaks.
let sfuProtocol = 16

// MARK: protobuf, by hand

struct PbWriter {
    private(set) var bytes: [UInt8] = []

    private mutating func varint(_ v: UInt64) {
        var x = v
        while x > 0x7f {
            bytes.append(UInt8(x & 0x7f) | 0x80)
            x >>= 7
        }
        bytes.append(UInt8(x))
    }

    private mutating func key(_ field: Int, _ wire: Int) { varint(UInt64(field << 3 | wire)) }

    mutating func int64(_ field: Int, _ v: Int64) {
        if v == 0 { return }
        key(field, 0)
        varint(UInt64(bitPattern: v))
    }

    mutating func boolean(_ field: Int, _ v: Bool) { int64(field, v ? 1 : 0) }

    mutating func data(_ field: Int, _ v: [UInt8]) {
        key(field, 2)
        varint(UInt64(v.count))
        bytes += v
    }

    mutating func string(_ field: Int, _ v: String) {
        if v.isEmpty { return }
        data(field, Array(v.utf8))
    }

    mutating func message(_ field: Int, _ m: PbWriter) { data(field, m.bytes) }
}

struct PbError: Error {}

struct PbMessage {
    private var fields: [Int: [Any]] = [:]

    init(_ b: [UInt8]) throws {
        var i = 0
        func varint() throws -> UInt64 {
            var shift: UInt64 = 0
            var v: UInt64 = 0
            while true {
                guard i < b.count, shift <= 63 else { throw PbError() }
                let c = b[i]
                i += 1
                v |= UInt64(c & 0x7f) << shift
                if c & 0x80 == 0 { return v }
                shift += 7
            }
        }
        while i < b.count {
            let key = try varint()
            let field = Int(key >> 3)
            let value: Any
            switch key & 7 {
            case 0: value = Int64(bitPattern: try varint())
            case 1:
                guard i + 8 <= b.count else { throw PbError() }
                value = Array(b[i..<i + 8])
                i += 8
            case 2:
                let n = Int(try varint())
                guard n >= 0, i + n <= b.count else { throw PbError() }
                value = Array(b[i..<i + n])
                i += n
            case 5:
                guard i + 4 <= b.count else { throw PbError() }
                value = Array(b[i..<i + 4])
                i += 4
            default: throw PbError()
            }
            fields[field, default: []].append(value)
        }
    }

    func has(_ f: Int) -> Bool { fields[f] != nil }
    func int64(_ f: Int) -> Int64 { fields[f]?.last as? Int64 ?? 0 }
    func boolean(_ f: Int) -> Bool { int64(f) != 0 }
    func bytes(_ f: Int) -> [UInt8]? { fields[f]?.last as? [UInt8] }
    func string(_ f: Int) -> String { bytes(f).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    func message(_ f: Int) -> PbMessage? { bytes(f).flatMap { try? PbMessage($0) } }
    func messages(_ f: Int) -> [PbMessage] { (fields[f] ?? []).compactMap { ($0 as? [UInt8]).flatMap { try? PbMessage($0) } } }
}

// MARK: the messages

enum SfuTarget: Int, Sendable { case publisher = 0, subscriber = 1 }
enum SfuTrackType: Int, Sendable { case audio = 0, video = 1 }

struct SfuTrack: Equatable, Sendable {
    var sid: String
    var type: SfuTrackType
    var muted: Bool

    init(_ m: PbMessage) {
        sid = m.string(1)
        type = m.int64(2) == 1 ? .video : .audio
        muted = m.boolean(4)
    }
}

/// A participant as the SFU knows it: its SFU-assigned `sid` and the `identity` of its join token.
struct SfuParticipant: Equatable, Sendable {
    var sid: String
    var identity: String
    var disconnected: Bool
    var tracks: [SfuTrack]

    init(sid: String, identity: String, disconnected: Bool = false, tracks: [SfuTrack] = []) {
        self.sid = sid
        self.identity = identity
        self.disconnected = disconnected
        self.tracks = tracks
    }

    init(_ m: PbMessage) {
        sid = m.string(1)
        identity = m.string(2)
        disconnected = m.int64(3) == 3
        tracks = m.messages(4).map(SfuTrack.init)
    }
}

enum SfuResponse: Sendable {
    case join(participant: SfuParticipant, others: [SfuParticipant], pingTimeout: Int64, pingInterval: Int64)
    /// The SFU's answer to the publisher's offer, or its offer for the subscriber connection.
    case description(target: SfuTarget, type: String, sdp: String, id: Int64)
    /// One of the SFU's ICE candidates (JSON of `RTCIceCandidateInit`).
    case trickle(candidateInit: String, target: SfuTarget)
    case update([SfuParticipant])
    case trackPublished(cid: String, trackSid: String)
    case leave(canReconnect: Bool, reason: Int64)
    case refreshToken(String)
    case other

    /// Decodes one `SignalResponse`.
    static func decode(_ bytes: [UInt8]) throws -> SfuResponse {
        let m = try PbMessage(bytes)
        if let j = m.message(1) {
            return .join(participant: SfuParticipant(try j.message(2) ?? PbMessage([])),
                         others: j.messages(3).map(SfuParticipant.init), pingTimeout: j.int64(10),
                         pingInterval: j.int64(11))
        }
        if let a = m.message(2) { return .description(target: .publisher, type: "answer", sdp: a.string(2), id: a.int64(3)) }
        if let o = m.message(3) { return .description(target: .subscriber, type: "offer", sdp: o.string(2), id: o.int64(3)) }
        if let t = m.message(4) {
            return .trickle(candidateInit: t.string(1), target: t.int64(2) == 1 ? .subscriber : .publisher)
        }
        if let u = m.message(5) { return .update(u.messages(1).map(SfuParticipant.init)) }
        if let p = m.message(6) { return .trackPublished(cid: p.string(1), trackSid: p.message(2)?.string(1) ?? "") }
        if let l = m.message(8) { return .leave(canReconnect: l.boolean(1), reason: l.int64(2)) }
        if m.has(16) { return .refreshToken(m.string(16)) }
        return .other
    }
}

/// The `SignalRequest`s this client sends.
enum SfuRequest {
    private static func wrap(_ field: Int, _ inner: PbWriter) -> [UInt8] {
        var w = PbWriter()
        w.message(field, inner)
        return w.bytes
    }

    private static func description(_ type: String, _ sdp: String, _ id: Int64) -> PbWriter {
        var w = PbWriter()
        w.string(1, type)
        w.string(2, sdp)
        w.int64(3, id)
        return w
    }

    static func offer(_ sdp: String, id: Int64 = 0) -> [UInt8] { wrap(1, description("offer", sdp, id)) }
    static func answer(_ sdp: String, id: Int64 = 0) -> [UInt8] { wrap(2, description("answer", sdp, id)) }

    static func trickle(_ candidateInit: String, _ target: SfuTarget) -> [UInt8] {
        var w = PbWriter()
        w.string(1, candidateInit)
        w.int64(2, Int64(target.rawValue))
        return wrap(3, w)
    }

    /// Announces a track before the offer that carries it, marked end-to-end encrypted (`Encryption.Type` GCM).
    static func addTrack(cid: String, type: SfuTrackType, width: Int64 = 0, height: Int64 = 0) -> [UInt8] {
        var w = PbWriter()
        w.string(1, cid)
        w.string(2, type == .video ? "camera" : "microphone")
        w.int64(3, Int64(type.rawValue))
        w.int64(4, width)
        w.int64(5, height)
        w.int64(8, type == .video ? 1 : 2)
        w.int64(14, 1)
        return wrap(4, w)
    }

    static func mute(_ trackSid: String, muted: Bool) -> [UInt8] {
        var w = PbWriter()
        w.string(1, trackSid)
        w.boolean(2, muted)
        return wrap(5, w)
    }

    static func leave() -> [UInt8] { wrap(8, PbWriter()) }

    static func ping(_ timestampMs: Int64) -> [UInt8] {
        var w = PbWriter()
        w.int64(1, timestampMs)
        return wrap(16, w)
    }
}

/// The URL a join opens: the SFU's base URL with `/rtc`, the token and the protocol version.
func sfuJoinURL(_ base: String, token: String) -> URL? {
    let b = base.hasSuffix("/") ? String(base.dropLast()) : base
    guard var c = URLComponents(string: b) else { return nil }
    c.path += "/rtc"
    c.queryItems = [
        URLQueryItem(name: "access_token", value: token), URLQueryItem(name: "auto_subscribe", value: "1"),
        URLQueryItem(name: "protocol", value: "\(sfuProtocol)"), URLQueryItem(name: "sdk", value: "antenna"),
    ]
    return c.url
}

/// `RTCIceCandidateInit` as LiveKit's trickle carries it.
func sfuCandidateJSON(_ candidate: String, mid: String?, index: Int32?) -> String {
    var o: [String: Any] = ["candidate": candidate]
    o["sdpMid"] = mid ?? NSNull()
    o["sdpMLineIndex"] = index.map { NSNumber(value: $0) } ?? NSNull()
    let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    return String(decoding: d, as: UTF8.self)
}

/// One participant's signalling connection over URLSession's WebSocket.
@MainActor
final class SfuSignal {
    private let task: URLSessionWebSocketTask
    private var ping: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private(set) var closed = false
    private(set) var token: String
    private(set) var joined: SfuResponse?
    private var waiting: [SfuResponse] = []
    /// Everything after the join, in order; set once (what came before waits for it).
    var onResponse: ((SfuResponse) -> Void)? {
        didSet {
            let w = waiting
            waiting = []
            for r in w { onResponse?(r) }
        }
    }

    private init(_ task: URLSessionWebSocketTask, token: String) {
        self.task = task
        self.token = token
    }

    /// Connects with `token` and waits for the SFU's `join` (at most 15 s).
    static func connect(_ base: String, token: String) async throws -> SfuSignal {
        guard let url = sfuJoinURL(base, token: token) else { throw CoreError(code: "bad_request", message: "sfu url") }
        let task = URLSession.shared.webSocketTask(with: url)
        let s = SfuSignal(task, token: token)
        task.resume()
        let first: SfuResponse = try await withThrowingTaskGroup(of: SfuResponse.self) { g in
            g.addTask { try await s.readJoin() }
            g.addTask {
                try await Task.sleep(for: .seconds(15))
                throw CoreError(code: "timeout", message: "sfu: no join")
            }
            let r = try await g.next()!
            g.cancelAll()
            return r
        }
        s.joined = first
        if case .join(_, _, _, let every) = first, every > 0 {
            s.ping = Task { @MainActor [weak s] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(Int(every)))
                    s?.send(SfuRequest.ping(Int64(Date().timeIntervalSince1970 * 1000)))
                }
            }
        }
        s.reading = Task { @MainActor [weak s] in await s?.readLoop() }
        return s
    }

    private func frame() async throws -> [UInt8] {
        switch try await task.receive() {
        case .data(let d): return Array(d)
        case .string(let t): return Array(t.utf8)
        @unknown default: return []
        }
    }

    private func readJoin() async throws -> SfuResponse {
        while true {
            let r = try SfuResponse.decode(try await frame())
            if case .join = r { return r }
            waiting.append(r)
        }
    }

    private func readLoop() async {
        while !closed {
            guard let bytes = try? await frame() else { break }
            guard let r = try? SfuResponse.decode(bytes) else { continue }
            if case .refreshToken(let t) = r { token = t }
            if let f = onResponse { f(r) } else { waiting.append(r) }
        }
        done()
    }

    private func done() {
        if closed { return }
        closed = true
        ping?.cancel()
    }

    private func send(_ b: [UInt8]) {
        if closed { return }
        task.send(.data(Data(b))) { _ in }
    }

    func offer(_ sdp: String) { send(SfuRequest.offer(sdp)) }
    func answer(_ sdp: String, id: Int64) { send(SfuRequest.answer(sdp, id: id)) }
    func trickle(_ candidateInit: String, _ target: SfuTarget) { send(SfuRequest.trickle(candidateInit, target)) }
    func addTrack(_ cid: String, _ type: SfuTrackType) { send(SfuRequest.addTrack(cid: cid, type: type)) }
    func mute(_ trackSid: String, muted: Bool) { send(SfuRequest.mute(trackSid, muted: muted)) }

    /// Leaves and closes.
    func close() {
        if !closed { send(SfuRequest.leave()) }
        done()
        reading?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
    }
}

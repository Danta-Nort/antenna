// SPDX-License-Identifier: AGPL-3.0-only
// What a call did, for the report a person can send after a call (CALLS.md §2.9; lib/state/call_report.dart). The
// relay keeps no logs on purpose, so this is the only account of a failed call. Privacy by construction: everything
// is a number, a time or a word from a closed list; a candidate, a stats report or a device fact is read field by field
// and only the allowed words are kept, so no address, port, relay name, credential, name or message reaches the text.

import Foundation

private let candidateTypes: Set<String> = ["host", "srflx", "prflx", "relay"]
private let transports: Set<String> = ["udp", "tcp", "tls"]

private func pathKind(_ type: Any?, _ proto: Any?, _ relayProto: Any? = nil) -> String {
    let t = (type as? String).flatMap { candidateTypes.contains($0) ? $0 : nil } ?? "other"
    let p = (proto as? String).flatMap { transports.contains($0) ? $0 : nil } ?? "other"
    if t == "relay", let r = relayProto as? String, transports.contains(r) { return "\(t)/\(p) via \(r)" }
    return "\(t)/\(p)"
}

/// The kind of a candidate line (`host/udp`, `relay/tcp`), never its address.
func candidateKind(_ line: String) -> String {
    let f = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    let typ = f.firstIndex(of: "typ")
    return pathKind(typ.flatMap { $0 + 1 < f.count ? f[$0 + 1] : nil }, f.count > 2 ? f[2].lowercased() : nil)
}

/// A relay URL as its scheme and transport only (`turns/tcp`).
func relayKind(_ url: String) -> String {
    let scheme = url.split(separator: ":").first.map { $0.lowercased() } ?? ""
    let s = ["turn", "turns", "stun", "stuns"].contains(scheme) ? scheme : "other"
    var t: String?
    if let r = url.range(of: "transport=(udp|tcp)", options: [.regularExpression, .caseInsensitive]) {
        t = String(url[r]).split(separator: "=").last.map { $0.lowercased() }
    }
    return "\(s)/\(t ?? (s.hasSuffix("s") ? "tcp" : "udp"))"
}

/// The path's kinds and counts out of WebRTC's statistics; no address, port or relay name.
struct CallPathFacts: Equatable, Sendable {
    var local: [String: Int] = [:]
    var remote: [String: Int] = [:]
    var pairs: [String: Int] = [:]
    var selected: String?
    var rttMs: Int?
    var bytesSent: Int?
    var bytesReceived: Int?
    var network: String?

    static func from(_ reports: [(id: String, type: String, values: [String: Any])]) -> CallPathFacts {
        var byId: [String: [String: Any]] = [:]
        for r in reports { byId[r.id] = r.values }
        var f = CallPathFacts()
        var selectedId: String?
        let networks: Set<String> = ["wifi", "cellular", "ethernet", "vpn", "loopback", "unknown"]
        let states: Set<String> = ["frozen", "waiting", "in-progress", "succeeded", "failed"]
        for r in reports {
            let v = r.values
            switch r.type {
            case "local-candidate":
                f.local[pathKind(v["candidateType"], v["protocol"], v["relayProtocol"]), default: 0] += 1
                if f.network == nil, let n = v["networkType"] as? String, networks.contains(n) { f.network = n }
            case "remote-candidate":
                f.remote[pathKind(v["candidateType"], v["protocol"]), default: 0] += 1
            case "candidate-pair":
                let s = (v["state"] as? String).flatMap { states.contains($0) ? $0 : nil } ?? "other"
                f.pairs[s, default: 0] += 1
                if selectedId == nil, (v["nominated"] as? NSNumber)?.boolValue == true, v["state"] as? String == "succeeded" {
                    selectedId = r.id
                }
            case "transport":
                if let id = v["selectedCandidatePairId"] as? String, !id.isEmpty { selectedId = id }
                if let n = v["bytesSent"] as? NSNumber { f.bytesSent = n.intValue }
                if let n = v["bytesReceived"] as? NSNumber { f.bytesReceived = n.intValue }
            default: break
            }
        }
        if let sid = selectedId, let pair = byId[sid] {
            let l = (pair["localCandidateId"] as? String).flatMap { byId[$0] } ?? [:]
            let rm = (pair["remoteCandidateId"] as? String).flatMap { byId[$0] } ?? [:]
            f.selected = "\(pathKind(l["candidateType"], l["protocol"], l["relayProtocol"])) → "
                + pathKind(rm["candidateType"], rm["protocol"])
            if let t = pair["currentRoundTripTime"] as? NSNumber { f.rttMs = Int((t.doubleValue * 1000).rounded()) }
        }
        return f
    }
}

/// Who ended a call, for the report.
enum CallEndedBy: String, Sendable { case person, system, daemon, path, app }

/// The steps of one call: times after its start, counts of candidate kinds, the relays' kinds.
final class CallTrace {
    let startedAt = Date()
    private let clock = ContinuousClock.now
    private(set) var marks: [(String, Int)] = []
    var sent: [String: Int] = [:]
    var received: [String: Int] = [:]
    var relays: [String] = []
    var offerReached: Bool?
    var startError: String?
    var endedBy: CallEndedBy?
    var iceRestarts = 0
    var path: CallPathFacts?
    var lastPath: CallPathFacts?

    private var elapsedMs: Int {
        let d = ContinuousClock.now - clock
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// The first time of a step (a step marked again keeps its first time).
    func mark(_ step: String) {
        if !marks.contains(where: { $0.0 == step }) { marks.append((step, elapsedMs)) }
    }

    func has(_ step: String) -> Bool { marks.contains { $0.0 == step } }

    func keepPath(_ f: CallPathFacts) { if !f.pairs.isEmpty { lastPath = f } }
    func countSent(_ c: CallCandidate) { sent[candidateKind(c.candidate), default: 0] += 1 }
    func countReceived(_ c: CallCandidate) { received[candidateKind(c.candidate), default: 0] += 1 }
    func setRelays(_ servers: [IceServer]) { relays = servers.flatMap { $0.urls.map(relayKind) } }
}

/// Device facts kept only in their expected shapes.
func safeDeviceFacts(_ raw: [String: String]) -> [String: String] {
    var out: [String: String] = [:]
    func keep(_ key: String, _ pattern: String) {
        if let v = raw[key], v.range(of: pattern, options: .regularExpression) != nil { out[key] = v }
    }
    keep("build", #"^\d{1,12}$"#)
    keep("os", #"^(iOS|iPadOS|macOS|Android) \d{1,3}(\.\d{1,3}){0,2}$"#)
    keep("device", #"^(iPhone|iPad|iPod|Mac|arm|x86_)[A-Za-z0-9_]{0,10}(,\d{1,3})?$"#)
    keep("network", #"^(wifi|cellular|wired|other|none)( low-data)?$"#)
    return out
}

private func word(_ s: String) -> String { s.range(of: #"^[a-z0-9_]{1,32}$"#, options: .regularExpression) != nil ? s : "other" }

/// The report's text (format 1, as the Flutter app writes it).
func callReport(trace: CallTrace, outgoing: Bool, video: Bool, relayOnly: Bool, reason: String, callId: String?,
                device: [String: String], appVersion: String) -> String {
    let d = safeDeviceFacts(device)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let t = cal.dateComponents([.year, .month, .day, .hour, .minute], from: trace.startedAt)
    func two(_ n: Int?) -> String { String(format: "%02d", n ?? 0) }
    func counts(_ m: [String: Int]) -> String {
        m.isEmpty ? "none" : m.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    }
    let ref = callId.flatMap { $0.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil ? String($0.prefix(8)) : nil } ?? "none"
    let reached: String
    if !outgoing {
        reached = "n/a (incoming)"
    } else {
        switch trace.offerReached {
        case true?: reached = "yes"
        case false?: reached = "no" + (trace.startError.map { " (\(word($0)))" } ?? "")
        case nil: reached = "not confirmed"
        }
    }
    var lines = [
        "format: 1",
        "app: \(appVersion) (build \(d["build"] ?? "unknown"), native)",
        "system: \(d["os"] ?? "unknown")\(d["device"].map { ", \($0)" } ?? "")",
        "network: \(d["network"] ?? trace.path?.network ?? "unknown")",
        "call: \(outgoing ? "outgoing" : "incoming") \(video ? "video" : "voice"), ref \(ref), "
            + "started \(t.year ?? 0)-\(two(t.month))-\(two(t.day)) \(two(t.hour)):\(two(t.minute)) UTC",
        "ended: \(word(reason)) (by \(trace.endedBy?.rawValue ?? "unknown"))",
        "offer reached the contact: \(reached)",
        "relay only: \(relayOnly ? "yes" : "no")",
        "relays given: \(trace.relays.isEmpty ? "none" : trace.relays.joined(separator: ", "))",
        "steps (ms after start): \(trace.marks.isEmpty ? "none" : trace.marks.map { "\($0.0) \($0.1)" }.joined(separator: ", "))",
    ]
    if trace.iceRestarts > 0 { lines.append("ice restarts: \(trace.iceRestarts)") }
    lines.append("candidates sent: \(counts(trace.sent))")
    lines.append("candidates received: \(counts(trace.received))")
    if let p = trace.path {
        lines += [
            "local candidates (stats): \(counts(p.local))",
            "remote candidates (stats): \(counts(p.remote))",
            "pairs: \(counts(p.pairs))",
            "selected pair: \(p.selected ?? "none")\(p.rttMs.map { ", rtt \($0) ms" } ?? "")",
            "bytes: sent \(p.bytesSent ?? 0), received \(p.bytesReceived ?? 0)",
        ]
    } else {
        lines.append("stats: none (no media path was opened)")
    }
    return lines.joined(separator: "\n")
}

// SPDX-License-Identifier: AGPL-3.0-only
// What a call's SDP says about how the contact sends to this side (CALLS.md §2.6; lib/host/call_video.dart `tuneSdp`
// line for line): video codecs start at 1 Mbit/s, Opus is asked for in-band FEC and DTX. Only `a=fmtp` lines of known
// codecs are touched; every other line, the fingerprint and the candidates included, passes as it is.

import Foundation

enum CallSDP {
    /// The bitrate video starts at before libwebrtc's estimate has measured the path, kbit/s.
    static let videoStartKbps = 1000
    static let videoCodecs: Set<String> = ["H264", "H265", "VP8", "VP9", "AV1"]

    static func tune(_ sdp: String) -> String {
        let eol = sdp.contains("\r\n") ? "\r\n" : "\n"
        var out: [String] = []
        var section: [String] = []
        for l in sdp.components(separatedBy: eol) {
            if l.hasPrefix("m=") {
                out += tuneSection(section)
                section = []
            }
            section.append(l)
        }
        out += tuneSection(section)
        return out.joined(separator: eol)
    }

    private static func match(_ l: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) else { return nil }
        return (1..<m.numberOfRanges).map { i in Range(m.range(at: i), in: l).map { String(l[$0]) } ?? "" }
    }

    private static func tuneSection(_ lines: [String]) -> [String] {
        let video = lines.first?.hasPrefix("m=video") ?? false
        let audio = lines.first?.hasPrefix("m=audio") ?? false
        if !video && !audio { return lines }
        var names: [String: String] = [:]
        for l in lines {
            if let g = match(l, #"^a=rtpmap:(\d+) ([^/\s]+)/"#) { names[g[0]] = g[1].uppercased() }
        }
        var want: [String: String] = [:]
        for (pt, name) in names {
            if audio, name == "OPUS" { want[pt] = "useinbandfec=1;usedtx=1" }
            if video, videoCodecs.contains(name) { want[pt] = "x-google-start-bitrate=\(videoStartKbps)" }
        }
        return withFmtp(lines, want)
    }

    /// `lines` with each payload type of `want` carrying its parameters; a parameter already named keeps its value.
    private static func withFmtp(_ lines: [String], _ want: [String: String]) -> [String] {
        var out: [String] = []
        var done = Set<String>()
        for l in lines {
            if let g = match(l, #"^a=fmtp:(\d+) (.*)$"#), let w = want[g[0]] {
                var params = g[1]
                for p in w.split(separator: ";") {
                    let key = p.split(separator: "=").first.map(String.init) ?? ""
                    let has = params.split(separator: ";").contains {
                        $0.trimmingCharacters(in: .whitespaces).split(separator: "=").first.map(String.init) == key
                    }
                    if !has { params += ";\(p)" }
                }
                out.append("a=fmtp:\(g[0]) \(params)")
                done.insert(g[0])
                continue
            }
            out.append(l)
        }
        var result: [String] = []
        for l in out {
            result.append(l)
            if let g = match(l, #"^a=rtpmap:(\d+) "#), let w = want[g[0]], !done.contains(g[0]) {
                result.append("a=fmtp:\(g[0]) \(w)")
            }
        }
        return result
    }
}

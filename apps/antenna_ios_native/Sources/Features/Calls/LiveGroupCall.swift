// SPDX-License-Identifier: AGPL-3.0-only
// Debug builds: the native app as a member of tools/groupcall-rig (rig.py --ios --ios-native, ios_native_side.sh), the
// counterpart of the Flutter app's integration_test/group_call_live_test.dart. After the PIN made the node, it pairs
// with Alice's invite (`link`, the code from `sas`), accepts the group, sets the rig's SFU, and joins the call Alice
// starts through the app's own group call path (GroupCallManager, WebRTCGroupCall, the frame cryptor keyed from the
// core in this process). Only the address the engine dials is the rig's (the SFU on the Mac's loopback through the
// tunnel), and the simulator's missing camera is a drawn pattern (`-live-sim-camera`). Every second it reads each
// participant's decoded video frames (a frame decodes only after its cryptor decrypted it) and the epoch, and at the
// end writes its report in the Mac member's shape to `iphone.json`. Files in the run folder (the simulator reads the
// Mac's): ready, joined, done, iphone.json, side.log.
//   -live-group-dir <run> -live-group-sfu ws://127.0.0.1:<port> -live-group-seconds <n> -live-pin <PIN>

#if DEBUG || LIVE_HOOKS
import Foundation

@MainActor
enum LiveGroupCall {
    static let sfuURL = "wss://sfu.example.com"
    static let sfuKey = "APIrig"

    /// The engine dialling the rig's SFU instead of the address the call names; everything else is the engine's.
    final class RigEngine: GroupCallEngine {
        let url: String
        let inner = WebRTCGroupCallEngine()
        init(url: String) { self.url = url }
        func connect(_ c: GroupCallConnect) async throws -> GroupCallMedia {
            var c = c
            c.sfu = url
            return try await inner.connect(c)
        }
    }

    static func arg(_ name: String) -> String? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    static func run(_ calls: CallManager, core: any CoreCalling) async {
        guard let dir = arg("-live-group-dir"), let sfu = arg("-live-group-sfu"), let pin = arg("-live-pin") else { return }
        let seconds = Int(arg("-live-group-seconds") ?? "60") ?? 60
        let run = URL(fileURLWithPath: dir)
        func log(_ s: String) {
            NSLog("ANTENNA_LIVE: %@", s)
            let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
            let f = run.appendingPathComponent("side.log")
            if let h = try? FileHandle(forWritingTo: f) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: f)
            }
        }
        func touch(_ name: String) { try? Data().write(to: run.appendingPathComponent(name)) }
        func file(_ name: String, minutes: Double = 30) async -> String? {
            let end = Date().addingTimeInterval(minutes * 60)
            while Date() < end {
                if FileManager.default.fileExists(atPath: run.appendingPathComponent("cancel").path) { return nil }
                if let s = try? String(contentsOf: run.appendingPathComponent(name), encoding: .utf8) {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            return nil
        }
        var report: [String: Any] = [
            "name": "iphone", "cryptor": "libwebrtc FrameCryptor (WebRTC SDK, iOS, the native app)",
            "epochs": [Int](), "epoch_at_ms": [Int](), "errors": [String](),
        ]
        var senders: [String: [String: Int]] = [:]
        let started = ContinuousClock.now
        func ms() -> Int {
            let d = ContinuousClock.now - started
            return Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
        }
        func fail(_ e: String) {
            log("error: \(e)")
            report["errors"] = (report["errors"] as? [String] ?? []) + [e]
        }
        defer {
            report["senders"] = senders
            if let data = try? JSONSerialization.data(withJSONObject: report) {
                try? data.write(to: run.appendingPathComponent("iphone.json.part"))
                try? FileManager.default.removeItem(at: run.appendingPathComponent("iphone.json"))
                try? FileManager.default.moveItem(at: run.appendingPathComponent("iphone.json.part"),
                                                  to: run.appendingPathComponent("iphone.json"))
            }
            log("done")
            touch("done")
        }

        // The node is made once the PIN was typed: the core answers then
        while (try? await core.call("group_list", [:])) == nil {
            try? await Task.sleep(for: .seconds(1))
        }
        log("node created")
        touch("ready")

        // Alice's invite and its code
        guard let link = await file("link") else { return fail("no link") }
        do {
            let d = try await EmbeddedCore.shared.dialog("join", [
                "link": .string(link), "trust": 3, "label": "alice", "connect_timeout_ms": 120_000,
                "password": .string(pin),
            ])
            let inputs = Task { @MainActor in
                for await e in d.events where e["kind"]?.string == "need_input" && e["what"]?.string == "sas_code" {
                    log("code asked")
                    guard let code = await file("sas") else { return }
                    try? d.send(["input": ["sas_code": ["code": .string(code)]]])
                }
            }
            _ = try await d.result()
            inputs.cancel()
            log("paired")
        } catch {
            return fail("pairing: \(error)")
        }

        // The group: Alice's invitation, accepted; then the SFU every member sets
        var gid: String?
        let waitGroup = Date().addingTimeInterval(600)
        while gid == nil, Date() < waitGroup {
            if case .array(let gs)? = (try? await core.call("group_list", [:]))?["groups"] {
                for g in gs where g["name"]?.string == "Rig" && g["status"]?.string == "invited" {
                    gid = g["group_id"]?.string
                }
            }
            if gid == nil { try? await Task.sleep(for: .seconds(1)) }
        }
        guard let gid else { return fail("no group invitation") }
        do {
            _ = try await core.call("group_accept", ["group": .string(gid)])
            log("in the group")
            guard let secret = await file("sfu-secret") else { return fail("no sfu secret") }
            _ = try await core.call("group_call_sfu", ["url": .string(sfuURL), "key": .string(sfuKey),
                                                      "secret": .string(secret)])
            calls.group.engine = RigEngine(url: sfu)
            await calls.group.refreshSfu()
            log("joined")
            touch("joined")
        } catch {
            return fail("group: \(error)")
        }

        // Alice starts the call: this member joins it through the app's own path
        var callId: String?
        let waitCall = Date().addingTimeInterval(900)
        while callId == nil, Date() < waitCall {
            if FileManager.default.fileExists(atPath: run.appendingPathComponent("cancel").path) { return fail("cancelled") }
            callId = (try? await core.groupCalls(group: gid))?.first { $0.running }?.callId
            if callId == nil { try? await Task.sleep(for: .milliseconds(500)) }
        }
        guard let callId else { return fail("no call") }
        let joinAt = ms()
        await calls.group.join(gid, callId: callId, video: true)
        guard let s = calls.group.session, s.stage == .live else {
            return fail("the call did not go live: \(String(describing: calls.group.session?.end))")
        }
        report["identity"] = s.identity ?? ""
        report["join_ms"] = ms() - joinAt
        log("live in the call as \(s.identity ?? "?")")

        var epoch = s.epoch
        var epochs = [Int(epoch ?? 0)]
        var epochAt = 0
        var epochTimes: [Int] = []
        let end = ms() + seconds * 1000
        let liveAt = ms()
        while ms() < end, s.stage == .live {
            try? await Task.sleep(for: .seconds(1))
            // The screen as the test's screenshot (12 s after this point) catches it
            if report["tiles_at_14s"] == nil, ms() - liveAt >= 14000, let media = s.media as? WebRTCGroupCall {
                report["tiles_at_14s"] = media.tileFacts()
            }
            if s.epoch != epoch {
                epoch = s.epoch
                epochAt = ms()
                epochs.append(Int(epoch ?? 0))
                epochTimes.append(epochAt)
                log("epoch \(epoch ?? 0)")
            }
            guard let media = s.media as? WebRTCGroupCall else { continue }
            for (who, decoded) in await media.decodedFrames() {
                var st = senders[who] ?? ["decoded": 0, "first_decoded_ms": 0, "decoded_at_epoch_event": -1,
                                          "first_decoded_after_epoch_ms": 0]
                let before = st["decoded"]!
                if decoded > 0, st["first_decoded_ms"] == 0 { st["first_decoded_ms"] = ms() - joinAt }
                if epochAt > 0, st["decoded_at_epoch_event"]! < 0 { st["decoded_at_epoch_event"] = before }
                if epochAt > 0, ms() - epochAt >= 3000, st["decoded_3s_after_epoch"] == nil {
                    st["decoded_3s_after_epoch"] = decoded
                }
                if epochAt > 0, st["first_decoded_after_epoch_ms"] == 0, decoded > st["decoded_at_epoch_event"]! {
                    st["first_decoded_after_epoch_ms"] = ms() - epochAt
                }
                if decoded > before { st["decoded"] = decoded }
                senders[who] = st
            }
        }
        report["epochs"] = epochs
        report["epoch_at_ms"] = epochTimes
        // What the tiles drew: the pictures on screen, not only the decoder's count
        if let media = s.media as? WebRTCGroupCall {
            report["drawn"] = media.framesDrawn()
            report["tiles_end"] = media.tileFacts()
        }
        if s.stage != .live { fail("ended early: \(String(describing: s.end))") }
        await calls.group.leave()
        log("left the call")
    }
}
#endif

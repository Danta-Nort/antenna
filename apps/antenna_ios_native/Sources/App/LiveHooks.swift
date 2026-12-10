// SPDX-License-Identifier: AGPL-3.0-only
// Debug builds, and the Release build of the timing run (LIVE_HOOKS, live-m1-sim.sh): the live test's join
// (UITests/LiveM1UITests.swift, live-m1.py). The test hands the app a computer's invite link and the PIN it typed at
// the gate, and the app joins once it is unlocked: `join {link, trust: 3, label, connect_timeout_ms, password: <PIN>}` (CONTROL §41), as the Flutter
// app's join dialog does.
//   -live-join <link> -live-label <label> -live-pin <PIN>

#if DEBUG || LIVE_HOOKS
import Foundation

enum LiveHooks {
    @MainActor
    static func run(state: AppState) async {
        guard let link = Launch.value("-live-join"), let pin = Launch.value("-live-pin") else { return }
        let label = Launch.value("-live-label") ?? "computer"
        // Joined already (a second launch of the same test): nothing to do
        if state.chats.contains(where: { $0.contact.handle == label }) { return }
        do {
            let d = try await EmbeddedCore.shared.dialog("join", [
                "link": .string(link), "trust": 3, "label": .string(label), "connect_timeout_ms": 120_000,
                "password": .string(pin),
            ])
            let reply = try await d.result()
            NSLog("antenna live: joined (%@)", reply["state"]?.string ?? "?")
        } catch {
            NSLog("antenna live: join failed: %@", String(describing: error))
        }
        await state.reload()
    }
}
#endif

#if DEBUG || LIVE_HOOKS
import Foundation

/// Device runs: a launch by the system (a VoIP push, a notification, a tap on the banner) has no console. Once a run
/// was started with `-live-call-stats`, later launches without it write their log lines (NSLog and the core's) to
/// Library/Caches/live-log/app-<time>.log in the app's container, which the run copies back.
enum LiveLogFile {
    static var on: Bool { UserDefaults.standard.bool(forKey: "liveCallStats") }

    static func start() {
        if ProcessInfo.processInfo.arguments.contains("-live-call-stats") {
            UserDefaults.standard.set(true, forKey: "liveCallStats")
            return
        }
        guard on else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live-log", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("app-\(Int(Date().timeIntervalSince1970)).log").path
        // NSLog writes to stderr as well when this is set, as under a debugger's console
        setenv("OS_ACTIVITY_DT_MODE", "YES", 1)
        setenv("CFLOG_FORCE_STDERR", "1", 1)
        guard freopen(file, "a", stderr) != nil else { return }
        setvbuf(stderr, nil, _IOLBF, 0)
        NSLog("antenna live: log file for a launch by the system (%@)", ProcessInfo.processInfo.arguments.joined(separator: " "))
    }
}
#endif

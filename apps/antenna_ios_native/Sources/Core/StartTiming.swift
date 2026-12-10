// SPDX-License-Identifier: AGPL-3.0-only
// How long the way to the first screen of messages takes, from the process's start (the kernel's own start time, so the
// launch before `main` counts): the core started, its state known, the node open, the first `chats` and the first
// `history` reply. Each step once per process, in the log as `antenna-timing <step> <ms>` (live-m1-sim.sh collects
// them), never with any content. The numbers for "open from a notification with the messages in the first frame"
// (PARITY row 42) start here.

import Darwin
import Foundation

enum StartTiming {
    /// The process's start, in seconds since 1970 (sysctl `kern.proc.pid`), or now when it cannot be read.
    static let processStart: Double = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: Set<String> = []

    /// Logs `step` with the milliseconds since the process started, the first time only.
    static func mark(_ step: String) {
        let first = lock.withLock { seen.insert(step).inserted }
        guard first else { return }
        let ms = Int((Date().timeIntervalSince1970 - processStart) * 1000)
        NSLog("antenna-timing %@ %ld", step, ms)
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The app's crash and hang reports (CrashReports.swift): MetricKit's call stack tree becomes a short summary with the
// crashed thread's frames and nothing of the person's; reports are kept once each, at most `keep`, and go to Support
// in one message, after which none is pending. MetricKit delivers nothing in a simulator, so the reports here are
// made as MetricKit's would be.

import XCTest
@testable import AntennaNative

@MainActor
final class CrashReportsTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// A call stack tree as MetricKit writes it: two threads, the second attributed (crashed), frames nested.
    private func tree(_ names: [String]) -> Data {
        var frame: [String: Any]? = nil
        for (i, n) in names.enumerated().reversed() {
            var f: [String: Any] = ["binaryName": n, "binaryUUID": "UUID", "offsetIntoBinaryTextSegment": 100 + i,
                                    "address": 4096 + i, "sampleCount": 1]
            if let frame { f["subFrames"] = [frame] }
            frame = f
        }
        let other: [String: Any] = ["threadAttributed": false,
                                    "callStackRootFrames": [["binaryName": "libsystem", "offsetIntoBinaryTextSegment": 1]]]
        let crashed: [String: Any] = ["threadAttributed": true, "callStackRootFrames": [frame!]]
        return try! JSONSerialization.data(withJSONObject: ["callStacks": [other, crashed], "callStackPerThread": true])
    }

    private func crash(_ at: TimeInterval, frames: [String] = ["Antenna", "SwiftUI", "UIKitCore"]) -> AppDiagnostic {
        AppDiagnostic(kind: "crash", build: "264470000", exceptionType: 1, signal: 11, reason: "Namespace SIGNAL",
                      hangSeconds: nil, at: Date(timeIntervalSince1970: at), stackJSON: tree(frames))
    }

    func testTheSummaryShowsTheCrashedThreadOnly() {
        let s = CrashReports.summary(crash(1_796_806_690))
        XCTAssertTrue(s.hasPrefix("crash · build 264470000"), s)
        XCTAssertTrue(s.contains("signal 11"))
        XCTAssertTrue(s.contains("0 Antenna + 100"))
        XCTAssertTrue(s.contains("2 UIKitCore + 102"))
        XCTAssertFalse(s.contains("libsystem"), "only the crashed thread")
    }

    func testReportsAreKeptOnceAtMostTenAndGoToSupportInOneMessage() {
        let r = CrashReports(folder: folder)
        XCTAssertNil(r.messageForSupport(), "nothing pending")
        r.keepPending(crash(100))
        r.keepPending(crash(100))
        XCTAssertEqual(r.pendingTexts().count, 1, "the same report once")
        for i in 1...12 { r.keepPending(crash(Double(100 + i), frames: ["Antenna", "F\(i)"])) }
        XCTAssertEqual(r.pendingTexts().count, CrashReports.keep, "at most keep, the oldest go")
        let message = r.messageForSupport() ?? ""
        XCTAssertTrue(message.contains("automatic report (\(CrashReports.keep))"), message)
        XCTAssertTrue(message.contains("F12"), "the newest is kept")
        r.markSent()
        XCTAssertNil(r.messageForSupport(), "sent: none pending")
    }

    func testAHangIsSummarisedWithItsLength() {
        let h = AppDiagnostic(kind: "hang", build: "264470000", exceptionType: nil, signal: nil, reason: nil,
                              hangSeconds: 3.25, at: Date(timeIntervalSince1970: 1_796_806_690), stackJSON: tree(["Antenna"]))
        XCTAssertTrue(CrashReports.summary(h).contains("hang · build 264470000"))
        XCTAssertTrue(CrashReports.summary(h).contains("3.2 s") || CrashReports.summary(h).contains("3.3 s"))
    }
}

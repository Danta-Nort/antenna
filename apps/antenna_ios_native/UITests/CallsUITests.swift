// SPDX-License-Identifier: AGPL-3.0-only
// The calls' screens on the fake core (`-core fake`, Fixtures/call-demo.json): the Calls tab with the history, an
// incoming call answered and ended, an outgoing call that connects, and the family's wake. Muted (`-UITestsMuted YES`).
// Screenshots go to SHOTS_DIR as `calls-<name>.png` and into the result bundle.

import XCTest

final class CallsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = "calls-\(name)"
        a.lifetime = .keepAlways
        add(a)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("calls-\(name).png"))
        }
    }

    /// Any element with this identifier (a button, a text, a group): what SwiftUI makes of it is not the test's concern.
    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// Waits for `id`; on a miss the screen is kept (`calls-miss-<id>`) before the test fails.
    private func wait(_ app: XCUIApplication, _ id: String, _ timeout: TimeInterval = 10) -> Bool {
        if el(app, id).waitForExistence(timeout: timeout) { return true }
        shot("miss-\(id)")
        return false
    }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-core", "fake", "-UITestsMuted", "YES", "-screen", "calls"] + extra
        app.launch()
        return app
    }

    func testCallsTabShowsTheHistory() {
        let app = launch([])
        let list = app.descendants(matching: .any)["calls-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Ryan Brooks"].exists || app.staticTexts.matching(identifier: "Ryan Brooks").count > 0
                      || app.buttons.containing(NSPredicate(format: "label CONTAINS 'Ryan'")).count > 0)
        sleep(2) // the replayed missed call arrives
        shot("tab")
    }

    func testAnIncomingCallIsAnsweredAndEnded() {
        let app = launch(["-calls-demo", "incoming"])
        let accept = el(app, "call-accept")
        XCTAssertTrue(wait(app, "call-accept", 12))
        XCTAssertTrue(el(app, "call-decline").exists)
        shot("incoming")
        accept.tap()
        XCTAssertTrue(wait(app, "call-timer", 10), "connected: the time runs")
        XCTAssertTrue(el(app, "call-mute").exists)
        XCTAssertTrue(wait(app, "call-emoji", 5), "the call's 4 emoji")
        let muteName = el(app, "call-mute").label
        el(app, "call-mute").tap()
        sleep(1)
        XCTAssertEqual(el(app, "call-mute").label, muteName, "a control keeps its name; the state is its fill")
        let mute = el(app, "call-mute")
        XCTAssertTrue(mute.isSelected || (mute.value as? String) == "1", "muted: the switch is on (value \(String(describing: mute.value)))")
        shot("connected")
        el(app, "call-end").tap()
        XCTAssertTrue(wait(app, "call-ended", 5))
        shot("ended")
        XCTAssertTrue(el(app, "call-report-show").exists, "a call that connected offers its quality report")
        el(app, "call-close").tap()
        XCTAssertTrue(app.descendants(matching: .any)["calls-list"].waitForExistence(timeout: 5))
    }

    func testAnOutgoingCallRingsAndConnects() {
        let app = launch(["-calls-demo", "outgoing"])
        XCTAssertTrue(wait(app, "call-end", 10))
        shot("calling")
        XCTAssertTrue(wait(app, "call-timer", 10))
        shot("outgoing-connected")
        el(app, "call-end").tap()
        XCTAssertTrue(wait(app, "call-ended", 5))
    }

    func testTheFamilyWakeRings() {
        let app = launch(["-calls-demo", "ring"])
        let ok = el(app, "ring-ok")
        XCTAssertTrue(wait(app, "ring-ok", 12))
        XCTAssertTrue(el(app, "ring-answer").exists)
        XCTAssertTrue(el(app, "ring-dismiss").exists)
        shot("ring")
        el(app, "ring-dismiss").tap()
        XCTAssertFalse(el(app, "ring-ok").waitForExistence(timeout: 2))
    }

    /// Emily asks to record the call: what would be recorded and the rule, Allow, the red dot with Stop, and after the
    /// call the one choice, Send my recording (the fake core's demo; its recorder writes nothing).
    func testARecordingIsAllowedStoppedAndSentAfterTheCall() {
        let app = launch(["-calls-demo", "record"])
        XCTAssertTrue(wait(app, "record-allow", 15))
        XCTAssertTrue(el(app, "record-kind-voice").exists)
        XCTAssertTrue(el(app, "record-deny").exists)
        shot("record-ask")
        el(app, "record-allow").tap()
        XCTAssertTrue(wait(app, "record-stop", 8), "everyone agreed: the red dot with Stop")
        shot("record-on")
        el(app, "record-stop").tap()
        XCTAssertTrue(wait(app, "record-note", 5), "Recording stopped")
        XCTAssertFalse(el(app, "record-stop").exists)
        el(app, "call-end").tap()
        XCTAssertTrue(wait(app, "call-ended", 5))
        el(app, "call-close").tap()
        XCTAssertTrue(wait(app, "record-send", 10), "after the call: send my recording or not")
        XCTAssertTrue(el(app, "record-dont-send").exists)
        sleep(1) // the sheet settles
        shot("record-choice")
        el(app, "record-send").tap()
        let gone = el(app, "record-send").waitForNonExistence(timeout: 5)
        XCTAssertTrue(gone, "chosen: the choice is gone")
    }
}

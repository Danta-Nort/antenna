// SPDX-License-Identifier: AGPL-3.0-only
// A live 1:1 call both ways between the app on the real core in a simulator and a node next to it that runs a
// headless WebRTC peer (tools/calls-check `peer`), driven by live-calls-run.sh: the computer's invite joined as in M1
// (LiveHooks), then (1) the app calls the computer from the chat's header, the peer answers, the call connects and
// the app hangs up; (2) the computer calls the app with a video file as its camera, the app answers on its own ring
// screen, the call connects, the contact's picture arrives and the computer hangs up. `-live-calls` keeps CallKit out
// (its screen is the system's), starts each call muted (nothing of the room is sent) and logs the calls' statistics
// as `antenna live:` lines, which the driver reads. TEST_RUNNER_LIVE_LINK and TEST_RUNNER_SHOTS_DIR come from it.

import XCTest

final class LiveCallsUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() {
        continueAfterFailure = false
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = env["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func say(_ s: String) { NSLog("live-calls: %@", s) }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    /// A new node opens the first-run profile page over the chats (Features/Onboarding): accept its suggestion.
    private func passFirstRunProfile(_ app: XCUIApplication) {
        let done = app.buttons["profile-setup-done"]
        if done.waitForExistence(timeout: 20) { done.tap() }
    }

    private func enterPin(_ app: XCUIApplication, _ pin: String) {
        let field = app.secureTextFields["gate-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the gate's PIN field")
        field.tap()
        field.typeText(pin)
        app.buttons["gate-go"].tap()
    }

    func testLiveCallsBothWays() throws {
        guard let link = env["LIVE_LINK"], !link.isEmpty else { throw XCTSkip("no LIVE_LINK: run live-calls-run.sh") }
        let pin = "246810"
        let app = XCUIApplication()
        app.launchArguments = ["-core", "real", "-UITestsMuted", "YES", "-live-calls",
                               "-live-join", link, "-live-label", "computer", "-live-pin", pin]
            + (env["LIVE_RELAY"].map { ["-live-call-relay", $0] } ?? [])
        app.launch()
        enterPin(app, pin)
        enterPin(app, pin)
        passFirstRunProfile(app)
        let row = text(app, containing: "computer")
        XCTAssertTrue(row.waitForExistence(timeout: 240), "the computer's row after the join")
        say("joined")

        // 1. The app calls the computer from the chat's header; the peer answers. The computer shares its relay once
        // it sees the phone joined (calls are relay only, D-189): until it has arrived a call ends at once as
        // `no_relay`, so the call is tried again a few times
        row.tap()
        let voice = el(app, "header.voice")
        var connected = false
        for attempt in 1...8 where !connected {
            XCTAssertTrue(voice.waitForExistence(timeout: 30), "the header's call button")
            voice.tap()
            if attempt == 1 { shot("live-out-calling") }
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if el(app, "call-timer").exists { connected = true; break }
                if el(app, "call-ended").exists { break }
                usleep(500_000)
            }
            if !connected {
                say("outgoing attempt \(attempt) ended before connecting")
                if el(app, "call-close").exists { el(app, "call-close").tap() }
                sleep(15)
            }
        }
        XCTAssertTrue(connected, "the outgoing call connected")
        say("outgoing connected")
        sleep(15)
        shot("live-out-connected")
        el(app, "call-end").tap()
        XCTAssertTrue(el(app, "call-ended").waitForExistence(timeout: 20), "the outgoing call ended")
        say("outgoing ended")
        shot("live-out-ended")
        if el(app, "call-close").exists { el(app, "call-close").tap() }

        // 2. The computer calls the app (video from a file); the app answers on its own ring screen
        let accept = el(app, "call-accept")
        XCTAssertTrue(accept.waitForExistence(timeout: 300), "the computer's call rings")
        say("incoming rings")
        shot("live-in-ringing")
        accept.tap()
        XCTAssertTrue(el(app, "call-timer").waitForExistence(timeout: 120), "the incoming call connected")
        say("incoming connected")
        XCTAssertTrue(el(app, "call-remote-video").waitForExistence(timeout: 30), "the contact's picture arrived")
        say("remote video shows")
        sleep(10)
        shot("live-in-connected")
        // The computer hangs up after its duration
        XCTAssertTrue(el(app, "call-ended").waitForExistence(timeout: 120), "the computer hung up")
        say("incoming ended by the computer")
        shot("live-in-ended")
        app.terminate()
    }
}

/// A recording everyone agreed to (D-176), live: the computer calls the app (voice), its scripted participant
/// (calls-check `record`) asks to record; the app shows the question and allows, records itself while the daemon says
/// so, the computer stops it; after the call the app sends its recording, the computer sends its own prepared file, and
/// the app makes the one file of both sides by itself (`antenna live: recording …` lines, which the driver reads).
/// Run by `LIVE_RECORD=1 live-calls-run.sh`.
final class LiveRecordingUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() {
        continueAfterFailure = false
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = env["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func say(_ s: String) { NSLog("live-calls: %@", s) }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    func testARecordingEveryoneAgreedTo() throws {
        guard let link = env["LIVE_LINK"], !link.isEmpty else { throw XCTSkip("no LIVE_LINK: run live-calls-run.sh") }
        let pin = "246810"
        let app = XCUIApplication()
        app.launchArguments = ["-core", "real", "-UITestsMuted", "YES", "-live-calls", "-call-recording",
                               "-live-join", link, "-live-label", "computer", "-live-pin", pin]
            + (env["LIVE_RELAY"].map { ["-live-call-relay", $0] } ?? [])
        app.launch()
        for _ in 0..<2 {
            let field = app.secureTextFields["gate-pin"]
            XCTAssertTrue(field.waitForExistence(timeout: 90), "the gate's PIN field")
            field.tap()
            field.typeText(pin)
            app.buttons["gate-go"].tap()
        }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "computer")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 240), "the computer's row after the join")
        say("joined")

        let accept = el(app, "call-accept")
        XCTAssertTrue(accept.waitForExistence(timeout: 300), "the computer's call rings")
        accept.tap()
        XCTAssertTrue(el(app, "call-timer").waitForExistence(timeout: 120), "the call connected")
        say("connected")
        XCTAssertTrue(el(app, "record-allow").waitForExistence(timeout: 60), "the computer asks to record")
        say("asked")
        shot("live-record-ask")
        el(app, "record-allow").tap()
        XCTAssertTrue(el(app, "record-stop").waitForExistence(timeout: 30), "everyone agreed: recording")
        say("recording")
        sleep(3)
        shot("live-record-on")
        XCTAssertTrue(el(app, "record-stop").waitForNonExistence(timeout: 60), "the computer stopped it")
        say("stopped")
        XCTAssertTrue(el(app, "call-ended").waitForExistence(timeout: 120), "the computer hung up")
        if el(app, "call-close").exists { el(app, "call-close").tap() }
        XCTAssertTrue(el(app, "record-send").waitForExistence(timeout: 30), "the choice after the call")
        shot("live-record-choice")
        el(app, "record-send").tap()
        say("sent")
        XCTAssertTrue(el(app, "record-send").waitForNonExistence(timeout: 10))
        // The exchange and the one file take a little while; the driver reads the app's lines
        sleep(60)
        shot("live-record-after")
        app.terminate()
    }
}


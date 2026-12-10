// SPDX-License-Identifier: AGPL-3.0-only
// M1 (README, "Milestones"): the app on the real core in a simulator against a computer's node (live-m1.py runs it and
// plays the computer). A new node with a PIN; the computer's invite link joined (LiveHooks, until the contacts area has
// its join sheet); the computer's message arrives in the chat list and the chat; the reply goes back (the computer
// checks it arrived, and that the read mark of its own message came); then the app starts again, opens with the PIN,
// still has the chat, changes the PIN in Security, and opens with the new one.
// TEST_RUNNER_LIVE_LINK, TEST_RUNNER_LIVE_NONCE come from the driver; TEST_RUNNER_SHOTS_DIR gets the screenshots.

import XCTest

final class LiveM1UITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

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

    private func say(_ s: String) { NSLog("live-m1: %@", s) }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // The timing run's "before" (LIVE_SERIAL=1): the gate's reads one after the other
        let serial = env["LIVE_SERIAL"] == "1" ? ["-live-serial-refresh"] : []
        app.launchArguments = ["-core", "real", "-UITestsMuted", "YES"] + serial + extra
        app.launch()
        return app
    }

    /// Types the PIN into the gate and taps its button.
    /// A new node opens the first-run profile page over the chats (Features/Onboarding): accept its suggestion.
    private func passFirstRunProfile(_ app: XCUIApplication) {
        let done = app.buttons["profile-setup-done"]
        if done.waitForExistence(timeout: 20) { done.tap() }
    }

    private func enterPin(_ app: XCUIApplication, _ pin: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.secureTextFields["gate-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the gate's PIN field", file: file, line: line)
        field.tap()
        field.typeText(pin)
        app.buttons["gate-go"].tap()
    }

    /// Any element whose label holds `s` (a list row combines its texts into one label).
    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    func testLiveM1() throws {
        guard let link = env["LIVE_LINK"], !link.isEmpty else { throw XCTSkip("no LIVE_LINK: run live-m1.py") }
        let nonce = env["LIVE_NONCE"] ?? "0"
        let pin = "246810"
        let newPin = "135790"
        let fromComputer = "Hello from the computer \(nonce)"
        let fromPhone = "Reply from the iPhone \(nonce)"

        // 1. A new node with a PIN, typed twice; the computer joined; its message in the list and in the chat
        var app = launch(["-live-join", link, "-live-label", "computer", "-live-pin", pin])
        enterPin(app, pin)
        enterPin(app, pin)
        passFirstRunProfile(app)
        say("node created")
        let row = text(app, containing: "computer")
        XCTAssertTrue(row.waitForExistence(timeout: 180), "the computer's row after the join")
        say("joined")
        XCTAssertTrue(text(app, containing: fromComputer).waitForExistence(timeout: 300), "the computer's message in the list")
        say("message in the list")
        shot("m1-chats-real")
        row.tap()
        XCTAssertTrue(text(app, containing: fromComputer).waitForExistence(timeout: 30), "the message in the chat")
        // The conversation's composer (Features/Chat), or the prototype's field
        let composer = app.descendants(matching: .any)["composer.field"]
        let field = composer.waitForExistence(timeout: 5) ? composer
            : (app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer")
        field.tap()
        field.typeText(fromPhone)
        let send = app.buttons["composer.send"]
        (send.waitForExistence(timeout: 5) ? send : app.buttons["Send"]).tap()
        XCTAssertTrue(text(app, containing: fromPhone).waitForExistence(timeout: 30), "the reply in the chat")
        // The computer's node confirmed it: the status line under the last outgoing message
        let delivered = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH 'Delivered' OR label BEGINSWITH 'Read'")).firstMatch
        XCTAssertTrue(delivered.waitForExistence(timeout: 180), "the reply delivered")
        say("reply delivered")
        shot("m1-chat-real")
        // Time for the read mark to reach the computer (the driver checks it)
        sleep(8)
        app.terminate()

        // 2. Again: the PIN opens the node, the chat is still there; Security changes the PIN
        app = launch(["-screen", "security"])
        enterPin(app, pin)
        let change = app.buttons["security-change-pin"]
        // The app's Settings opens Security from its own row (the prototype's shell pushes it directly)
        // (Settings → Privacy & Security; an older Settings had Security one level further)
        if !change.waitForExistence(timeout: 20) {
            for id in ["settings-privacy", "settings-security"] where !change.waitForExistence(timeout: 3) {
                let row = app.descendants(matching: .any)[id]
                for _ in 0..<4 where !row.exists || !row.isHittable { app.swipeUp() }
                XCTAssertTrue(row.waitForExistence(timeout: 10), "Settings' row \(id)")
                row.tap()
            }
        }
        XCTAssertTrue(change.waitForExistence(timeout: 60), "Security after the unlock")
        say("unlocked with the PIN")
        shot("m1-security-real")
        change.tap()
        for (id, value) in [("pin-current", pin), ("pin-new", newPin), ("pin-again", newPin)] {
            let f = app.secureTextFields[id]
            XCTAssertTrue(f.waitForExistence(timeout: 10), id)
            f.tap()
            f.typeText(value)
        }
        let save = app.buttons["pin-save"]
        save.tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: save)
        wait(for: [gone], timeout: 30)
        XCTAssertTrue(change.waitForExistence(timeout: 10), "back on Security after the change")
        say("PIN changed")
        app.terminate()

        // 3. The new PIN opens it, and the chat list still has the computer with both messages
        app = launch()
        enterPin(app, newPin)
        XCTAssertTrue(text(app, containing: "computer").waitForExistence(timeout: 60), "the chat after the new PIN")
        say("unlocked with the new PIN")
        shot("m1-chats-after-pin-change")
        // The history after a restart (the app logs how long the first `history` took: antenna-timing)
        text(app, containing: "computer").tap()
        XCTAssertTrue(text(app, containing: fromComputer).waitForExistence(timeout: 30), "the history after a restart")
        app.terminate()

        // 4. A cold start as from a tapped notification (`-live-open-first`): after the PIN the chat opens by itself
        // with its messages (antenna-timing notified_chat_found, notified_history_ready)
        app = launch(["-live-open-first"])
        enterPin(app, newPin)
        XCTAssertTrue(text(app, containing: fromComputer).waitForExistence(timeout: 60), "the notified chat opened")
        say("opened as from a notification")
        shot("m1-opened-from-notification")
        app.terminate()
    }
}

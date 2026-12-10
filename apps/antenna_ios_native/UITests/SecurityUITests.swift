// SPDX-License-Identifier: AGPL-3.0-only
// The start, the gate and Settings → Privacy & Security over a scripted core (`-core fake -gate <name>`,
// Sources/Features/Security/GateFake.swift, Fixtures/gate-*.json): the app's own StartView, GateView and SecurityView on
// CoreHost, with the script deciding what the core would (a start that fails, the PIN or the password, the wait after
// wrong PINs, Face ID as a device would have it). The real Face ID needs a device: here only its switches and the
// gate's Face ID path are run. Screenshots go to SHOTS_DIR (TEST_RUNNER_SHOTS_DIR).

import XCTest

final class SecurityUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ gate: String, screen: String = "settings") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-core", "fake", "-gate", gate, "-screen", screen, "-UITestsMuted", "YES",
                               "-resetSettings", "YES", "-profileName", "Amigo"]
        app.launch()
        return app
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    /// Flips a switch row: the tap goes to the switch at the row's trailing end (a tap on the row's middle lands on
    /// its label and changes nothing).
    private func flip(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }

    /// Types into the gate's field and taps Open.
    private func enter(_ app: XCUIApplication, _ secret: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.secureTextFields["gate-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the gate's field", file: file, line: line)
        field.tap()
        field.typeText(secret)
        app.buttons["gate-go"].tap()
    }

    /// The app is open: the Settings tab's home.
    private func assertOpen(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["settings-profile"].waitForExistence(timeout: 10), "the app opened", file: file, line: line)
    }

    // MARK: Row 1: the start failed

    func testStartFailedSaysWhyAndTriesAgain() {
        let app = launch("start-failed")
        XCTAssertTrue(app.descendants(matching: .any)["start-failed"].waitForExistence(timeout: 10))
        XCTAssertTrue(text(app, containing: "Couldn't start Antenna").exists, "the title")
        XCTAssertTrue(text(app, containing: "Permission denied").exists, "the core's own words")
        XCTAssertTrue(app.buttons["start-copy"].exists, "the reason can be copied")
        shot("start-failed")
        app.buttons["start-try-again"].tap()
        // The second start works: the gate
        XCTAssertTrue(app.secureTextFields["gate-pin"].waitForExistence(timeout: 10), "the gate after Try again")
        shot("start-then-gate")
    }

    /// A new phone (owner, 10.12.2026): the first screen does not only offer a new account; it says moving from the
    /// old phone is coming, and that line goes once the PIN is being repeated.
    func testNewPhoneSaysMovingFromTheOldOneIsComing() {
        let app = launch("new")
        XCTAssertTrue(app.secureTextFields["gate-pin"].waitForExistence(timeout: 10), "the first screen")
        let move = app.descendants(matching: .any)["gate-move-soon"]
        XCTAssertTrue(move.waitForExistence(timeout: 5), "the line about moving from the old phone")
        XCTAssertTrue(move.label.contains("Moving from another iPhone?"), move.label)
        XCTAssertTrue(move.label.contains("coming soon"), move.label)
        shot("gate-new-phone")
        enter(app, "2580")
        XCTAssertTrue(app.navigationBars["Repeat the PIN"].waitForExistence(timeout: 5)
                      || text(app, containing: "Repeat").exists, "the PIN asked again")
        XCTAssertFalse(app.descendants(matching: .any)["gate-move-soon"].exists, "the line is only on the first screen")
    }

    // MARK: Row 2: the wait after wrong PINs, a password node

    func testWrongPinsThenTheCoresWait() {
        let app = launch("pin-wait")
        XCTAssertTrue(app.navigationBars["Enter your PIN"].waitForExistence(timeout: 10))
        enter(app, "1111")
        let error = app.staticTexts["gate-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Wrong PIN.")
        enter(app, "2222")
        enter(app, "3333")
        // The third wrong one starts the core's wait: said in minutes, the pad off, Try again offered
        XCTAssertTrue(text(app, containing: "Try again in 1 minute").waitForExistence(timeout: 5), error.label)
        XCTAssertTrue(app.staticTexts["gate-error"].label.hasPrefix("Wrong PIN."), app.staticTexts["gate-error"].label)
        XCTAssertFalse(app.secureTextFields["gate-pin"].isEnabled, "no PIN while the core waits")
        XCTAssertFalse(app.buttons["gate-go"].isEnabled)
        let recheck = app.buttons["gate-recheck"]
        XCTAssertTrue(recheck.exists)
        shot("gate-pin-wait")
        // Still waiting: Try again says so again
        recheck.tap()
        XCTAssertTrue(text(app, containing: "Try again in 1 minute").waitForExistence(timeout: 3))
        XCTAssertFalse(app.secureTextFields["gate-pin"].isEnabled)
        // The wait is over (the script's is 6 s): Try again turns the pad back on, the right PIN opens
        sleep(7)
        recheck.tap()
        sleep(1)
        XCTAssertFalse(app.buttons["gate-recheck"].exists, "no Try again once the wait is over")
        XCTAssertTrue(app.secureTextFields["gate-pin"].isEnabled)
        enter(app, "2580")
        assertOpen(app)
    }

    func testPasswordNode() {
        let app = launch("password")
        XCTAssertTrue(app.navigationBars["Enter your password"].waitForExistence(timeout: 10), "a password, not a PIN")
        enter(app, "nope")
        XCTAssertTrue(app.staticTexts["gate-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["gate-error"].label, "Wrong password.")
        shot("gate-password")
        enter(app, "blue harbor 42")
        assertOpen(app)
    }

    func testPinNodeWithAddedPassword() {
        let app = launch("pin-and-password")
        XCTAssertTrue(app.navigationBars["Enter your PIN"].waitForExistence(timeout: 10))
        let use = app.buttons["gate-switch-secret"]
        XCTAssertTrue(use.exists)
        XCTAssertEqual(use.label, "Use your password")
        use.tap()
        XCTAssertTrue(app.navigationBars["Enter your password"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["gate-switch-secret"].label, "Use a PIN instead")
        enter(app, "blue harbor 42")
        assertOpen(app)
    }

    // MARK: Row 4: Lock now

    func testLockNowShowsTheGate() {
        let app = launch("unlocked")
        assertOpen(app)
        app.buttons["settings-privacy"].tap()
        let lock = app.buttons["security-lock"]
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["read-receipts"].exists, "Read receipts first, then Security")
        XCTAssertTrue(app.switches["security-faceid"].exists)
        XCTAssertTrue(app.buttons["security-change-pin"].exists)
        shot("security-faceid-off")
        lock.tap()
        XCTAssertTrue(app.navigationBars["Enter your PIN"].waitForExistence(timeout: 5), "the gate after Lock now")
        shot("gate-after-lock")
        enter(app, "2580")
        assertOpen(app)
    }

    // MARK: Row 3: Face ID's switches (the look itself needs a device)

    func testFaceIDSwitches() {
        // Face ID on: the gate opens with one look by itself
        let app = launch("faceid")
        assertOpen(app)
        app.buttons["settings-privacy"].tap()
        let faceID = app.switches["security-faceid"]
        XCTAssertTrue(faceID.waitForExistence(timeout: 5))
        XCTAssertEqual(faceID.value as? String, "1")
        // When the password is asked next (`owner_key_list` password_due_ms)
        let due = app.staticTexts["security-password-due"]
        XCTAssertTrue(due.exists)
        XCTAssertTrue(due.label.contains("Antenna asks for your password"), due.label)
        let signIn = app.switches["security-signin-faceid"]
        XCTAssertTrue(signIn.exists)
        XCTAssertEqual(signIn.value as? String, "1", "Sign in with Face ID is on by default (D-235)")
        shot("security-faceid-on")
        flip(signIn)
        XCTAssertEqual(app.switches["security-signin-faceid"].value as? String, "0")
        shot("security-signin-off")
        // Face ID off: its second switch and the due line go
        flip(faceID)
        XCTAssertFalse(app.switches["security-signin-faceid"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.switches["security-faceid"].value as? String, "0")
        // On again: the PIN first, then it is on with Sign in with Face ID on
        flip(app.switches["security-faceid"])
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "the PIN is asked")
        let pin = alert.secureTextFields.firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 3))
        shot("security-faceid-enroll")
        pin.tap()
        pin.typeText("2580")
        app.alerts.buttons["Turn on Face ID"].tap()
        XCTAssertTrue(app.switches["security-signin-faceid"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["security-faceid"].value as? String, "1")
        XCTAssertEqual(app.switches["security-signin-faceid"].value as? String, "1")
    }
}

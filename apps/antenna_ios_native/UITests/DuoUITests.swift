// SPDX-License-Identifier: AGPL-3.0-only
// iPhone Duo (PARITY row 119), over the fake core: the four tabs shot in the mode the simulator is in (`DUO_MODE`,
// TEST_RUNNER_DUO_MODE for xcodebuild), and what is open stays open while the phone switches between its screens: with
// `DUO_SWITCH=1` the test opens Settings → Appearance, writes `duo-ready` into SHOTS_DIR and waits for the window to
// change size (the script that runs it switches the simulator's screen then), and checks the page is still there.
// Screenshots go to SHOTS_DIR (TEST_RUNNER_SHOTS_DIR).

import XCTest

final class DuoUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    override func setUp() { continueAfterFailure = true }

    private func launch(_ screen: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-core", "fake", "-screen", screen, "-UITestsMuted", "YES", "-resetSettings", "YES",
                               "-profileName", "Amigo"]
        app.launch()
        return app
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

    private func mark(_ name: String, _ text: String) {
        guard let dir = env["SHOTS_DIR"], !dir.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    /// A tab's button: in the tab bar, or (Duo's outer screen, iOS 26) in the side rail the tab bar becomes, which
    /// is no TabBar element; there it is the right-most button with the tab's name.
    private func tabButton(_ app: XCUIApplication, _ tab: String) -> XCUIElement {
        let inBar = app.tabBars.buttons[tab]
        if inBar.exists { return inBar }
        let all = app.buttons.matching(NSPredicate(format: "label == %@", tab)).allElementsBoundByIndex
        return all.max { $0.frame.minX < $1.frame.minX } ?? inBar
    }

    func testMainTabs() {
        let mode = env["DUO_MODE"] ?? "default"
        let app = launch("chats")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        mark("duo-\(mode)-size.txt", "\(window.frame.width)x\(window.frame.height)")
        for tab in ["Chats", "Agents", "Calls", "Settings"] {
            let button = tabButton(app, tab)
            XCTAssertTrue(button.waitForExistence(timeout: 10), "the \(tab) tab")
            button.tap()
            sleep(2)
            XCTAssertTrue(app.navigationBars[tab].waitForExistence(timeout: 5) || tab == "Agents", "\(tab) is shown")
            shot("duo-\(mode)-\(tab.lowercased())")
        }
        // A chat open, as people use the phone most
        tabButton(app, "Chats").tap()
        let row = app.cells.firstMatch
        if row.waitForExistence(timeout: 5) {
            row.tap()
            sleep(2)
            shot("duo-\(mode)-chat")
        }
    }

    func testStateKeptAcrossTheSwitch() throws {
        guard env["DUO_SWITCH"] == "1" else { throw XCTSkip("DUO_SWITCH=1: the script switches the screen") }
        let app = launch("settings")
        let appearance = app.buttons["settings-appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 10))
        appearance.tap()
        let picker = app.segmentedControls["theme-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let before = app.windows.firstMatch.frame.size
        shot("duo-switch-before")
        mark("duo-ready", "\(before.width)x\(before.height)")
        // The script switches the screen now; at most 3 minutes
        var after = before
        for _ in 0..<180 {
            sleep(1)
            after = app.windows.firstMatch.frame.size
            if after != before { break }
        }
        sleep(2)
        shot("duo-switch-after")
        mark("duo-done", "\(before.width)x\(before.height) -> \(after.width)x\(after.height)")
        XCTAssertNotEqual(after, before, "the window changed size")
        XCTAssertTrue(app.segmentedControls["theme-picker"].exists, "Appearance is still open after the switch")
    }
}

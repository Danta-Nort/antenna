// SPDX-License-Identifier: AGPL-3.0-only
// The default text one step larger (owner, 10.12.2026: the text a little larger in Antenna): with no choice in
// Settings the app shows the system's size one step up (Large → Extra Large, Body 17 → 19 pt), and the person's own
// size still wins. Then the main screens at the new default and at the system's larger sizes: the chat list, a chat
// with replies, the composer, the media bubbles and a group album with its caption, the contact card, Settings and the
// call screen, each shot and checked that its key controls are on screen and the chat's header does not run into its
// call buttons. Sizes: TEXT_SIZES (TEST_RUNNER_TEXT_SIZES for xcodebuild), comma-separated, of `default`, `XXXL`,
// `AX3`, `AX5` (default: `default,AX5`). Screenshots go to SHOTS_DIR as `textsize-<screen>-<size>.png`.

import XCTest

final class TextSizeUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    override func setUp() { continueAfterFailure = true }

    private static let categories = [
        "XXXL": "UICTContentSizeCategoryXXXL",
        "AX3": "UICTContentSizeCategoryAccessibilityL",
        "AX5": "UICTContentSizeCategoryAccessibilityXXXL",
    ]

    private func launch(_ screen: String, size: String, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-core", "fake", "-screen", screen, "-UITestsMuted", "YES", "-resetSettings", "YES",
                    "-profileName", "Amigo"] + extra
        if let c = Self.categories[size] { args += ["-UIPreferredContentSizeCategoryName", c] }
        app.launchArguments = args
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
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

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @discardableResult
    private func seen(_ app: XCUIApplication, _ id: String, _ what: String, timeout: TimeInterval = 10,
                      file: StaticString = #filePath, line: UInt = #line) -> XCUIElement
    {
        let e = el(app, id)
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "\(what): no \(id)", file: file, line: line)
        if e.exists {
            let window = app.windows.firstMatch.frame
            XCTAssertTrue(window.intersects(e.frame), "\(what): \(id) is off the screen \(e.frame)", file: file,
                          line: line)
        }
        return e
    }

    // MARK: The default and the person's choice

    /// Settings' rows are taller by default than at the system's own size (100 %), the slider starts at the shown
    /// size (112 %), and the person's choice wins over the default.
    func testDefaultTextIsOneStepLarger() {
        let app = launch("settings", size: "default")
        let row = app.buttons["settings-appearance"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        sleep(1)
        let byDefault = row.frame.height
        row.tap()
        let size = app.buttons["settings-textsize"]
        XCTAssertTrue(size.waitForExistence(timeout: 5))
        size.tap()
        let system = app.switches["textsize-system"]
        XCTAssertTrue(system.waitForExistence(timeout: 5))
        XCTAssertEqual(system.value as? String, "1", "nothing chosen: the system's size, one step up")
        system.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        XCTAssertTrue((slider.value as? String ?? "").contains("112"),
                      "the slider starts where the text is (Extra Large): \(slider.value ?? "")")
        shot("textsize-default-page")
        // The middle of seven steps; the thumb's own width shifts where a position lands, so nudge until 100 %
        for position in stride(from: 0.40, through: 0.70, by: 0.02) {
            slider.adjust(toNormalizedSliderPosition: position)
            sleep(1)
            if (slider.value as? String ?? "").contains("100") { break }
        }
        XCTAssertTrue((slider.value as? String ?? "").contains("100"), "the system's own size: \(slider.value ?? "")")
        for _ in 0..<2 {
            app.navigationBars.buttons.element(boundBy: 0).tap()
            sleep(1)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let chosen = row.frame.height
        XCTAssertLessThan(chosen, byDefault - 1, "the person's 100 % is smaller than the default: \(byDefault) → \(chosen)")
    }

    // MARK: Nothing cut or overlapping

    func testScreensAtTheDefaultAndLargerSizes() {
        let sizes = (env["TEXT_SIZES"] ?? "default,AX5").split(separator: ",").map(String.init)
        for size in sizes {
            chats(size)
            chat(size)
            media(size)
            card(size)
            settings(size)
            call(size)
        }
    }

    private func chats(_ size: String) {
        let app = launch("chats", size: size)
        seen(app, "compose-menu", "chat list \(size)")
        sleep(2)
        shot("textsize-chats-\(size)")
        app.terminate()
    }

    private func chat(_ size: String) {
        let app = launch("chat", size: size, ["-chatNoFocus"])
        let title = seen(app, "header.title", "chat \(size)")
        sleep(2)
        for button in ["header.video", "header.voice"] {
            let b = seen(app, button, "chat \(size)")
            if title.exists && b.exists {
                XCTAssertFalse(title.frame.intersects(b.frame),
                               "chat \(size): the header \(title.frame) runs into \(button) \(b.frame)")
            }
        }
        shot("textsize-chat-\(size)")
        let field = seen(app, "composer.field", "composer \(size)")
        field.tap()
        sleep(2)
        field.typeText("A longer line to see how the composer grows with the text")
        sleep(1)
        seen(app, "composer.send", "composer \(size)")
        shot("textsize-composer-\(size)")
        app.terminate()
    }

    private func media(_ size: String) {
        let app = launch("media", size: size)
        seen(app, "media-lab", "media \(size)")
        sleep(2)
        shot("textsize-media-\(size)")
        let group = el(app, "lab-group-chat")
        if group.waitForExistence(timeout: 5) {
            group.tap()
            sleep(3)
            shot("textsize-album-caption-\(size)")
        }
        app.terminate()
    }

    private func card(_ size: String) {
        let app = launch("contact-page", size: size)
        seen(app, "contact-name", "card \(size)")
        seen(app, "contact-message", "card \(size)")
        seen(app, "contact-search", "card \(size)")
        sleep(1)
        shot("textsize-card-\(size)")
        app.terminate()
    }

    private func settings(_ size: String) {
        let app = launch("settings", size: size)
        seen(app, "settings-appearance", "settings \(size)")
        sleep(1)
        shot("textsize-settings-\(size)")
        app.terminate()
    }

    private func call(_ size: String) {
        let app = launch("calls", size: size, ["-calls-demo", "outgoing"])
        seen(app, "call-screen", "call \(size)", timeout: 12)
        seen(app, "call-name", "call \(size)")
        sleep(3)
        shot("textsize-call-\(size)")
        app.terminate()
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Settings on the fake core (`-core fake`): home with the owner's card, the profile sheet (edit and save), the
// notification preview choice, in English and in Russian; appearance (light and dark seen on the screen and kept
// after a relaunch), language (Russian and back), text size (the rows grow), Chats (photo quality kept, Show first),
// offline delivery, Help (Support, About) and Invite friends. Every launch starts from no choices of a previous test
// (`-resetSettings YES`). Screenshots go to SHOTS_DIR (TEST_RUNNER_SHOTS_DIR).

import UIKit
import XCTest

final class SettingsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private func launch(_ screen: String = "settings", language: String? = nil, reset: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-screen", screen, "-core", "fake", "-UITestsMuted", "YES", "-profileName", "Amigo"]
        if reset { args += ["-resetSettings", "YES"] }
        if let language { args += ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "ru" ? "ru_RU" : "en_US"] }
        app.launchArguments = args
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

    func testSettingsHome() {
        let app = launch()
        XCTAssertTrue(app.buttons["settings-profile"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["@amigo"].waitForExistence(timeout: 5))
        sleep(1)
        shot("settings-home-en")
    }

    func testProfileEditAndSave() {
        let app = launch()
        app.buttons["settings-profile"].tap()
        let name = app.textFields["profile-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        shot("profile-sheet-en")
        name.tap()
        name.typeText("x")
        let save = app.buttons["profile-save"]
        XCTAssertTrue(save.isEnabled, "Save is on after a change")
        save.tap()
        XCTAssertFalse(name.waitForExistence(timeout: 3), "the sheet closes after a save")
        XCTAssertTrue(app.staticTexts["Amigox"].waitForExistence(timeout: 3))
    }

    func testNotificationPreviewChoice() {
        let app = launch()
        app.buttons["settings-notifications"].tap()
        let name = app.buttons["Name only"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        sleep(1)
        shot("notifications-en")
        XCTAssertTrue(app.buttons["Name only"].isSelected || app.buttons["Name only"].value as? String == "1")
    }

    func testPrivacyAndSecurityOneRowReachesReadReceipts() {
        let app = launch()
        let row = app.buttons["settings-privacy"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Privacy & Security"), "one row, as iOS has it: \(row.label)")
        row.tap()
        XCTAssertTrue(app.switches["read-receipts"].waitForExistence(timeout: 5), "Read receipts is the first section")
        shot("privacy-security-en")
    }

    func testRussianHome() {
        let app = launch(language: "ru")
        XCTAssertTrue(app.buttons["settings-profile"].waitForExistence(timeout: 10))
        sleep(1)
        shot("settings-home-ru")
        app.buttons["settings-notifications"].tap()
        sleep(1)
        shot("notifications-ru")
    }

    // MARK: Helpers

    /// Flips a switch row: the tap goes to the switch at the row's trailing end (a tap on the row's middle lands on
    /// its label and changes nothing).
    private func flip(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }

    /// The screen's mean brightness, 0 (black) to 1 (white), from a small copy of a screenshot.
    private func brightness() -> Double {
        guard let cg = XCUIScreen.main.screenshot().image.cgImage else { return -1 }
        let w = 24, h = 48
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            sum += 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
        }
        return sum / Double(w * h) / 255
    }

    /// Any element whose label holds `s`.
    private func text(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    private func back(_ app: XCUIApplication) {
        let b = app.navigationBars.buttons.element(boundBy: 0)
        if b.waitForExistence(timeout: 3) { b.tap() }
        sleep(1)
    }

    private func open(_ app: XCUIApplication, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = app.buttons[id]
        XCTAssertTrue(row.waitForExistence(timeout: 10), id, file: file, line: line)
        row.tap()
        sleep(1)
    }

    // MARK: Row 101: appearance

    func testAppearanceDarkAndLightApplyAndStay() {
        var app = launch()
        open(app, "settings-appearance")
        let picker = app.segmentedControls["theme-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.buttons["Light"].tap()
        sleep(1)
        let light = brightness()
        shot("appearance-light")
        picker.buttons["Dark"].tap()
        sleep(1)
        let dark = brightness()
        shot("appearance-dark")
        XCTAssertGreaterThan(light, 0.7, "Light: a light screen (\(light))")
        XCTAssertLessThan(dark, 0.3, "Dark: a dark screen (\(dark))")
        // Kept on the phone: the next launch opens dark
        app.terminate()
        app = launch(reset: false)
        XCTAssertTrue(app.buttons["settings-profile"].waitForExistence(timeout: 10))
        sleep(1)
        XCTAssertLessThan(brightness(), 0.3, "Dark is kept after a relaunch")
        open(app, "settings-appearance")
        app.segmentedControls["theme-picker"].buttons["System"].tap()
        sleep(1)
        XCTAssertGreaterThan(brightness(), 0.7, "System follows the simulator's light appearance")
    }

    // MARK: Row 102: language

    func testLanguageRussianAndBack() {
        let app = launch()
        open(app, "settings-appearance")
        open(app, "settings-language")
        XCTAssertTrue(app.buttons["lang-ru"].waitForExistence(timeout: 5))
        shot("language-list-en")
        app.buttons["lang-ru"].tap()
        // The whole app is drawn again in Russian, Settings in front ("Settings" and "Appearance" in Russian, as the
        // catalog has them; escaped so the source stays English)
        let ruSettings = "\u{41D}\u{430}\u{441}\u{442}\u{440}\u{43E}\u{439}\u{43A}\u{438}"
        let ruAppearance = "\u{41E}\u{444}\u{43E}\u{440}\u{43C}\u{43B}\u{435}\u{43D}\u{438}\u{435}"
        XCTAssertTrue(app.navigationBars[ruSettings].waitForExistence(timeout: 10), "Settings' title in Russian")
        XCTAssertTrue(text(app, containing: ruAppearance).exists, "the rows in Russian")
        shot("language-ru")
        sleep(2)
        open(app, "settings-appearance")
        open(app, "settings-language")
        app.buttons["lang-en"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "back in English")
        XCTAssertTrue(text(app, containing: "Appearance").exists)
        // Kept on the phone: relaunched on a phone set to Russian, the app stays in the English chosen here
        app.terminate()
        let again = launch(language: "ru", reset: false)
        XCTAssertTrue(again.navigationBars["Settings"].waitForExistence(timeout: 10), "the chosen English over the system's Russian")
    }

    // MARK: Row 103: text size

    func testTextSizeGrowsTheRows() {
        let app = launch()
        // A row near the top: at the largest size on a small screen (Duo's outer one) the lower rows scroll away
        let row = app.buttons["settings-appearance"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let before = row.frame.height
        open(app, "settings-appearance")
        open(app, "settings-textsize")
        let system = app.switches["textsize-system"]
        XCTAssertTrue(system.waitForExistence(timeout: 5))
        XCTAssertEqual(system.value as? String, "1", "the system's size by default")
        flip(system)
        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "the slider shows once the system's size is off")
        slider.adjust(toNormalizedSliderPosition: 1.0)
        sleep(1)
        XCTAssertTrue((slider.value as? String ?? "").contains("135"), "the largest step: \(slider.value ?? "")")
        shot("textsize-largest")
        back(app)
        back(app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let after = row.frame.height
        shot("settings-home-largest-text")
        XCTAssertGreaterThan(after, before + 4, "the rows grew: \(before) → \(after)")
    }

    // MARK: Row 104: Chats

    func testChatsOriginalKeptAndShowFirst() {
        var app = launch()
        open(app, "settings-chats")
        let original = app.switches["media-original"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertEqual(original.value as? String, "1", "Original by default")
        flip(original)
        sleep(1)
        XCTAssertEqual(original.value as? String, "0", "Smaller")
        // Show first: the core's folders, Nothing at first; Family chosen (`folders_main`)
        let main = app.buttons["folders-main"]
        XCTAssertTrue(main.waitForExistence(timeout: 5))
        XCTAssertTrue(main.label.contains("Nothing"), main.label)
        main.tap()
        let family = app.buttons["Family"]
        XCTAssertTrue(family.waitForExistence(timeout: 5), "the folders in the menu")
        shot("chats-show-first-menu")
        family.tap()
        sleep(1)
        XCTAssertTrue(app.buttons["folders-main"].label.contains("Family"), app.buttons["folders-main"].label)
        shot("chats-settings")
        // Smaller is kept on the phone, where the photo screens read it
        app.terminate()
        app = launch(reset: false)
        open(app, "settings-chats")
        XCTAssertEqual(app.switches["media-original"].value as? String, "0", "Smaller after a relaunch")
    }

    // MARK: Row 106: offline delivery

    func testOfflineDeliverySwitch() {
        let app = launch()
        open(app, "settings-network")
        let mailbox = app.switches["mailbox-switch"]
        XCTAssertTrue(mailbox.waitForExistence(timeout: 5))
        XCTAssertEqual(mailbox.value as? String, "1", "on, as `mailbox_status` says")
        shot("network-mailbox-on")
        flip(mailbox)
        // `mailbox_set {enabled: false}` answered off
        let off = NSPredicate(format: "value == '0'")
        expectation(for: off, evaluatedWith: mailbox)
        waitForExpectations(timeout: 5)
        shot("network-mailbox-off")
    }

    // MARK: Row 107: help

    func testHelpAboutAndSupport() {
        let app = launch()
        open(app, "settings-help")
        let about = app.descendants(matching: .any)["help-about"]
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        let said = "\(about.label) \(about.value as? String ?? "")"
        XCTAssertTrue(said.contains("About"), said)
        XCTAssertNotNil(said.range(of: #"\d+(\.\d+)* \(\d+\)"#, options: .regularExpression), "the version: \(said)")
        XCTAssertFalse(app.switches["error-reports"].exists, "no error reports switch until reports are sent")
        XCTAssertTrue(app.buttons["help-tour"].exists, "Show the tour again")
        shot("help")
        let support = app.buttons["help-support"]
        XCTAssertTrue(support.exists)
        support.tap()
        // Support is added (`contact_add antenna_support`) and its chat opens on the Chats tab
        XCTAssertTrue(app.navigationBars["Chats"].waitForExistence(timeout: 10), "the Chats tab")
    }

    // MARK: Row 108: invite friends

    func testInviteFriendsOpensAddContact() {
        let app = launch()
        open(app, "settings-invite")
        XCTAssertTrue(app.navigationBars["Add contact"].waitForExistence(timeout: 5), "Add contact, as the Flutter app opens")
        XCTAssertTrue(app.descendants(matching: .any)["add-share-link"].waitForExistence(timeout: 5), "Share a link")
        shot("invite-add-contact")
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Screenshots for the comparison: the prototype's three screens, and the system's own equivalents (Messages for the
// list and a chat, Contacts' card editor and Settings for the profile). Each shot is the whole screen
// (`XCUIScreen.main`), written as `<screen>-<variant>.png` into SHOTS_DIR (TEST_RUNNER_SHOTS_DIR for xcodebuild) and
// kept as an attachment of the result bundle. The system apps are only opened and tapped, never changed.

import XCTest

final class ShotsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    /// The keyboard's one-time "slide to type" card, if it shows, is closed with its own button.
    private func dismissKeyboardIntro() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for app in [XCUIApplication(), springboard] where app.buttons["Continue"].exists {
            app.buttons["Continue"].tap()
            sleep(1)
        }
    }

    func test1Prototype() {
        for screen in ["chats", "chat", "settings", "profile"] {
            let app = XCUIApplication()
            app.launchArguments = ["-core", "fake", "-screen", screen, "-UITestsMuted", "YES"]
            app.launch()
            sleep(screen == "chats" ? 2 : 3)
            dismissKeyboardIntro()
            shot("\(screen)-native")
            app.terminate()
        }
    }

    func test2Messages() {
        let sms = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        sms.launch()
        sleep(3)
        // A first-launch sheet, if any, is closed with its own button
        for label in ["Continue", "Not Now", "OK"] where sms.buttons[label].exists {
            sms.buttons[label].tap()
            sleep(1)
        }
        shot("chats-ios-messages")
        // The first conversation, then its message field, so the keyboard and the composer show as in a chat
        let first = sms.cells.firstMatch
        if first.waitForExistence(timeout: 5) {
            first.tap()
            sleep(2)
            let body = sms.textViews.firstMatch.exists ? sms.textViews.firstMatch : sms.textFields.firstMatch
            if body.waitForExistence(timeout: 3) {
                body.tap()
                sleep(2)
                dismissKeyboardIntro()
            }
        }
        shot("chat-ios-messages")
        sms.terminate()
    }

    func test3Contacts() {
        let contacts = XCUIApplication(bundleIdentifier: "com.apple.MobileAddressBook")
        contacts.launch()
        sleep(3)
        for label in ["Continue", "Not Now", "OK"] where contacts.buttons[label].exists {
            contacts.buttons[label].tap()
            sleep(1)
        }
        let person = contacts.staticTexts["John Appleseed"].firstMatch
        if person.waitForExistence(timeout: 5) {
            person.tap()
            sleep(2)
            let edit = contacts.buttons["Edit"].firstMatch
            if edit.waitForExistence(timeout: 3) {
                edit.tap()
                sleep(2)
                let first = contacts.textFields.firstMatch
                if first.waitForExistence(timeout: 3) {
                    first.tap()
                    sleep(2)
                }
            }
        }
        shot("profile-ios-contacts")
        contacts.terminate()
    }

    func test4Settings() {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        sleep(3)
        shot("settings-ios-settings")
        settings.terminate()
    }
}

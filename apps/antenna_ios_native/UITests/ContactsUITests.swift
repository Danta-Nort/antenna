// SPDX-License-Identifier: AGPL-3.0-only
// The contacts screens over the fake core (`-core fake`, Fixtures/): find by @name and add, a message request
// accepted and one declined by a swipe, the contact page (closeness, trust level with the PIN, the security code),
// My QR code and "Add this contact?" for a scanned link, an opened link and a pasted one, sharing a contact, a pending
// contact's chat. Each screen opens directly (`-screen …`, ContactsScreens.swift). Screenshots go to SHOTS_DIR (TEST_RUNNER_SHOTS_DIR for xcodebuild) as `contacts-<name>.png`
// and stay attached to the result bundle. Elements are found by accessibility identifiers, never by their text: the
// text comes from the string catalog.

import UIKit
import XCTest

class ContactsUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    func launch(_ screen: String) {
        app = XCUIApplication()
        app.launchArguments = ["-screen", screen, "-core", "fake", "-UITestsMuted", "YES"]
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
    }

    /// The keyboard's one-time "slide to type" card, if it shows, is closed with its own button.
    func dismissKeyboardIntro() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for a in [app!, springboard] where a.buttons["Continue"].exists {
            a.buttons["Continue"].firstMatch.tap()
        }
    }

    /// Scrolls the screen up until the element with this identifier is on it.
    @discardableResult
    func scrollTo(_ id: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let e = app.descendants(matching: .any)[id].firstMatch
        for _ in 0..<8 where !(e.exists && e.isHittable) {
            app.swipeUp()
        }
        XCTAssertTrue(e.waitForExistence(timeout: 3), "\(id) did not appear", file: file, line: line)
        return e
    }

    func shot(_ name: String) {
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

    /// The element with this identifier, of any type, once it exists.
    @discardableResult
    func wait(_ id: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line)
        -> XCUIElement
    {
        let e = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "\(id) did not appear", file: file, line: line)
        return e
    }

    /// The system alert's "Confirm with your PIN": types it and confirms.
    func enterPin(_ pin: String = "1234", file: StaticString = #filePath, line: UInt = #line) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "no PIN prompt", file: file, line: line)
        let field = alert.secureTextFields.firstMatch
        field.tap()
        field.typeText(pin)
        let byID = alert.buttons["owner-pin-confirm"].firstMatch
        if byID.exists {
            byID.tap()
        } else {
            // The confirm button is the one that is not Cancel (the last one)
            alert.buttons.element(boundBy: alert.buttons.count - 1).tap()
        }
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5), file: file, line: line)
    }

    /// The request the screen made, as the harness's log lists it (ContactsScreens.swift `RecordingCore`): an element
    /// `sent-<cmd>` whose text has every one of `containing` (`key=value`).
    @discardableResult
    func sent(_ cmd: String, _ containing: String..., timeout: TimeInterval = 8, file: StaticString = #filePath,
              line: UInt = #line) -> XCUIElement
    {
        var format = "identifier == %@"
        var args: [Any] = ["sent-\(cmd)"]
        for c in containing {
            format += " AND label CONTAINS %@"
            args.append(c)
        }
        let e = app.descendants(matching: .any).matching(NSPredicate(format: format, argumentArray: args)).firstMatch
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "no \(cmd) request with \(containing)", file: file, line: line)
        return e
    }

    /// The first photo of the system's photo picker (the test run adds photos to the simulator's library), until the
    /// crop shows (`picture-crop-use`). The picker runs out of process: a photo's cell says "Photo, <date>" when its
    /// grid is in the app's own element tree (a screen's own symbols say "Photo" alone); presented from a sheet over a
    /// sheet it is not, and the first photo is tapped where it is on screen, again until the picker has loaded.
    func pickFirstPhoto(_ name: String = "photos-picker", file: StaticString = #filePath, line: UInt = #line) {
        let photos = app.images.matching(NSPredicate(format: "label BEGINSWITH %@", "Photo,"))
        let crop = app.descendants(matching: .any)["picture-crop-use"].firstMatch
        let start = Date()
        var lastTap = Date.distantPast
        var shotTaken = false
        while Date().timeIntervalSince(start) < 45 {
            if crop.exists { return }
            if photos.firstMatch.exists && photos.firstMatch.isHittable {
                if !shotTaken { shot(name); shotTaken = true }
                photos.firstMatch.tap()
                lastTap = Date()
            } else if Date().timeIntervalSince(start) > 8, Date().timeIntervalSince(lastTap) > 5 {
                if !shotTaken { shot(name + "-by-place"); shotTaken = true }
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.43)).tap()
                lastTap = Date()
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        shot(name + "-missing")
        XCTFail("no photo picked in the system's picker", file: file, line: line)
    }

    /// The button of an action sheet or confirmation dialog with this identifier, or its last destructive one.
    func confirmDialog(_ id: String) {
        let byID = app.buttons[id].firstMatch
        if byID.waitForExistence(timeout: 3) {
            byID.tap()
            return
        }
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3), "no dialog for \(id)")
        sheet.buttons.element(boundBy: 0).tap()
    }
}

final class ContactsUITests: ContactsUITestCase {
    /// Find by @name: the rules while typing, the person found with their profile, Message adds them after the PIN.
    func testAddByUsername() {
        launch("contacts-add")
        let field = wait("add-username-field")
        field.tap()
        field.typeText("mar")
        dismissKeyboardIntro()
        wait("add-username-problem")
        field.typeText("ia_lopez")
        let message = wait("add-found-message")
        shot("contacts-add-found")
        message.tap()
        enterPin()
        wait("toast")
        shot("contacts-add-sent")
        XCTAssertFalse(app.descendants(matching: .any)["add-username-error"].exists)
    }

    /// A message request: the list, its page, the messages after a tap, Accept with the PIN; another declined by a
    /// swipe.
    func testRequestAccept() {
        launch("contacts-requests")
        let row = wait("request-c84a09757ebaad3d")
        wait("request-0e3cc730d9c08262")
        shot("contacts-requests")
        row.tap()
        wait("request-name")
        wait("request-show-messages").tap()
        wait("request-message")
        shot("contacts-request-page")
        wait("request-accept").tap()
        enterPin()
        // Back on the list without the accepted request
        let other = wait("request-0e3cc730d9c08262")
        XCTAssertTrue(app.descendants(matching: .any)["request-c84a09757ebaad3d"].waitForNonExistence(timeout: 5))
        other.swipeLeft()
        shot("contacts-request-swipe")
        let decline = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "requestDecline", "Decline"))
            .firstMatch
        XCTAssertTrue(decline.waitForExistence(timeout: 3))
        decline.tap()
        confirmDialog("request-decline-ok")
        XCTAssertTrue(app.descendants(matching: .any)["request-0e3cc730d9c08262"].waitForNonExistence(timeout: 5))
        wait("requests-empty")
        shot("contacts-requests-empty")
    }

    /// The contact page: the name, closeness (one tap), the trust level (with the PIN), the security code.
    func testContactPage() {
        launch("contact-page")
        wait("contact-name")
        wait("contact-username")
        wait("contact-message")
        wait("contact-voice")
        wait("contact-video")
        shot("contacts-page")
        // Under the card's facts (how, since when, groups): scrolled to at the larger default text
        let family = scrollTo("closeness-family")
        family.tap()
        XCTAssertTrue(family.waitForSelected())
        let partner = scrollTo("trust-4")
        partner.tap()
        enterPin()
        XCTAssertTrue(partner.waitForSelected())
        shot("contacts-page-levels")
        for _ in 0..<6 where !app.descendants(matching: .any)["contact-verify"].firstMatch.isHittable {
            app.swipeDown()
        }
        wait("contact-verify").tap()
        wait("verify-code")
        shot("contacts-verify")
        wait("verify-match").tap()
        wait("verify-outcome")
        shot("contacts-verified")
    }

    /// My QR code: the PIN once, then the code with the @name, Share.
    func testMyQR() {
        launch("contacts-myqr")
        enterPin()
        wait("my-qr-code")
        wait("my-qr-username")
        wait("my-qr-share")
        shot("contacts-myqr")
    }

    /// A link the system opens (`antenna://pair#…`, as a tap in Safari or Messages would): "Add this contact?" with that
    /// link over the chat list, Add with the PIN, the sheet closes once added.
    func testIncomingLinkAsks() throws {
        launch("chats")
        wait("compose-menu")
        let link = "antenna://pair#q7k2m4c9x1v8b3n6p0z5r2t7y4w1e8u3i6o9a2s5d8f1g4h7j0kl."
            + "mz3xq8c1v6b9n2p5r8t1y4w7e0u3i6o9a2s5d8f1g4h7j0k3l6z9xq.aHR0cHM6Ly9yZWxheS5leGFtcGxlLw"
        app.open(try XCTUnwrap(URL(string: link)))
        let add = wait("join-start", timeout: 10)
        XCTAssertFalse(app.descendants(matching: .any)["join-link"].exists, "the link is taken, not asked for")
        shot("contacts-link-opened")
        add.tap()
        enterPin()
        XCTAssertTrue(add.waitForNonExistence(timeout: 10), "the sheet closes once added")
    }

    /// Paste a link: "Add this contact?" with the system's Paste button, which takes the clipboard's link without an
    /// "Allow Paste" question; `join` goes with that link and the PIN.
    func testPasteALink() {
        let body = "q7k2m4c9x1v8b3n6p0z5r2t7y4w1e8u3i6o9a2s5d8f1g4h7j0kl.mz3xq8c1v6b9n2p5r8t1y4w7e0u3i6o9a2s5d8f1g4h7j0k3l6z9xq"
        UIPasteboard.general.string = "https://antenna.contact/#\(body)"
        launch("contacts-add")
        dismissKeyboardIntro()
        scrollTo("add-paste-link").tap()
        let field = wait("join-link")
        wait("join-paste").tap()
        XCTAssertTrue(field.waitForValue("https://antenna.contact/#\(body)"), "the clipboard's link is in the field")
        shot("contacts-paste-link")
        // The system's "pasted from" banner may cover Add for a moment: tap again until the PIN is asked
        let add = wait("join-start")
        for _ in 0..<4 where !app.alerts.firstMatch.exists {
            add.tap()
            _ = app.alerts.firstMatch.waitForExistence(timeout: 3)
        }
        enterPin()
        sent("join", "link=x://pair#\(body.prefix(20))", "trust=2")
    }

    /// Paste a link with an empty clipboard: the field to paste it into, the system's Paste button, Add.
    func testPasteALinkByHand() {
        UIPasteboard.general.items = []
        launch("contacts-add")
        dismissKeyboardIntro()
        scrollTo("add-paste-link").tap()
        let field = wait("join-link")
        wait("join-paste")
        field.tap()
        field.typeText("antenna://pair#GE3TCMZWHAZTENBR.k3Jd9fQmZp2Lr8Xw.relay.antennachat.com")
        dismissKeyboardIntro()
        shot("contacts-paste-by-hand")
        wait("join-start").tap()
        enterPin()
        sent("join", "link=antenna://pair#GE3TCMZWHAZTENBR")
    }

    /// Share a contact: their @name into the system's share sheet.
    func testShareContact() {
        launch("contact-page")
        wait("contact-name")
        scrollTo("contact-share").tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        let copy = app.buttons["Copy"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 8) || copy.waitForExistence(timeout: 2), "no share sheet")
        shot("contacts-share")
        let close = app.buttons["Close"].firstMatch
        if close.exists { close.tap() } else { app.swipeDown(velocity: .fast) }
        wait("contact-name")
    }

    /// A pending contact's chat: a first message goes with the request, then Stop trying.
    func testPendingChat() {
        launch("contacts-pending")
        let field = wait("pending-composer")
        field.tap()
        field.typeText("Hello Maria")
        dismissKeyboardIntro()
        wait("pending-send").tap()
        sent("send", "contact=p-1a70c463", "text=Hello Maria")
        shot("contacts-pending")
        wait("pending-menu").tap()
        wait("pending-stop").tap()
        confirmDialog("pending-stop-confirm")
        sent("pending_cancel", "id=p-1a70c463")
    }

    /// A scanned invite link: "Add this contact?", Add with the PIN, the sheet closes once added.
    func testJoinScannedLink() {
        launch("contacts-join")
        wait("join-label").tap()
        app.typeText("Sam")
        dismissKeyboardIntro()
        shot("contacts-join")
        wait("join-start").tap()
        enterPin()
        wait("sheet-closed", timeout: 10)
    }
}

extension XCUIElement {
    /// Waits until the element reports itself selected.
    func waitForSelected(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isSelected { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return isSelected
    }
}

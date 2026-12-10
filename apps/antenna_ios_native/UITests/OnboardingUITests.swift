// SPDX-License-Identifier: AGPL-3.0-only
// The first launch and the owner's own profile over the fake core: the first-run profile page (prefilled, the picture
// changed, Done sends the picture, the name and the @name), the picture picker with a drawn animal and with a photo and
// its crop, Settings → Username (hide, show, remove, claim another), and the tour from Settings → Help. Helpers and
// screenshots as in ContactsUITests.swift; requests are read from the harness's log (`sent`).

import XCTest

final class OnboardingUITests: ContactsUITestCase {
    private func value(_ e: XCUIElement) -> String { (e.value as? String) ?? "" }

    /// The page comes filled in: a drawn animal, its name, an @name of the animal and four digits. Another animal
    /// takes the name and the @name along until the person typed in them; Done sends all three.
    func testFirstRunProfile() {
        launch("first-run-profile")
        let name = wait("profile-setup-name")
        let username = wait("profile-setup-username")
        wait("profile-setup-later")
        XCTAssertFalse(value(name).isEmpty, "a name is there at once")
        XCTAssertTrue(value(username).range(of: "^[a-z]+[0-9]{4}$", options: .regularExpression) != nil,
                      "an @name of the animal and four digits: \(value(username))")
        shot("onboarding-profile")

        wait("profile-setup-picture").tap()
        wait("picture-owl").tap()
        XCTAssertTrue(wait("profile-setup-name").waitForValue("Owl"), "the name follows the animal")
        XCTAssertTrue(value(username).hasPrefix("owl"), "the @name follows the animal: \(value(username))")

        // Once typed in, the name stays when the animal changes
        name.endOfText().tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "Sam Rivera")
        dismissKeyboardIntro()
        wait("profile-setup-picture").tap()
        wait("picture-fox").tap()
        XCTAssertTrue(wait("profile-setup-name").waitForValue("Sam Rivera"))
        XCTAssertTrue(value(username).hasPrefix("fox"), value(username))
        shot("onboarding-profile-typed")

        wait("profile-setup-done").tap()
        sent("picture_set", "drawn=set1/fox")
        sent("profile_name_set", "name=Sam Rivera")
        sent("username_set", "name=fox")
        wait("sheet-closed", timeout: 10)
    }

    /// A malformed @name keeps Done off and says why.
    func testFirstRunProfileRulesWhileTyping() {
        launch("first-run-profile")
        let username = wait("profile-setup-username")
        username.endOfText().tap()
        username.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + "9ab")
        dismissKeyboardIntro()
        XCTAssertFalse(wait("profile-setup-done").isEnabled, "Done waits for a well-formed @name")
        shot("onboarding-profile-rules")
    }

    /// The profile's picture: a drawn animal at once (`picture_set {drawn}`), then a photo from the system's picker,
    /// cropped in a circle (`picture_set {photo}`).
    func testPicturePickerAndCrop() {
        launch("profile-picture")
        wait("profile-picture-change").tap()
        wait("picture-photo")
        shot("onboarding-picture-picker")
        wait("picture-bear").tap()
        sent("picture_set", "drawn=set1/bear")

        wait("profile-picture-change").tap()
        wait("picture-photo").tap()
        pickFirstPhoto("onboarding-photo-picker")
        let use = wait("picture-crop-use", timeout: 10)
        // Move the photo under the circle before using it
        app.swipeLeft()
        shot("onboarding-picture-crop")
        use.tap()
        sent("picture_set", "photo=")
        shot("onboarding-picture-photo")
    }

    /// Settings → Username: the @name, hidden from search and shown again, removed (asked first), another claimed.
    func testUsernameHideRemoveClaim() {
        launch("username")
        wait("username-current")
        shot("onboarding-username")
        wait("username-hide").tap()
        sent("username_hide")
        wait("username-show")
        shot("onboarding-username-hidden")
        wait("username-show").tap()
        sent("username_set", "name=amigo")
        wait("username-hide")
        wait("username-remove").tap()
        confirmDialog("username-remove-confirm")
        sent("username_remove")
        let field = wait("username-field")
        field.tap()
        field.typeText("amigo_two")
        dismissKeyboardIntro()
        wait("username-claim").tap()
        sent("username_set", "name=amigo_two")
        wait("username-current")
    }

    /// The tour from Settings → Help: it opens the Chats tab, a ring and a card per step, Next, then Done.
    func testTourFromSettings() {
        launch("settings")
        scrollTo("settings-help").tap()
        wait("help-tour").tap()
        wait("tour-chats", timeout: 10)
        XCTAssertTrue(wait("compose-menu").exists, "the tour is on the Chats tab")
        XCTAssertEqual(wait("tour-count").label, "1 of 2")
        sleep(1)
        shot("onboarding-tour-chats")
        wait("tour-next").tap()
        wait("tour-invite")
        XCTAssertEqual(wait("tour-count").label, "2 of 2")
        sleep(1)
        shot("onboarding-tour-invite")
        // Nothing under the ring is blocked: the compose button still opens its menu
        XCTAssertTrue(wait("compose-menu").isHittable)
        wait("tour-next").tap()
        XCTAssertTrue(app.descendants(matching: .any)["tour-invite"].waitForNonExistence(timeout: 5), "Done ends it")

        // Again from Settings (still on Help), and Skip ends it at once
        app.tabBars.buttons.element(boundBy: 3).tap()
        wait("help-tour").tap()
        wait("tour-skip", timeout: 10).tap()
        XCTAssertTrue(app.descendants(matching: .any)["tour-chats"].waitForNonExistence(timeout: 5), "Skip ends it")
    }
}

extension XCUIElement {
    /// The point just inside the field's right end: a tap there puts the cursor after the text.
    func endOfText() -> XCUICoordinate { coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)) }

    /// Waits until a text field shows this text.
    func waitForValue(_ text: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (value as? String) == text { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return (value as? String) == text
    }
}

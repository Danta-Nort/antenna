// SPDX-License-Identifier: AGPL-3.0-only
// One card for anyone (owner, 10.12.2026: a chat's profile showed only "New contact"): from a chat's header the
// existing contact's real card (name, @name, trust level, the round actions, what is known), a message request's card
// with Accept, and the card of a group member who is not a contact with Add to contacts. The chat runs in the
// chats-area harness (its own core in the root's environment): the profile sheet must talk to that core, so a sheet put
// above the root again would get `NoCore` and fail here. Screenshots go to SHOTS_DIR as `profile-<name>.png`.

import XCTest

final class ProfileCardUITests: ContactsUITestCase {
    private func launchChats() {
        app = XCUIApplication()
        app.launchArguments = ["-screen", "chats-area", "-core", "fake", "-UITestsMuted", "YES", "-chatNoFocus", "-chatDraftsReset"]
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        wait("notes-row", timeout: 15)
    }

    private func launch(_ screen: String, _ extra: [String]) {
        app = XCUIApplication()
        app.launchArguments = ["-screen", screen, "-core", "fake", "-UITestsMuted", "YES"] + extra
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
    }

    private func row(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chat-row")
            .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }

    private func label(_ id: String) -> String { wait(id).label }

    /// Opens [name]'s chat from the list and its profile from the header.
    private func openProfileFromHeader(_ name: String) {
        let r = row(name)
        XCTAssertTrue(r.waitForExistence(timeout: 8), name)
        r.tap()
        wait("header.title", timeout: 8).tap()
    }

    private func closeProfile() {
        wait("profile-close").tap()
        XCTAssertTrue(app.descendants(matching: .any)["contact-card"].waitForNonExistence(timeout: 5))
    }

    /// The regression: the chat's header opens the existing contact's real card, never "New contact".
    func testChatHeaderOpensTheRealCard() {
        launchChats()
        openProfileFromHeader("Emily Carter")
        XCTAssertEqual(label("contact-name"), "Emily Carter")
        XCTAssertTrue(label("contact-username").contains("emily_carter"), "the @name")
        for id in ["contact-message", "contact-voice", "contact-video", "contact-mute", "contact-search",
                   "contact-verified", "contact-since"] {
            wait(id)
        }
        shot("profile-from-chat-header")
        XCTAssertTrue(scrollTo("trust-3").isSelected, "Emily's trust level (3) is the chosen one")
        shot("profile-from-chat-header-levels")
        closeProfile()

        // A contact the owner never named: their own name, not the core's placeholder label
        wait("chat.list")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        openProfileFromHeader("Jordan Lee")
        XCTAssertEqual(label("contact-name"), "Jordan Lee")
        XCTAssertTrue(label("contact-username").contains("jordan"))
        wait("contact-via")
        XCTAssertTrue(scrollTo("closeness-close").isSelected, "Jordan is Close")
        closeProfile()
    }

    /// The card at the top of the history opens the same card; Mute and Search work from it.
    func testHistoryCardOpensTheCardWithMuteAndSearch() {
        launchChats()
        let r = row("Emily Carter")
        XCTAssertTrue(r.waitForExistence(timeout: 8))
        r.tap()
        let name = app.descendants(matching: .any)["card.name"].firstMatch
        for _ in 0..<12 where !(name.exists && name.isHittable) { app.swipeDown() }
        name.tap()
        XCTAssertEqual(label("contact-name"), "Emily Carter")
        wait("contact-mute").tap()
        let log = app.descendants(matching: .any)["core-log"].firstMatch
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !log.label.contains("chat_set notify=off") { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(log.label.contains("chat_set notify=off"), log.label)
        wait("contact-search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("invoice")
        XCTAssertTrue(app.descendants(matching: .any)["contact-search-hit"].firstMatch.waitForExistence(timeout: 5))
        shot("profile-search")
    }

    /// A message request: who they are, how they came, Accept with the PIN.
    func testRequestCard() {
        launch("contact-page-request", ["-chatFixture", "contacts=contacts-request"])
        XCTAssertEqual(label("contact-name"), "Maria López")
        XCTAssertTrue(label("contact-username").contains("maria_lopez"))
        wait("contact-request")
        wait("contact-decline")
        wait("contact-request-block")
        wait("contact-via")
        wait("contact-since")
        shot("profile-request")
        wait("contact-accept").tap()
        enterPin()
        sent("request_accept")
    }

    /// Someone with no link here (a group member who is not a contact): what is known and Add to contacts.
    func testStrangerCard() {
        launch("contact-page-stranger", [])
        XCTAssertFalse(label("contact-name").isEmpty)
        wait("contact-not-contact")
        XCTAssertTrue(label("contact-groups").contains("Contract team"))
        shot("profile-stranger")
        wait("contact-add").tap()
        wait("add-username-field")
        shot("profile-stranger-add")
    }
}

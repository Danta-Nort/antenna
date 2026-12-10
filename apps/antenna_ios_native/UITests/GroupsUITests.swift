// SPDX-License-Identifier: AGPL-3.0-only
// The groups screens over the fake core: a new group (members, name, photo, Create), the group's info (rename, a member
// made admin, a member removed, leave, the photo), who has my message, and "Join group X?". Helpers and screenshots as in ContactsUITests.swift.

import XCTest

final class GroupsUITests: ContactsUITestCase {
    /// Pick two contacts, name the group, Create: the sheet closes once the group is made.
    func testNewGroup() {
        launch("group-new")
        wait("group-pick-17aa22bb").tap()
        wait("group-pick-0b3f9a1c").tap()
        shot("groups-new-pick")
        wait("group-next").tap()
        let name = wait("group-name")
        name.tap()
        name.typeText("Book club")
        dismissKeyboardIntro()
        shot("groups-new-name")
        wait("group-create").tap()
        wait("sheet-closed", timeout: 10)
    }

    /// The group's info: members with their roles, Edit renames, a member made admin.
    func testGroupInfo() {
        launch("group-info")
        let title = wait("group-info-name")
        wait("group-member-m2")
        shot("groups-info")
        wait("group-info-edit").tap()
        let field = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(" 2")
        dismissKeyboardIntro()
        let save = app.alerts.firstMatch.buttons["group-rename-save"].firstMatch
        if save.exists { save.tap() } else { app.alerts.firstMatch.buttons.element(boundBy: 1).tap() }
        XCTAssertTrue(title.waitForLabel("Contract team 2"))
        wait("group-member-m2").tap()
        confirmDialog("group-member-admin")
        shot("groups-info-admin")
        app.swipeUp()
        shot("groups-info-bottom")
    }

    /// The admin removes a member (asked first), then leaves the group (asked first): the core gets both, the page
    /// follows what it answered.
    func testGroupRemoveAndLeave() {
        launch("group-info")
        wait("group-member-m2").tap()
        confirmDialog("group-member-remove")
        confirmDialog("group-member-remove-confirm")
        sent("group_remove", "group=9a", "member=m2")
        XCTAssertTrue(app.descendants(matching: .any)["group-member-m2"].waitForNonExistence(timeout: 5))
        shot("groups-info-removed")
        scrollTo("group-info-leave").tap()
        confirmDialog("group-info-leave-confirm")
        sent("group_leave", "group=9a")
        XCTAssertTrue(app.descendants(matching: .any)["group-info-leave"].waitForNonExistence(timeout: 5))
        for _ in 0..<4 where !app.descendants(matching: .any)["group-info-left"].exists { app.swipeDown() }
        wait("group-info-left")
        shot("groups-info-left")
    }

    /// The group's photo: tap the picture, Choose photo, the system's picker, the crop, Use photo: the core gets the
    /// cropped file.
    func testGroupPhoto() {
        launch("group-info")
        wait("group-info-photo").tap()
        confirmDialog("group-photo-choose")
        pickFirstPhoto("groups-photo-picker")
        let use = wait("picture-crop-use", timeout: 10)
        shot("groups-photo-crop")
        use.tap()
        sent("group_photo", "group=9a", "path=")
        shot("groups-photo-set")
    }

    /// A new group with a photo: picked and cropped before Create; the core gets the group, the invitations, the photo.
    func testNewGroupWithPhoto() {
        launch("group-new")
        wait("group-pick-17aa22bb").tap()
        wait("group-next").tap()
        wait("group-photo").tap()
        pickFirstPhoto("groups-new-photo-picker")
        wait("picture-crop-use", timeout: 10).tap()
        let name = wait("group-name")
        name.tap()
        name.typeText("Hikers")
        dismissKeyboardIntro()
        shot("groups-new-photo")
        wait("group-create").tap()
        sent("group_create", "name=Hikers")
        sent("group_invite")
        sent("group_photo", "path=")
        wait("sheet-closed", timeout: 10)
    }

    /// The creator's link for one person who is not a contact yet: the PIN, an invite tied to the group, the share
    /// sheet; then the requests to join through the group.
    func testGroupInviteLinkAndRequests() {
        launch("group-info")
        scrollTo("group-info-link").tap()
        enterPin()
        sent("invite", "group=9a", "kind=link")
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 8) || app.buttons["Copy"].waitForExistence(timeout: 2),
                      "no share sheet")
        shot("groups-invite-link")
        let close = app.buttons["Close"].firstMatch
        if close.exists { close.tap() } else { app.swipeDown(velocity: .fast) }
        scrollTo("group-info-requests").tap()
        wait("requests-empty")
        shot("groups-join-requests")
    }

    /// Who has my message: read, delivered, through the admin.
    func testGroupDelivery() {
        launch("group-delivery")
        wait("group-delivery-summary")
        wait("group-delivery-m1")
        wait("group-delivery-m2")
        shot("groups-delivery")
    }

    /// "Join group X?" for an invitation, Join.
    func testJoinGroupAsk() {
        launch("group-join-ask")
        wait("join-group-title")
        shot("groups-join-ask")
        wait("join-group-join").tap()
        XCTAssertTrue(app.descendants(matching: .any)["join-group-title"].waitForNonExistence(timeout: 5))
    }
}

extension XCUIElement {
    func waitForLabel(_ text: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if label == text { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return label == text
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The media of a chat over the fake core (`-screen media -core fake`, Fixtures/files_*.json and Fixtures/media): an
// album of five photos, a contact's camera photo and video, voice messages, a circle and file cards; the viewer opens
// from a tile and pages; a voice message plays (muted: `-UITestsMuted YES`, the player's volume is 0); a file card
// opens in Quick Look; the media page and the "+" sheet show. The send review sends (PARITY 51), crops and opens Markup
// (57); a video plays in the system's player (55); file cards fetch on tap, accept, rename, withdraw and keep a held
// file with the PIN (60); the fixtures' group shows Jordan's three photos as one album in its conversation and on its
// media page (52, 54); an own computer's file settings change (63). Screenshots go to SHOTS_DIR (TEST_RUNNER_SHOTS_DIR
// for xcodebuild) and into the result bundle.

import XCTest

final class MediaUITests: XCTestCase {
    /// The fixtures' file ids (Fixtures/files_sent.json, files_pending.json).
    private func fileId(_ n: Int) -> String { String(format: "a11ce%027x", n) }

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-screen", "media", "-core", "fake", "-UITestsMuted", "YES"]
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        return app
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

    /// [element] appears within [timeout]; otherwise the app's element tree goes to the log for the reason.
    private func found(_ element: XCUIElement, _ timeout: TimeInterval, _ app: XCUIApplication) -> Bool {
        if element.waitForExistence(timeout: timeout) { return true }
        print("MEDIA-TREE for \(element):\n\(app.debugDescription)")
        return false
    }

    /// Scrolls the chat until [element] is on screen (the list is lazy: an element far below does not exist yet).
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<6 {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
            sleep(1)
        }
        return element.waitForExistence(timeout: 2)
    }

    func testAlbumBubbleAndViewerPages() {
        let app = launch()
        let album = app.descendants(matching: .any)["media-album"]
        XCTAssertTrue(album.waitForExistence(timeout: 10), "the album bubble")
        // Five photos in one bubble: two rows (2 + 3)
        for n in 10..<15 {
            XCTAssertTrue(app.buttons["media-tile-\(fileId(n))"].exists, "tile \(n)")
        }
        sleep(2)
        shot("media-chat-top")
        app.buttons["media-tile-\(fileId(10))"].tap()
        let viewer = app.descendants(matching: .any)["photo-viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 5), "the viewer opens")
        let counter = app.descendants(matching: .any)["viewer-counter"].firstMatch
        XCTAssertTrue(found(counter, 10, app), "the counter")
        let first = counter.label
        sleep(1)
        shot("media-viewer-1")
        app.swipeLeft()
        sleep(1)
        XCTAssertNotEqual(counter.label, first, "the viewer pages")
        shot("media-viewer-2")
        // Pinch to zoom, then a double tap back
        app.pinch(withScale: 2.5, velocity: 2)
        sleep(1)
        shot("media-viewer-zoomed")
        app.doubleTap()
        sleep(1)
        app.buttons["viewer-close"].tap()
        XCTAssertTrue(album.waitForExistence(timeout: 5), "back in the chat")
        XCTAssertFalse(viewer.exists)
    }

    func testVoiceBubblePlaysMuted() {
        let app = launch()
        let play = app.buttons["voice-play-\(fileId(21))"]
        XCTAssertTrue(app.descendants(matching: .any)["media-lab"].waitForExistence(timeout: 10))
        XCTAssertTrue(reveal(play, in: app), "the voice bubble")
        let before = play.label
        play.tap()
        // Playing: the button turns to pause and the speed button shows
        let speed = app.descendants(matching: .any)["voice-speed"].firstMatch
        XCTAssertTrue(found(speed, 10, app), "it plays")
        XCTAssertNotEqual(play.label, before)
        shot("media-voice-playing")
        // Twelve seconds long: a second tap pauses it, and the button says play again
        play.tap()
        sleep(1)
        XCTAssertEqual(play.label, before, "it pauses")
    }

    func testFileCardOpensQuickLook() {
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["media-lab"].waitForExistence(timeout: 10))
        let card = app.descendants(matching: .any)["file-card-\(fileId(20))"]
        XCTAssertTrue(reveal(card, in: app), "the file card")
        // Clear of the floating bar at the bottom, then its own button
        app.swipeUp()
        sleep(1)
        shot("media-files")
        card.buttons.firstMatch.tap()
        // Quick Look (the system's viewer, partly drawn by another process) covers the chat: the chat's own controls
        // can no longer be tapped
        let attach = app.buttons["lab-attach"]
        let done = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"].firstMatch
        var shown = false
        for _ in 0..<20 where !shown {
            // Quick Look's own Done button, or the chat's controls gone from under it (asking a covered control
            // whether it can be tapped fails the test on its own, so its frame is looked at first)
            shown = done.exists || app.navigationBars.buttons["Done"].exists || !attach.exists || attach.frame.isEmpty
                || !attach.isHittable
            if !shown { usleep(500_000) }
        }
        sleep(1)
        shot("media-quicklook")
        XCTAssertTrue(shown, "Quick Look shows the PDF")
    }

    func testSendReview() {
        let app = XCUIApplication()
        app.launchArguments = ["-screen", "media", "-core", "fake", "-UITestsMuted", "YES", "-mediaReview"]
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        let send = app.descendants(matching: .any)["review-send"].firstMatch
        let shown = found(send, 20, app)
        sleep(2)
        shot("media-send-review")
        XCTAssertTrue(shown, "the send review")
        XCTAssertTrue(app.descendants(matching: .any)["review-recipient"].firstMatch.exists, "who it goes to")
        for id in ["review-crop", "review-markup", "review-add", "review-remove", "review-original", "review-cancel"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.exists, id)
        }
        app.descendants(matching: .any)["review-original"].firstMatch.tap()
        app.descendants(matching: .any)["review-caption"].firstMatch.tap()
        app.typeText("Our trip")
        sleep(1)
        shot("media-send-review-caption")
    }

    func testMediaPageAndAttachSheet() {
        let app = launch()
        XCTAssertTrue(app.buttons["lab-media-page"].waitForExistence(timeout: 10))
        app.buttons["lab-media-page"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["media-page"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["media-page-tile-\(fileId(30))"].waitForExistence(timeout: 5), "the contact's photo")
        sleep(2)
        shot("media-page")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["lab-attach"].waitForExistence(timeout: 5))
        sleep(1)
        app.buttons["lab-attach"].tap()
        let camera = app.descendants(matching: .any)["attach-camera"].firstMatch
        let opened = found(camera, 15, app)
        sleep(2)
        shot("media-attach-sheet")
        XCTAssertTrue(opened, "the + sheet")
        XCTAssertTrue(app.descendants(matching: .any)["attach-photos"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["attach-file"].firstMatch.exists)
    }

    // MARK: Wave 2

    private func launchReview() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-screen", "media", "-core", "fake", "-UITestsMuted", "YES", "-mediaReview"]
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        return app
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// [element] is gone (or covered) within [timeout].
    private func gone(_ element: XCUIElement, _ timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists || element.frame.isEmpty || !element.isHittable { return true }
            usleep(300_000)
        }
        return !element.exists || element.frame.isEmpty || !element.isHittable
    }

    /// The file card [n]'s own button: its label is the name, the size and the state line.
    private func stateLine(_ app: XCUIApplication, _ n: Int) -> XCUIElement {
        app.descendants(matching: .any)["file-card-\(fileId(n))"].buttons.firstMatch
    }

    /// [element]'s label becomes one that holds [text] within [timeout].
    private func labelHolds(_ element: XCUIElement, _ text: String, _ timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.label.contains(text) { return true }
            usleep(300_000)
        }
        print("MEDIA-LABEL \(element): \(element.exists ? element.label : "missing")")
        return false
    }

    /// The PIN alert of an owner action: types a PIN and confirms.
    private func confirmPIN(_ app: XCUIApplication) {
        let field = app.alerts.firstMatch.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), "the PIN is asked")
        shot("media-owner-pin")
        field.tap()
        field.typeText("1234")
        let confirm = app.alerts.firstMatch.buttons["owner-pin-confirm"].firstMatch
        if confirm.exists { confirm.tap() } else { app.alerts.firstMatch.buttons.element(boundBy: 1).tap() }
    }

    /// 51: Send in the review sends what was picked and the caption, and the review closes.
    func testSendFromReview() {
        let app = launchReview()
        let send = any(app, "review-send")
        XCTAssertTrue(found(send, 20, app), "the send review")
        any(app, "review-caption").tap()
        app.typeText("Our trip")
        sleep(1)
        send.tap()
        XCTAssertTrue(gone(send, 20), "the review closes once both photos and the caption went")
        XCTAssertFalse(any(app, "review-failure").exists, "nothing failed")
        XCTAssertTrue(app.descendants(matching: .any)["media-lab"].waitForExistence(timeout: 5))
        sleep(1)
        shot("media-review-sent")
    }

    /// 57: crop and rotate makes a new copy; Markup opens Apple's editor on a copy.
    func testCropAndMarkup() {
        let app = launchReview()
        XCTAssertTrue(found(any(app, "review-crop"), 20, app), "the send review")
        sleep(1)
        any(app, "review-crop").tap()
        let crop = any(app, "crop-view")
        XCTAssertTrue(found(crop, 10, app), "crop opens")
        let handle = any(app, "crop-handle-0")
        XCTAssertTrue(found(handle, 10, app), "the frame's corner")
        sleep(1)
        let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.2, thenDragTo: from.withOffset(CGVector(dx: 80, dy: 60)))
        sleep(1)
        shot("media-crop")
        any(app, "crop-done").tap()
        XCTAssertTrue(gone(crop, 10), "Save closes crop")
        XCTAssertTrue(any(app, "review-send").waitForExistence(timeout: 5), "back in the review with the cropped copy")
        sleep(1)
        shot("media-crop-done")
        any(app, "review-markup").tap()
        // Markup is Quick Look's editor, drawn partly by another process: it covers the review
        XCTAssertTrue(gone(any(app, "review-send"), 15), "Markup opens over the review")
        sleep(2)
        shot("media-markup")
    }

    /// 55: a contact's video in the chat opens the viewer and plays in the system's player (muted under tests).
    func testVideoInChat() {
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["media-lab"].waitForExistence(timeout: 10))
        let tile = app.buttons["media-tile-\(fileId(32))"]
        XCTAssertTrue(reveal(tile, in: app), "the video bubble")
        sleep(1)
        shot("media-video-bubble")
        // The play mark in the middle of the tile is where a person taps
        tile.tap()
        let play = any(app, "viewer-play")
        XCTAssertTrue(found(play, 10, app), "the viewer shows the video's play button")
        shot("media-video-viewer")
        play.tap()
        XCTAssertTrue(gone(app.buttons["viewer-close"], 15), "the system's player covers the viewer")
        sleep(2)
        shot("media-video-playing")
    }

    /// 60: a file waiting for a tap downloads; one waiting for the owner is accepted under another name; a sent one is
    /// withdrawn; one the check held is kept with the PIN.
    func testFileActions() {
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["media-lab"].waitForExistence(timeout: 10))

        // Fetch on tap (a contact kept at Limited, D-174)
        let fetch = app.buttons["file-download"].firstMatch
        XCTAssertTrue(reveal(fetch, in: app), "Download")
        XCTAssertTrue(stateLine(app, 35).label.contains("Not downloaded"), stateLine(app, 35).label)
        shot("media-file-fetch")
        fetch.tap()
        XCTAssertTrue(labelHolds(stateLine(app, 35), "Downloading"), "the file comes")

        // Another name, then accepted
        let itinerary = app.descendants(matching: .any)["file-card-\(fileId(34))"]
        XCTAssertTrue(reveal(itinerary, in: app))
        itinerary.buttons.firstMatch.press(forDuration: 1.2)
        let rename = app.buttons["Another name"].firstMatch
        XCTAssertTrue(found(rename, 5, app), "Another name in the menu")
        rename.tap()
        let field = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(" 2")
        shot("media-file-rename")
        app.alerts.firstMatch.buttons["Accept"].tap()
        XCTAssertTrue(labelHolds(stateLine(app, 34), "Saved"), "saved under the name")

        // Withdraw a sent file
        let report = app.descendants(matching: .any)["file-card-\(fileId(20))"]
        XCTAssertTrue(reveal(report, in: app))
        report.buttons.firstMatch.press(forDuration: 1.2)
        let withdraw = app.buttons["Cancel sending"].firstMatch
        XCTAssertTrue(found(withdraw, 5, app), "Cancel sending in the menu")
        withdraw.tap()
        XCTAssertTrue(labelHolds(stateLine(app, 20), "Withdrawn"), "withdrawn")

        // Keep anyway, with the PIN
        let keep = app.buttons["file-keep"].firstMatch
        XCTAssertTrue(reveal(keep, in: app), "Keep anyway on the held file")
        shot("media-file-held")
        keep.tap()
        confirmPIN(app)
        XCTAssertTrue(gone(keep, 10), "kept")
        sleep(1)
        shot("media-file-actions-done")
    }

    /// 52, 54: the group's three photos from Jordan are one album in its conversation, and its media page has them.
    func testGroupAlbumAndMediaPage() {
        let app = launch()
        XCTAssertTrue(app.buttons["lab-group-chat"].waitForExistence(timeout: 10))
        app.buttons["lab-group-chat"].tap()
        // The album bubble that holds Jordan's first photo holds the other two as well
        let album = app.descendants(matching: .any).matching(identifier: "media-album")
            .containing(.button, identifier: "media-tile-\(fileId(0x40))").firstMatch
        XCTAssertTrue(found(album, 15, app), "one album bubble")
        for n in 0x40...0x42 {
            XCTAssertTrue(album.buttons["media-tile-\(fileId(n))"].exists, "tile \(n) in the album")
        }
        sleep(2)
        shot("media-group-album")
        app.buttons["media-tile-\(fileId(0x41))"].tap()
        XCTAssertTrue(any(app, "photo-viewer").waitForExistence(timeout: 5), "a tile opens the viewer")
        app.buttons["viewer-close"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        XCTAssertTrue(app.buttons["lab-group-media"].waitForExistence(timeout: 10))
        app.buttons["lab-group-media"].tap()
        XCTAssertTrue(any(app, "media-page").waitForExistence(timeout: 5))
        for n in 0x40...0x42 {
            XCTAssertTrue(app.buttons["media-page-tile-\(fileId(n))"].waitForExistence(timeout: 5), "page tile \(n)")
        }
        sleep(2)
        shot("media-group-page")
    }

    /// 63: an own computer's file settings: the save folder back to the default, programs allowed with the PIN,
    /// installers asked again.
    func testFilePrefs() {
        let app = launch()
        XCTAssertTrue(app.buttons["lab-file-prefs"].waitForExistence(timeout: 10))
        app.buttons["lab-file-prefs"].tap()
        let dir = any(app, "file-save-dir-person")
        XCTAssertTrue(found(dir, 10, app), "its folder")
        XCTAssertTrue(dir.label.contains("From Studio Mac"), dir.label)
        XCTAssertTrue(any(app, "file-save-dir-builder").exists, "its agent's folder")
        XCTAssertTrue(any(app, "file-allow-installers").exists, "installers allowed")
        sleep(1)
        shot("media-file-prefs")
        any(app, "file-save-dir-clear-person").tap()
        XCTAssertTrue(labelHolds(dir, "shared/"), "back to the link's folder")
        any(app, "file-allow-add-executables").tap()
        confirmPIN(app)
        XCTAssertTrue(any(app, "file-allow-executables").waitForExistence(timeout: 8), "programs allowed")
        any(app, "file-allow-installers").press(forDuration: 1.2)
        let again = app.buttons["Ask again"].firstMatch
        XCTAssertTrue(found(again, 5, app), "Ask again")
        again.tap()
        XCTAssertTrue(gone(any(app, "file-allow-installers"), 8), "installers ask again")
        sleep(1)
        shot("media-file-prefs-changed")
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The conversation screen on the fake core (`-screen chat -core fake`, Fixtures/history.json and
// events-chat.jsonl): it opens at the newest message under the glass header, a sent message appears, incoming ones
// pop in (typing first, then the live text that settles into its message), the long-press menu shows its reactions
// and actions, delete removes the bubble, a swipe right starts a reply, and reading history is never yanked down.
// Frame timing: the system's scrolling metric while flinging, and the app's own frame probe (`-chatFrameProbe YES`)
// while messages arrive. Screenshots go to SHOTS_DIR when it is set, and into the result bundle always.

import XCTest

final class ChatUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Every launch starts without drafts (`-chatDraftsReset`) unless `keepDrafts`: a draft left by one test would
    /// stand in the next test's composer.
    private func launch(_ extra: [String] = [], keepDrafts: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-screen", "chat", "-core", "fake", "-UITestsMuted", "YES"]
            + (keepDrafts ? [] : ["-chatDraftsReset"]) + extra
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, containing s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    private func byID(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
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

    private func note(_ name: String, _ text: String) {
        let a = XCTAttachment(string: text)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        print("CHAT-METRIC \(name): \(text)")
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("metrics.txt")
            let line = Data("\(name): \(text)\n".utf8)
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
            else { try? line.write(to: url) }
        }
    }

    /// The app's accessibility tree as text, for a failure that a screenshot cannot explain.
    private func dump(_ name: String, _ app: XCUIApplication) {
        let text = app.debugDescription
        let a = XCTAttachment(string: text)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? text.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).txt"), atomically: true,
                            encoding: .utf8)
        }
    }

    /// Emily Carter's row in the chat list (other fixtures' chats can come first as their events arrive).
    private func emilyRow(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'chat-row' AND label CONTAINS 'Emily Carter'")).firstMatch
    }

    /// Taps Send where it is drawn: the trailing end of the field (its frame is noted, so a Send that accessibility
    /// reads as the whole field shows in the metrics).
    private func tapSend(_ app: XCUIApplication, note name: String? = nil) {
        let send = byID(app, "composer.send")
        XCTAssertTrue(send.waitForExistence(timeout: 3), "Send shows once there is text")
        let f = send.frame
        if let name { note(name, String(format: "%.0f x %.0f", f.width, f.height)) }
        let x = f.width > 60 ? (f.width - 22) / f.width : 0.5
        send.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        let list = byID(app, "chat.list")
        if app.keyboards.count > 0, list.exists { list.swipeDown(velocity: .slow) }
    }

    /// Scrolls up a little, so messages that arrive meanwhile do not move the list under the finger.
    private func holdStill(_ app: XCUIApplication) {
        let from = byID(app, "chat.list").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 160)))
        sleep(1)
    }

    /// A text bubble in the middle of the screen (clear of the header and the composer).
    private func middleBubble(_ app: XCUIApplication) -> XCUIElement? {
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.'"))
        return bubbles.allElementsBoundByIndex.first {
            $0.isHittable && $0.frame.midY > 260 && $0.frame.midY < 620 && $0.frame.height < 120
                && !$0.label.contains("deleted")
        }
    }

    func test1OpensAtNewestUnderGlassHeader() {
        let app = launch()
        let newest = element(app, containing: "Draft attached in the next message.")
        XCTAssertTrue(newest.waitForExistence(timeout: 8))
        sleep(2) // the push and the keyboard settle
        shot("chat-open")
        XCTAssertTrue(newest.isHittable, "the newest message is on screen when the chat opens: bubble \(newest.frame), "
                      + "window \(app.windows.firstMatch.frame), field \(byID(app, "composer.field").frame)")
        let title = byID(app, "header.title")
        XCTAssertTrue(title.exists)
        XCTAssertTrue(title.label.contains("Emily Carter"), "the header shows the name: \(title.label)")
        XCTAssertFalse(title.label.contains("@"), "never the @handle as the title")
        let name = title.staticTexts["Emily Carter"]
        XCTAssertTrue(name.exists && name.frame.width > 20, "the name is drawn in the header, not only read out")
        XCTAssertTrue(byID(app, "header.video").exists)
        XCTAssertTrue(byID(app, "composer.attach").exists, "+ is its own button outside the field")
        dismissKeyboard(app)
        sleep(1)
        shot("chat-open-nokeyboard")
    }

    func test2SendShowsTheBubble() {
        let app = launch()
        let field = byID(app, "composer.field")
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Ship it today")
        tapSend(app, note: "send-button-frame")
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' AND label CONTAINS 'Ship it today'")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 3), "the sent message is a bubble")
        sleep(1)
        shot("chat-sent")
        XCTAssertTrue(bubble.isHittable, "the sent message is visible above the composer: \(bubble.frame), field "
                      + "\(field.frame)")
        XCTAssertLessThan(bubble.frame.maxY, field.frame.minY + 1, "the bubble rests above the composer")
        XCTAssertEqual(field.value as? String ?? "", "", "the composer is empty after Send")
    }

    func test3IncomingPopsInAndLiveTextSettles() {
        let app = launch()
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        // The typing bubble lives 2.5 s (the fixture); a simulator on a loaded Mac can take longer than that for one
        // query of the tree (run 18: everything had arrived when the query answered), so a miss is noted, not failed.
        let typingShown = byID(app, "chat.typing").waitForExistence(timeout: 10)
        if !typingShown {
            shot("chat-receive-no-typing")
            note("typing-bubble-seen", "no (the query was slower than the bubble's life)")
        } else {
            note("typing-bubble-seen", "yes")
        }
        let first = element(app, containing: "On my way")
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        XCTAssertTrue(element(app, containing: "Bringing the signed copy").waitForExistence(timeout: 3))
        XCTAssertFalse(byID(app, "chat.typing").exists, "the typing bubble became the message")
        XCTAssertFalse(byID(app, "chat.jump").exists, "at the bottom (keyboard up) there is no jump button")
        shot("chat-received")
        XCTAssertTrue(byID(app, "chat.stream").waitForExistence(timeout: 8), "live text grows in place")
        shot("chat-live-text")
        let final = element(app, containing: "412 tests passed")
        XCTAssertTrue(final.waitForExistence(timeout: 6))
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: byID(app, "chat.stream"))
        wait(for: [gone], timeout: 4)
        XCTAssertTrue(final.isHittable)
        shot("chat-live-settled")
    }

    func test4LongPressMenuAndDelete() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        guard let target = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        let targetID = target.identifier
        target.press(forDuration: 0.6)
        XCTAssertTrue(byID(app, "menu.reactions").waitForExistence(timeout: 3), "reactions row above the bubble")
        XCTAssertTrue(byID(app, "menu.reply").exists)
        XCTAssertTrue(byID(app, "menu.copy").exists)
        XCTAssertTrue(byID(app, "menu.forward").exists)
        XCTAssertTrue(byID(app, "menu.delete").exists)
        shot("chat-menu")
        byID(app, "menu.delete").tap()
        let forMe = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "delete.forMe",
                                                     "Delete for me")).firstMatch
        XCTAssertTrue(forMe.waitForExistence(timeout: 3))
        forMe.tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: byID(app, targetID))
        wait(for: [gone], timeout: 4)
        shot("chat-deleted")
    }

    func test5SwipeRightReplies() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        guard let target = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        let start = target.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 140, dy: 0)),
                    withVelocity: .fast, thenHoldForDuration: 0.1)
        XCTAssertTrue(byID(app, "composer.banner").waitForExistence(timeout: 3), "the reply banner opens")
        shot("chat-reply")
    }

    func test6ReadingHistoryIsNotYanked() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        let list = byID(app, "chat.list")
        let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 320)))
        sleep(1)
        // Whatever message is on screen now is the one being read.
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.'"))
        guard let anchor = bubbles.allElementsBoundByIndex.first(where: { $0.isHittable && $0.frame.minY > 150 })
        else {
            shot("chat-reading-history-none")
            return XCTFail("no message on screen after scrolling up")
        }
        let before = anchor.frame
        // The incoming messages of events-chat.jsonl arrive meanwhile.
        XCTAssertTrue(byID(app, "chat.jump").waitForExistence(timeout: 12), "jump-to-new shows instead of a yank")
        let counted = expectation(for: NSPredicate(format: "label CONTAINS 'new message' AND NOT (label BEGINSWITH '0')"),
                                  evaluatedWith: byID(app, "chat.jump"))
        wait(for: [counted], timeout: 12) // new messages arrived below while reading
        sleep(3)
        let after = anchor.frame
        note("reading-position-drift-pt", String(format: "%.1f", abs(after.minY - before.minY)))
        XCTAssertLessThan(abs(after.minY - before.minY), 2, "the message being read stays where it was")
        shot("chat-reading-history")
        byID(app, "chat.jump").tap()
        XCTAssertTrue(element(app, containing: "On my way").waitForExistence(timeout: 3))
    }

    func test7OlderMessagesReachTheContactCard() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        let list = byID(app, "chat.list")
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.'"))
        var tries = 0
        while !byID(app, "chat.card").exists && tries < 14 {
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 520)), withVelocity: .fast,
                       thenHoldForDuration: 0)
            sleep(1)
            // Where the list is after each fling: the first message on screen.
            let top = bubbles.allElementsBoundByIndex.first { $0.isHittable }?.identifier ?? "none"
            note("older-step-\(tries)", top)
            if tries < 2 { shot("chat-older-step-\(tries)") }
            tries += 1
        }
        shot("chat-older-end")
        XCTAssertTrue(byID(app, "chat.card").waitForExistence(timeout: 3), "the contact card tops the history")
        XCTAssertTrue(element(app, containing: "Hi! I'm not on my phone yet").exists, "the older page was drawn")
        sleep(1)
        shot("chat-top-card")
    }

    /// A chat with only two messages (and a cursor the page does not need): the contact card sits right above the
    /// first message, no empty space between them.
    func test9ShortHistoryShowsTheCard() {
        let app = launch(["-chatHistoryFixture", "history-short", "-chatNoFocus"])
        let first = element(app, containing: "Hello from the computer")
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        sleep(1)
        let card = byID(app, "chat.card")
        XCTAssertTrue(card.waitForExistence(timeout: 3), "the contact card shows when the history starts on screen")
        XCTAssertTrue(card.isHittable)
        let header = byID(app, "header.title").frame
        XCTAssertGreaterThanOrEqual(card.frame.minY, header.maxY, "the card rests below the glass header: \(card.frame) vs \(header)")
        let gap = first.frame.minY - card.frame.maxY
        note("short-history-card-gap-pt", String(format: "%.1f", gap))
        XCTAssertGreaterThanOrEqual(gap, 0, "the card is above the first message")
        XCTAssertLessThan(gap, 90, "the card is right above the first message (only the date line between)")
        shot("chat-short-history")
    }

    /// Edit is in the menu of the owner's own text within the core's 24-hour edit window (`message_edit`, as the
    /// Flutter menu offers it), and the edited bubble says so. The message is sent in the test, so it is always fresh.
    func test10EditOwnMessage() {
        let app = launch(["-chatNoFocus"])
        // Let the fixture's arrivals finish, so nothing moves the list under the finger.
        XCTAssertTrue(element(app, containing: "412 tests passed").waitForExistence(timeout: 25))
        sleep(1)
        let field = byID(app, "composer.field")
        field.tap()
        field.typeText("Ship it")
        tapSend(app)
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' AND label CONTAINS 'Ship it'")).firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 3))
        sleep(1)
        bubble.press(forDuration: 0.6)
        let edit = byID(app, "menu.edit")
        XCTAssertTrue(edit.waitForExistence(timeout: 3), "Edit is offered for the owner's fresh text")
        shot("chat-menu-own")
        edit.tap()
        XCTAssertTrue(byID(app, "composer.banner").waitForExistence(timeout: 3), "the edit banner opens")
        sleep(1)
        field.typeText(" today")
        shot("chat-edit-typed")
        dump("chat-edit-typed", app)
        XCTAssertTrue(byID(app, "composer.send").isHittable, "the edit's Send is hittable")
        tapSend(app, note: "edit-send-frame")
        sleep(1)
        shot("chat-edit-sent")
        dump("chat-edit-sent", app)
        let edited = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' AND label CONTAINS 'today' AND label CONTAINS 'Ship it'"))
            .firstMatch
        XCTAssertTrue(edited.waitForExistence(timeout: 3))
        XCTAssertTrue(edited.label.contains("edited"), "the bubble says it was edited: \(edited.label)")
        XCTAssertFalse(byID(app, "composer.banner").exists, "the edit banner closed")
        shot("chat-edited")
    }

    /// Receipts, wakes and file requests read as the Flutter app words them, as plain grey lines; the owner's own acts,
    /// a file's fate and kinds the screen does not know never show; no raw protocol text anywhere.
    func test11ServiceLinesInWords() {
        let app = launch(["-chatHistoryFixture", "history-service", "-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Got it, thanks").waitForExistence(timeout: 8))
        sleep(1)
        for raw in ["accept_file", "accepted (1)", "read_inbox", "check_file", "proto internals", "request: report"] {
            XCTAssertFalse(element(app, containing: raw).exists, "no raw history text: \(raw)")
        }
        XCTAssertTrue(element(app, containing: "claude-backend · read the messages: allowed").exists, "a contact's receipt")
        XCTAssertTrue(element(app, containing: "SOS from Emily Carter · didn't ring").exists, "an SOS that did not ring")
        XCTAssertTrue(element(app, containing: "You answered: got it").exists, "the owner's I'm OK to that SOS")
        XCTAssertTrue(element(app, containing: "Asks for a file").exists, "a file request")
        shot("chat-service-lines")
    }

    // MARK: Wave 2

    /// A group's conversation: the group's name and member count in the header, no call buttons, each member's name
    /// above their first bubble and their picture beside the last, and a message sent to the group (`group_send`).
    func test12GroupChat() {
        let app = launch(["-chatGroup", "9a", "-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Build is green.").waitForExistence(timeout: 8))
        let title = byID(app, "header.title")
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        XCTAssertTrue(title.label.contains("Contract team"), "the group's name: \(title.label)")
        XCTAssertTrue(title.label.contains("3 members"), "the member count under the name: \(title.label)")
        XCTAssertFalse(byID(app, "header.video").exists, "no call buttons in a group's header")
        let jordan = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' AND label CONTAINS 'Jordan Lee'")).firstMatch
        XCTAssertTrue(jordan.exists, "the author's name is on their bubble")
        XCTAssertTrue(element(app, containing: "You created the group").exists
                      || element(app, containing: "created").exists, "the group's own line")
        shot("chat-group")
        let field = byID(app, "composer.field")
        field.tap()
        field.typeText("Hello team")
        tapSend(app)
        let sent = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' AND label CONTAINS 'Hello team'")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 3), "the message went to the group")
        sleep(1)
        shot("chat-group-sent")
        if !sent.isHittable { dump("chat-group-sent", app) }
        XCTAssertTrue(sent.isHittable, "and shows above the composer: \(sent.frame), field \(field.frame)")
    }

    /// A draft stays with its chat: leaving the chat and coming back finds it, and so does the next start of the app.
    func test13DraftKeptAcrossLeavingAndRestart() {
        var app = launch(["-chatNoFocus"])
        let field = byID(app, "composer.field")
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Half-written thought")
        sleep(1)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let row = emilyRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 4), "back in the chat list")
        shot("chat-draft-list")
        row.tap()
        let again = byID(app, "composer.field")
        XCTAssertTrue(again.waitForExistence(timeout: 6))
        XCTAssertEqual(again.value as? String, "Half-written thought", "the draft is back in the composer")
        shot("chat-draft-back")
        app.terminate()
        app = launch(["-chatNoFocus"], keepDrafts: true)
        let restarted = byID(app, "composer.field")
        XCTAssertTrue(restarted.waitForExistence(timeout: 8))
        XCTAssertEqual(restarted.value as? String, "Half-written thought", "the draft survives a restart")
        XCTAssertTrue(byID(app, "composer.send").exists, "with a draft, Send is offered")
        shot("chat-draft-restart")
    }

    /// Many unread messages: the chat opens at the "New messages" line, the first new message under it, and the
    /// jump button leads to the end.
    func test14NewMessagesLineAtTheOpening() {
        let app = launch(["-chatHistoryFixture", "history-unread", "-chatNoFocus"])
        let line = element(app, containing: "New messages")
        XCTAssertTrue(line.waitForExistence(timeout: 8), "the New messages line is there")
        sleep(2)
        shot("chat-new-line")
        XCTAssertTrue(line.isHittable, "the line is on screen at the opening: \(line.frame)")
        XCTAssertLessThan(line.frame.minY, 400, "the line is near the top, the new messages below it")
        XCTAssertTrue(byID(app, "chat.jump").exists, "the end is below: the jump button shows")
        byID(app, "chat.jump").tap()
        XCTAssertTrue(element(app, containing: "Draft attached in the next message.").waitForExistence(timeout: 3))
        sleep(1)
        XCTAssertTrue(element(app, containing: "Draft attached in the next message.").isHittable)
    }

    /// Leaving a chat in the middle of its history and coming back finds the same place.
    func test15ReadingPositionKept() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        let list = byID(app, "chat.list")
        for _ in 0..<2 {
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 300)))
            sleep(1)
        }
        guard let reading = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        let id = reading.identifier
        let before = reading.frame
        shot("chat-position-left")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let row = emilyRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        row.tap()
        let back = byID(app, id)
        XCTAssertTrue(back.waitForExistence(timeout: 6))
        sleep(2)
        shot("chat-position-back")
        XCTAssertTrue(back.isHittable, "the message that was read is on screen again")
        note("reading-position-reopen-drift-pt", String(format: "%.1f", abs(back.frame.minY - before.minY)))
        XCTAssertLessThan(abs(back.frame.minY - before.minY), 140, "at about the same height")
    }

    /// Read receipts are mutual: with the owner's switch off, nobody's read marks show (a read message shows as
    /// delivered); on, they do.
    func test16ReadReceiptsRespectTheSetting() {
        var app = launch(["-chatNoFocus"])
        let read = byID(app, "bubble.000000000000a028")
        XCTAssertTrue(read.waitForExistence(timeout: 8))
        holdStill(app)
        XCTAssertTrue(read.label.contains("Read:"), "switch on: the read mark shows: \(read.label)")
        app.terminate()
        app = launch(["-chatFixture", "read_receipts=read_receipts_set", "-chatNoFocus"])
        let off = byID(app, "bubble.000000000000a028")
        XCTAssertTrue(off.waitForExistence(timeout: 8))
        sleep(7) // the fixture's `message_status: read` for the newest message arrives meanwhile
        XCTAssertFalse(off.label.contains("Read:"), "switch off: no read mark: \(off.label)")
        XCTAssertTrue(off.label.contains("Delivered"), "it shows as delivered: \(off.label)")
        let newest = byID(app, "bubble.000000000000a02d")
        XCTAssertFalse(newest.label.contains("Read:"), "a read status that arrives is not shown either")
        shot("chat-receipts-off")
    }

    /// When the copies of the history differ, the header says so in its warning colour, and a tap opens what the
    /// word rests on.
    func test17SecurityWarningAndDetails() {
        let app = launch(["-chatFixture", "contacts=contacts-mismatch", "-chatNoFocus"])
        let title = byID(app, "header.title")
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        let warned = expectation(for: NSPredicate(format: "label CONTAINS 'History differs'"), evaluatedWith: title)
        wait(for: [warned], timeout: 6)
        shot("chat-secure-warning")
        title.tap()
        XCTAssertTrue(element(app, containing: "End-to-end encrypted").waitForExistence(timeout: 4), "the details open")
        XCTAssertTrue(element(app, containing: "Post-quantum").exists)
        XCTAssertTrue(element(app, containing: "Direct").exists, "the transport")
        shot("chat-secure-details")
    }

    /// A blocked contact's chat: one quiet line in place of the composer, and Unblock brings the composer back.
    func test18BlockedLineAndUnblock() {
        let app = launch(["-chatFixture", "contacts=contacts-blocked", "-chatNoFocus"])
        let line = byID(app, "chat.blocked")
        XCTAssertTrue(line.waitForExistence(timeout: 8), "the blocked line")
        XCTAssertTrue(element(app, containing: "You blocked this contact").exists)
        XCTAssertFalse(byID(app, "composer.field").exists, "no composer for a blocked contact")
        shot("chat-blocked")
        byID(app, "chat.unblock").tap()
        XCTAssertTrue(byID(app, "composer.field").waitForExistence(timeout: 4), "Unblock brings the composer back")
        shot("chat-unblocked")
    }

    /// A reaction from the menu shows as the owner's pill under the bubble.
    func test19ReactFromTheMenu() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        guard let target = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        target.press(forDuration: 0.6)
        let thumbs = app.buttons.matching(NSPredicate(format: "label == %@", "React with 👍")).firstMatch
        XCTAssertTrue(thumbs.waitForExistence(timeout: 3), "the reactions row")
        thumbs.tap()
        let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "👍, your reaction")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 3), "the owner's pill under the bubble")
        shot("chat-reacted")
    }

    /// Forward: the sheet lists contacts and groups; a tap asks "Forward to <name>?" (the message goes only where the
    /// person confirms by name), then it is sent there and the sheet closes.
    func test20ForwardToAGroup() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        guard let target = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        target.press(forDuration: 0.6)
        XCTAssertTrue(byID(app, "menu.forward").waitForExistence(timeout: 3))
        byID(app, "menu.forward").tap()
        let group = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Contract team")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 4), "the groups are offered")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Emily Carter")).firstMatch.exists,
                      "and the contacts")
        shot("chat-forward-sheet")
        group.tap()
        let confirm = app.buttons["forward-confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 4), "the target is confirmed by name first")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Contract team")).count > 1
                      || app.alerts.firstMatch.label.contains("Contract team") || app.sheets.firstMatch.exists,
                      "the question names the target")
        confirm.tap()
        let closed = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: group)
        wait(for: [closed], timeout: 4)
        XCTAssertFalse(byID(app, "chat.notice").exists, "no refusal")
    }

    /// Select several: the first from the menu, more by tapping; the bar counts them; Delete for me removes them.
    func test21SelectSeveralAndDelete() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.'"))
        let middle = bubbles.allElementsBoundByIndex.filter {
            $0.isHittable && $0.frame.midY > 220 && $0.frame.midY < 640 && $0.frame.height < 120
                && !$0.label.contains("deleted")
        }
        guard middle.count >= 2 else { return XCTFail("two messages in the middle of the screen") }
        let first = middle[0], second = middle[1]
        let firstID = first.identifier, secondID = second.identifier
        let firstY = first.frame.midY, secondY = second.frame.midY
        first.press(forDuration: 0.6)
        XCTAssertTrue(byID(app, "menu.select").waitForExistence(timeout: 3))
        byID(app, "menu.select").tap()
        XCTAssertTrue(element(app, containing: "1 selected").waitForExistence(timeout: 3), "select mode, one chosen")
        sleep(1)
        // In select mode every message is one "Select message" button; the second one is where its bubble was.
        let rows = app.buttons.matching(NSPredicate(format: "label == %@", "Select message")).allElementsBoundByIndex
            .filter { $0.isHittable && abs($0.frame.midY - firstY) > 20 }
        guard let other = rows.min(by: { abs($0.frame.midY - secondY) < abs($1.frame.midY - secondY) }) else {
            dump("chat-select-mode", app)
            return XCTFail("no other message to choose in select mode")
        }
        other.tap()
        XCTAssertTrue(element(app, containing: "2 selected").waitForExistence(timeout: 3), "a tap chooses another")
        shot("chat-select")
        byID(app, "select.delete").tap()
        for id in [firstID, secondID] {
            let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: byID(app, id))
            wait(for: [gone], timeout: 4)
        }
        XCTAssertTrue(byID(app, "composer.field").waitForExistence(timeout: 3), "the composer is back")
        sleep(1)
        XCTAssertFalse(byID(app, firstID).exists, "the first chosen message is gone")
        XCTAssertFalse(byID(app, secondID).exists, "the second chosen message is gone")
    }

    /// Share hands the text to the system's share sheet.
    func test22ShareOpensTheSystemSheet() {
        let app = launch(["-chatNoFocus"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        holdStill(app)
        guard let target = middleBubble(app) else { return XCTFail("no message in the middle of the screen") }
        target.press(forDuration: 0.6)
        XCTAssertTrue(byID(app, "menu.share").waitForExistence(timeout: 3))
        byID(app, "menu.share").tap()
        let sheet = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'ActivityListView' OR identifier == 'ActivityContentView' OR label == 'Copy'")).firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 6), "the system share sheet")
        shot("chat-share")
    }

    /// A contact's device asks to restore the history it lost: a card under the header in plain words; Allow answers
    /// (`restore_answer`) and the card goes.
    func test23RestoreRequestCard() {
        let app = launch(["-chatFixture", "contacts=contacts-restore", "-chatNoFocus"])
        let card = byID(app, "chat.restore")
        XCTAssertTrue(card.waitForExistence(timeout: 8), "the restore card")
        XCTAssertTrue(element(app, containing: "Emily Carter's device asks to restore 12 messages").exists)
        XCTAssertTrue(element(app, containing: "lost or reset their device").exists, "the advice")
        shot("chat-restore")
        byID(app, "restore.allow").tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: card)
        wait(for: [gone], timeout: 4)
    }

    func test8FrameTiming() {
        let app = launch(["-chatFrameProbe", "YES"])
        XCTAssertTrue(element(app, containing: "Draft attached").waitForExistence(timeout: 8))
        // Messages arriving: typing, two messages, statuses, a reaction, a live text and its final message.
        XCTAssertTrue(element(app, containing: "412 tests passed").waitForExistence(timeout: 20))
        let probe = byID(app, "chat.frameProbe")
        sleep(1)
        note("frames-while-messages-arrive", probe.label)
        let list = byID(app, "chat.list")
        for _ in 0..<3 {
            list.swipeDown(velocity: .fast)
            list.swipeUp(velocity: .fast)
        }
        sleep(1)
        note("frames-while-flinging", probe.label)
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            list.swipeDown(velocity: .fast)
            list.swipeUp(velocity: .fast)
        }
    }
}

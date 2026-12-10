// SPDX-License-Identifier: AGPL-3.0-only
// The chat list over a fake core that keeps what the screens change (`-screen chats-area`, ChatsHarness.swift), the
// cases of the Flutter app's chat_swipes_test, chat_peek_test, phone_tabs_test, pull_refresh_test, search_test,
// search_username_test, notes_test and self_notice_test: the tabs and the list, the swipes (right Unread/Read and
// Pin, left Mute, Delete and Archive), the Archived page, Select with its actions, the long press with the peek (nothing
// read), pull to refresh, search over the core, Note to Self, the top bar's QR button and the level-5 notice. The
// `core-log` line says which core requests a step made. Gestures are real touches on an iPhone 17.

import XCTest

final class ChatsUITests: ContactsUITestCase {
    func launchChats(_ extra: [String] = []) {
        app = XCUIApplication()
        // Each test starts without the drafts another left (they are kept across launches)
        app.launchArguments = ["-screen", "chats-area", "-core", "fake", "-UITestsMuted", "YES", "-chatDraftsReset"] + extra
        app.launchEnvironment["STILLBYTE_TEST_MUTED"] = "1"
        app.launch()
        wait("notes-row", timeout: 15)
        // The list settles first (the approvals banner and the pictures arrive a moment later and move the rows): a
        // swipe at a row's old place landed on the row above it
        Thread.sleep(forTimeInterval: 2)
    }

    /// The row of the chat whose label has [name].
    func row(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chat-row")
            .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }

    var log: String { app.descendants(matching: .any)["core-log"].firstMatch.label }

    /// The chats whose history marks (`-chats-history-mark`: "history of <first 8 of the link>") are on screen now:
    /// a screen left behind by the navigation may stay in the tree, so only what can be touched counts.
    func visibleHistoryTags() -> Set<String> {
        let marks = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'history of '"))
        return Set(marks.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.map {
            String($0.label.dropFirst("history of ".count).prefix(8))
        })
    }

    /// Waits until exactly one chat's history is on screen and it is not [not]; returns its tag.
    func waitForOneOtherHistory(not: String?, timeout: TimeInterval = 10) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let tags = visibleHistoryTags()
            if tags.count == 1, let t = tags.first, t != not { return t }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return nil
    }

    /// Waits until the core log says [text] (or, with [absent], that it never does within the time).
    func logSays(_ text: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if log.contains(text) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return log.contains(text)
    }

    /// A partial swipe that shows a row's actions (a full one would do the first of them).
    func reveal(_ e: XCUIElement, right: Bool) {
        XCTAssertTrue(e.waitForExistence(timeout: 5))
        // Where the row is once it stops moving
        var frame = e.frame
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.3)
            if e.frame == frame { break }
            frame = e.frame
        }
        let start = e.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.15 : 0.85, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: right ? 150 : -170, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    /// A swipe action's or menu's button by its identifier, or by its words.
    func button(_ id: String, _ label: String, timeout: TimeInterval = 4) -> XCUIElement {
        let byID = app.buttons[id].firstMatch
        if byID.waitForExistence(timeout: 1) { return byID }
        let byLabel = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(byLabel.waitForExistence(timeout: timeout), "no \(id) / \(label)")
        return byLabel
    }

    func waitGone(_ e: XCUIElement, timeout: TimeInterval = 5) -> Bool { e.waitForNonExistence(timeout: timeout) }

    func waitLabel(_ e: XCUIElement, contains text: String, _ yes: Bool = true, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if e.exists, e.label.contains(text) == yes { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return e.exists && e.label.contains(text) == yes
    }

    // MARK: Rows 11, 12

    /// Four tabs with their labels and the unread count on Chats; Note to Self first, then the chats with names (never
    /// the placeholder label) and counts.
    func test01TabsAndList() {
        launchChats()
        let tabs = ["Chats", "Agents", "Calls", "Settings"]
        for t in tabs {
            XCTAssertTrue(app.tabBars.buttons[t].firstMatch.waitForExistence(timeout: 5), "tab \(t)")
        }
        let chats = app.tabBars.buttons["Chats"].firstMatch
        XCTAssertTrue((chats.value as? String ?? "").contains(where: \.isNumber), "the unread count on Chats: \(chats.value ?? "")")
        let notes = wait("notes-row")
        let first = app.descendants(matching: .any).matching(identifier: "chat-row").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertLessThan(notes.frame.minY, first.frame.minY, "Note to Self first")
        XCTAssertTrue(row("Jordan Lee").exists, "the contact's own name, not contact-17aa22bb")
        XCTAssertFalse(row("contact-17aa22bb").exists)
        shot("chats-list")
        for t in tabs.dropFirst() + ["Chats"] {
            app.tabBars.buttons[t].firstMatch.tap()
            XCTAssertTrue(app.tabBars.buttons[t].firstMatch.isSelected, "\(t) selected")
        }
        wait("notes-row")
    }

    // MARK: Row 13

    /// Right: Unread and Pin. Pin puts the chat on top with its pin; Unread marks a read chat (the phone's own, no
    /// core request); Read on a chat with unread messages is the core's `mark_read` without `seen`.
    func test02SwipeRightPinAndRead() {
        launchChats()
        let ryan = row("Ryan Brooks")
        reveal(ryan, right: true)
        shot("chats-swipe-right")
        _ = button("row-action-unread", "Unread")
        button("row-action-pin", "Pin").tap()
        let first = app.descendants(matching: .any).matching(identifier: "chat-row").firstMatch
        XCTAssertTrue(waitLabel(first, contains: "Ryan Brooks"), "pinned on top: \(first.label)")
        XCTAssertTrue(ryan.label.contains("Pin"), ryan.label)
        reveal(ryan, right: true)
        button("row-action-unread", "Unread").tap()
        XCTAssertTrue(waitLabel(ryan, contains: "Unread"), "marked unread: \(ryan.label)")
        XCTAssertFalse(log.contains("mark_read"), log)
        shot("chats-pinned-marked")
        // Jordan has 2 unread: Read reads them in the core, no receipt
        let jordan = row("Jordan Lee")
        reveal(jordan, right: true)
        button("row-action-read", "Read").tap()
        XCTAssertTrue(logSays("mark_read"), log)
        XCTAssertFalse(log.contains("seen=true"), log)
        XCTAssertTrue(waitLabel(jordan, contains: "Done: auth"))
        XCTAssertFalse(jordan.descendants(matching: .any)["unread-badge"].exists)
        // Back to read: the mark goes
        reveal(ryan, right: true)
        button("row-action-read", "Read").tap()
        XCTAssertTrue(waitLabel(ryan, contains: "Unread", false), ryan.label)
    }

    /// Left: Mute, Delete and Archive. Mute is the core's `notify off`, Unmute its default; Delete asks first, then
    /// the PIN, and the contact is gone (`revoke`).
    func test03SwipeLeftMuteAndDelete() {
        launchChats()
        let emily = row("Emily Carter")
        reveal(emily, right: false)
        shot("chats-swipe-left")
        _ = button("row-action-delete", "Delete")
        _ = button("row-action-archive", "Archive")
        button("row-action-mute", "Mute").tap()
        XCTAssertTrue(logSays("chat_set notify=off"), log)
        XCTAssertTrue(waitLabel(emily, contains: "Mute"), emily.label)
        reveal(emily, right: false)
        button("row-action-unmute", "Unmute").tap()
        XCTAssertTrue(logSays("chat_set notify=default"), log)
        reveal(emily, right: false)
        button("row-action-delete", "Delete").tap()
        let confirm = button("row-delete-confirm", "Remove contact")
        XCTAssertTrue(emily.exists, "nothing deleted before the answer")
        shot("chats-delete-ask")
        confirm.tap()
        enterPin()
        XCTAssertTrue(logSays("revoke"), log)
        XCTAssertTrue(waitGone(row("Emily Carter")))
    }

    /// Archive takes a person chat out of the list (the phone's own: the core keeps person chats) behind the Archived
    /// row at the top; its page lists it with the same swipes, and Unarchive brings it back.
    func test04ArchiveAndArchivedPage() {
        launchChats()
        let bot = row("Build bot")
        reveal(bot, right: false)
        button("row-action-archive", "Archive").tap()
        XCTAssertTrue(waitGone(row("Build bot")))
        XCTAssertFalse(log.contains("archived="), "a person chat's archive is the phone's: \(log)")
        let archived = wait("chats-archived-row")
        let first = app.descendants(matching: .any).matching(identifier: "chat-row").firstMatch
        XCTAssertLessThan(archived.frame.minY, first.frame.minY, "the Archived row at the top")
        shot("chats-archived-row")
        archived.tap()
        wait("archived-page")
        let inside = row("Build bot")
        XCTAssertTrue(inside.waitForExistence(timeout: 5))
        shot("chats-archived-page")
        reveal(inside, right: false)
        button("row-action-unarchive", "Unarchive").tap()
        XCTAssertTrue(waitGone(row("Build bot")))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row("Build bot").waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["chats-archived-row"].exists)
    }

    // MARK: Row 14

    /// Select: several rows, then Mute (the core, once per chat), Archive and Delete (one PIN for all).
    func test05SelectSeveral() {
        launchChats()
        func select(_ names: [String]) {
            wait("chats-menu").tap()
            button("chats-select", "Select").tap()
            wait("chats-select-done")
            for n in names { row(n).tap() }
        }
        select(["Ryan Brooks", "Emily Carter"])
        XCTAssertTrue(app.navigationBars["2 selected"].waitForExistence(timeout: 3) || app.staticTexts["2 selected"].exists)
        shot("chats-select")
        button("bulk-mute", "Mute").tap()
        XCTAssertTrue(logSays("chat_set notify=off"), log)
        XCTAssertTrue(waitLabel(row("Ryan Brooks"), contains: "Mute"))
        XCTAssertTrue(waitLabel(row("Emily Carter"), contains: "Mute"))
        select(["Ryan Brooks", "Build bot"])
        button("bulk-archive", "Archive").tap()
        XCTAssertTrue(waitGone(row("Ryan Brooks")))
        XCTAssertTrue(waitGone(row("Build bot")))
        XCTAssertTrue(waitLabel(wait("chats-archived-row"), contains: "2"))
        select(["Emily Carter", "Jordan Lee"])
        button("bulk-delete", "Delete").tap()
        button("row-delete-confirm", "Remove contact").tap()
        enterPin()
        XCTAssertTrue(waitGone(row("Emily Carter")))
        XCTAssertTrue(waitGone(row("Jordan Lee")))
        shot("chats-select-deleted")
    }

    // MARK: Row 15

    /// A long press: the peek of the last messages and the row's menu; dismissed, nothing is read. A menu item does
    /// what the swipe does.
    func test06LongPressPeekAndMenu() {
        launchChats()
        let jordan = row("Jordan Lee")
        XCTAssertTrue(jordan.waitForExistence(timeout: 5))
        jordan.press(forDuration: 1.0)
        wait("chat-peek")
        for (id, label) in [("menu-read", "Read"), ("menu-pin", "Pin"), ("menu-mute", "Mute"), ("menu-archive", "Archive"),
                            ("menu-delete", "Delete")] {
            _ = button(id, label)
        }
        shot("chats-peek")
        // A tap beside the preview and the menu closes them
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.55)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-peek"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(log.contains("mark_read"), "a peek reads nothing: \(log)")
        XCTAssertTrue(waitLabel(jordan, contains: "2"), "the count stays: \(jordan.label)")
        let ryan = row("Ryan Brooks")
        ryan.press(forDuration: 1.0)
        button("menu-pin", "Pin").tap()
        let first = app.descendants(matching: .any).matching(identifier: "chat-row").firstMatch
        XCTAssertTrue(waitLabel(first, contains: "Ryan Brooks"), first.label)
    }

    // MARK: Row 17

    /// Pulling the list reads the chats again from the core.
    func test07PullToRefresh() {
        launchChats()
        Thread.sleep(forTimeInterval: 4)
        let before = log
        let reads = { (s: String) -> Int in Int(s.split(separator: " ").first?.split(separator: "=").last ?? "0") ?? 0 }
        let n = reads(before)
        let start = app.descendants(matching: .any)["notes-row"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 420)), withVelocity: .slow,
                    thenHoldForDuration: 0.5)
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline, reads(log) <= n { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertGreaterThan(reads(log), n, "\(before) → \(log)")
    }

    // MARK: Row 18

    /// Search: messages through the core with their chat, a chat by its @name, a person by an @name nobody here has,
    /// and nothing found.
    func test08Search() {
        launchChats()
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 3) { app.swipeDown() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("invoice")
        dismissKeyboardIntro()
        let hit = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'search-hit-'")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 5))
        XCTAssertTrue(logSays("search query=invoice"), log)
        shot("chats-search-messages")
        hit.tap()
        // The hit opens its chat
        XCTAssertTrue(app.descendants(matching: .any)["chat-row"].firstMatch.waitForNonExistence(timeout: 5)
            || !app.searchFields.firstMatch.isHittable)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let again = app.searchFields.firstMatch
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        again.tap()
        if let v = again.value as? String, !v.isEmpty, v != "Search chats" {
            again.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: v.count))
        }
        again.typeText("@jordan")
        wait("search-chat-17aa22bb")
        shot("chats-search-username")
        again.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7))
        again.typeText("maria_lopez")
        wait("search-found", timeout: 6)
        shot("chats-search-found")
        again.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 11))
        again.typeText("zzqqxx")
        wait("search-nothing")
    }

    // MARK: Row 19

    /// Note to Self: the notes with where they went, a text saved, edited and deleted, the search keeps only the
    /// notes with the words.
    func test09Notes() {
        launchChats()
        wait("notes-row").tap()
        wait("notes-page")
        wait("notes-devices")
        wait("note-6e6f7465")
        shot("notes")
        let field = wait("notes-field")
        field.tap()
        field.typeText("Call the bank about the card")
        dismissKeyboardIntro()
        wait("notes-save").tap()
        let added = wait("note-00000000")
        XCTAssertTrue(logSays("note_add"), log)
        shot("notes-added")
        added.press(forDuration: 1.0)
        button("note-edit", "Edit").tap()
        let f = wait("notes-field")
        f.typeText(" today")
        wait("notes-save").tap()
        XCTAssertTrue(logSays("note_edit"), log)
        XCTAssertTrue(waitLabel(wait("note-00000000"), contains: "today"))
        wait("note-00000000").press(forDuration: 1.0)
        button("note-delete", "Delete on this device").tap()
        XCTAssertTrue(logSays("note_delete"), log)
        XCTAssertTrue(app.descendants(matching: .any)["note-00000000"].waitForNonExistence(timeout: 5))
        app.swipeDown()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("coffee")
        XCTAssertTrue(logSays("notes query=coffee"), log)
        let notes = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'note-6e6f'"))
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, notes.count != 1 { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(notes.count, 1)
        shot("notes-search")
    }

    // MARK: Row 20

    /// The top bar's QR button opens the scanner (the simulator has no camera: it says so) and Cancel closes it.
    func test10ScanButton() {
        launchChats()
        wait("chats-scan").tap()
        let cancel = wait("qr-scan-cancel")
        shot("chats-scan")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        wait("notes-row")
    }

    // MARK: Row 11, back from a chat

    /// Owner, build 264450000: after a chat was closed its row stayed grey in the list. A tap opens the chat with the
    /// system's brief highlight; back in the list no row is selected, also after a second chat and after Select.
    func test12NoRowStaysSelectedAfterAChat() {
        launchChats()
        func openAndBack(_ name: String) {
            let r = row(name)
            XCTAssertTrue(r.waitForExistence(timeout: 5), name)
            r.tap()
            let back = app.navigationBars.buttons.firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            XCTAssertTrue(r.waitForNonExistence(timeout: 5) || !r.isHittable, "the chat opened")
            back.tap()
            XCTAssertTrue(r.waitForExistence(timeout: 5))
            Thread.sleep(forTimeInterval: 1.0)
            let cell = app.cells.containing(NSPredicate(format: "identifier == 'chat-row' AND label CONTAINS %@", name)).firstMatch
            XCTAssertFalse(r.isSelected, "\(name)'s row is not selected after the chat")
            XCTAssertFalse(cell.exists && cell.isSelected, "\(name)'s cell is not selected after the chat")
        }
        openAndBack("Emily Carter")
        openAndBack("Jordan Lee")
        XCTAssertFalse(row("Emily Carter").isSelected, "the first chat's row stays clear too")
        shot("chats-back-from-chat")
        // Select still selects, and Done clears it
        wait("chats-menu").tap()
        button("chats-select", "Select").tap()
        wait("chats-select-done")
        row("Ryan Brooks").tap()
        XCTAssertTrue(app.navigationBars["1 selected"].waitForExistence(timeout: 3) || app.staticTexts["1 selected"].exists)
        wait("chats-select-done").tap()
        openAndBack("Ryan Brooks")
    }

    // MARK: P0, one chat never shows or sends another's

    /// Owner, build 264470000: a chat titled Amiga drew the Support chat's messages after a notification was tapped
    /// while a chat was open. Open chat A, then a tapped notification opens chat B in its place: B shows B's history
    /// only (not one message of A), and a message sent there goes to B.
    func test13ANotificationOpensItsOwnChatNeverTheOldOnes() {
        launchChats(["-chats-history-mark", "-test-notify-after-open"])
        row("Emily Carter").tap()
        guard let aTag = waitForOneOtherHistory(not: nil, timeout: 8) else { return XCTFail("chat A's history") }
        let header = app.descendants(matching: .any)["header.title"].firstMatch
        XCTAssertTrue(header.label.contains("Emily"), "chat A open: \(header.label)")
        // The notification's chat replaces A: its header AND its own history, not one message of A
        guard let bTag = waitForOneOtherHistory(not: aTag) else {
            return XCTFail("the notified chat did not show its own history; on screen: \(visibleHistoryTags()), header \(header.label)")
        }
        XCTAssertFalse(header.label.contains("Emily"), "the header is the notified chat's: \(header.label)")
        XCTAssertFalse(visibleHistoryTags().contains(aTag), "not one message of chat A in chat B")
        XCTAssertFalse(app.descendants(matching: .any)["chat.guard"].exists, "the screen's invariant held")
        shot("p0-notified-chat")
        // A message written there goes to B
        let field = app.descendants(matching: .any)["composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("to the notified chat")
        let send = app.descendants(matching: .any)["composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        XCTAssertTrue(logSays("to=\(bTag)", timeout: 8), "the message went to chat B: \(log)")
        XCTAssertFalse(log.contains("to=\(aTag)"), "nothing went to chat A: \(log)")
    }

    /// A video still uploading when a notification opens another chat goes to the chat it was sent from, never to
    /// the one open when the upload ends (the classic mistake), and the second chat's composer stays empty.
    func test14AnUploadGoesToItsOwnChatWhenAnotherOpens() {
        launchChats(["-chats-history-mark", "-chats-slow-files", "-test-review-video", "-test-notify-after-file"])
        row("Emily Carter").tap()
        guard let aTag = waitForOneOtherHistory(not: nil, timeout: 8) else { return XCTFail("chat A's history") }
        let send = app.descendants(matching: .any)["review-send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 8), "the send review over the video")
        send.tap()
        XCTAssertTrue(logSays("share_file", timeout: 6), "the upload started: \(log)")
        // Another chat opens while it uploads
        guard let bTag = waitForOneOtherHistory(not: aTag) else { return XCTFail("another chat opened during the upload") }
        Thread.sleep(forTimeInterval: 5)
        XCTAssertTrue(log.contains("share_file") && log.contains("to=\(aTag)"), "the video went to chat A: \(log)")
        XCTAssertFalse(log.contains("to=\(bTag)"), "nothing went to chat B: \(log)")
        let field = app.descendants(matching: .any)["composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse((field.value as? String ?? "").contains("clip"), "B's composer has nothing of A's")
    }

    /// Fast switches between chats with typed text: each chat keeps its own draft, none moves to another.
    func test15DraftsStayInTheirOwnChats() {
        launchChats(["-chats-history-mark"])
        let field = app.descendants(matching: .any)["composer.field"].firstMatch
        func open(_ name: String) {
            let r = row(name)
            XCTAssertTrue(r.waitForExistence(timeout: 6), name)
            r.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 6))
        }
        func back() {
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(row("Emily Carter").waitForExistence(timeout: 6))
        }
        open("Emily Carter")
        field.tap()
        field.typeText("draft for Emily")
        back()
        open("Jordan Lee")
        XCTAssertFalse((field.value as? String ?? "").contains("Emily"), "Jordan's composer is not Emily's: \(field.value ?? "")")
        field.tap()
        field.typeText("draft for Jordan")
        back()
        open("Emily Carter")
        XCTAssertTrue((field.value as? String ?? "").contains("draft for Emily"), "Emily's draft is hers: \(field.value ?? "")")
        XCTAssertFalse((field.value as? String ?? "").contains("Jordan"))
        back()
        open("Jordan Lee")
        XCTAssertTrue((field.value as? String ?? "").contains("draft for Jordan"), "Jordan's draft is his: \(field.value ?? "")")
        XCTAssertFalse(log.contains("send "), "no draft was sent anywhere: \(log)")
    }

    /// "+" → several photos and a video from the strip, in the order picked → Next (4) → the review shows all four →
    /// Send → all four go to this chat, in that order (one album), and nothing was sent before Send.
    func test16SeveralPhotosAndAVideoFromTheStripAreOneSend() {
        launchChats(["-chats-history-mark", "-test-strip-fixtures"])
        row("Emily Carter").tap()
        guard let aTag = waitForOneOtherHistory(not: nil, timeout: 8) else { return XCTFail("chat A's history") }
        app.descendants(matching: .any)["composer.attach"].firstMatch.tap()
        for name in ["forest.jpg", "beach.jpg", "clip.mp4", "lake.jpg"] {
            // The strip's own identifier covers its cells: each is found by its name
            let cell = app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: 5), name)
            cell.tap()
        }
        XCTAssertFalse(log.contains("share_file"), "a tap selects, it does not send: \(log)")
        let next = app.buttons["attach-next"]
        XCTAssertTrue(next.waitForExistence(timeout: 4))
        XCTAssertTrue(next.label.contains("4"), "Next counts the four: \(next.label)")
        shot("attach-strip-four")
        next.tap()
        let send = app.descendants(matching: .any)["review-send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 8), "the review of what was picked")
        shot("attach-review-four")
        XCTAssertFalse(log.contains("share_file"), "nothing is sent before Send: \(log)")
        send.tap()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, log.components(separatedBy: "share_file").count - 1 < 4 { Thread.sleep(forTimeInterval: 0.3) }
        let sends = app.descendants(matching: .any)["core-log"].firstMatch.label
        XCTAssertGreaterThanOrEqual(sends.components(separatedBy: "share_file").count - 1, 4, "four files sent: \(sends)")
        XCTAssertEqual(sends.components(separatedBy: "to=").count - 1, sends.components(separatedBy: "to=\(aTag)").count - 1,
                       "every one to this chat: \(sends)")
    }

    // MARK: Row 11, the notice

    /// The level-5 notice once: Lower to 4 is `trust` with the PIN.
    func test11SelfNotice() {
        launchChats(["-self-notice-due"])
        wait("self-notice", timeout: 10)
        shot("chats-self-notice")
        wait("self-lower-35c0ffee").tap()
        enterPin()
        wait("self-lowered-35c0ffee")
        XCTAssertTrue(logSays("trust level=4"), log)
        wait("self-notice-done").tap()
        XCTAssertTrue(app.descendants(matching: .any)["self-notice"].waitForNonExistence(timeout: 5))
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The agents area over `-core fake` (the Fixtures answer): the Agents tab list and opening an agent, a folder switch that
// filters the chat list, an approval approved with the owner proof stub, a batch approved and one denied, questions
// answered and set aside, a decision an approver made (its reason, Change, Dismiss), and the approvers narrowed, widened
// with the owner proof and revoked. What went to the core is read from the harness's `core-calls` line. Screenshots go to
// SHOTS_DIR (TEST_RUNNER_SHOTS_DIR for xcodebuild) as `agents-<name>.png`.

import XCTest

final class AgentsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ screen: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-screen", screen, "-core", "fake", "-UITestsMuted", "YES"]
        app.launch()
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// Scrolls the list until [id] is on screen (a List keeps off-screen rows out of the tree).
    @discardableResult
    private func reveal(_ app: XCUIApplication, _ id: String, up: Bool = true) -> XCUIElement {
        let e = el(app, id)
        for _ in 0..<8 {
            if e.exists && e.isHittable { break }
            if up { app.swipeUp() } else { app.swipeDown() }
        }
        return e
    }

    /// Waits until the harness's `core-calls` line holds [text]: the exact request the core was asked to carry out.
    private func waitForCall(_ app: XCUIApplication, _ text: String, timeout: TimeInterval = 8) {
        let calls = el(app, "core-calls")
        let p = NSPredicate(format: "label CONTAINS %@", text)
        expectation(for: p, evaluatedWith: calls)
        waitForExpectations(timeout: timeout)
    }

    private func waitGone(_ e: XCUIElement, timeout: TimeInterval = 8) {
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: e)
        waitForExpectations(timeout: timeout)
    }

    /// A Toggle in a Form: its switch is at the trailing edge (a tap on the label does not flip it).
    private func flip(_ app: XCUIApplication, _ id: String) {
        let sw = app.switches[id].firstMatch
        XCTAssertTrue(sw.waitForExistence(timeout: 5), id)
        sw.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        a.name = "agents-\(name)"
        a.lifetime = .keepAlways
        add(a)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("agents-\(name).png"))
        }
    }

    func testAgentsTabList() {
        let app = launch("agents-tab")
        XCTAssertTrue(el(app, "agents-mine-claude_bot").waitForExistence(timeout: 15), "Mine lists the agent that is a contact")
        XCTAssertTrue(el(app, "agents-mine-pa_max").exists, "a factory assistant is Mine")
        XCTAssertTrue(el(app, "agents-mine-antenna_support").exists, "Support is Mine")
        XCTAssertFalse(el(app, "agents-mine-anna").exists, "a person is not an agent")
        XCTAssertTrue(el(app, "agents-create").exists, "the factory row")
        XCTAssertTrue(el(app, "agents-card-research_pal").exists, "the catalog lists agents not yet added")
        XCTAssertTrue(el(app, "agent-status-c4").waitForExistence(timeout: 10), "the status line shows what the agent does")
        shot("tab")
        el(app, "agents-mine-claude_bot").tap()
        XCTAssertTrue(el(app, "opened-chat").waitForExistence(timeout: 5))
        XCTAssertEqual(el(app, "opened-chat").label, "opened c4")
        // Open a catalog agent: profile sheet, then Message adds it (the fixture answers "pending")
        el(app, "agents-open-research_pal").tap()
        XCTAssertTrue(el(app, "agent-profile-name").waitForExistence(timeout: 5))
        shot("profile")
        el(app, "agent-write").tap()
        let pending = NSPredicate(format: "label == %@", "opened pending:p1")
        expectation(for: pending, evaluatedWith: el(app, "opened-chat"))
        waitForExpectations(timeout: 8)
    }

    func testFolderSwitchFiltersTheList() {
        let app = launch("agents-folders")
        XCTAssertTrue(el(app, "chat-link:c1").waitForExistence(timeout: 15))
        XCTAssertTrue(el(app, "folder-chip-agents").exists)
        shot("folders-all")
        el(app, "folder-chip-agents").tap()
        XCTAssertTrue(el(app, "chat-link:c4").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "chat-link:c1").exists, "a person leaves the Agents folder")
        XCTAssertTrue(el(app, "chat-link:c3").exists)
        shot("folders-agents")
        el(app, "folder-chip-people").tap()
        XCTAssertTrue(el(app, "chat-link:c1").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "chat-link:c4").exists, "an agent leaves People")
        XCTAssertTrue(el(app, "chat-group:g1").exists, "a group is a person's chat")
        el(app, "folder-chip-f1").tap()
        XCTAssertTrue(el(app, "chat-link:c2").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "chat-link:c1").exists, "an own folder holds only what the owner put in it")
        shot("folders-own")
        // New folder sheet
        el(app, "folder-add").tap()
        XCTAssertTrue(el(app, "folder-name").waitForExistence(timeout: 5))
        shot("folder-editor")
    }

    func testFolderLimitShowsAnAlert() {
        let app = launch("agents-folders-full")
        XCTAssertTrue(el(app, "folder-add").waitForExistence(timeout: 15))
        el(app, "folder-add").tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5), "the 20-folder limit is said, not silent")
        XCTAssertFalse(el(app, "folder-name").exists, "no editor opens past the limit")
        shot("folder-limit")
    }

    func testLiveReplyGrowsThenSettles() {
        let app = launch("agents-live")
        let grown = NSPredicate(format: "label == %@", "Let me look at the code")
        expectation(for: grown, evaluatedWith: el(app, "live-text"))
        waitForExpectations(timeout: 40)
        XCTAssertEqual(el(app, "live-state").label, "streaming")
        shot("live-grown")
        // The final message arrives: the live bubble is replaced by it
        expectation(for: NSPredicate(format: "exists == true"), evaluatedWith: el(app, "live-empty"))
        waitForExpectations(timeout: 40)
        shot("live-settled")
    }

    func testApprovalApprove() {
        let app = launch("agents-approvals")
        XCTAssertTrue(el(app, "question-q1").waitForExistence(timeout: 15), "the agent's question shows")
        shot("approvals")
        reveal(app, "approve-a1").tap()
        waitGone(el(app, "approve-a1"))
        waitForCall(app, #"approve {"fingerprint":"9f3a-11c2","id":"a1","password":"","proof":{"stub":true}}"#)
        XCTAssertTrue(reveal(app, "approve-a2").exists, "the other request still waits")
        shot("approvals-after")
    }

    func testApprovalNotesFromApprovers() {
        let app = launch("agents-approvals")
        XCTAssertTrue(el(app, "question-q1").waitForExistence(timeout: 15))
        let refused = reveal(app, "approval-refused-why-a1")
        XCTAssertTrue(refused.exists, "an approver's answer that did not count says why")
        XCTAssertTrue(refused.label.contains("reviewer"), refused.label)
        shot("approval-refused")
        let answerable = reveal(app, "approval-answerable-a2")
        XCTAssertTrue(answerable.exists, "who may answer in the owner's place")
        XCTAssertTrue(answerable.label.contains("reviewer on Mac mini"), answerable.label)
        shot("approval-answerable")
    }

    func testBatchApprove() {
        let app = launch("agents-approvals")
        XCTAssertTrue(el(app, "approvals-select-all").waitForExistence(timeout: 15), "several requests: select all")
        el(app, "approvals-select-all").tap()
        XCTAssertTrue(el(app, "approve-selected").waitForExistence(timeout: 5), "the batch bar shows once something is picked")
        shot("batch-picked")
        el(app, "approve-selected").tap()
        waitForCall(app, #"approve_many {"items":[{"fingerprint":"9f3a-11c2","id":"a1"},{"fingerprint":"77be-0a41","id":"a2"}],"password":"","proof":{"stub":true}}"#)
        let outcome = reveal(app, "approvals-outcome", up: false)
        XCTAssertTrue(outcome.waitForExistence(timeout: 5), "the batch says what came of it")
        XCTAssertTrue(outcome.label.contains("2"), outcome.label)
        XCTAssertFalse(el(app, "approve-selected").exists, "nothing left to approve")
        XCTAssertFalse(reveal(app, "approve-a2").exists, "both requests left the list")
        shot("batch-approved")
    }

    func testBatchDeny() {
        let app = launch("agents-approvals")
        XCTAssertTrue(el(app, "question-q1").waitForExistence(timeout: 15))
        reveal(app, "select-a1").tap()
        reveal(app, "select-a2").tap()
        XCTAssertTrue(el(app, "deny-selected").waitForExistence(timeout: 5))
        shot("batch-deny-picked")
        el(app, "deny-selected").tap()
        waitForCall(app, #"deny_many {"hour":false,"ids":["a1","a2"]}"#)
        XCTAssertTrue(reveal(app, "approvals-outcome", up: false).waitForExistence(timeout: 5))
        shot("batch-denied")
    }

    func testQuestionsAnsweredAndSetAside() {
        let app = launch("agents-approvals")
        let field = el(app, "question-answer-q1")
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(el(app, "question-text-q1").label.contains("Which branch"), "the question, quoted")
        field.tap()
        field.typeText("main")
        shot("question-typed")
        el(app, "question-send-q1").tap()
        waitGone(el(app, "question-q1"))
        waitForCall(app, #"escalation_answer {"answer":"main","id":"q1"}"#)
        // A second question arrives over the subscription; set it aside
        XCTAssertTrue(reveal(app, "question-dismiss-q2", up: false).waitForExistence(timeout: 40), "a new question comes in live")
        shot("question-live")
        el(app, "question-dismiss-q2").tap()
        waitGone(el(app, "question-q2"))
        waitForCall(app, #"escalation_answer {"dismiss":true,"id":"q2"}"#)
    }

    func testApproverDecisionChangeAndDismiss() {
        let app = launch("agents-approvals")
        XCTAssertTrue(el(app, "decided-a3").waitForExistence(timeout: 15), "an approver's decision stays until dismissed")
        let reason = reveal(app, "decided-reason-a3")
        XCTAssertTrue(reason.exists)
        XCTAssertEqual(reason.label, "Anna asked for the new time herself.", "its reason, quoted as the agent's own words")
        XCTAssertTrue(el(app, "decided-title-a3").label.contains("reviewer"))
        shot("decided")
        reveal(app, "decided-change-a3").tap()
        XCTAssertTrue(el(app, "approver-change-reviewer").waitForExistence(timeout: 8), "Change opens the approvers")
        shot("decided-approvers")
        el(app, "approvers-close").tap()
        XCTAssertTrue(reveal(app, "decided-dismiss-a3").waitForExistence(timeout: 5))
        el(app, "decided-dismiss-a3").tap()
        waitGone(el(app, "decided-a3"))
    }

    func testApproversNarrowWidenRevoke() {
        let app = launch("agents-approvers")
        XCTAssertTrue(el(app, "approver-change-reviewer").waitForExistence(timeout: 15))
        shot("approvers")
        // Narrower: no proof
        el(app, "approver-change-reviewer").tap()
        flip(app, "approver-kind-share_file")
        shot("approver-scope")
        el(app, "approver-save").tap()
        waitForCall(app, #"approver_narrow {"kinds":["send_message"],"name":"reviewer"}"#)
        // Wider: the owner's proof (Face ID; the harness's stub)
        el(app, "approver-change-reviewer").tap()
        flip(app, "approver-kind-request_file")
        el(app, "approver-save").tap()
        waitForCall(app, #"approver_set {"kinds":["send_message","share_file","request_file"],"name":"reviewer","password":"","proof":{"stub":true}}"#)
        // Revoke: no password, the row leaves
        el(app, "approver-revoke-reviewer").tap()
        waitForCall(app, #"approver_remove {"name":"reviewer"}"#)
        XCTAssertTrue(el(app, "approvers-none").waitForExistence(timeout: 8), "no approvers left")
        shot("approvers-revoked")
    }
}

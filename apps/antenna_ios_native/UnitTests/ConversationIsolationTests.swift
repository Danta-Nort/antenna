// SPDX-License-Identifier: AGPL-3.0-only
// One chat never takes another's messages (P0 on build 264470000, and the review of the same class): a live message
// belongs to the chat of its link and its counterpart (Flutter threads.dart: an incoming message its author, an
// outgoing one its addressee), an event is matched by its link ID only (never by a name, which the contact may choose),
// and each chat keeps its own cache. The person chat and the chat with one of the contact's agents share a link and
// nothing else.

import XCTest
@testable import AntennaNative

@MainActor
final class ConversationIsolationTests: XCTestCase {
    private let link = String(repeating: "ab", count: 32)
    private let other = String(repeating: "cd", count: 32)

    override func setUp() {
        super.setUp()
        ChatHistoryCache.entries = [:]
    }

    private func message(_ id: String, link: String, out: Bool = false, via: String? = nil, to: String? = nil,
                         toAgent: String? = nil, contact: String = "Anna") -> CoreEventLine {
        var m: [String: CoreValue] = ["seq": 1, "id": .string(id), "direction": .string(out ? "out" : "in"),
                                      "kind": "text", "text": .string("text \(id)"), "ts": 1_796_806_690_000,
                                      "status": "delivered"]
        if let via { m["via_agent"] = .string(via) }
        if let to { m["to"] = .string(to) }
        if let toAgent { m["to_agent"] = .string(toAgent) }
        return CoreEventLine(kind: "message", body: .object([
            "contact": .string(contact), "link_id": .string(link), "message": .object(m),
        ]))
    }

    private func model(agent: String? = nil) -> ConversationModel {
        ConversationModel(conversation: .contact(id: link, name: "Anna", picture: Picture(drawn: nil, initials: "A")),
                          agent: agent)
    }

    /// New messages pop in one after another (`drain`, 140 ms apart): wait until the model has taken them all.
    private func feed(_ m: ConversationModel, _ lines: [CoreEventLine]) async {
        for e in lines { m.handle(e) }
        try? await Task.sleep(for: .milliseconds(150 * lines.count + 400))
    }

    private var stream: [CoreEventLine] {
        [
            message("person-in", link: link),
            message("person-out", link: link, out: true),
            message("person-out-everyone", link: link, out: true, to: "everyone"),
            message("helper-in", link: link, via: "helper"),
            message("helper-out", link: link, out: true, to: "agent", toAgent: "helper"),
            message("lead-in", link: link, via: "lead"),
            message("lead-out", link: link, out: true, to: "agent", toAgent: "lead"),
            message("other-link", link: other),
        ]
    }

    func testThePersonChatTakesOnlyThePersonsMessages() async {
        let m = model()
        await feed(m, stream)
        XCTAssertEqual(Set(m.messages.map(\.id)), ["person-in", "person-out", "person-out-everyone"])
        XCTAssertTrue(m.messages.allSatisfy { $0.conversationID == link })
    }

    func testAnAgentsChatTakesOnlyThatAgentsMessages() async {
        let m = model(agent: "helper")
        await feed(m, stream)
        XCTAssertEqual(Set(m.messages.map(\.id)), ["helper-in", "helper-out"])
        XCTAssertTrue(m.messages.allSatisfy { $0.conversationID == "\(link)/helper" })
    }

    func testAnEventIsMatchedByItsLinkNeverByAName() async {
        let m = model()
        // Another link whose contact calls itself "Anna", the open chat's name
        await feed(m, [message("impostor", link: other, contact: "Anna")])
        XCTAssertTrue(m.messages.isEmpty, "a message of another link is never taken for its name")
    }

    func testEachChatKeepsItsOwnCache() async {
        let person = model()
        await feed(person, stream)
        let helper = model(agent: "helper")
        XCTAssertTrue(helper.messages.isEmpty, "the agent's chat does not open with the person chat's cache")
        await feed(helper, stream)
        let again = model()
        XCTAssertEqual(Set(again.messages.map(\.id)), ["person-in", "person-out", "person-out-everyone"],
                       "the person chat reopens with its own messages only")
    }

    /// Owner, build 264470000: the Support chat crashed while its replies came one after another. Each reply took
    /// the typing row's place (and its ID); the contact writing again made a second row of that ID, and a lazy list
    /// stops the app on a repeated ID. Writing, a reply, writing again, a reply: every row ID once.
    func testRepliesAfterTypingNeverRepeatARowID() async {
        let m = model()
        func typing(_ on: Bool) -> CoreEventLine {
            CoreEventLine(kind: "typing", body: .object(["contact": "Anna", "link_id": .string(link), "on": .bool(on)]))
        }
        for i in 0..<4 {
            m.handle(typing(true))
            await feed(m, [message("reply-\(i)", link: link)])
        }
        m.handle(typing(true))
        let ids = m.rows.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "every row ID once: \(ids)")
        XCTAssertEqual(Set(m.messages.map(\.id)), ["reply-0", "reply-1", "reply-2", "reply-3"])
    }

    func testRowsWithARepeatedIDAreKeptApart() {
        let msg = ChatMessage(id: "a", seq: 1, outgoing: false, kind: "text", text: "t", at: .now, delivery: .delivered,
                              readAt: nil, viaAgent: nil)
        let rows = ChatRows.unique([ChatRow(id: "x", kind: .typing), ChatRow(id: "x", kind: .message(msg,
                                    GroupPosition(first: true, last: true), showAuthor: false)), ChatRow(id: "y", kind: .typing)])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.map(\.id)).count, 3)
        XCTAssertEqual(rows[0].id, "x")
    }

    func testTheCounterpartRule() {
        func msg(out: Bool, via: String? = nil, to: String? = nil, toAgent: String? = nil) -> ChatMessage {
            var m = ChatMessage(id: "m", seq: 1, outgoing: out, kind: "text", text: "t", at: .now, delivery: .delivered,
                                readAt: nil, viaAgent: via)
            m.to = to
            m.toAgent = toAgent
            return m
        }
        XCTAssertNil(msg(out: false).counterpart)
        XCTAssertEqual(msg(out: false, via: "helper").counterpart, "helper")
        XCTAssertNil(msg(out: true, via: "mine").counterpart, "this side's agent wrote it to the person")
        XCTAssertEqual(msg(out: true, to: "agent", toAgent: "lead").counterpart, "lead")
        XCTAssertNil(msg(out: true, to: "everyone").counterpart)
    }
}

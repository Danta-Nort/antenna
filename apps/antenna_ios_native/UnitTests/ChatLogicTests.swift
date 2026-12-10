// SPDX-License-Identifier: AGPL-3.0-only
// The chat's logic without a screen: the expiring wording (never a clock), the security word from the core's facts,
// read marks with the switch off, the "New messages" line in the rows, and drafts kept in their file.

import XCTest
@testable import AntennaNative

@MainActor
final class ChatLogicTests: XCTestCase {
    private func t(_ key: String, _ args: [String: CustomStringConvertible] = [:]) -> String {
        let path = Bundle.main.path(forResource: "en", ofType: "lproj")!
        return localized(key, args, bundle: Bundle(path: path)!, locale: Locale(identifier: "en"))
    }

    func testExpiresInWordsNeverAClock() {
        // The app's language is the simulator's (English on the test simulators).
        XCTAssertEqual(ExpiresWords.expiresIn(seconds: 8 * 60 + 35), "Expires in 8 min")
        XCTAssertEqual(ExpiresWords.expiresIn(seconds: 3600 + 5 * 60), "Expires in 1 h 5 min")
        XCTAssertEqual(ExpiresWords.expiresIn(seconds: 35), "Expires in 35 s")
        XCTAssertEqual(ExpiresWords.expiresIn(seconds: 0), "Expired")
        XCTAssertEqual(ExpiresWords.expiresIn(seconds: -3), "Expired")
        let clock = try! NSRegularExpression(pattern: #"\b\d{1,2}:\d\d\b"#)
        for s in [515, 7200, 9] {
            let w = ExpiresWords.expiresIn(seconds: s)
            XCTAssertNil(clock.firstMatch(in: w, range: NSRange(w.startIndex..., in: w)), w)
        }
    }

    private func contact(_ json: String) throws -> WireContactInfo {
        try JSONDecoder.core.decode(WireContactInfo.self, from: Data(json.utf8))
    }

    func testSecureStateFromFacts() throws {
        let base = #""label":"A","link_id":"ab","presence":"online""#
        XCTAssertEqual(SecureState(try contact("{\(base),\"e2e\":{},\"transport\":{}}")), .unconfirmed)
        XCTAssertEqual(SecureState(try contact("""
            {\(base),"e2e":{"session_version":4},"transport":{"pairing_kx_group":"X25519MLKEM768"}}
            """)), .secure)
        XCTAssertEqual(SecureState(try contact("""
            {\(base),"e2e":{"session_version":3},"transport":{"pairing_kx_group":"X25519MLKEM768"}}
            """)), .encrypted)
        XCTAssertEqual(SecureState(try contact("""
            {\(base),"e2e":{"session_version":4},"transport":{"pairing_kx_group":"X25519"}}
            """)), .encrypted)
        let mismatch = try contact("""
            {\(base),"e2e":{"session_version":4},"history":{"state":"mismatch","send_blocked":true}}
            """)
        XCTAssertEqual(SecureState(mismatch), .mismatch)
        XCTAssertTrue(SecureState(mismatch).isWarning)
        XCTAssertEqual(SecureState(try contact("{\(base),\"history\":{\"state\":\"peer_rolled_back\"}}")), .rekey)
        XCTAssertFalse(SecureState.secure.isWarning)
        XCTAssertEqual(try contact("{\(base),\"closeness\":\"blocked\"}").closeness, "blocked")
    }

    private func message(_ id: String, seq: Int64, out: Bool, delivery: Delivery = .delivered, unread: Bool = false)
        -> ChatMessage {
        var m = ChatMessage(id: id, seq: seq, outgoing: out, kind: "text", text: id, at: Date(timeIntervalSince1970: 1_000 + Double(seq) * 60),
                            delivery: delivery, readAt: nil, viaAgent: nil)
        m.unread = unread
        return m
    }

    func testReadMarksHiddenWithTheSwitchOff() {
        XCTAssertEqual(message("a", seq: 1, out: true, delivery: .read).withoutReadMarks().delivery, .delivered)
        XCTAssertEqual(message("b", seq: 2, out: true, delivery: .inMailbox).withoutReadMarks().delivery, .inMailbox)
        var g = message("c", seq: 3, out: true, delivery: .read)
        g.groupDelivered = GroupCounts(to: 2, of: 2, read: 2)
        XCTAssertEqual(g.withoutReadMarks().groupDelivered?.read, 0)
        XCTAssertEqual(message("d", seq: 4, out: false).withoutReadMarks().delivery, .delivered)
    }

    func testNewMessagesLineStandsAboveTheFirstNew() {
        let list = [message("a", seq: 1, out: false), message("b", seq: 2, out: true),
                    message("c", seq: 3, out: false, unread: true), message("d", seq: 4, out: false, unread: true)]
        let rows = ChatRows.build(messages: list, atStart: true, isGroup: false, typing: false, streams: [], adopted: [:],
                                  newLineBefore: "c")
        let ids = rows.map(\.id)
        let line = try! XCTUnwrap(ids.firstIndex(of: "new-line"))
        XCTAssertEqual(ids[line + 1], "c", "the line is right above the first new message: \(ids)")
        // The message before the line ends its group (its tail), the first new one starts a group.
        if case .message(_, let pos, _) = rows[line + 1].kind { XCTAssertTrue(pos.first) } else { XCTFail() }
    }

    func testWakeLinesInWords() throws {
        let ok = try JSONDecoder.core.decode(WireHistoryItem.self, from: Data("""
            {"seq":6,"id":"f6","direction":"out","kind":"wake","text":"","ts":1,"status":"delivered",
             "wake":{"kind":"ok","ref":"f5"}}
            """.utf8))
        XCTAssertEqual(ok.wake?.reference, "f5", "the SOS it answers comes as `ref`")
        let m = ChatMessage(ok)
        XCTAssertEqual(m.serviceText(contact: "Anna"), t("wakeLineOkOut"))
        XCTAssertEqual(m.serviceText(contact: "Anna", answersSOS: true), t("wakeLineSeenOut"))
    }

    func testDraftsKeptInTheirFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let anna = Conversation.contact(id: "ab12", name: "Anna", picture: Picture(drawn: nil, initials: "A"))
        let team = Conversation.group(id: "9a", name: "Team", picture: Picture(drawn: nil, initials: "T"))
        let drafts = ChatDrafts(file: file)
        drafts.set("first line\nsecond", for: anna)
        drafts.set("   ", for: team)
        XCTAssertTrue(drafts.hasDraft(anna))
        XCTAssertFalse(drafts.hasDraft(team), "blank is no draft")
        XCTAssertEqual(drafts.line(contact: "ab12"), t("listPreviewDraft", ["text": "first line second"]))
        XCTAssertNil(drafts.line(for: team))
        drafts.flush()
        let again = ChatDrafts(file: file)
        XCTAssertEqual(again.text(for: anna), "first line\nsecond", "the next start finds the draft")
        XCTAssertEqual(again.text(group: "9a"), "")
        again.set("", for: anna)
        again.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "no drafts, no file")
        let third = ChatDrafts(file: file)
        third.set("x", for: team)
        third.clearAll()
        XCTAssertEqual(third.text(for: team), "")
    }
}

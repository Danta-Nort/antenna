// SPDX-License-Identifier: AGPL-3.0-only
// Photos sent together are one album in the conversation (PARITY 52, MediaAlbums): the Flutter app's rule
// (lib/state/media.dart `joinsAlbum`, chat_view.dart): the same sender, the same day, each within two minutes of the
// one before, nothing else between them, at most one picker's worth; the row keeps the first photo's ID and shows the
// last one's time and delivery.

import XCTest
@testable import AntennaNative

final class MediaAlbumsTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_796_818_800)

    private func photo(_ id: String, at s: TimeInterval, out: Bool = true, author: String? = nil,
                       mime: String = "image/jpeg", name: String? = nil) -> ChatMessage {
        let n = name ?? "\(id).jpg"
        var m = ChatMessage(id: id, seq: 0, outgoing: out, kind: "file",
                            text: "file: \(n) (1000 bytes, \(mime), blake3 0f1e2d3c4b5a6978)",
                            at: base.addingTimeInterval(s), delivery: .delivered, readAt: nil, viaAgent: nil)
        m.authorID = author
        m.file = FileMeta(id: nil, name: n, size: 1000, mime: mime)
        return m
    }

    private func text(_ id: String, at s: TimeInterval, out: Bool = true) -> ChatMessage {
        ChatMessage(id: id, seq: 0, outgoing: out, kind: "text", text: "Our trip", at: base.addingTimeInterval(s),
                    delivery: .delivered, readAt: nil, viaAgent: nil)
    }

    /// The fold's result: the IDs left in the list and each album's other IDs.
    private func fold(_ ms: [ChatMessage]) -> (ids: [String], albums: [String: [String]], out: [ChatMessage]) {
        var albums: [String: [String]] = [:]
        let out = MediaAlbums.fold(ms) { lead, rest in albums[lead.id] = rest.map(\.id) }
        return (out.map(\.id), albums, out)
    }

    func testOnePickIsOneAlbum() {
        var last = photo("p3", at: 40)
        last.delivery = .read
        let r = fold([photo("p1", at: 0), photo("p2", at: 20), last, text("t1", at: 45)])
        XCTAssertEqual(r.ids, ["p1", "t1"], "three photos are one row, the caption after them its own")
        XCTAssertEqual(r.albums["p1"], ["p2", "p3"])
        XCTAssertEqual(r.out[0].at, base.addingTimeInterval(40), "the album shows the last photo's time")
        XCTAssertEqual(r.out[0].delivery, .read, "and its delivery")
    }

    func testTheTextAfterAnAlbumIsItsCaption() {
        let r = fold([photo("p1", at: 0), photo("p2", at: 20), text("t1", at: 60), text("t2", at: 61),
                      photo("q1", at: 200), photo("q2", at: 210), text("late", at: 210 + 121),
                      photo("s1", at: 400), text("alone", at: 405)])
        XCTAssertEqual(r.ids, ["p1", "t1", "t2", "q1", "late", "s1", "alone"])
        let caption = Dictionary(uniqueKeysWithValues: r.out.map { ($0.id, $0.albumCaption) })
        XCTAssertEqual(caption["t1"], true, "the text right after the album is its caption")
        XCTAssertEqual(caption["t2"], false, "only the first text")
        XCTAssertEqual(caption["late"], false, "more than two minutes after the last photo")
        XCTAssertEqual(caption["alone"], false, "a lone photo is not an album")
    }

    func testWhatEndsAnAlbum() {
        var forwarded = photo("f", at: 30)
        forwarded.forwarded = true
        var replying = photo("r", at: 40)
        replying.reply = ReplyQuote(id: "x", snippet: "hi", own: false, found: true, author: nil)
        let r = fold([
            photo("a1", at: 0), text("t", at: 5), photo("a2", at: 10),  // a text between
            photo("b1", at: 20, out: false),  // the other side
            forwarded, replying,  // drawn with something above them
            photo("c1", at: 200), photo("c2", at: 200 + 121),  // more than two minutes apart
            photo("d1", at: 600), photo("pdf", at: 605, mime: "application/pdf", name: "plan.pdf"),
        ])
        XCTAssertEqual(r.ids, ["a1", "t", "a2", "b1", "f", "r", "c1", "c2", "d1", "pdf"])
        XCTAssertTrue(r.albums.isEmpty)
    }

    func testGroupAuthorsAndDays() {
        let r = fold([
            photo("j1", at: 0, out: false, author: "m2"), photo("j2", at: 20, out: false, author: "m2"),
            photo("e1", at: 30, out: false, author: "m1"),
        ])
        XCTAssertEqual(r.ids, ["j1", "e1"], "a group's album is one member's")
        XCTAssertEqual(r.albums["j1"], ["j2"])

        // Two photos either side of midnight are two days, never one album
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let midnight = cal.startOfDay(for: base.addingTimeInterval(86_400))
        var late = photo("late", at: 0)
        late.at = midnight.addingTimeInterval(-30)
        var early = photo("early", at: 0)
        early.at = midnight.addingTimeInterval(30)
        XCTAssertFalse(MediaAlbums.joins(late, early, calendar: cal))
    }

    func testAPickerWorthAtMost() {
        let many = (0..<(MediaRules.albumMax + 3)).map { photo("m\($0)", at: TimeInterval($0)) }
        let r = fold(many)
        XCTAssertEqual(r.ids, ["m0", "m\(MediaRules.albumMax)"])
        XCTAssertEqual(r.albums["m0"]?.count, MediaRules.albumMax - 1)
        XCTAssertEqual(r.albums["m\(MediaRules.albumMax)"]?.count, 2)
    }

    func testANameSaysPhotoWhenTheTypeDoesNot() {
        let r = fold([photo("h1", at: 0, mime: "application/octet-stream", name: "IMG_1.HEIC"),
                      photo("h2", at: 5, mime: "application/octet-stream", name: "IMG_2.heic")])
        XCTAssertEqual(r.ids, ["h1"])
    }

    @MainActor
    func testTheBubbleIsTheAlbum() {
        let ms = [photo("p1", at: 0), photo("p2", at: 20), photo("p3", at: 40)]
        let item = MediaAlbums.item(ms, store: nil)
        guard case .album(let files) = item else { return XCTFail("an album, not \(item)") }
        XCTAssertEqual(files.map(\.messageId), ["p1", "p2", "p3"])
        XCTAssertTrue(files.allSatisfy(\.outgoing))
        guard case .photo = MediaAlbums.item([ms[0]], store: nil) else { return XCTFail("one photo is a photo") }
    }
}

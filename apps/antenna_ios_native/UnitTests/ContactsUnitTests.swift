// SPDX-License-Identifier: AGPL-3.0-only
// The contacts area's logic without a screen: invite links as lib/state/invite_link.dart reads them (the vectors of
// test/host/links_test.dart), what a contact is called (lib/state/contact_names.dart, names_receipts_test.dart), the
// first launch's prefilled profile (lib/state/profile.dart), the tour's steps, and that the test harness's request log
// never shows a password.

import XCTest
@testable import AntennaNative

@MainActor
final class ContactsUnitTests: XCTestCase {
    private let demoLink = "x://pair#q7k2m4c9x1v8b3n6p0z5r2t7y4w1e8u3i6o9a2s5d8f1g4h7j0kl."
        + "mz3xq8c1v6b9n2p5r8t1y4w7e0u3i6o9a2s5d8f1g4h7j0k3l6z9xq."
        + "aHR0cHM6Ly9ldWMxLTEucmVsYXkubjAuaXJvaC1jYW5hcnkuaXJvaC5saW5rLi8"
    private var body: String { String(demoLink.dropFirst("x://pair#".count)) }

    // MARK: Links (links_test.dart)

    func testAppLinksPassThrough() {
        XCTAssertEqual(LinkRouter.normalize(demoLink), demoLink)
        XCTAssertEqual(LinkRouter.normalize("  antenna://pair#\(body)\n"), "antenna://pair#\(body)")
    }

    func testTheSiteHandlerPage() {
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/#\(body)"), "x://pair#\(body)")
        XCTAssertEqual(LinkRouter.normalize("https://www.antenna.contact#\(body)"), "x://pair#\(body)")
        XCTAssertEqual(LinkRouter.normalize("antenna.contact/#\(body)"), "x://pair#\(body)")
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/#\(demoLink)"), demoLink)
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/#antenna://pair#\(body)"), "antenna://pair#\(body)")
        let encoded = demoLink.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/#\(encoded)"), demoLink)
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/?from=mail#\(body)"), "x://pair#\(body)")
    }

    func testALinkWrappedByAMessenger() {
        let i = demoLink.index(demoLink.startIndex, offsetBy: 40)
        XCTAssertEqual(LinkRouter.normalize("\(demoLink[..<i])\n  \(demoLink[i...])"), demoLink)
    }

    func testAShortQRCodeInUpperCase() {
        let t = "LJNFUWS2LJNFUWS2LJNFUWS2LI", f = "YPB4HQ6DYPB4HQ6DYPB4HQ6DYM"
        XCTAssertEqual(LinkRouter.normalize("HTTPS://ANTENNA.CONTACT/#\(t).\(f)"), "x://pair#\(t).\(f)")
        XCTAssertEqual(LinkRouter.normalize("https://antenna.contact/#\(t.lowercased()).\(f.lowercased())"),
                       "x://pair#\(t.lowercased()).\(f.lowercased())")
        XCTAssertNil(LinkRouter.normalize("HTTPS://EVIL.EXAMPLE/#\(t).\(f)"))
    }

    func testNotAnInvite() {
        XCTAssertNil(LinkRouter.normalize(""))
        XCTAssertNil(LinkRouter.normalize("https://antenna.contact/#beta"))
        XCTAssertNil(LinkRouter.normalize("https://evil.example/#\(body)"), "only our site")
        XCTAssertNil(LinkRouter.normalize("x://join#\(body)"))
        XCTAssertNil(LinkRouter.normalize("antenna://pair#"))
        XCTAssertNil(LinkRouter.normalize("hello"))
        XCTAssertTrue(LinkRouter.looksLikeVerifyCode(" antenna://verify#ABCDEF "))
        XCTAssertFalse(LinkRouter.looksLikeInvite("antenna://verify#ABCDEF"))
    }

    /// An opened URL asks "Add this contact?" with the normalized link; anything else is left to the caller.
    @MainActor
    func testTheRouterAsksForAnOpenedLink() throws {
        let router = LinkRouter()
        XCTAssertTrue(router.handle(try XCTUnwrap(URL(string: "https://antenna.contact/#\(body)"))))
        XCTAssertEqual(router.pendingJoin?.link, "x://pair#\(body)")
        XCTAssertEqual(router.pendingJoin?.scanned, false)
        router.pendingJoin = nil
        XCTAssertFalse(router.handle(try XCTUnwrap(URL(string: "https://example.com/#\(body)"))))
        XCTAssertNil(router.pendingJoin)
        XCTAssertTrue(router.handle(text: demoLink, scanned: true))
        XCTAssertEqual(router.pendingJoin?.scanned, true)
    }

    // MARK: Names (contact_names.dart)

    private let link = "17aa22bb33cc44dd55ee66ff77008899"

    private func contact(label: String, name: String? = nil, username: String? = nil, peerUsername: String? = nil) throws
        -> PeerContact
    {
        var o: [String: Any] = ["label": label, "link_id": link, "trust": 2]
        if let name { o["peer_name"] = name }
        if let username { o["username"] = username }
        if let peerUsername { o["peer_username"] = peerUsername }
        return try JSONDecoder.core.decode(PeerContact.self, from: JSONSerialization.data(withJSONObject: o))
    }

    func testThePlaceholderLabelIsNeverAName() throws {
        XCTAssertFalse(try contact(label: "contact-17aa22bb").ownerNamed)
        XCTAssertFalse(try contact(label: "contact-17aa22bb-2").ownerNamed)
        XCTAssertTrue(try contact(label: "contact-17aa22bb-x").ownerNamed)
        XCTAssertTrue(try contact(label: "contact-00000000").ownerNamed, "another link's placeholder is a real name")
        XCTAssertTrue(try contact(label: "Maria").ownerNamed)
        XCTAssertFalse(try contact(label: "  ").ownerNamed)
    }

    func testWhichNameIsShown() throws {
        XCTAssertEqual(try contact(label: "contact-17aa22bb", name: "Maria Silva").shownName, "Maria Silva")
        XCTAssertEqual(try contact(label: "contact-17aa22bb", peerUsername: "maria_s").shownName, "@maria_s")
        XCTAssertEqual(try contact(label: "contact-17aa22bb", username: "maria", peerUsername: "other").shownName,
                       "@maria", "the proven @name before the one they say")
        XCTAssertNil(try contact(label: "contact-17aa22bb").shownName)
        XCTAssertEqual(try contact(label: "contact-17aa22bb").displayName, tr("contactNewName"))
        XCTAssertEqual(try contact(label: "Mom", name: "Maria Silva").shownName, "Mom", "the owner's own name wins")
        XCTAssertEqual(try contact(label: "contact-17aa22bb", name: "  ", peerUsername: "maria_s").shownName, "@maria_s")
    }

    func testPicturesAndInitials() {
        XCTAssertEqual(Picture.contactsPicture(drawn: "set1/fox", name: "Maria Silva").drawn, "fox")
        XCTAssertEqual(Picture.contactsPicture(drawn: nil, name: "Maria Silva").initials, "MS")
        XCTAssertEqual(Picture.contactsInitials(of: "@maria_silva"), "MS")
        XCTAssertEqual(Picture.contactsInitials(of: "Jordan"), "J")
        XCTAssertEqual(Picture.contactsInitials(of: ""), "?")
        XCTAssertNil(Picture.contactsPicture(drawn: "set1/", name: "x").drawn)
    }

    // MARK: The first launch's profile (profile.dart)

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testTheSuggestedUsername() {
        var rng = SplitMix(state: 7)
        for animal in ["fox", "snow-leopard", "9lives", "", String(repeating: "a", count: 40)] {
            let u = ProfileSetupView.suggestUsername(animal, using: &rng)
            XCTAssertNil(UsernameRules.problem(u), "\(u) is a valid @name")
            XCTAssertTrue(u.suffix(4).allSatisfy(\.isNumber), u)
        }
        XCTAssertTrue(ProfileSetupView.suggestUsername("snow-leopard", using: &rng).hasPrefix("snowleopard"))
        XCTAssertTrue(ProfileSetupView.suggestUsername("9lives", using: &rng).hasPrefix("friend9lives"))
        XCTAssertEqual(ProfileSetupView.suggestUsername(String(repeating: "a", count: 40), using: &rng).count, 28)
    }

    func testTheRandomAnimalIsADrawnOneWithItsName() throws {
        XCTAssertFalse(ProfileSetupView.animals.isEmpty, "the app bundles set1")
        var rng = SplitMix(state: 1)
        let animal = try XCTUnwrap(ProfileSetupView.randomAnimal(using: &rng))
        XCTAssertTrue(ProfileSetupView.animals.contains(animal))
        XCTAssertNotNil(Avatar.image(animal), "its picture is in the bundle")
        XCTAssertEqual(ProfileSetupView.animalName("fox"), tr("pictureAnimal", ["animal": "fox"]))
        XCTAssertFalse(ProfileSetupView.animalName("fox").isEmpty)
        XCTAssertNotEqual(ProfileSetupView.animalName("fox"), "pictureAnimal")
    }

    // MARK: The tour (tour.dart, the phone's steps)

    @MainActor
    func testTheTourSteps() {
        let tour = Tour()
        XCTAssertFalse(tour.active)
        tour.start()
        XCTAssertEqual(tour.step, .chats)
        XCTAssertEqual(tour.step?.spot, .chatList)
        tour.next()
        XCTAssertEqual(tour.step, .invite)
        XCTAssertEqual(tour.step?.spot, .newContact)
        tour.next()
        XCTAssertNil(tour.step, "past the last step the tour ends")
        tour.start()
        tour.close()
        XCTAssertFalse(tour.active)
    }

    // MARK: The test harness's request log

    func testTheRequestLogNeverShowsASecret() {
        let line = RecordingCore.describe("join", [
            "link": "x://pair#abc", "trust": 2, "password": "1234", "scanned": true, "label": .null,
        ])
        XCTAssertEqual(line, "join link=x://pair#abc scanned=true trust=2")
        XCTAssertFalse(line.contains("1234"))
    }
}

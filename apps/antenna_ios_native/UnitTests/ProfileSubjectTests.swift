// SPDX-License-Identifier: AGPL-3.0-only
// Whose card the contact page shows (ProfileSubject.swift), over the real core's JSON: `contacts` and `chats` as
// crates/antenna-proto serializes `ContactsReply` / `ChatsReply` (64-hex link IDs, every field `ContactInfo` carries,
// the nested objects the app does not read, v9's `state`, `via`, `peer_name`), and `requests`' IDs (the link ID's first
// 16 hex digits). The fake core's fixtures use shorter IDs, so these shapes are checked here. Also the default text size
// (AppPreferences.defaultSize): one step over the system's.

import SwiftUI
import XCTest
@testable import AntennaNative

final class ProfileSubjectTests: XCTestCase {
    private let wife = "6f1d2c3b4a5968778695a4b3c2d1e0f00112233445566778899aabbccddeeff"
    private let son = "a0b1c2d3e4f5061728394a5b6c7d8e9f00ffeeddccbbaa998877665544332211"
    private let asker = "c84a09757ebaad3dbdc07d455da0b62427fff0f874c83fd5d961f5d4503523a1"

    /// `ContactInfo` as the core writes it (control.rs), with the parts the app skips.
    private func contact(_ link: String, label: String, state: String, extra: String = "") -> String {
        """
        {"label":"\(label)","link_id":"\(link)","trust":4,"net_mode":"direct","role":"joiner",
         "created_ms":1796268848706,"peer_endpoint":"9a1f","local_endpoint":"77c2","local_addrs":["192.168.1.4:4433"],
         "e2e":{"session_version":4,"pq_ratchet":"spqr","pairing_kx_group":"X25519MLKEM768","connected":true,
                "last_paths":["direct"]},
         "transport":{"pairing_kx_group":"X25519MLKEM768","last_kx_group":"X25519MLKEM768","connected":true,
                      "last_paths":["direct 192.168.1.9:4433"]},
         "outbox":0,"failed":0,"heads":["aa11"],"lamport":42,"presence":"online","peer_kind":"human",
         "agents":[{"name":"helper","state":"active","since_ms":1796268848706}],"peer_addressing":true,
         "unread":2,"rights":{"level":4,"name":"Partner","messages":"all","files":"all","tasks":"ask",
                              "commands":"none","msgs_per_min":60},
         "history":{"state":"verified","fingerprint":"ab","fingerprint_digits":"1234","at_ms":1,"accepted":true,
                    "send_blocked":false,"counts":[3,4],"heads":["aa11"],"detail":""},
         "state":"\(state)"\(extra)}
        """
    }

    private func contactsReply() throws -> [PeerContact] {
        let json = """
        {"type":"contacts","contacts":[
          \(contact(wife, label: "Anna", state: "active",
                    extra: #","verified":true,"via":"qr","username":"anna_s","closeness":"family","may_ring":true"#)),
          \(contact(son, label: "contact-a0b1c2d3", state: "active",
                    extra: #","via":"link","peer_name":"Misha","peer_username":"misha","closeness":"close""#)),
          \(contact(asker, label: "contact-c84a0975", state: "request", extra: #","via":"username""#))
        ],"pending":[{"id":"p-1a70c463","contact":"maria_lopez","trust":2,"created_ms":1796770800000,
                      "next_ms":1796774460000,"expires_ms":1797379200000,"waiting":1}]}
        """
        return try JSONDecoder.core.decode(PeerContactsReply.self, from: Data(json.utf8)).contacts
    }

    func testTheRealCoresContactsDecode() throws {
        let list = try contactsReply()
        XCTAssertEqual(list.map(\.linkId), [wife, son, asker])
        XCTAssertEqual(list[0].displayName, "Anna")
        XCTAssertEqual(list[1].displayName, "Misha", "the contact's own name over the core's placeholder label")
        XCTAssertEqual(list[0].level, .family)
        XCTAssertEqual(list[0].trust, 4)
    }

    /// Every chat of the real `chats` reply finds its contact's card by the chat's link ID (the header's path).
    func testEveryChatFindsItsContact() throws {
        let contacts = try contactsReply()
        let chatsJSON = """
        {"type":"chats","chats":[
          {"contact":"Anna","link_id":"\(wife)","notify":"all","count":120,"unread":2,"last_seq":119,
           "last_ms":1796268848706},
          {"contact":"Anna","link_id":"\(wife)","agent":"helper","notify":"asks","count":3,"unread":0},
          {"contact":"contact-a0b1c2d3","link_id":"\(son)","notify":"off","notify_set":true,"count":9,"unread":0,
           "saved":true}
        ]}
        """
        let chats = try JSONDecoder.core.decode(ChatsAPI.ChatsReply.self, from: Data(chatsJSON.utf8)).chats
        for chat in chats {
            // What the chat list puts in the conversation (`Contact.id` = the chat's link ID)
            guard case .contact(let c) = ProfileSubject.resolve(chat.linkId, in: contacts) else {
                return XCTFail("no card for \(chat.contact)")
            }
            XCTAssertEqual(c.linkId, chat.linkId)
        }
    }

    func testRequestByItsIDAndByItsLink() throws {
        let contacts = try contactsReply()
        let requestID = String(asker.prefix(16))
        XCTAssertEqual(ProfileSubject.requestID(of: asker), requestID)
        for id in [requestID, asker, asker.uppercased(), "contact-c84a0975"] {
            guard case .request(let c, let rid) = ProfileSubject.resolve(id, in: contacts) else {
                return XCTFail("\(id) is the request")
            }
            XCTAssertEqual(c.linkId, asker)
            XCTAssertEqual(rid, requestID)
        }
    }

    func testByLabelAndUniquePrefix() throws {
        let contacts = try contactsReply()
        XCTAssertEqual(ProfileSubject.resolve("Anna", in: contacts).contact?.linkId, wife)
        XCTAssertEqual(ProfileSubject.resolve(String(son.prefix(8)), in: contacts).contact?.linkId, son)
        XCTAssertEqual(ProfileSubject.resolve(" \(wife) ", in: contacts).contact?.linkId, wife)
    }

    /// No link here: a stranger's card, never someone else's.
    func testStrangers() throws {
        let contacts = try contactsReply()
        // A group member's ID: 32 random bytes, nothing to do with a link
        XCTAssertEqual(ProfileSubject.resolve(String(repeating: "5e", count: 32), in: contacts), .stranger)
        XCTAssertEqual(ProfileSubject.resolve("", in: contacts), .stranger)
        // Too short a prefix, and a prefix two links share, match nobody
        XCTAssertEqual(ProfileSubject.resolve("6f1d", in: contacts), .stranger)
        let twins = contacts + [PeerContact(label: "Twin", linkId: String(wife.prefix(8)) + String(repeating: "0", count: 56),
                                            trust: 2)]
        XCTAssertEqual(ProfileSubject.resolve(String(wife.prefix(8)), in: twins), .stranger)
        // The fake core's demo contacts never stand in for a real chat's link
        XCTAssertEqual(ProfileSubject.resolve(wife, in: []), .stranger)
    }

    // MARK: Text size

    @MainActor
    func testDefaultTextIsOneStepOverTheSystems() {
        XCTAssertEqual(AppPreferences.defaultSize(forSystem: .large), .xLarge, "Body 17 pt reads as 19 pt")
        XCTAssertEqual(AppPreferences.defaultSize(forSystem: .xSmall), .small)
        XCTAssertEqual(AppPreferences.defaultSize(forSystem: .xxLarge), .xxxLarge)
        XCTAssertEqual(AppPreferences.defaultSize(forSystem: .xxxLarge), .xxxLarge)
        XCTAssertEqual(AppPreferences.defaultSize(forSystem: .accessibility3), .accessibility3)
        XCTAssertEqual(AppPreferences.step(for: .xLarge), 4)
        XCTAssertEqual(AppPreferences.textSizePercents[AppPreferences.step(for: .xLarge)], 112)
        XCTAssertEqual(AppPreferences.step(for: .accessibility5), 6)
    }
}

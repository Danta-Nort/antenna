// SPDX-License-Identifier: AGPL-3.0-only
// Whose card the contact page shows: the ID it was opened with (a chat's link ID, a group member's link ID, a call's,
// a message request's ID, or a label) found in the core's `contacts` (control.rs `ContactInfo`). Every person gets a
// card: a contact, a message request, someone waiting for them to accept, and someone the core has no link with (a
// group member who is not a contact), each with what is known and what can be done.

import Foundation

enum ProfileSubject: Equatable {
    /// A contact (`active`, or `requested`: waiting for them to accept).
    case contact(PeerContact)
    /// A message request to answer (`request`); `requestID` is what `request_accept`, `request_decline` and
    /// `request_block` take: the link ID's first 16 hex digits (contacts.rs `RequestInfo.id`).
    case request(PeerContact, requestID: String)
    /// No link with this person here.
    case stranger

    var contact: PeerContact? {
        switch self {
        case .contact(let c), .request(let c, _): c
        case .stranger: nil
        }
    }

    /// The ID a request has in `requests` for a link ID.
    static func requestID(of linkId: String) -> String { String(linkId.lowercased().prefix(16)) }

    /// The link ID (any case), the label as the core has it, or a prefix of at least 8 hex digits that only one link
    /// has (a request's ID is the first 16): the core takes a contact by the same three.
    static func resolve(_ id: String, in contacts: [PeerContact]) -> ProfileSubject {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .stranger }
        let lower = key.lowercased()
        var found = contacts.first { $0.linkId.lowercased() == lower } ?? contacts.first { $0.label == key }
        if found == nil, key.count >= 8, key.count < 32, lower.allSatisfy(\.isHexDigit) {
            let matches = contacts.filter { $0.linkId.lowercased().hasPrefix(lower) }
            if matches.count == 1 { found = matches[0] }
        }
        guard let c = found else { return .stranger }
        return c.state == "request" ? .request(c, requestID: requestID(of: c.linkId)) : .contact(c)
    }
}

/// What the screen that opens a card already shows of the person (the chat's name and picture, a group member's name
/// and group): the card of someone with no link here is made of it.
struct ProfileKnown: Hashable {
    var name: String?
    var picture: Picture?
    var username: String?
    /// Groups the person is in with the owner, by name.
    var groups: [String] = []
}

extension PeerContact {
    /// How the link was made, in words, and its symbol; nil when the core does not say.
    var viaLine: (text: String, symbol: String)? {
        switch via {
        case "qr": (tr("verifyScannedInPerson"), "qrcode.viewfinder")
        case "username": (tr("contactViaUsername"), "at")
        case "link": (tr("contactViaLink"), "link")
        case "code": (tr("contactViaCode"), "number")
        default: nil
        }
    }

    /// When the link was made, as a date.
    var since: Date? { createdMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

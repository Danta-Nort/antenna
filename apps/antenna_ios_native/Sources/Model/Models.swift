// SPDX-License-Identifier: AGPL-3.0-only
// What the screens show, made from the control protocol's shapes (docs/CONTROL.md): a chat from `ChatInfo` (`chats`,
// §26) and the contact's `ContactInfo` (`contacts`, its name per D-185), a message from `HistoryItem` (`history`), a
// picture from `PictureEntry` (`pictures`, §28). The wire shapes are in Features/Chats/ChatsAPI.swift.

import Foundation

/// A drawn picture from the app's own set (`set1/fox`), or initials when there is none.
struct Picture: Hashable {
    var drawn: String?
    var initials: String

    /// Initials of a shown name: the first letters of its first two words.
    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "·" || $0 == "@" }).prefix(2)
        return words.compactMap { $0.first.map { String($0).uppercased() } }.joined()
    }
}

struct Contact: Identifiable, Hashable {
    /// The link ID (hex): how requests name the contact (the core takes a label or a link ID).
    var id: String
    /// The name shown (`shownContactName`: the owner's name for them, their own name, their @name).
    var label: String
    var picture: Picture
    /// The contact is connected now (`presence`).
    var online: Bool
    /// The core's label for the contact (an identifier; never shown when it is the placeholder `contact-<hex>`).
    var handle: String = ""
}

enum MessageStatus: String {
    case received, delivered, read, queued, inMailbox = "in_mailbox"
}

struct Message: Identifiable, Hashable {
    var id: String
    var seq: Int64
    var outgoing: Bool
    var text: String
    var at: Date
    var status: MessageStatus
    /// The contact's agent that wrote it (`via_agent`), shown under the bubble.
    var viaAgent: String?
    /// `text`, `file`, `wake`, `receipt`, …
    var kind: String = "text"
    /// Outgoing and refused by the contact five times (`failed`).
    var failed: Bool = false
    /// Incoming and not read yet.
    var unread: Bool = false
}

struct Chat: Identifiable, Hashable {
    /// The link ID for the person chat, `<link ID>/<agent>` for a chat with one of the contact's agents.
    var id: String { agent.map { "\(contact.id)/\($0)" } ?? contact.id }
    var contact: Contact
    var last: Message?
    var unread: Int
    var pinned: Bool = false
    var muted: Bool = false
    /// The contact's agent this chat is with (`ChatInfo.agent`); nil for the person chat.
    var agent: String? = nil
    /// The owner's local name for the chat (`ChatInfo.name`).
    var name: String? = nil
    var archived: Bool = false

    /// What the row and the chat's header say.
    var title: String {
        if let name, !name.isEmpty { return name }
        if let agent { return "\(contact.label) · \(agent)" }
        return contact.label
    }
}

struct Profile: Hashable {
    var name: String
    var username: String
    var picture: Picture
}

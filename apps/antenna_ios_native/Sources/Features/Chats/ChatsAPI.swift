// SPDX-License-Identifier: AGPL-3.0-only
// The chat list's requests, in the shapes of crates/antenna-proto (control/chats.rs `ChatInfo`, control.rs
// `ContactInfo`, `HistoryItem`, `PictureEntry`; snake_case on the wire, camelCase here through `JSONDecoder.core`).
// Only the fields the list reads; every field is optional where the protocol omits it.

import Foundation

enum ChatsAPI {
    /// `HistoryItem` (CONTROL §7).
    struct HistoryItem: Decodable, Hashable, Sendable {
        var seq: Int64
        var id: String
        var direction: String
        var kind: String
        var text: String
        var ts: Int64
        var localMs: Int64?
        var status: String
        var viaAgent: String?
        var to: String?
        var toAgent: String?
        var unread: Bool?
        var readMs: Int64?
        var deleted: Bool?
    }

    /// `ChatInfo` (CONTROL §26).
    struct ChatInfo: Decodable, Hashable, Sendable {
        var contact: String
        var linkId: String
        var agent: String?
        var name: String?
        var notify: String
        var archived: Bool?
        var count: Int64
        var unread: Int64
        var lastSeq: Int64?
        var lastMs: Int64?
        var last: HistoryItem?
    }

    struct ChatsReply: Decodable, Sendable { var chats: [ChatInfo] }

    /// `ContactInfo` (CONTROL §9, §41, §44): what names the contact and whether it is online.
    struct ContactInfo: Decodable, Hashable, Sendable {
        var label: String
        var linkId: String
        var presence: String?
        var state: String?
        var username: String?
        var peerName: String?
        var peerUsername: String?
        var closeness: String?
        /// The owner's trust level, 1–5 (5: the owner's own computer).
        var trust: Int?
    }

    struct ContactsReply: Decodable, Sendable { var contacts: [ContactInfo] }

    /// `PictureEntry` (CONTROL §28).
    struct PictureEntry: Decodable, Hashable, Sendable {
        var contact: String?
        var linkId: String?
        var agent: String?
        var drawn: String?
        var photo: String?
    }

    struct PicturesReply: Decodable, Sendable { var pictures: [PictureEntry] }

    /// `SearchHit` (CONTROL §45): one message whose text matched.
    struct SearchHit: Decodable, Hashable, Sendable, Identifiable {
        var contact: String
        var linkId: String
        var id: String
        var seq: Int64
        var ts: Int64
        var direction: String
        var text: String
    }

    /// `search_results`: hits newest first; `nextBefore` goes on with an older page, nil when all was looked through.
    struct SearchResults: Decodable, Sendable {
        var results: [SearchHit]
        var nextBefore: Int64?
    }

    struct HistoryReply: Decodable, Sendable {
        var contact: String
        var linkId: String
        var messages: [HistoryItem]
        var nextBefore: Int64?
    }

    /// `sent` (CONTROL §4).
    struct SentReply: Decodable, Sendable {
        var id: String
        var status: String
    }

    /// The label the core gives a contact nobody named: `contact-<first 8 hex of the link>`, maybe `-<n>`
    /// (lib/state/contact_names.dart `placeholderLabel`).
    static func placeholderLabel(_ label: String, linkId: String) -> Bool {
        guard linkId.count >= 8 else { return false }
        let base = "contact-" + linkId.prefix(8).lowercased()
        if label == base { return true }
        guard label.hasPrefix(base + "-") else { return false }
        let n = label.dropFirst(base.count + 1)
        return !n.isEmpty && n.allSatisfy(\.isNumber)
    }

    /// The name shown for a contact (`shownContactName`): the owner's name for them, their own name, their @name;
    /// nil when nobody named them (the list says "New contact").
    static func shownName(_ c: ContactInfo) -> String? {
        let label = c.label.trimmingCharacters(in: .whitespaces)
        if !label.isEmpty, !placeholderLabel(label, linkId: c.linkId) { return label }
        if let own = c.peerName?.trimmingCharacters(in: .whitespaces), !own.isEmpty { return own }
        if let at = c.username ?? c.peerUsername, !at.isEmpty { return "@" + at }
        return nil
    }
}

extension CoreCalling {
    func chats() async throws -> [ChatsAPI.ChatInfo] {
        try await call("chats", as: ChatsAPI.ChatsReply.self).chats
    }

    func contacts() async throws -> [ChatsAPI.ContactInfo] {
        try await call("contacts", as: ChatsAPI.ContactsReply.self).contacts
    }

    func pictures() async throws -> [ChatsAPI.PictureEntry] {
        try await call("pictures", as: ChatsAPI.PicturesReply.self).pictures
    }

    /// The last `limit` messages of a contact's chat (the person chat, or the chat with `agent`), oldest first.
    func history(contact: String, agent: String? = nil, before: Int64? = nil, limit: Int = 50) async throws
        -> ChatsAPI.HistoryReply
    {
        var args: [String: CoreValue] = ["contact": .string(contact), "limit": .int(Int64(limit))]
        if let before { args["before"] = .int(before) }
        args["chat"] = agent.map { ["agent": .string($0)] } ?? [:]
        return try await call("history", args, as: ChatsAPI.HistoryReply.self)
    }

    /// `send`: the reply comes at once (`wait_ms: 0`); delivery follows as `message_status` events.
    func send(contact: String, text: String) async throws -> ChatsAPI.SentReply {
        try await call("send", ["contact": .string(contact), "text": .string(text), "wait_ms": 0],
                       as: ChatsAPI.SentReply.self)
    }

    /// `mark_read` up to `seq` in one chat; `seen`: the person has the messages on screen, so read receipts go out
    /// (CONTROL §44). Without it they turn read here only.
    func markRead(contact: String, agent: String? = nil, upTo seq: Int64, seen: Bool) async throws {
        var args: [String: CoreValue] = ["contact": .string(contact), "up_to_seq": .int(seq)]
        args["chat"] = agent.map { ["agent": .string($0)] } ?? [:]
        if seen { args["seen"] = true }
        _ = try await call("mark_read", args)
    }

    /// `chat_set`: the owner's notifications for one chat (`all`, `asks`, `off`, `default`), or archive.
    func chatSet(contact: String, agent: String? = nil, notify: String? = nil, archived: Bool? = nil) async throws {
        var args: [String: CoreValue] = ["contact": .string(contact)]
        if let agent { args["agent"] = .string(agent) }
        if let notify { args["notify"] = .string(notify) }
        if let archived { args["archived"] = .bool(archived) }
        _ = try await call("chat_set", args)
    }

    /// `search` (CONTROL §45): the node looks through the text of every chat's messages (or one contact's), newest
    /// first; the history never leaves it.
    func searchMessages(_ query: String, contact: String? = nil, before: Int64? = nil, limit: Int = 30) async throws
        -> ChatsAPI.SearchResults
    {
        var args: [String: CoreValue] = ["query": .string(query), "limit": .int(Int64(limit))]
        if let contact { args["contact"] = .string(contact) }
        if let before { args["before"] = .int(before) }
        return try await call("search", args, as: ChatsAPI.SearchResults.self)
    }
}

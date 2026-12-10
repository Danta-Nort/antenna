// SPDX-License-Identifier: AGPL-3.0-only
// The requests and events of one conversation, typed, in the exact shapes of crates/antenna-proto (control.rs and
// control/groups.rs): `history`, `send`, `mark_read`, `typing`, `react`, `message_edit`, `message_delete`, `forward`,
// `group_messages`, `group_send`, `group_read`; the events `message`, `message_status`, `reactions`,
// `message_changed`, `typing`, `message_stream`, `group`, `contact`. Keys are snake_case on the wire and camelCase here
// (`JSONDecoder.core`). Only the fields this screen reads are declared; everything else in a reply is ignored.

import Foundation

// MARK: - Wire types

/// `HistoryItem` (control.rs): one message of a link's history.
struct WireHistoryItem: Decodable, Sendable {
    var seq: Int64
    var id: String
    var direction: String
    var kind: String
    var text: String
    var ts: UInt64
    var localMs: UInt64?
    var status: String
    var viaAgent: String?
    /// Who it is for (v6): `person` / `everyone` / `agent`; with `agent`, `toAgent` names the agent.
    var to: String?
    var toAgent: String?
    var unread: Bool?
    var readMs: UInt64?
    var reactions: [WireReaction]?
    var reply: WireReply?
    var forwarded: Bool?
    var editedMs: UInt64?
    var deleted: Bool?
    var receipt: WireReceipt?
    var wake: WireWake?
}

/// `ReceiptView`: a receipt for an action taken on a request (`kind = receipt`).
struct WireReceipt: Decodable, Hashable, Sendable {
    var actor: String
    var action: String
    var decision: String
}

/// `WakeView`: a wake, an SOS or an "I'm OK" (`kind = wake`, empty text).
struct WireWake: Decodable, Hashable, Sendable {
    var kind: String
    /// The SOS an "I'm OK" answers (`ref` on the wire).
    var reference: String?
    var rang: Bool?

    enum CodingKeys: String, CodingKey {
        case kind, rang
        case reference = "ref"
    }
}

/// `ReactionView`.
struct WireReaction: Decodable, Hashable, Sendable {
    var emoji: String
    var mine: Bool?
}

/// `ReplyView`: the quote of the message another one answers.
struct WireReply: Decodable, Hashable, Sendable {
    var id: String
    var snippet: String
    var own: Bool?
    var found: Bool?
    var author: String?
    var contact: String?
}

/// `HistoryReply`: a page, oldest first; `next_before` is the cursor of the older page, absent at the start.
struct WireHistoryPage: Decodable, Sendable {
    var contact: String
    var linkId: String
    var messages: [WireHistoryItem]
    var nextBefore: Int64?
}

/// `SentReply`.
struct WireSent: Decodable, Sendable {
    var id: String
    var status: String
}

/// `MessageChange`: the `message_changed` reply and event.
struct WireMessageChange: Decodable, Sendable {
    var contact: String?
    var linkId: String?
    var group: String?
    var id: String
    var text: String?
    var editedMs: UInt64?
    var deleted: Bool?
    var hidden: Bool?
}

/// `ReactionsInfo`: the `reactions` reply and event (the whole set under one message).
struct WireReactions: Decodable, Sendable {
    var contact: String
    var linkId: String
    var id: String
    var reactions: [WireReaction]
}

/// `TypingInfo`.
struct WireTyping: Decodable, Sendable {
    var contact: String
    var linkId: String
    var on: Bool
    var outcome: String?
}

/// `ForwardedReply`.
struct WireForwarded: Decodable, Sendable {
    var id: String
    var contact: String?
    var group: String?
}

/// The `message` event: a new message of a link, either side.
struct WireMessageEvent: Decodable, Sendable {
    var contact: String
    var linkId: String
    var message: WireHistoryItem
}

/// The `message_status` event: `delivered` / `failed` / `in_mailbox` / `read` / `no_agent`.
struct WireMessageStatus: Decodable, Sendable {
    var contact: String
    var linkId: String
    var id: String
    var status: String
}

/// `StreamEventBody`: the `message_stream` event (CONTROL §15, D-232).
struct WireStream: Decodable, Sendable {
    var contact: String
    var linkId: String
    var streamId: String
    var direction: String
    var state: String
    var seq: UInt64
    var delta: String?
    var textLen: UInt64
    var activity: String?
    var live: Bool
    var messageId: String?
    var end: String?
    var reason: String?
    var text: String?
    var viaAgent: String?
}

/// `ContactSummary` inside the `contact` event.
struct WireContactEvent: Decodable, Sendable {
    struct Summary: Decodable, Sendable {
        var contact: String
        var linkId: String
        var presence: String
        var peerName: String?
    }
    var contact: Summary
}

/// `ContactInfo`: only what the header, the contact card, the security details and the blocked line read.
struct WireContactInfo: Decodable, Sendable {
    var label: String
    var linkId: String
    var presence: String
    var verified: Bool?
    var username: String?
    var peerName: String?
    var netMode: String?
    var e2e: WireE2e?
    var transport: WireTransport?
    var history: WireHistoryStatus?
    /// CONTROL §42: `blocked`, `limited`, `normal`, `close`, `family`.
    var closeness: String?
    /// CONTROL §12: the contact's device asks to restore the history it lost.
    var restore: WireRestoreRequest?
}

/// `RestoreRequest`.
struct WireRestoreRequest: Decodable, Hashable, Sendable {
    var count: UInt64
    var fromMs: UInt64
    var toMs: UInt64
}

/// The `restore` event: a request came, grew, or went (no `request`).
struct WireRestoreEvent: Decodable, Sendable {
    var contact: String
    var linkId: String
    var request: WireRestoreRequest?
}

/// `E2eInfo`: the libsignal session facts.
struct WireE2e: Decodable, Hashable, Sendable {
    var sessionVersion: UInt32?
    var pqRatchet: String?
}

/// `TransportInfo`: the TLS groups.
struct WireTransport: Decodable, Hashable, Sendable {
    var pairingKxGroup: String?
    var lastKxGroup: String?
}

/// `HistoryStatus`: the history verification.
struct WireHistoryStatus: Decodable, Hashable, Sendable {
    var state: String
    var fingerprintDigits: String?
    var atMs: UInt64?
    var sendBlocked: Bool?
}

struct WireContacts: Decodable, Sendable {
    var contacts: [WireContactInfo]
}

/// `GroupMemberView` / `GroupView` / `GroupDeliveryView` / `GroupFileView` / `GroupLineView` / `GroupMessageView`.
struct WireGroupMember: Decodable, Sendable {
    var memberId: String
    var contact: String?
    var linkId: String?
    var you: Bool
}

struct WireGroup: Decodable, Sendable {
    var groupId: String
    var name: String
    var status: String
    var members: [WireGroupMember]
}

struct WireGroups: Decodable, Sendable {
    var groups: [WireGroup]
}

struct WireGroupDelivery: Decodable, Hashable, Sendable {
    var id: String
    var deliveredTo: UInt32
    var recipients: UInt32
    var readBy: UInt32?
}

struct WireGroupFile: Decodable, Hashable, Sendable {
    var id: String
    var size: UInt64
    var senderMime: String
    var width: UInt32?
    var height: UInt32?
    var durationMs: UInt64?
}

struct WireGroupLine: Decodable, Hashable, Sendable {
    var change: String
    var member: String
    var contact: String?
    var you: Bool
    var by: String?
    var byContact: String?
    var byYou: Bool?
    var name: String?
}

struct WireGroupMessage: Decodable, Sendable {
    var id: String
    var author: String
    var contact: String?
    var linkId: String?
    var own: Bool
    var ts: UInt64
    var kind: String
    var text: String?
    var fileName: String?
    var file: WireGroupFile?
    var event: WireGroupLine?
    var delivery: WireGroupDelivery?
    var reply: WireReply?
    var forwarded: Bool?
    var editedMs: UInt64?
    var deleted: Bool?
}

struct WireGroupMessages: Decodable, Sendable {
    var groupId: String
    var messages: [WireGroupMessage]
}

struct WireGroupSent: Decodable, Sendable {
    var groupId: String
    var id: String
}

/// The `group` event: `change` = `message` carries the new message; `delivery` a new count.
struct WireGroupEvent: Decodable, Sendable {
    var groupId: String
    var change: String
    var message: WireGroupMessage?
    var delivery: WireGroupDelivery?
}

// MARK: - Requests

extension CoreCalling {
    /// `history {contact, before?, limit?}`: a page of a link's history, oldest first.
    /// `chat` (v7, CONTROL §26): only one chat of the link, the person's (nil) or one of the contact's agents'.
    func chatHistory(contact: String, agent: String? = nil, before: Int64? = nil, limit: Int = 50) async throws
        -> WireHistoryPage
    {
        var args: [String: CoreValue] = ["contact": .string(contact), "limit": .int(Int64(limit)),
                                         "chat": .object(agent.map { ["agent": .string($0)] } ?? [:])]
        if let before { args["before"] = .int(before) }
        return try await call("history", args, as: WireHistoryPage.self)
    }

    /// `send {contact, text, wait_ms, reply_to?}`; `wait_ms: 0` answers at once, the status follows as events.
    /// In a chat with one of the contact's agents, the message is addressed to that agent (`to: agent`).
    func chatSend(contact: String, text: String, replyTo: String? = nil, toAgent: String? = nil) async throws -> WireSent {
        var args: [String: CoreValue] = ["contact": .string(contact), "text": .string(text), "wait_ms": 0]
        if let toAgent {
            args["to"] = "agent"
            args["to_agent"] = .string(toAgent)
        }
        if let replyTo { args["reply_to"] = .string(replyTo) }
        return try await call("send", args, as: WireSent.self)
    }

    /// `mark_read {contact, up_to_seq, seen: true}`: the opened chat shows these messages (sends read receipts).
    func chatMarkRead(contact: String, upToSeq: Int64) async throws {
        _ = try await call("mark_read", ["contact": .string(contact), "up_to_seq": .int(upToSeq), "seen": true])
    }

    /// `typing {contact, on}`.
    func chatTyping(contact: String, on: Bool) async throws {
        _ = try await call("typing", ["contact": .string(contact), "on": .bool(on)])
    }

    /// `react {contact, id, emoji?}`: `nil` takes the owner's reaction back.
    func chatReact(contact: String, id: String, emoji: String?) async throws -> WireReactions {
        try await call("react", ["contact": .string(contact), "id": .string(id), "emoji": emoji.map { .string($0) } ?? .null],
                       as: WireReactions.self)
    }

    /// `message_edit {contact | group, id, text}`.
    func chatEdit(_ target: ChatTarget, id: String, text: String) async throws -> WireMessageChange {
        var args = target.args
        args["id"] = .string(id)
        args["text"] = .string(text)
        return try await call("message_edit", args, as: WireMessageChange.self)
    }

    /// `message_delete {contact | group, id, everyone}`.
    func chatDelete(_ target: ChatTarget, id: String, everyone: Bool) async throws -> WireMessageChange {
        var args = target.args
        args["id"] = .string(id)
        if everyone { args["everyone"] = true }
        return try await call("message_delete", args, as: WireMessageChange.self)
    }

    /// `forward {contact | group, id, to_contact | to_group}`.
    func chatForward(from: ChatTarget, id: String, to: ChatTarget) async throws -> WireForwarded {
        var args = from.args
        args["id"] = .string(id)
        switch to {
        case .contact(let c): args["to_contact"] = .string(c)
        case .group(let g): args["to_group"] = .string(g)
        }
        return try await call("forward", args, as: WireForwarded.self)
    }

    /// `contacts`: for the header's presence and the contact card.
    func chatContacts() async throws -> WireContacts {
        try await call("contacts", [:], as: WireContacts.self)
    }

    /// `group_list`: the groups, for "groups in common" and a group's members.
    func chatGroups() async throws -> WireGroups {
        try await call("group_list", [:], as: WireGroups.self)
    }

    /// `group_messages {group, limit?}`: the latest messages, oldest first.
    func chatGroupMessages(group: String, limit: Int = 200) async throws -> WireGroupMessages {
        try await call("group_messages", ["group": .string(group), "limit": .int(Int64(limit))], as: WireGroupMessages.self)
    }

    /// `group_send {group, text, reply_to?}`.
    func chatGroupSend(group: String, text: String, replyTo: String? = nil) async throws -> WireGroupSent {
        var args: [String: CoreValue] = ["group": .string(group), "text": .string(text)]
        if let replyTo { args["reply_to"] = .string(replyTo) }
        return try await call("group_send", args, as: WireGroupSent.self)
    }

    /// `group_read {group, id}`: the newest message shown.
    /// `restore_answer` (CONTROL §12): allow resends the history now; decline drops the request.
    func chatRestoreAnswer(contact: String, allow: Bool) async throws {
        _ = try await call("restore_answer", ["contact": .string(contact), "allow": .bool(allow)])
    }

    func chatGroupRead(group: String, id: String) async throws {
        _ = try await call("group_read", ["group": .string(group), "id": .string(id)])
    }
}

/// A chat a message can be forwarded to.
struct ForwardTarget: Identifiable, Hashable, Sendable {
    var target: ChatTarget
    var name: String
    var id: ChatTarget { target }
    var isGroup: Bool { if case .group = target { true } else { false } }
}

/// Which chat a message action addresses: exactly one of `contact` and `group` on the wire.
enum ChatTarget: Hashable, Sendable {
    case contact(String)
    case group(String)

    var args: [String: CoreValue] {
        switch self {
        case .contact(let c): ["contact": .string(c)]
        case .group(let g): ["group": .string(g)]
        }
    }
}

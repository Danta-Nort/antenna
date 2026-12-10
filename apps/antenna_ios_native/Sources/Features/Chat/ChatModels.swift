// SPDX-License-Identifier: AGPL-3.0-only
// What the conversation screen draws: the conversation it is opened on, its messages as the screen needs them (made
// from `HistoryItem` and `GroupMessageView`), and the rows of the list (the contact card, date lines, service lines,
// messages grouped by sender, the typing bubble, a live stream).

import Foundation
import SwiftUI

/// The chat a `ConversationView` shows, as the chat list opens it.
enum Conversation: Hashable, Sendable {
    /// A contact: its link ID (hex), the name to show (the owner's label, else the contact's own name), its picture.
    case contact(id: String, name: String, picture: Picture)
    /// A group: its ID (hex), name and picture.
    case group(id: String, name: String, picture: Picture)

    var id: String {
        switch self {
        case .contact(let id, _, _), .group(let id, _, _): id
        }
    }

    var name: String {
        switch self {
        case .contact(_, let n, _), .group(_, let n, _): n
        }
    }

    var picture: Picture {
        switch self {
        case .contact(_, _, let p), .group(_, _, let p): p
        }
    }

    var isGroup: Bool { if case .group = self { true } else { false } }

    var target: ChatTarget {
        switch self {
        case .contact(let id, _, _): .contact(id)
        case .group(let id, _, _): .group(id)
        }
    }
}

/// Where an outgoing message is: the marks only move forward (CONTROL §44: clock, one check, two checks, coloured).
enum Delivery: Int, Comparable, Sendable {
    case sending, queued, waiting, inMailbox, delivered, read, failed

    init(wire: String) {
        switch wire {
        case "queued": self = .queued
        case "waiting": self = .waiting
        case "in_mailbox": self = .inMailbox
        case "delivered", "no_agent": self = .delivered
        case "read": self = .read
        case "failed": self = .failed
        default: self = .delivered
        }
    }

    static func < (a: Delivery, b: Delivery) -> Bool { a.rawValue < b.rawValue }

    /// VoiceOver words for the mark.
    var label: String {
        switch self {
        case .sending: tr("deliverySending")
        case .queued: tr("deliveryQueued")
        case .waiting: tr("deliveryWaiting")
        case .inMailbox: tr("deliveryInMailbox")
        case .delivered: tr("deliveryDelivered")
        case .read: tr("deliveryRead")
        case .failed: tr("bubbleRejectedByContact")
        }
    }
}

struct Reaction: Hashable, Sendable {
    var emoji: String
    var count: Int
    var mine: Bool
}

struct GroupCounts: Hashable, Sendable {
    var to: UInt32
    var of: UInt32
    var read: UInt32
}

struct ReplyQuote: Hashable, Sendable {
    var id: String
    var snippet: String
    var own: Bool
    var found: Bool
    var author: String?
}

/// A file message's metadata, enough to reserve its size before anything loads.
struct FileMeta: Hashable, Sendable {
    enum Kind: Sendable { case photo, video, voice, file }
    var id: String?
    var name: String
    var size: UInt64
    var mime: String
    var width: Int?
    var height: Int?
    var durationMs: UInt64?

    var kind: Kind {
        if mime.hasPrefix("image/") { return .photo }
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .voice }
        return .file
    }
}

struct ChatMessage: Identifiable, Hashable, Sendable {
    var id: String
    /// The history's `seq` (pagination and read marks); groups count their own order.
    var seq: Int64
    var outgoing: Bool
    /// `text`, `file`, `receipt`, `wake`, `event` (a group's system line), …
    var kind: String
    var text: String
    var at: Date
    var delivery: Delivery
    var readAt: Date?
    var viaAgent: String?
    var reactions: [Reaction] = []
    var reply: ReplyQuote?
    var forwarded = false
    var editedAt: Date?
    var deleted = false
    /// In a group: who wrote it (member ID) and the name to show above the bubble.
    var authorID: String?
    var authorName: String?
    /// In a group: the author's link here, when the author is a contact (for their picture).
    var authorLink: String?
    var file: FileMeta?
    /// The photos after this one that are its album (`MediaAlbums.fold`), in order.
    var album: [ChatMessage] = []
    /// The conversation this message was read or sent in (`ConversationModel` stamps it as it takes the message in);
    /// a screen never draws a message stamped with another conversation (ConversationGuard).
    var conversationID: String?
    /// Who an outgoing message was for (v6): `agent` with `toAgent`, else the person.
    var to: String?
    var toAgent: String?

    /// The counterpart on the contact's side this message belongs to (Flutter threads.dart `threadOf`): an incoming
    /// message its author (`viaAgent`, or the person), an outgoing one its addressee (`toAgent` when `to` is `agent`,
    /// else the person). nil: the person.
    var counterpart: String? {
        if outgoing { return to == "agent" ? toAgent : nil }
        return kind == "text" || kind == "file" ? viaAgent : nil
    }
    /// The text right after an album that is its caption (`MediaAlbums.fold`): drawn under it at least as wide.
    var albumCaption = false
    var receipt: WireReceipt?
    var wake: WireWake?
    /// A group's own message: how many members have it / read it.
    var groupDelivered: GroupCounts?
    /// The contact's message was not read yet when the history was read (`HistoryItem.unread`): the "New messages"
    /// line stands above the first one.
    var unread = false

    var isText: Bool { kind == "text" }
    var isMedia: Bool { kind == "file" && !deleted }
    var isService: Bool { kind == "event" || kind == "receipt" || kind == "wake" || kind == "request" }

    /// Whether the phone's chat shows this row at all (the Flutter app's rule, D-165): a receipt only when it is the
    /// contact's and every part of it has words (the owner's own acts and a file's fate are not items); kinds this
    /// screen does not know are left out rather than shown as protocol text.
    var shownOnPhone: Bool {
        switch kind {
        case "text", "file", "event", "wake", "request": return true
        case "receipt":
            guard let r = receipt, !outgoing else { return false }
            return Self.receiptActions.contains(r.action) && Self.receiptDecisions.contains(r.decision)
        default: return false
        }
    }

    static let receiptActions: Set<String> = ["read_inbox", "inbox", "read_messages", "send_message", "send", "history",
                                              "share_file", "request_file", "check:read", "check:write", "check:exec",
                                              "deliver"]
    static let receiptDecisions: Set<String> = ["allowed", "approved", "approval_required", "denied", "rate_limited",
                                                "withdrawn", "no_such_agent"]

    /// A service row in words (receipts and wakes as the Flutter app says them; a group's line was made from its
    /// event when the message was read).
    /// `answersSOS`: an "I'm OK" that answers an SOS of this chat (`wake.ref`): on an SOS the ring offers "Got it", so
    /// the line says the signal was seen, not that the person is fine (wake_line.dart `answersSos`).
    func serviceText(contact: String, answersSOS: Bool = false) -> String {
        switch kind {
        case "receipt":
            guard let r = receipt else { return "" }
            let who = r.actor == "owner" ? contact : r.actor
            return "\(who) · \(Self.actionWords(r.action)): \(Self.decisionWords(r.decision))"
        case "wake":
            guard let w = wake else { return "" }
            let line: String
            switch w.kind {
            case "ok" where answersSOS:
                line = outgoing ? tr("wakeLineSeenOut") : tr("wakeLineSeenIn", ["name": contact])
            case "ok": line = outgoing ? tr("wakeLineOkOut") : tr("wakeLineOkIn", ["name": contact])
            case "sos": line = outgoing ? tr("wakeLineSosOut") : tr("wakeLineSosIn", ["name": contact])
            default: line = outgoing ? tr("wakeLineOut") : tr("wakeLineIn", ["name": contact])
            }
            return !outgoing && w.kind != "ok" && w.rang == false ? "\(line) · \(tr("wakeLineQuiet"))" : line
        case "request": return tr("notifyFileRequest")
        default: return deleted ? tr("msgDeleted") : text
        }
    }

    static func actionWords(_ a: String) -> String {
        switch a {
        case "read_inbox", "inbox", "read_messages": tr("receiptReadMessages")
        case "send_message", "send": tr("receiptSentMessage")
        case "history": tr("receiptReadHistory")
        case "share_file": tr("receiptSentFile")
        case "request_file": tr("receiptRequestedFile")
        case "check:read": tr("receiptCheckRead")
        case "check:write": tr("receiptCheckWrite")
        case "check:exec": tr("receiptCheckExec")
        case "deliver": tr("receiptDeliver")
        default: a
        }
    }

    static func decisionWords(_ d: String) -> String {
        switch d {
        case "allowed": tr("receiptAllowed")
        case "approved": tr("receiptApproved")
        case "approval_required": tr("receiptApprovalRequired")
        case "denied": tr("receiptDenied")
        case "rate_limited": tr("receiptRateLimited")
        case "withdrawn": tr("receiptWithdrawn")
        case "no_such_agent": tr("receiptNoSuchAgent")
        default: d
        }
    }
}

extension ChatMessage {
    init(_ w: WireHistoryItem) {
        let out = w.direction == "out"
        self.init(id: w.id, seq: w.seq, outgoing: out, kind: w.kind, text: w.text,
                  at: Date(timeIntervalSince1970: Double(w.ts) / 1000),
                  delivery: out ? (w.readMs != nil ? .read : Delivery(wire: w.status)) : .delivered,
                  readAt: w.readMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                  viaAgent: w.viaAgent)
        to = w.to
        toAgent = w.toAgent
        reactions = Self.reactions(w.reactions ?? [])
        reply = w.reply.map { ReplyQuote(id: $0.id, snippet: $0.snippet, own: $0.own ?? false, found: $0.found ?? false,
                                         author: $0.contact) }
        forwarded = w.forwarded ?? false
        editedAt = w.editedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        deleted = w.deleted ?? false
        if w.kind == "file" { file = Self.parseFileLine(w.text) }
        receipt = w.receipt
        wake = w.wake
        unread = !out && (w.unread ?? false)
    }

    /// As the screen shows it with the owner's read receipts off (mutual, as Signal's): nobody's read marks, so a read
    /// message shows as delivered.
    func withoutReadMarks() -> ChatMessage {
        guard outgoing, delivery == .read || (groupDelivered?.read ?? 0) > 0 else { return self }
        var m = self
        if m.delivery == .read { m.delivery = .delivered }
        m.groupDelivered?.read = 0
        return m
    }

    init(group w: WireGroupMessage, seq: Int64, members: [String: String]) {
        self.init(id: w.id, seq: seq, outgoing: w.own, kind: w.kind, text: w.text ?? "",
                  at: Date(timeIntervalSince1970: Double(w.ts) / 1000), delivery: .delivered, readAt: nil,
                  viaAgent: nil)
        authorID = w.author
        authorName = w.contact ?? members[w.author] ?? String(w.author.prefix(6))
        authorLink = w.linkId
        reply = w.reply.map { ReplyQuote(id: $0.id, snippet: $0.snippet, own: $0.own ?? false, found: $0.found ?? false,
                                         author: $0.contact) }
        forwarded = w.forwarded ?? false
        editedAt = w.editedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        deleted = w.deleted ?? false
        if let d = w.delivery {
            groupDelivered = GroupCounts(to: d.deliveredTo, of: d.recipients, read: d.readBy ?? 0)
            delivery = (d.readBy ?? 0) > 0 && d.readBy == d.recipients ? .read
                : d.deliveredTo > 0 ? .delivered : .inMailbox
        }
        if let f = w.file {
            file = FileMeta(id: f.id, name: w.fileName ?? "", size: f.size, mime: f.senderMime,
                            width: f.width.map(Int.init), height: f.height.map(Int.init), durationMs: f.durationMs)
        }
        if let e = w.event {
            text = Self.groupLine(e)
        }
    }

    /// One person's reaction each; shown as pills of `emoji · count`, the owner's own marked.
    static func reactions(_ list: [WireReaction]) -> [Reaction] {
        var order: [String] = []
        var map: [String: Reaction] = [:]
        for r in list {
            if map[r.emoji] == nil { order.append(r.emoji); map[r.emoji] = Reaction(emoji: r.emoji, count: 0, mine: false) }
            map[r.emoji]!.count += 1
            if r.mine == true { map[r.emoji]!.mine = true }
        }
        return order.compactMap { map[$0] }
    }

    /// The history line of a file (CONTROL §14): `file: <name> (<size> bytes, <mime>, blake3 <16 hex>)`.
    static func parseFileLine(_ line: String) -> FileMeta {
        var body = line
        if body.hasPrefix("file: ") { body.removeFirst(6) }
        guard let open = body.lastIndex(of: "("), body.hasSuffix(")") else {
            return FileMeta(name: body, size: 0, mime: "application/octet-stream")
        }
        let name = String(body[..<open]).trimmingCharacters(in: .whitespaces)
        let inside = body[body.index(after: open)..<body.index(before: body.endIndex)]
        let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let size = parts.first.flatMap { UInt64($0.split(separator: " ").first ?? "") } ?? 0
        let mime = parts.count > 1 ? parts[1] : "application/octet-stream"
        return FileMeta(name: name, size: size, mime: mime)
    }

    /// A group's system line in the Flutter app's words (`groupLine*` keys); `by` is who did it.
    static func groupLine(_ e: WireGroupLine) -> String {
        let name = e.contact ?? String(e.member.prefix(6))
        let by = e.byContact ?? (e.by.map { String($0.prefix(6)) } ?? "")
        let you = e.you, byYou = e.byYou ?? false
        switch e.change {
        case "created": return you ? tr("groupLineCreatedYou") : tr("groupLineCreated", ["name": name])
        case "added":
            if you { return tr("groupLineAddedYou", ["by": by]) }
            return byYou ? tr("groupLineAddedByYou", ["name": name]) : tr("groupLineAdded", ["by": by, "name": name])
        case "joined": return you ? tr("groupLineJoinedYou") : tr("groupLineAdded", ["by": by, "name": name])
        case "removed":
            if you { return tr("groupLineRemovedYou", ["by": by]) }
            return byYou ? tr("groupLineRemovedByYou", ["name": name]) : tr("groupLineRemoved", ["by": by, "name": name])
        case "left": return you ? tr("groupLineLeftYou") : tr("groupLineLeft", ["name": name])
        case "renamed":
            return you ? tr("groupLineRenamedYou", ["title": e.name ?? ""])
                : tr("groupLineRenamed", ["name": name, "title": e.name ?? ""])
        case "photo": return you ? tr("groupLinePhotoYou") : tr("groupLinePhoto", ["name": name])
        case "photo_removed": return you ? tr("groupLinePhotoRemovedYou") : tr("groupLinePhotoRemoved", ["name": name])
        default: return name
        }
    }
}

// MARK: - Live things that are not in the history yet

/// A contact's live text (D-232) while it is written.
struct LiveStream: Hashable, Sendable {
    var id: String
    var outgoing: Bool
    var text: String
    var activity: String?
    var viaAgent: String?
    var interrupted: String?
    /// `final` came; the row waits for the `message` with this ID, then the message takes the row's place.
    var finalMessageID: String?
}

// MARK: - Rows

/// Where a message sits in its group of consecutive messages from one sender: the tail is on the last one.
struct GroupPosition: Hashable, Sendable {
    var first: Bool
    var last: Bool
}

enum ChatRowKind: Hashable, Sendable {
    case card
    case date(Date)
    case message(ChatMessage, GroupPosition, showAuthor: Bool)
    case service(ChatMessage)
    case typing
    case stream(LiveStream)
    case newMessages
}

struct ChatRow: Identifiable, Hashable, Sendable {
    let id: String
    let kind: ChatRowKind
}

enum ChatRows {
    /// Messages within this many seconds of each other from one sender form one group (iMessage's rule of thumb).
    static let groupGap: TimeInterval = 180

    /// The rows of the list from the messages, oldest first. `adopted` maps a message ID to the row ID it inherits
    /// (the typing bubble's or a live stream's), so the final message takes that row's place without a jump.
    static func build(messages: [ChatMessage], atStart: Bool, isGroup: Bool, typing: Bool, streams: [LiveStream],
                      adopted: [String: String], newLineBefore: String?, typingID: String = "typing") -> [ChatRow] {
        var rows: [ChatRow] = []
        rows.reserveCapacity(messages.count + 16)
        if atStart { rows.append(ChatRow(id: "card", kind: .card)) }
        let cal = Calendar.current
        let list = messages.filter(\.shownOnPhone)
        for (i, m) in list.enumerated() {
            let prev = i > 0 ? list[i - 1] : nil
            let next = i + 1 < list.count ? list[i + 1] : nil
            if prev == nil || !cal.isDate(prev!.at, inSameDayAs: m.at) {
                rows.append(ChatRow(id: "date-\(m.id)", kind: .date(m.at)))
            }
            if m.id == newLineBefore { rows.append(ChatRow(id: "new-line", kind: .newMessages)) }
            let rowID = adopted[m.id] ?? m.id
            if m.isService {
                rows.append(ChatRow(id: rowID, kind: .service(m)))
                continue
            }
            let first = prev == nil || !sameGroup(prev!, m, cal)
            let last = next == nil || !sameGroup(m, next!, cal) || next!.id == newLineBefore
            rows.append(ChatRow(id: rowID, kind: .message(m, GroupPosition(first: first, last: last),
                                                          showAuthor: isGroup && !m.outgoing && first)))
        }
        for s in streams { rows.append(ChatRow(id: "stream-\(s.id)", kind: .stream(s))) }
        if typing { rows.append(ChatRow(id: typingID, kind: .typing)) }
        return unique(rows)
    }

    /// Every row ID once: a lazy list with two rows of one ID stops the app (owner, build 264470000: the Support chat
    /// crashed while its replies came one after another, each taking the typing bubble's row). A repeat keeps its
    /// place under an ID of its own, and the repeat is logged.
    static func unique(_ rows: [ChatRow]) -> [ChatRow] {
        var seen = Set<String>()
        seen.reserveCapacity(rows.count)
        return rows.enumerated().map { i, r in
            if seen.insert(r.id).inserted { return r }
            NSLog("antenna chat rows: a repeated row ID %@ kept apart", r.id)
            let id = "\(r.id)#\(i)"
            seen.insert(id)
            return ChatRow(id: id, kind: r.kind)
        }
    }

    static func sameGroup(_ a: ChatMessage, _ b: ChatMessage, _ cal: Calendar) -> Bool {
        a.outgoing == b.outgoing && a.authorID == b.authorID && !a.isService && !b.isService
            && b.at.timeIntervalSince(a.at) < groupGap && cal.isDate(a.at, inSameDayAs: b.at)
    }
}

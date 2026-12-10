// SPDX-License-Identifier: AGPL-3.0-only
// The state of one open conversation over the core: the messages (from `history` or `group_messages`, then the
// subscription), what is live (typing, a live text), the header's presence and the contact card's facts, and every
// action (send, reply, edit, delete, react, forward, read marks, typing). The list's rows are rebuilt only when
// something changes, never per frame.
//
// First frame: a conversation the app has already read (or that the shell prefetched with
// `ConversationModel.prefetch` when a notification was tapped) starts from `ChatHistoryCache` synchronously, so the
// opened chat shows its messages in the first frame; the core's `history` then refreshes it.

import Foundation
import Observation
import SwiftUI

/// How a row comes into the list: the motion is chosen at insertion time.
enum RowAppearance: Hashable {
    /// Already there when the chat opened, or an older page: no motion.
    case still
    /// The owner sent it: it inflates from the Send button.
    case sent
    /// It arrived: it inflates from its side.
    case received
    /// It takes the place of the typing bubble or a live text: no second inflate.
    case settled
}

/// The invariant of every chat screen (owner, build 264470000: a chat titled Amiga drew the Support chat's messages):
/// the screen's conversation, its model's and its media's are one, and no message of another conversation is drawn or
/// sent. A breach is logged (`antenna chat guard:`) and counted for the tests; the screen then shows nothing of it.
@MainActor
enum ConversationGuard {
    static private(set) var breaches = 0

    static func report(_ what: String) {
        breaches += 1
        NSLog("antenna chat guard: %@", what)
    }
}

/// The last pages each conversation showed, so reopening it (or opening it from a notification after a prefetch)
/// draws its messages in the first frame.
@MainActor
enum ChatHistoryCache {
    struct Entry {
        var messages: [ChatMessage]
        var nextBefore: Int64?
    }
    static var entries: [String: Entry] = [:]
}

@MainActor
@Observable
final class ConversationModel {
    let conversation: Conversation

    private(set) var rows: [ChatRow] = []
    private(set) var messages: [ChatMessage] = []
    /// The history was read at least once (from the cache or the core).
    private(set) var loaded = false
    private(set) var loadingOlder = false
    /// The contact is writing now (D-231).
    private(set) var typing = false
    private(set) var streams: [LiveStream] = []
    private(set) var online: Bool?
    private(set) var verified: Bool?
    private(set) var username: String?
    private(set) var groupsInCommon: [String]?
    private(set) var memberCount: Int?
    /// The contact as `contacts` reports it: the security facts and the closeness.
    private(set) var contact: WireContactInfo?
    /// The owner's one Read receipts switch (mutual): off, nobody's read marks show. Nil while not known.
    private(set) var readReceipts: Bool?
    /// The "New messages" line stands above this message: the first that was unread when the chat opened. Taken once,
    /// so marking them read while the chat is open neither moves nor removes it; the owner's own message ends it.
    private(set) var newLineBefore: String?
    @ObservationIgnored private var newLineTaken = false
    private(set) var unblocking = false
    private(set) var answeringRestore = false
    /// A refusal to show once (an arb key).
    var notice: String?
    /// The composer's mode.
    var replyingTo: ChatMessage?
    var editing: ChatMessage?

    /// How each row came in (read by the row's transition when it is inserted).
    @ObservationIgnored private(set) var appearances: [String: RowAppearance] = [:]
    /// Called inside the insertion's animation, so the list can make room in the same motion.
    @ObservationIgnored var onAppended: ((_ outgoing: Bool, _ newMessage: Bool) -> Void)?

    @ObservationIgnored private var core: (any CoreCalling)?
    @ObservationIgnored private var nextBefore: Int64?
    /// Messages kept in memory but not drawn yet: the list draws the newest `window` and grows upwards as the person
    /// scrolls, so opening a long chat lays out only what is on screen.
    @ObservationIgnored private var windowStart = 0
    @ObservationIgnored private var adopted: [String: String] = [:]
    @ObservationIgnored private var members: [String: String] = [:]
    @ObservationIgnored private var arrivals: [ChatMessage] = []
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var typingSentAt: Date?
    @ObservationIgnored private var typingOn = false
    @ObservationIgnored private var lastReadSeq: Int64 = -1
    @ObservationIgnored private var started = false
    @ObservationIgnored var reduceMotion = false

    static let pageSize = 50
    static let window = 40

    /// The contact's agent this chat is with (`Chat.agent`); nil: the person chat, or a group.
    let agent: String?

    /// The typing row of this writing session (a new one each time the contact starts writing).
    private var typingSeq = 0
    private var typingRowID: String { "typing-\(typingSeq)" }

    /// This chat among all of the app's: the link (or group), and the agent for an agent's chat (`Chat.id`).
    var key: String { agent.map { "\(conversation.id)/\($0)" } ?? conversation.id }

    init(conversation: Conversation, agent: String? = nil) {
        self.conversation = conversation
        self.agent = agent
        let key = agent.map { "\(conversation.id)/\($0)" } ?? conversation.id
        if let hit = ChatHistoryCache.entries[key] {
            messages = hit.messages.filter { $0.conversationID == key }
            nextBefore = hit.nextBefore
            windowStart = max(0, messages.count - Self.window)
            loaded = true
            rebuild()
        }
    }

    /// Reads the history into the cache before the screen opens (a notification tap): the core answers `history`
    /// from its local database, so this takes milliseconds; the shell awaits it with a short bound, then pushes.
    static func prefetch(core: any CoreCalling, conversation: Conversation) async {
        let model = ConversationModel(conversation: conversation)
        model.core = core
        await model.loadFirstPage()
    }

    // MARK: Start

    func start(core: any CoreCalling) async {
        guard !started else { return }
        started = true
        self.core = core
        await loadFirstPage()
        await loadFacts()
        markRead()
    }

    /// The subscription: runs while the screen is open (`.task`).
    func listen(core: any CoreCalling) async {
        for await line in core.events() {
            handle(line)
        }
    }

    private func loadFirstPage() async {
        guard let core else { return }
        do {
            let fresh: [ChatMessage]
            switch conversation {
            case .contact(let id, _, _):
                let page = try await core.chatHistory(contact: id, agent: agent, limit: Self.pageSize)
                fresh = page.messages.map { stamped(named(ChatMessage($0)), link: id) }
                if !newLineTaken {
                    newLineTaken = true
                    newLineBefore = fresh.first(where: { $0.unread && $0.shownOnPhone })?.id
                }
                // A page shorter than asked is the start of the history, whatever the cursor says: the contact
                // card shows right above the first message.
                nextBefore = page.messages.count < Self.pageSize ? nil : page.nextBefore
            case .group(let id, _, _):
                if members.isEmpty { await loadGroupMembers() }
                let reply = try await core.chatGroupMessages(group: id)
                fresh = reply.messages.enumerated().map {
                    groupStamped(ChatMessage(group: $1, seq: Int64($0), members: members), group: id)
                }
                nextBefore = nil
            }
            merge(fresh)
        } catch {
            loaded = true
            rebuild()
        }
    }

    /// The first page replaces what the cache had (the core is the truth), keeping rows that are only local.
    private func merge(_ fresh: [ChatMessage]) {
        // Rows the core's page does not have yet: messages still sending, and events that came before the page.
        let known = Set(fresh.map(\.id))
        let local = messages.filter { !known.contains($0.id) && ($0.delivery == .sending || ($0.seq > (fresh.last?.seq ?? 0))) }
        let wasEmpty = messages.isEmpty
        messages = fresh + local
        if wasEmpty || !loaded { windowStart = max(0, messages.count - Self.window) }
        windowStart = min(windowStart, max(0, messages.count - Self.window))
        loaded = true
        saveCache()
        rebuild()
    }

    private func saveCache() {
        ChatHistoryCache.entries[key] = .init(messages: messages.filter { $0.delivery != .sending },
                                                          nextBefore: nextBefore)
    }

    private func loadFacts() async {
        guard let core else { return }
        switch conversation {
        case .contact(let id, _, _):
            if let list = try? await core.chatContacts(), let me = list.contacts.first(where: { $0.linkId == id }) {
                online = me.presence == "online" ? true : (me.presence == "offline" ? false : nil)
                verified = me.verified
                username = me.username
                contact = me
            }
            if let groups = try? await core.chatGroups() {
                groupsInCommon = groups.groups
                    .filter { $0.status == "member" && $0.members.contains(where: { $0.linkId == id }) }
                    .map(\.name)
            }
        case .group:
            if members.isEmpty { await loadGroupMembers() }
        }
        // An older core has no switch: marks show as they come.
        if let r = try? await core.readReceipts(), r.enabled != readReceipts {
            readReceipts = r.enabled
            rebuild()
        }
    }

    private func loadGroupMembers() async {
        guard let core, case .group(let id, _, _) = conversation,
              let groups = try? await core.chatGroups(), let g = groups.groups.first(where: { $0.groupId == id })
        else { return }
        for m in g.members { members[m.memberId] = m.you ? tr("approvalsYou") : (m.contact ?? String(m.memberId.prefix(6))) }
        memberCount = g.members.count
    }

    // MARK: Older pages

    /// The person reached the top: first draw more of what is in memory, then read the older page.
    func loadOlder() async {
        guard !loadingOlder else { return }
        if windowStart > 0 {
            loadingOlder = true
            windowStart = max(0, windowStart - Self.window)
            quietly { rebuild() }
            loadingOlder = false
            return
        }
        guard let core, case .contact(let id, _, _) = conversation, let before = nextBefore else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        guard let page = try? await core.chatHistory(contact: id, agent: agent, before: before, limit: Self.pageSize)
        else { return }
        let known = Set(messages.map(\.id))
        let older = page.messages.map { stamped(named(ChatMessage($0)), link: id) }.filter { !known.contains($0.id) }
        // A page that adds nothing (or repeats the cursor) is the start of the history.
        nextBefore = older.isEmpty || page.nextBefore == before || page.messages.count < Self.pageSize ? nil
            : page.nextBefore
        messages.insert(contentsOf: older, at: 0)
        quietly { rebuild() }
        saveCache()
    }

    var canLoadOlder: Bool { windowStart > 0 || nextBefore != nil }

    /// The header's security word: only for a person, from the core's facts.
    var secure: SecureState? { contact.map(SecureState.init) }

    /// The owner blocked the contact (CONTROL §42): the composer gives way to the blocked line.
    var blocked: Bool { contact?.closeness == "blocked" }

    /// The contact's device asks to restore the history it lost: the card under the header.
    var restoreRequest: WireRestoreRequest? { contact?.restore }

    /// Allow or decline the restore (the core resends nothing until the owner allows).
    func answerRestore(allow: Bool) async {
        guard let core, case .contact(let id, _, _) = conversation, !answeringRestore else { return }
        answeringRestore = true
        defer { answeringRestore = false }
        do {
            try await core.chatRestoreAnswer(contact: id, allow: allow)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { contact?.restore = nil }
        } catch {
            notice = "msgFailed"
        }
    }

    /// Unblock: the contact becomes Normal with one tap (closeness is the owner's own setting, no password).
    func unblock() async {
        guard let core, case .contact(let id, _, _) = conversation, !unblocking else { return }
        unblocking = true
        defer { unblocking = false }
        do {
            _ = try await core.closenessSet(id, level: .normal)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { contact?.closeness = "normal" }
        } catch {
            notice = "msgFailed"
        }
    }

    /// A 1:1 quote of the contact's message carries no author (`ReplyView.contact` is for groups): it is this
    /// conversation's contact.
    private func named(_ m: ChatMessage) -> ChatMessage {
        guard var q = m.reply, !q.own, q.author == nil else { return m }
        var out = m
        q.author = conversation.name
        out.reply = q
        return out
    }

    // MARK: Rows

    /// [m] with the chat it really belongs to, from where it came (the link or group of its page or event) and its
    /// own addressing (`counterpart`), never from the chat that is open: a message routed here by mistake keeps its
    /// own chat and the invariant in `rebuild` drops it.
    private func stamped(_ m: ChatMessage, link: String) -> ChatMessage {
        var m = m
        m.conversationID = m.counterpart.map { "\(link)/\($0)" } ?? link
        return m
    }

    /// A group's message belongs to the group it came from.
    private func groupStamped(_ m: ChatMessage, group: String) -> ChatMessage {
        var m = m
        m.conversationID = group
        return m
    }

    /// A message the owner writes here belongs here.
    private func own(_ m: ChatMessage) -> ChatMessage {
        guard m.conversationID == nil else { return m }
        var m = m
        m.conversationID = key
        return m
    }

    private func rebuild() {
        // The invariant: nothing of another conversation is drawn (or kept in the cache), whatever put it here
        if messages.contains(where: { $0.conversationID != key }) {
            let foreign = messages.filter { $0.conversationID != key }
            ConversationGuard.report("\(foreign.count) message(s) of another chat dropped from \(key.prefix(8))")
            messages.removeAll { $0.conversationID != key }
            windowStart = min(windowStart, max(0, messages.count - Self.window))
        }
        var shown = Array(messages[min(windowStart, messages.count)...])
        if readReceipts == false { shown = shown.map { $0.withoutReadMarks() } }
        rows = ChatRows.build(messages: MediaAlbums.fold(shown) { $0.album = $1 }, atStart: windowStart == 0 && nextBefore == nil && loaded,
                              isGroup: conversation.isGroup, typing: typing, streams: streams, adopted: adopted,
                              newLineBefore: newLineBefore, typingID: typingRowID)
    }

    private func quietly(_ body: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, body)
    }

    func appearance(of rowID: String) -> RowAppearance { appearances[rowID] ?? .still }

    private var insertAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.34, dampingFraction: 0.74)
    }

    /// Appends one message with its motion; the list makes room in the same animation.
    private func append(_ m: ChatMessage, as how: RowAppearance) {
        let m = own(m)
        appearances[adopted[m.id] ?? m.id] = how
        withAnimation(insertAnimation) {
            messages.append(m)
            rebuild()
            onAppended?(m.outgoing, true)
        }
        saveCache()
    }

    // MARK: Sending

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let editing {
            self.editing = nil
            applyEdit(id: editing.id, text: text, at: .now)
            Task { await edit(editing, text: text) }
            return
        }
        let reply = replyingTo
        replyingTo = nil
        newLineBefore = nil
        let localID = "local-\(UUID().uuidString)"
        var m = ChatMessage(id: localID, seq: (messages.last?.seq ?? 0) + 1, outgoing: true, kind: "text", text: text,
                            at: .now, delivery: .sending, readAt: nil, viaAgent: nil)
        if let reply {
            m.reply = ReplyQuote(id: reply.id, snippet: String(reply.text.prefix(120)), own: reply.outgoing, found: true,
                                 author: reply.outgoing ? nil : (reply.authorName ?? conversation.name))
        }
        append(m, as: .sent)
        setTyping(false)
        Task { await deliver(localID: localID, text: text, replyTo: reply?.id) }
    }

    private func deliver(localID: String, text: String, replyTo: String?) async {
        guard let core else { return }
        do {
            let realID: String
            let status: Delivery
            switch conversation {
            case .contact(let id, _, _):
                let sent = try await core.chatSend(contact: id, text: text, replyTo: replyTo, toAgent: agent)
                realID = sent.id
                status = Delivery(wire: sent.status)
                // The person wrote to Support: the app's crash and hang reports since the last time follow
                if agent == nil, let report = CrashReports.shared.messageForSupport(),
                   await SupportContact.linkID(core: core) == id {
                    if (try? await core.chatSend(contact: id, text: report)) != nil { CrashReports.shared.markSent() }
                }
            case .group(let id, _, _):
                let sent = try await core.chatGroupSend(group: id, text: text, replyTo: replyTo)
                realID = sent.id
                status = .inMailbox
            }
            guard let i = messages.firstIndex(where: { $0.id == localID }) else { return }
            // The row keeps its identity: the real ID adopts the local row (no second insertion).
            if !messages.contains(where: { $0.id == realID }) {
                adopted[realID] = localID
                messages[i].id = realID
            }
            if messages[i].delivery < status || messages[i].delivery == .sending { messages[i].delivery = status }
            rebuild()
            saveCache()
        } catch let e as CoreError {
            if let i = messages.firstIndex(where: { $0.id == localID }) { messages[i].delivery = .failed }
            notice = e.code == "forbidden" ? "msgNeedsUpdate" : nil
            rebuild()
        } catch {
            if let i = messages.firstIndex(where: { $0.id == localID }) { messages[i].delivery = .failed }
            rebuild()
        }
    }

    /// Sends a failed message again as a new one, in its place.
    func retry(_ m: ChatMessage) {
        messages.removeAll { $0.id == m.id }
        rebuild()
        send(m.text)
    }

    /// The draft changed: tell the contact the owner is writing (at most one frame per 5 s, CONTROL §52).
    func draftChanged(_ text: String) {
        setTyping(!text.isEmpty)
    }

    private func setTyping(_ on: Bool) {
        guard let core, case .contact(let id, _, _) = conversation else { return }
        if on {
            if typingOn, let at = typingSentAt, Date.now.timeIntervalSince(at) < 5 { return }
        } else if !typingOn { return }
        typingOn = on
        typingSentAt = .now
        Task { try? await core.chatTyping(contact: id, on: on) }
    }

    // MARK: Actions

    func react(_ m: ChatMessage, emoji: String?) {
        guard let core, case .contact(let id, _, _) = conversation,
              let i = messages.firstIndex(where: { $0.id == m.id }) else { return }
        var list = messages[i].reactions
        if let old = list.firstIndex(where: \.mine) {
            list[old].count -= 1
            list[old].mine = false
            if list[old].count == 0 { list.remove(at: old) }
        }
        if let emoji, emoji != m.reactions.first(where: \.mine)?.emoji {
            if let j = list.firstIndex(where: { $0.emoji == emoji }) { list[j].count += 1; list[j].mine = true }
            else { list.append(Reaction(emoji: emoji, count: 1, mine: true)) }
        }
        withAnimation(insertAnimation) {
            messages[i].reactions = list
            rebuild()
        }
        let take = emoji == m.reactions.first(where: \.mine)?.emoji ? nil : emoji
        Task {
            do {
                let r = try await core.chatReact(contact: id, id: m.id, emoji: take)
                if r.id == m.id { setReactions(id: m.id, ChatMessage.reactions(r.reactions)) }
            } catch let e as CoreError {
                notice = e.code == "forbidden" ? "reactionNeedsUpdate" : "reactionFailed"
            } catch {}
        }
    }

    private func setReactions(id: String, _ list: [Reaction]) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(insertAnimation) {
            messages[i].reactions = list
            rebuild()
        }
    }

    private func edit(_ m: ChatMessage, text: String) async {
        guard let core else { return }
        do {
            let c = try await core.chatEdit(conversation.target, id: m.id, text: text)
            if c.id == m.id, let t = c.text {
                applyEdit(id: m.id, text: t, at: c.editedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? .now)
            }
        } catch let e as CoreError {
            applyEdit(id: m.id, text: m.text, at: m.editedAt)
            notice = e.code == "forbidden" ? "msgNotAllowed" : "msgFailed"
        } catch {}
    }

    private func applyEdit(id: String, text: String, at: Date?) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(insertAnimation) {
            messages[i].text = text
            messages[i].editedAt = at
            rebuild()
        }
        saveCache()
    }

    /// Asks the core to delete; the screen has already started the dissolve, and calls `applyDelete` for the gap.
    func delete(_ m: ChatMessage, everyone: Bool) async -> Bool {
        guard let core else { return false }
        if m.delivery == .sending || m.id.hasPrefix("local-") { return true }
        do {
            _ = try await core.chatDelete(conversation.target, id: m.id, everyone: everyone)
            return true
        } catch let e as CoreError {
            notice = e.code == "forbidden" ? "msgNotAllowed" : (e.code == "not_found" ? "msgNotFound" : "msgFailed")
            return false
        } catch { return false }
    }

    /// Removes the message from the list (for me) or leaves its tombstone line (for everyone); neighbours close the
    /// gap in the same spring.
    func applyDelete(id: String, everyone: Bool) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.86)) {
            if everyone && !messages[i].outgoing {
                messages[i].deleted = true
                messages[i].text = ""
                messages[i].reactions = []
            } else {
                messages.remove(at: i)
            }
            rebuild()
        }
        saveCache()
    }

    func forward(_ m: ChatMessage, to: ChatTarget) async -> Bool {
        guard let core else { return false }
        do {
            _ = try await core.chatForward(from: conversation.target, id: m.id, to: to)
            return true
        } catch let e as CoreError {
            notice = switch e.code {
            case "forbidden": "msgForwardNoFiles"
            case "not_ready": "msgForwardNotReady"
            default: "msgFailed"
            }
            return false
        } catch { return false }
    }

    func forwardTargets() async -> [ForwardTarget] {
        guard let core else { return [] }
        var out: [ForwardTarget] = []
        if let c = try? await core.chatContacts() {
            out += c.contacts.map { ForwardTarget(target: .contact($0.linkId), name: $0.label) }
        }
        if let g = try? await core.chatGroups() {
            out += g.groups.filter { $0.status == "member" }.map { ForwardTarget(target: .group($0.groupId), name: $0.name) }
        }
        return out
    }

    /// The opened chat shows these messages: read receipts (CONTROL §44, `seen: true`).
    func markRead() {
        guard let core else { return }
        switch conversation {
        case .contact(let id, _, _):
            guard let seq = messages.last(where: { !$0.outgoing })?.seq, seq > lastReadSeq else { return }
            lastReadSeq = seq
            Task { try? await core.chatMarkRead(contact: id, upToSeq: seq) }
        case .group(let id, _, _):
            guard let last = messages.last(where: { !$0.outgoing && !$0.id.hasPrefix("local-") }),
                  last.seq > lastReadSeq else { return }
            lastReadSeq = last.seq
            Task { try? await core.chatGroupRead(group: id, id: last.id) }
        }
    }

    // MARK: Events

    /// An event of this link: by its link ID only (a name can be one the contact chose; an event without a link ID is
    /// not taken).
    private func mine(link: String?, label: String?) -> Bool {
        guard case .contact(let id, _, _) = conversation, let link else { return false }
        return link == id
    }

    func handle(_ line: CoreEventLine) {
        switch line.kind {
        case "message":
            guard let e = try? line.decode(WireMessageEvent.self), mine(link: e.linkId, label: e.contact) else { return }
            let m = stamped(named(ChatMessage(e.message)), link: e.linkId)
            // Another chat of the same link (the person's, or another agent's): not this one
            guard m.conversationID == key else { return }
            receive(m)
        case "message_status":
            guard let e = try? line.decode(WireMessageStatus.self), mine(link: e.linkId, label: e.contact),
                  let i = messages.firstIndex(where: { $0.id == e.id }) else { return }
            let new = Delivery(wire: e.status)
            if new > messages[i].delivery || new == .failed {
                messages[i].delivery = new
                if new == .read { messages[i].readAt = .now }
                rebuild()
                saveCache()
            }
        case "reactions":
            guard let e = try? line.decode(WireReactions.self), mine(link: e.linkId, label: e.contact) else { return }
            setReactions(id: e.id, ChatMessage.reactions(e.reactions))
        case "message_changed":
            guard let e = try? line.decode(WireMessageChange.self) else { return }
            let ours = e.group != nil ? e.group == conversation.id : mine(link: e.linkId, label: e.contact)
            guard ours, messages.contains(where: { $0.id == e.id }) else { return }
            if e.hidden == true { applyDelete(id: e.id, everyone: false) }
            else if e.deleted == true { applyDelete(id: e.id, everyone: true) }
            else if let t = e.text {
                applyEdit(id: e.id, text: t, at: e.editedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
            }
        case "typing":
            guard let e = try? line.decode(WireTyping.self), mine(link: e.linkId, label: e.contact),
                  e.on != typing else { return }
            if e.on {
                // Each time the contact starts writing, a typing row of its own: the last one may already be the row
                // of the message that took its place
                typingSeq += 1
                appearances[typingRowID] = .received
            }
            withAnimation(insertAnimation) {
                typing = e.on
                rebuild()
                if e.on { onAppended?(false, false) }
            }
        case "message_stream":
            guard let e = try? line.decode(WireStream.self), mine(link: e.linkId, label: e.contact),
                  e.viaAgent == agent else { return }
            stream(e)
        case "contact":
            guard let e = try? line.decode(WireContactEvent.self), mine(link: e.contact.linkId, label: e.contact.contact)
            else { return }
            online = e.contact.presence == "online" ? true : (e.contact.presence == "offline" ? false : nil)
        case "restore":
            guard let e = try? line.decode(WireRestoreEvent.self), mine(link: e.linkId, label: e.contact) else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { contact?.restore = e.request }
        case "read_receipts":
            guard let e = try? line.decode(ReadReceiptsInfo.self), e.enabled != readReceipts else { return }
            readReceipts = e.enabled
            rebuild()
        case "group":
            guard let e = try? line.decode(WireGroupEvent.self), e.groupId == conversation.id else { return }
            if e.change == "message", let gm = e.message {
                receive(groupStamped(ChatMessage(group: gm, seq: (messages.last?.seq ?? 0) + 1, members: members),
                                     group: e.groupId))
            } else if e.change == "delivery", let d = e.delivery, let i = messages.firstIndex(where: { $0.id == d.id }) {
                messages[i].groupDelivered = GroupCounts(to: d.deliveredTo, of: d.recipients, read: d.readBy ?? 0)
                messages[i].delivery = (d.readBy ?? 0) > 0 && d.readBy == d.recipients ? .read : .delivered
                rebuild()
            }
        default:
            break
        }
    }

    /// A new message from the subscription: ours echoed back, a known one updated, or a new one that pops in.
    private func receive(_ m: ChatMessage) {
        let m = own(m)
        if let i = messages.firstIndex(where: { $0.id == m.id }) {
            var keep = m
            keep.reactions = m.reactions.isEmpty ? messages[i].reactions : m.reactions
            if messages[i].delivery > keep.delivery { keep.delivery = messages[i].delivery }
            messages[i] = keep
            rebuild()
            return
        }
        if m.outgoing, let i = messages.firstIndex(where: { $0.delivery == .sending && $0.text == m.text }) {
            // Our own message echoed before `send` answered: it adopts the local row.
            adopted[m.id] = adopted[messages[i].id] ?? messages[i].id
            var keep = m
            if keep.delivery < .inMailbox { keep.delivery = .inMailbox }
            messages[i] = keep
            rebuild()
            saveCache()
            return
        }
        // A live text or the typing bubble becomes this message in place.
        if let s = streams.firstIndex(where: { s in
            s.finalMessageID == m.id
                || (s.outgoing == m.outgoing && !s.text.isEmpty && m.text.hasPrefix(String(s.text.prefix(40))))
        }) {
            let rowID = "stream-\(streams[s].id)"
            adopted[m.id] = rowID
            appearances[rowID] = .settled
            withAnimation(insertAnimation) {
                streams.remove(at: s)
                messages.append(m)
                rebuild()
                onAppended?(false, false)
            }
            saveCache()
            markRead()
            return
        }
        if typing && !m.outgoing {
            adopted[m.id] = typingRowID
            appearances[typingRowID] = .settled
            withAnimation(insertAnimation) {
                typing = false
                messages.append(m)
                rebuild()
                onAppended?(false, true)
            }
            saveCache()
            markRead()
            return
        }
        arrivals.append(m)
        drain()
    }

    /// Several messages at once pop in one after another, not all in one frame.
    private func drain() {
        guard !draining else { return }
        draining = true
        Task { @MainActor in
            while !arrivals.isEmpty {
                let m = arrivals.removeFirst()
                append(m, as: m.outgoing ? .settled : .received)
                markRead()
                if !arrivals.isEmpty { try? await Task.sleep(for: .milliseconds(reduceMotion ? 40 : 140)) }
            }
            draining = false
        }
    }

    private func stream(_ e: WireStream) {
        let i = streams.firstIndex(where: { $0.id == e.streamId })
        switch e.state {
        case "streaming":
            if let i {
                streams[i].text += e.delta ?? ""
                streams[i].activity = e.activity
                streams[i].interrupted = nil
                rebuild()
                // The live row grew: a list resting at the bottom keeps its end in view.
                onAppended?(false, false)
            } else {
                let rowID = "stream-\(e.streamId)"
                // A live text that starts while the typing bubble shows grows out of it.
                if typing { adopted[rowID] = typingRowID }
                appearances[rowID] = typing ? .settled : .received
                withAnimation(insertAnimation) {
                    typing = false
                    streams.append(LiveStream(id: e.streamId, outgoing: e.direction == "out", text: e.delta ?? "",
                                              activity: e.activity, viaAgent: e.viaAgent))
                    rebuild()
                    onAppended?(e.direction == "out", false)
                }
            }
        case "final":
            guard let i else { return }
            if let id = e.messageId, messages.contains(where: { $0.id == id }) {
                // The message is already in the list (it came first and took its own row): the live row goes.
                withAnimation(insertAnimation) {
                    streams.remove(at: i)
                    rebuild()
                }
            } else {
                streams[i].finalMessageID = e.messageId
            }
        case "interrupted":
            guard let i else { return }
            if e.reason == "cancelled" {
                withAnimation(insertAnimation) {
                    streams.remove(at: i)
                    rebuild()
                }
                return
            }
            if let t = e.text { streams[i].text = t }
            streams[i].interrupted = e.reason == "blocked" ? "liveHeldByCheck" : "streamInterruptedTag"
            rebuild()
        default:
            break
        }
    }
}

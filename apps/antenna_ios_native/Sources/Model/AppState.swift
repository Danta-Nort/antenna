// SPDX-License-Identifier: AGPL-3.0-only
// The screens' state over the core, as the Flutter app's `AppModel` is: the chat list (`chats`, `contacts`,
// `pictures`), each open chat's history (`history`), sending (`send`) and read marks (`mark_read` with `seen` while a
// chat is on screen, CONTROL §44), all kept current by the subscription's events (`message`, `message_status`,
// `contact`, `chat`, `contact_state`, `message_changed`, `picture`, `lagged`, CONTROL §8). The same code runs on the real
// core and on `FakeCore`.

import Foundation
import Observation

@MainActor
@Observable
final class AppState {
    @ObservationIgnored let core: any CoreCalling
    var chats: [Chat] = []
    var histories: [String: [Message]] = [:]
    var profile = Profile(name: "", username: "", picture: Picture(drawn: nil, initials: ""))
    /// The first `chats` answered.
    var loaded = false
    /// The chat on screen now: its incoming messages are marked read as they come.
    var openChatID: String?

    @ObservationIgnored private var contacts: [String: ChatsAPI.ContactInfo] = [:]
    @ObservationIgnored private var drawn: [String: String] = [:]
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// Each `reload` takes a number; an older one that answers after a newer one began keeps out (a list action's
    /// reload must not be overwritten by an event's reload that read the core before the change).
    @ObservationIgnored private var reloadRun = 0

    init(core: any CoreCalling) {
        self.core = core
    }

    /// Reads the list and listens to the subscription (once).
    func start() async {
        if listening == nil {
            let stream = core.events()
            listening = Task { [weak self] in
                for await e in stream { self?.handle(e) }
            }
        }
        await reload()
    }

    // MARK: The list

    func reload() async {
        do {
            // The list first, from `chats` and `contacts` (the store); the pictures after it (`pictures` may check a
            // contact's photo first), so the first frame does not wait for them
            StartTiming.mark("first_reload")
            reloadRun += 1
            let run = reloadRun
            async let c = core.contacts()
            let chatInfos = try await core.chats()
            let contactList = try await c
            guard run == reloadRun else { return }
            contacts = Dictionary(contactList.map { ($0.linkId, $0) }, uniquingKeysWith: { a, _ in a })
            let build = { [self] () -> [Chat] in
                var list = chatInfos.compactMap(chat(from:))
                // A contact with no chat yet (just added) still has its row
                let withChat = Set(list.map(\.contact.id))
                for c in contactList where !withChat.contains(c.linkId) && c.state != "request" {
                    list.append(Chat(contact: contact(c), last: nil, unread: 0))
                }
                return sorted(list)
            }
            chats = build()
            loaded = true
            StartTiming.mark("first_chats")
            guard let pics = try? await core.pictures(), run == reloadRun else { return }
            var next: [String: String] = [:]
            for pic in pics {
                guard let link = pic.linkId, let d = pic.drawn else { continue }
                next[pic.agent.map { "\(link)/\($0)" } ?? link] = d.split(separator: "/").last.map(String.init)
            }
            if next != drawn {
                drawn = next
                chats = build()
            }
        } catch {
            loaded = true
        }
    }

    private func sorted(_ list: [Chat]) -> [Chat] {
        list.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return ($0.last?.at ?? .distantPast) > ($1.last?.at ?? .distantPast)
        }
    }

    private func contact(_ c: ChatsAPI.ContactInfo, agent: String? = nil) -> Contact {
        let name = ChatsAPI.shownName(c) ?? tr("pairNewContact")
        let key = agent.map { "\(c.linkId)/\($0)" } ?? c.linkId
        return Contact(id: c.linkId, label: name,
                       picture: Picture(drawn: drawn[key], initials: Picture.initials(of: name)),
                       online: c.presence == "online", handle: c.label)
    }

    private func chat(from info: ChatsAPI.ChatInfo) -> Chat? {
        let c = contacts[info.linkId]
        if let state = c?.state, state == "request" { return nil }
        let person = c.map { contact($0, agent: info.agent) }
            ?? Contact(id: info.linkId, label: info.contact, picture: Picture(drawn: nil, initials: Picture.initials(of: info.contact)),
                       online: false, handle: info.contact)
        return Chat(contact: person, last: info.last.map(Self.message), unread: Int(info.unread),
                    muted: info.notify == "off", agent: info.agent, name: info.name, archived: info.archived ?? false)
    }

    static func message(_ m: ChatsAPI.HistoryItem) -> Message {
        let out = m.direction == "out"
        let status: MessageStatus = switch m.status {
        case "delivered": m.readMs != nil ? .read : .delivered
        case "in_mailbox": .inMailbox
        case "queued", "waiting", "failed": .queued
        case "read": .read
        default: out ? .delivered : .received
        }
        let ms = m.localMs ?? m.ts
        return Message(id: m.id, seq: m.seq, outgoing: out, text: m.text,
                       at: Date(timeIntervalSince1970: Double(ms) / 1000), status: status, viaAgent: m.viaAgent,
                       kind: m.kind, failed: m.status == "failed", unread: m.unread ?? false)
    }

    // MARK: A chat

    /// The chat is on screen: its history is read, and its messages are marked read (and the contact told).
    func open(_ chat: Chat) async {
        openChatID = chat.id
        await loadHistory(chat)
        await markRead(chat)
    }

    func close(_ chat: Chat) {
        if openChatID == chat.id { openChatID = nil }
    }

    func loadHistory(_ chat: Chat) async {
        guard let reply = try? await core.history(contact: chat.contact.id, agent: chat.agent, limit: 100) else { return }
        StartTiming.mark("first_history")
        histories[chat.id] = reply.messages.filter { $0.kind != "receipt" }.map(Self.message)
    }

    func markRead(_ chat: Chat) async {
        let seq = max(histories[chat.id]?.last?.seq ?? 0, chat.last?.seq ?? 0)
        guard seq > 0 else { return }
        if (try? await core.markRead(contact: chat.contact.id, agent: chat.agent, upTo: seq, seen: true)) != nil,
           let i = chats.firstIndex(where: { $0.id == chat.id })
        {
            var list = chats
            list[i].unread = 0
            chats = list
        }
    }

    func send(_ text: String, to chat: Chat) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let sent = try await core.send(contact: chat.contact.id, text: trimmed)
            // The subscription's `message` brings the stored row; until then the sent one shows
            if !(histories[chat.id]?.contains(where: { $0.id == sent.id }) ?? false) {
                let seq = (histories[chat.id]?.last?.seq ?? 0) + 1
                let m = Message(id: sent.id, seq: seq, outgoing: true, text: trimmed, at: .now,
                                status: sent.status == "delivered" ? .delivered : .queued)
                histories[chat.id, default: []].append(m)
                var list = chats
                if let i = list.firstIndex(where: { $0.id == chat.id }) { list[i].last = m }
                chats = sorted(list)
            }
        } catch {
            scheduleReload()
        }
    }

    /// The prototype's profile sheet (Settings owns the profile; until its agent lands, the name goes to the core with
    /// `profile_name_set`, CONTROL §44, and the @name stays as shown).
    func saveProfile(name: String, username: String) async {
        if (try? await core.call("profile_name_set", ["name": .string(name)])) != nil || core is FakeCore {
            profile.name = name
            profile.username = username
            profile.picture.initials = Picture.initials(of: name)
        }
    }

    // MARK: Events

    private func handle(_ e: CoreEventLine) {
        switch e.kind {
        case "message":
            guard let link = e.body["link_id"]?.string, let m = try? JSONDecoder.core.decode(
                ChatsAPI.HistoryItem.self, from: JSONEncoder().encode(e.body["message"] ?? .null))
            else { return scheduleReload() }
            guard m.kind != "receipt" else { return }
            let out = m.direction == "out"
            let agent = out ? (m.to == "agent" ? m.toAgent : nil) : m.viaAgent
            let id = agent.map { "\(link)/\($0)" } ?? link
            let msg = Self.message(m)
            // Every change below works on a copy and assigns it once: a write into an observed array while a view
            // reads it is a Swift exclusivity violation (it crashed the app on every status event).
            if var list = histories[id] {
                if let i = list.firstIndex(where: { $0.id == msg.id }) { list[i] = msg } else { list.append(msg) }
                histories[id] = list
            }
            var list = chats
            if let i = list.firstIndex(where: { $0.id == id }) {
                list[i].last = msg
                if !out && openChatID != id { list[i].unread += 1 }
                chats = sorted(list)
            } else {
                scheduleReload()
            }
            if !out, openChatID == id, let chat = chats.first(where: { $0.id == id }) {
                Task { await markRead(chat) }
            }
        case "message_status":
            guard let link = e.body["link_id"]?.string, let mid = e.body["id"]?.string,
                  let status = e.body["status"]?.string else { return }
            // Copies, assigned once (see "message").
            let keys = histories.keys.filter { $0 == link || $0.hasPrefix(link + "/") }
            for key in keys {
                guard var list = histories[key], let i = list.firstIndex(where: { $0.id == mid }) else { continue }
                list[i].status = Self.status(status, was: list[i].status)
                list[i].failed = status == "failed"
                histories[key] = list
            }
            var list = chats
            var changed = false
            for i in list.indices where list[i].contact.id == link && list[i].last?.id == mid {
                guard let was = list[i].last?.status else { continue }
                list[i].last?.status = Self.status(status, was: was)
                changed = true
            }
            if changed { chats = list }
        case "contact":
            guard let summary = e.body["contact"], let link = summary["link_id"]?.string else { return }
            let online = summary["presence"]?.string == "online"
            var list = chats
            var changed = false
            for i in list.indices where list[i].contact.id == link && list[i].contact.online != online {
                list[i].contact.online = online
                changed = true
            }
            if changed { chats = list }
            if contacts[link] == nil { scheduleReload() }
        case "chat", "contact_state", "message_changed", "picture", "lagged", "contact_accepted", "read_receipts":
            scheduleReload()
            if let id = openChatID, let chat = chats.first(where: { $0.id == id }), e.kind != "picture" {
                Task { await loadHistory(chat) }
            }
        default:
            break
        }
    }

    private static func status(_ s: String, was: MessageStatus) -> MessageStatus {
        switch s {
        case "delivered": was == .read ? .read : .delivered
        case "in_mailbox": .inMailbox
        case "read": .read
        case "failed", "queued": .queued
        default: was
        }
    }

    /// Many events in a row read the list once.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The chat list on its own, for UI tests and screenshots: `-screen chats-area` opens the whole app (its tab bar, Chats
// and what a row opens) over a fake core that keeps what the screens change, so a test sees the effect of a swipe, a
// menu item or Select the way the real core would show it: `chat_set` mutes and archives (refusing the person chat's
// archive, as the core does), `mark_read` reads, `revoke` removes the contact, `trust` changes the level, `search`
// looks through the fixture history, the notes commands keep notes. A line at the bottom names the core requests made
// (`core-log`), so a test can tell a core action from a phone-only one. `-self-notice-due` puts one contact at level 5
// and asks for the one-time notice.

import SwiftUI

struct ChatsHarness: View {
    @State private var notified = false
    @State private var core: ChatsFakeCore
    @State private var state: AppState
    @State private var log = ChatsCoreLog()

    @MainActor static func fromArguments() -> ChatsHarness? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-screen"), i + 1 < args.count, args[i + 1] == "chats-area" else { return nil }
        return ChatsHarness()
    }

    init() {
        let core = ChatsFakeCore(selfNotice: ProcessInfo.processInfo.arguments.contains("-self-notice-due"))
        _core = State(initialValue: core)
        _state = State(initialValue: AppState(core: core))
    }

    var body: some View {
        RootView(start: .chats)
            .environment(state)
            .environment(\.core, core)
            .environment(CallManager.shared)
            .overlay(alignment: .topLeading) {
                Text(log.text)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("core-log")
            }
            // `-test-notify-after-open`: a moment after the first chat opens, a notification of another person's chat
            // is tapped (the real path: NotificationOpen → RootView.openNotified replaces the open chat in place)
            // `-test-notify-after-file`: the same, the moment a file's send starts (while it still uploads)
            .onChange(of: log.lines.last ?? "") { _, line in
                guard ProcessInfo.processInfo.arguments.contains("-test-notify-after-file"), !notified,
                      line.hasPrefix("share_file"), let id = state.openChatID,
                      let other = state.chats.first(where: { $0.agent == nil && $0.id != id }) else { return }
                notified = true
                NotificationOpen.shared.pendingThread = NotificationOpen.testChat + other.contact.id
            }
            .onChange(of: state.openChatID) { _, id in
                guard ProcessInfo.processInfo.arguments.contains("-test-notify-after-open"), !notified, let id,
                      let other = state.chats.first(where: { $0.agent == nil && $0.id != id }) else { return }
                notified = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    NotificationOpen.shared.pendingThread = NotificationOpen.testChat + other.contact.id
                }
            }
            .task {
                let log = self.log
                core.onRequest = { line in Task { @MainActor in log.add(line) } }
                CallManager.shared.configureForApp(core: FakeCore())
                await state.start()
            }
    }
}

/// The core requests the harness saw, newest last (reads of the list counted, not listed).
@MainActor
@Observable
final class ChatsCoreLog {
    private(set) var lines: [String] = []
    private(set) var reads = 0

    var text: String { "reads=\(reads) " + lines.suffix(12).joined(separator: " | ") }

    /// Reads of what is on screen: listed only with their words (a search), the changes always.
    private static let reading: Set<String> = [
        "contacts", "pictures", "history", "notes", "folders", "approvals", "escalations", "group_list", "calls",
        "call_servers", "requests", "username_get", "read_receipts", "mailbox_status", "files_pending", "agent_list",
        "approvers", "streams", "pin_status", "owner_key_list", "group_messages", "username_lookup",
    ]

    func add(_ line: String) {
        let cmd = String(line.split(separator: " ").first ?? "")
        if cmd == "chats" {
            reads += 1
        } else if !Self.reading.contains(cmd) || line != cmd {
            lines.append(line)
        }
    }
}

/// A fake core with memory: the shared fixtures, changed by what the screens ask.
final class ChatsFakeCore: CoreCalling, @unchecked Sendable {
    private let base = FakeCore()
    private let lock = NSLock()
    private var chats: [CoreValue]?
    private var contacts: [CoreValue]?
    private var notes: [CoreValue]?
    private var noteSeq: Int64 = 100
    private let selfNotice: Bool
    /// Each request as one line (`chat_set notify=off`), for the harness's log.
    var onRequest: (@Sendable (String) -> Void)?

    init(selfNotice: Bool = false) {
        self.selfNotice = selfNotice
    }

    func events() -> AsyncStream<CoreEventLine> { base.events() }

    /// `-chats-history-mark`: each contact's first history page ends with a message naming that contact
    /// ("history of <first 8 of its link>"), so a test can tell one chat's messages from another's.
    let markHistories = ProcessInfo.processInfo.arguments.contains("-chats-history-mark")

    /// `-chats-slow-files`: `share_file` answers after 4 s, as a video's upload takes a while.
    let slowFiles = ProcessInfo.processInfo.arguments.contains("-chats-slow-files")

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        onRequest?(Self.line(cmd, args))
        try await load()
        if cmd == "share_file", slowFiles { try? await Task.sleep(for: .seconds(4)) }
        if cmd == "history", markHistories, args["before"] == nil, case .string(let contact)? = args["contact"],
           case .object(var page) = try await base.call(cmd, args), case .array(var list)? = page["messages"] {
            let tag = String(contact.prefix(8))
            list.append(.object(["seq": 46, "id": .string("mark\(tag)"), "direction": "in", "kind": "text",
                                 "text": .string("history of \(tag)"), "ts": 1_796_806_690_000,
                                 "local_ms": 1_796_806_690_000, "lamport": 46, "status": "read"]))
            page["messages"] = .array(list)
            return .object(page)
        }
        if cmd == "username_lookup" {
            // The fixture's person for their own @name only
            let fixture = try await base.call(cmd, args)
            let asked = args["username"]?.string ?? ""
            if fixture["username"]?.string == asked { return fixture }
            return ["type": "username_lookup", "username": .string(asked), "found": false]
        }
        if let v = try lock.withLock({ try answer(cmd, args) }) { return v }
        return try await base.call(cmd, args)
    }

    private static func line(_ cmd: String, _ args: [String: CoreValue]) -> String {
        let keys = ["notify", "archived", "seen", "delete_history", "level", "query", "text"]
        let parts = keys.compactMap { k -> String? in
            guard let v = args[k] else { return nil }
            switch v {
            case .string(let s): return "\(k)=\(s)"
            case .bool(let b): return "\(k)=\(b)"
            case .int(let i): return "\(k)=\(i)"
            default: return nil
            }
        }
        // A send names its chat (the first 8 of its link), so a test sees where a message went
        let to = cmd == "send" || cmd == "share_file" ? args["contact"].flatMap { v -> String? in
            if case .string(let s) = v { return "to=\(s.prefix(8))" } else { return nil }
        } : nil
        return ([cmd] + parts + (to.map { [$0] } ?? [])).joined(separator: " ")
    }

    private func load() async throws {
        if lock.withLock({ chats != nil }) { return }
        let c = try await base.call("chats", [:])["chats"]
        let p = try await base.call("contacts", [:])["contacts"]
        let n = (try? await base.call("notes", [:]))?["notes"]
        lock.withLock {
            guard chats == nil else { return }
            if case .array(let list)? = c { chats = list }
            if case .array(var list)? = p {
                // The one-time notice's case: Build bot is the owner's own computer
                if selfNotice, let i = list.firstIndex(where: { $0["label"]?.string == "Build bot" }) {
                    list[i] = Self.set(list[i], "trust", .int(5))
                }
                contacts = list
            }
            if case .array(let list)? = n { notes = list } else { notes = [] }
        }
    }

    /// The command's answer from memory, or nil for the shared fixtures.
    private func answer(_ cmd: String, _ args: [String: CoreValue]) throws -> CoreValue? {
        switch cmd {
        case "chats":
            return ["type": "chats", "chats": .array(chats ?? [])]
        case "contacts":
            return ["type": "contacts", "contacts": .array(contacts ?? [])]
        case "chat_set":
            guard let i = chatIndex(args) else { throw CoreError(code: "not_found", message: "no such chat") }
            var chat = chats![i]
            if case .bool(let on)? = args["archived"] {
                guard chat["agent"] != nil else {
                    throw CoreError(code: "bad_request",
                                    message: "chat_set: the person chat is the contact itself and is not archived")
                }
                chat = Self.set(chat, "archived", .bool(on))
            }
            if let n = args["notify"]?.string { chat = Self.set(chat, "notify", .string(n == "default" ? "all" : n)) }
            chats![i] = chat
            return Self.set(chat, "type", "chat")
        case "mark_read":
            if let i = chatIndex(args) { chats![i] = Self.set(chats![i], "unread", .int(0)) }
            return ["type": "done"]
        case "revoke":
            guard let link = linkID(args["contact"]?.string) else { throw CoreError(code: "not_found", message: "no such contact") }
            contacts = contacts?.filter { $0["link_id"]?.string != link }
            chats = chats?.filter { $0["link_id"]?.string != link }
            return ["type": "revoked", "contact": .string(link), "link_id": .string(link),
                    "history_deleted": args["delete_history"] ?? false]
        case "trust":
            guard let link = linkID(args["contact"]?.string),
                  let i = contacts?.firstIndex(where: { $0["link_id"]?.string == link }) else { return nil }
            contacts![i] = Self.set(contacts![i], "trust", args["level"] ?? .int(4))
            return ["type": "done"]
        case "search":
            return search(args)
        case "notes":
            let q = args["query"]?.string?.lowercased() ?? ""
            let list = (notes ?? []).filter { n in
                q.isEmpty || (n["text"]?.string?.lowercased().contains(q) ?? false)
                    || (n["file"]?["name"]?.string?.lowercased().contains(q) ?? false)
            }
            return ["type": "notes", "notes": .array(list), "more": false, "devices": 1, "changes": true]
        case "note_add":
            noteSeq += 1
            var note: CoreValue = ["id": .string(Self.hexID(noteSeq)), "seq": .int(noteSeq), "ts": .int(Self.nowMs),
                                   "kind": "text", "text": args["text"] ?? "", "synced": 1]
            if let r = args["reply_to"]?.string, let q = notes?.first(where: { $0["id"]?.string == r }) {
                note = Self.set(note, "reply", ["id": .string(r), "snippet": q["text"] ?? "", "found": true])
            }
            notes = (notes ?? []) + [note]
            return Self.set(note, "type", "note")
        case "note_edit":
            guard let id = args["id"]?.string, let i = notes?.firstIndex(where: { $0["id"]?.string == id }) else {
                throw CoreError(code: "not_found", message: "no such note")
            }
            notes![i] = Self.set(Self.set(notes![i], "text", args["text"] ?? ""), "edited_ms", .int(Self.nowMs))
            return Self.set(notes![i], "type", "note")
        case "note_delete":
            guard let id = args["id"]?.string, let n = notes?.first(where: { $0["id"]?.string == id }) else {
                throw CoreError(code: "not_found", message: "no such note")
            }
            notes = notes?.filter { $0["id"]?.string != id }
            return Self.set(n, "type", "note")
        case "note_file":
            noteSeq += 1
            let name = args["name"]?.string ?? (args["path"]?.string ?? "file").split(separator: "/").last.map(String.init) ?? "file"
            let note: CoreValue = ["id": .string(Self.hexID(noteSeq)), "seq": .int(noteSeq), "ts": .int(Self.nowMs),
                                   "kind": "file", "synced": 1,
                                   "file": ["name": .string(name), "size": 1024, "mime": "application/octet-stream",
                                            "state": "saved"]]
            notes = (notes ?? []) + [note]
            return Self.set(note, "type", "note")
        default:
            return nil
        }
    }

    /// `search` over the fixture history (one contact's) and every chat's last message, newest first.
    private func search(_ args: [String: CoreValue]) -> CoreValue {
        let q = (args["query"]?.string ?? "").lowercased()
        var hits: [CoreValue] = []
        var seen = Set<String>()
        func add(_ m: CoreValue, contact: String, link: String) {
            guard let id = m["id"]?.string, !seen.contains(id), let text = m["text"]?.string,
                  m["kind"]?.string == "text", text.lowercased().contains(q) else { return }
            seen.insert(id)
            hits.append(["contact": .string(contact), "link_id": .string(link), "id": .string(id),
                         "seq": m["seq"] ?? 0, "ts": m["ts"] ?? 0, "direction": m["direction"] ?? "in", "text": .string(text)])
        }
        if let url = Bundle.main.url(forResource: "Fixtures", withExtension: nil)?.appendingPathComponent("history.json"),
           let data = try? Data(contentsOf: url), let h = try? JSONDecoder().decode(CoreValue.self, from: data),
           case .array(let list)? = h["messages"], let link = h["link_id"]?.string,
           chats?.contains(where: { $0["link_id"]?.string == link }) ?? false
        {
            for m in list { add(m, contact: h["contact"]?.string ?? "", link: link) }
        }
        for c in chats ?? [] {
            if let m = c["last"], let link = c["link_id"]?.string { add(m, contact: c["contact"]?.string ?? "", link: link) }
        }
        let sorted = hits.sorted {
            if case .int(let a)? = $0["ts"], case .int(let b)? = $1["ts"] { return a > b }
            return false
        }
        let limit: Int = { if case .int(let l)? = args["limit"] { return Int(l) }; return 30 }()
        return ["type": "search_results", "results": .array(Array(sorted.prefix(limit))), "next_before": .null]
    }

    private func linkID(_ contact: String?) -> String? {
        guard let contact else { return nil }
        return contacts?.first { $0["link_id"]?.string == contact || $0["label"]?.string == contact }?["link_id"]?.string
            ?? chats?.first { $0["link_id"]?.string == contact || $0["contact"]?.string == contact }?["link_id"]?.string
    }

    private func chatIndex(_ args: [String: CoreValue]) -> Int? {
        guard let link = linkID(args["contact"]?.string) else { return nil }
        let agent = args["agent"]?.string ?? args["chat"]?["agent"]?.string
        return chats?.firstIndex { $0["link_id"]?.string == link && $0["agent"]?.string == agent }
    }

    private static func set(_ v: CoreValue, _ key: String, _ value: CoreValue) -> CoreValue {
        guard case .object(var o) = v else { return v }
        o[key] = value
        return .object(o)
    }

    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func hexID(_ n: Int64) -> String { String(format: "%032llx", n) }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The phone's own choices about chat rows, as the Flutter app keeps them (lib/state/chat_rows.dart): a chat pinned to
// the top, archived out of the list, marked unread. The core has archive only for a contact's agent chats (`chat_set
// {archived}` refuses the person chat, which is the contact itself), no pin and no "mark unread", so for the person
// chats they are this phone's display choices, never sent. They live in `chat_rows.json` next to the core's folder, the
// same file and keys the Flutter build writes, so an upgrade keeps them. Read and mute are the core's (`mark_read`,
// `chat_set {notify}`).

import Foundation
import Observation

@MainActor
@Observable
final class ChatListRows {
    /// The app's one store: the real core's file, or memory only over the fake core.
    static let shared = ChatListRows(file: ChatListRows.defaultFile())

    /// Pinned rows, the latest pinned first.
    private(set) var pinned: [String] = []
    private(set) var archived: Set<String> = []
    private(set) var markedUnread: Set<String> = []
    private(set) var hidden: Set<String> = []

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private var loaded = false

    init(file: URL?) {
        self.file = file
        load()
    }

    /// A person chat's row (`link:<id>`, as the Flutter build names it); a chat with one of the contact's agents has its
    /// own (`agent:<id>/<name>`, this app's only).
    static func row(of chat: Chat) -> String {
        chat.agent.map { "agent:\(chat.contact.id)/\($0)" } ?? "link:\(chat.contact.id)"
    }

    func isPinned(_ chat: Chat) -> Bool { load(); return pinned.contains(Self.row(of: chat)) }
    func isMarkedUnread(_ chat: Chat) -> Bool { load(); return markedUnread.contains(Self.row(of: chat)) }
    func isHidden(_ chat: Chat) -> Bool { load(); return hidden.contains(Self.row(of: chat)) }

    /// Archived: by the phone (a person chat) or by the core (an agent chat, `ChatInfo.archived`).
    func isArchived(_ chat: Chat) -> Bool {
        load()
        return chat.archived || archived.contains(Self.row(of: chat))
    }

    func setPinned(_ chat: Chat, _ on: Bool) {
        load()
        let row = Self.row(of: chat)
        var list = pinned
        list.removeAll { $0 == row }
        if on { list.insert(row, at: 0) }
        pinned = list
        save()
    }

    /// A person chat's archive (an agent chat's is the core's).
    func setArchived(_ chat: Chat, _ on: Bool) {
        load()
        let row = Self.row(of: chat)
        var set = archived
        if on {
            set.insert(row)
            // An archived chat leaves the top: Signal unpins it too
            pinned = pinned.filter { $0 != row }
        } else {
            set.remove(row)
        }
        archived = set
        save()
    }

    func setMarkedUnread(_ chat: Chat, _ on: Bool) {
        load()
        let row = Self.row(of: chat)
        guard markedUnread.contains(row) != on else { return }
        var set = markedUnread
        if on { set.insert(row) } else { set.remove(row) }
        markedUnread = set
        save()
    }

    /// The chat was opened: its "marked unread" ends.
    func opened(_ chatID: String) {
        load()
        let rows = markedUnread.filter { Self.chatID(ofRow: $0) == chatID }
        guard !rows.isEmpty else { return }
        markedUnread = markedUnread.subtracting(rows)
        save()
    }

    /// The contact is gone: every choice about its chats goes too.
    func forget(contact linkID: String) {
        load()
        let mine = { (r: String) in r == "link:\(linkID)" || r.hasPrefix("agent:\(linkID)/") }
        guard pinned.contains(where: mine) || archived.contains(where: mine) || markedUnread.contains(where: mine) else { return }
        pinned = pinned.filter { !mine($0) }
        archived = archived.filter { !mine($0) }
        markedUnread = markedUnread.filter { !mine($0) }
        save()
    }

    /// `link:<id>` → `<id>`, `agent:<id>/<name>` → `<id>/<name>` (`Chat.id`).
    static func chatID(ofRow row: String) -> String? {
        if row.hasPrefix("link:") { return String(row.dropFirst(5)) }
        if row.hasPrefix("agent:") { return String(row.dropFirst(6)) }
        return nil
    }

    // MARK: The file

    private static func defaultFile() -> URL? {
        if Launch.fromArguments().fake { return nil }
        guard let core = CoreHost.shared.paths["core"] ?? AntennaShared.coreFolder()?.path else { return nil }
        return URL(fileURLWithPath: core).deletingLastPathComponent().appendingPathComponent("chat_rows.json")
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let file, let data = try? Data(contentsOf: file),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        func strings(_ key: String) -> [String] { (j[key] as? [Any])?.compactMap { $0 as? String } ?? [] }
        pinned = strings("pinned")
        archived = Set(strings("archived"))
        markedUnread = Set(strings("unread"))
        hidden = Set(strings("hidden"))
    }

    private func save() {
        guard let file else { return }
        let j: [String: Any] = [
            "pinned": pinned, "archived": Array(archived).sorted(), "unread": Array(markedUnread).sorted(),
            "hidden": Array(hidden).sorted(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: j) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

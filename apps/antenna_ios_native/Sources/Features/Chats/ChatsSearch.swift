// SPDX-License-Identifier: AGPL-3.0-only
// Search in Chats, as Signal's and the Flutter app's (lib/ui/search/search_page.dart): one field over every chat. The
// chats whose name or @name matches, then a person found by a typed @name in the directory (`username_lookup`, D-204,
// a moment after typing stops), then the messages whose text matches, newest first with the matched words in bold. The
// messages are searched by the node itself (`search`, CONTROL §45): the history never leaves it.

import SwiftUI

@MainActor
@Observable
final class ChatsSearch {
    static let pageSize = 30

    private(set) var query = ""
    private(set) var hits: [ChatsAPI.SearchHit] = []
    private(set) var next: Int64?
    private(set) var busy = false
    private(set) var failed = false
    /// The person a typed @name found in the directory (not a contact here, not the owner).
    private(set) var found: PeerLookup?
    /// The contacts' @names, read once per search session (the list's chats do not carry them).
    private(set) var usernames: [String: String] = [:]

    @ObservationIgnored private var run = 0
    @ObservationIgnored private var older = false

    /// The field changed: the messages a quarter second after typing stops, an @name a little later.
    func changed(_ text: String, core: any CoreCalling) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            run += 1
            query = ""
            hits = []
            next = nil
            failed = false
            found = nil
            busy = false
            return
        }
        try? await Task.sleep(for: .milliseconds(250))
        if Task.isCancelled { return }
        if usernames.isEmpty, let list = try? await core.contacts() {
            usernames = Dictionary(list.compactMap { c in (c.username ?? c.peerUsername).map { (c.linkId, $0.lowercased()) } },
                                   uniquingKeysWith: { a, _ in a })
        }
        await search(q, more: false, core: core)
        await lookUp(q, core: core)
    }

    func more(core: any CoreCalling) async {
        await search(query, more: true, core: core)
    }

    private func search(_ q: String, more: Bool, core: any CoreCalling) async {
        run += 1
        let mine = run
        query = q
        busy = true
        failed = false
        defer { if mine == run { busy = false } }
        do {
            let page = try await core.searchMessages(q, before: more ? next : nil, limit: Self.pageSize)
            guard mine == run else { return }
            hits = more ? hits + page.results : page.results
            next = page.nextBefore
        } catch {
            guard mine == run else { return }
            if !more { hits = [] }
            next = nil
            failed = true
        }
    }

    /// A valid @name that is no contact here: who has it in the directory.
    private func lookUp(_ q: String, core: any CoreCalling) async {
        found = nil
        guard !older, let name = AtName.normalize(q), !usernames.values.contains(name) else { return }
        try? await Task.sleep(for: .milliseconds(400))
        if Task.isCancelled { return }
        do {
            let hit = try await core.usernameLookup(name)
            guard query == q else { return }
            found = hit.found && hit.own != true ? hit : nil
        } catch let e as CoreError where e.code == "unknown_command" || e.code == "bad_request" {
            older = true
        } catch {}
    }

    /// The chats whose name, label or @name has the words (archived ones too: search finds everything).
    func chats(in all: [Chat]) -> [Chat] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }
        let bare = needle.hasPrefix("@") ? String(needle.dropFirst()) : needle
        return all.filter { chat in
            chat.title.lowercased().contains(needle) || chat.contact.handle.lowercased().contains(needle)
                || (!bare.isEmpty && chat.agent == nil && (usernames[chat.contact.id]?.contains(bare) ?? false))
        }
    }

    /// A hit's text around its first match, the matched words in bold.
    static func snippet(_ text: String, _ needle: String) -> AttributedString {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        var shown = flat
        if let r = flat.range(of: needle, options: .caseInsensitive),
           flat.distance(from: flat.startIndex, to: r.lowerBound) > 40
        {
            shown = "…" + String(flat[flat.index(r.lowerBound, offsetBy: -30)...])
        }
        var out = AttributedString(shown)
        guard !needle.isEmpty else { return out }
        var from = out.startIndex
        while let r = out[from...].range(of: needle, options: .caseInsensitive) {
            out[r].inlinePresentationIntent = .stronglyEmphasized
            from = r.upperBound
        }
        return out
    }
}

/// The results in place of the list while the field has words.
struct ChatsSearchResults: View {
    let search: ChatsSearch
    let chats: [Chat]
    let onFound: (PeerLookup) -> Void
    @Environment(\.core) private var core

    var body: some View {
        let matched = search.chats(in: chats)
        let found = search.found.flatMap { f in matched.contains { $0.contact.id == f.linkId } ? nil : f }
        if !matched.isEmpty {
            Section(tr("searchSectionChats")) {
                ForEach(matched) { chat in
                    ZStack {
                        NavigationLink(value: chat) { EmptyView() }.opacity(0)
                        HStack(spacing: 12) {
                            Avatar(picture: chat.contact.picture, size: 40)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(chat.title).font(.body.weight(.semibold)).lineLimit(1)
                                if chat.agent == nil, let at = search.usernames[chat.contact.id] {
                                    Text("@" + at).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("search-chat-\(chat.contact.id.prefix(8))")
                }
            }
        }
        if let found {
            Section(tr("searchSectionGlobal")) {
                Button { onFound(found) } label: {
                    HStack(spacing: 12) {
                        Avatar(picture: Picture(drawn: found.drawn?.split(separator: "/").last.map(String.init),
                                                initials: Picture.initials(of: found.display ?? found.username)),
                               size: 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(found.display ?? "@" + found.username).font(.body.weight(.semibold)).lineLimit(1)
                            Text("@" + found.username).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Text(tr("foundMessage")).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("search-found")
            }
        }
        if !search.hits.isEmpty {
            Section(tr("searchSectionMessages")) {
                ForEach(search.hits) { hit in
                    hitRow(hit)
                }
                if search.next != nil {
                    Button(tr("searchMore")) { Task { await search.more(core: core) } }
                        .disabled(search.busy)
                        .accessibilityIdentifier("search-more")
                }
            }
        }
        if search.failed {
            Text(tr("searchFailed")).foregroundStyle(.secondary).accessibilityIdentifier("search-failed")
        } else if !search.busy, !search.query.isEmpty, matched.isEmpty, found == nil, search.hits.isEmpty {
            Text(tr("searchNothing"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("search-nothing")
        }
    }

    @ViewBuilder private func hitRow(_ hit: ChatsAPI.SearchHit) -> some View {
        let chat = chats.first { $0.contact.id == hit.linkId && $0.agent == nil }
        let name = chat?.title ?? hit.contact
        let row = HStack(alignment: .top, spacing: 12) {
            Avatar(picture: chat?.contact.picture ?? Picture(drawn: nil, initials: Picture.initials(of: name)), size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(hit.direction == "in" ? name : tr("searchYou"))
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(ChatListRow.time(Date(timeIntervalSince1970: Double(hit.ts) / 1000)))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(ChatsSearch.snippet(hit.text, search.query))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        if let chat {
            ZStack {
                NavigationLink(value: chat) { EmptyView() }.opacity(0)
                row
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("search-hit-\(hit.id.prefix(8))")
        } else {
            row.accessibilityElement(children: .combine).accessibilityIdentifier("search-hit-\(hit.id.prefix(8))")
        }
    }
}

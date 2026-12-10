// SPDX-License-Identifier: AGPL-3.0-only
// Search from a contact's card (Signal's Search): one field over this person's messages only, newest first with the
// matched words in bold. The node looks through its own history (`search` with `contact`, CONTROL §45); nothing leaves
// it. A hit opens the chat.

import SwiftUI

struct ContactSearchPage: View {
    let contactID: String
    let name: String
    let onOpen: () -> Void

    @Environment(\.core) private var core
    @State private var query = ""
    @State private var hits: [ChatsAPI.SearchHit] = []
    @State private var next: Int64?
    @State private var busy = false
    @State private var failed = false
    @State private var searched = ""

    var body: some View {
        List {
            ForEach(hits) { hit in
                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(hit.direction == "in" ? name : tr("searchYou"))
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(ChatListRow.time(Date(timeIntervalSince1970: Double(hit.ts) / 1000)))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text(ChatsSearch.snippet(hit.text, searched))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("contact-search-hit")
            }
            if next != nil {
                Button(tr("searchMore")) { Task { await search(more: true) } }
                    .disabled(busy)
            }
        }
        .overlay {
            if failed {
                ContentUnavailableView(tr("searchFailed"), systemImage: "exclamationmark.magnifyingglass")
            } else if !busy, !searched.isEmpty, hits.isEmpty {
                ContentUnavailableView(tr("searchNothing"), systemImage: "magnifyingglass")
                    .accessibilityIdentifier("contact-search-nothing")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(tr("cardSearch")))
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
            await search(more: false)
        }
    }

    private func search(more: Bool) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            hits = []
            next = nil
            searched = ""
            failed = false
            return
        }
        busy = true
        defer { busy = false }
        do {
            let page = try await core.searchMessages(q, contact: contactID, before: more ? next : nil)
            hits = more ? hits + page.results : page.results
            next = page.nextBefore
            searched = q
            failed = false
        } catch {
            if !more { hits = [] }
            next = nil
            failed = true
        }
    }
}

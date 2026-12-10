// SPDX-License-Identifier: AGPL-3.0-only
// The archived chats (lib/ui/home/contact_list.dart `ArchivedChatsPage`): their rows with the same swipes and menu;
// Unarchive brings one back to the list. An archived chat stays here when a message comes (the Flutter phone app's
// rule, Signal's "keep archived").

import SwiftUI

struct ArchivedChatsView: View {
    let actions: ChatListActions
    @Environment(AppState.self) private var state
    @Environment(\.core) private var core

    var body: some View {
        let archived = state.chats.filter { !actions.rows.isHidden($0) && actions.isArchived($0) }
        List {
            ForEach(archived) { chat in
                ZStack {
                    NavigationLink(value: chat) { EmptyView() }.opacity(0)
                    ChatListRow(chat: chat, markedUnread: actions.rows.isMarkedUnread(chat))
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("chat-row")
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .chatRowActions(chat, actions, core: core)
            }
        }
        .listStyle(.plain)
        .overlay {
            if archived.isEmpty {
                ContentUnavailableView(tr("chatMenuArchive"), systemImage: "archivebox")
            }
        }
        .navigationTitle(tr("chatMenuArchive"))
        .navigationBarTitleDisplayMode(.inline)
        .chatDeleteConfirmation(actions)
        .accessibilityIdentifier("archived-page")
    }
}

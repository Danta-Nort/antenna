// SPDX-License-Identifier: AGPL-3.0-only
// A chat row's actions, as Signal's and the Flutter phone app's (lib/ui/home/chat_row_actions.dart), one implementation
// for the swipes, the long-press menu and Select: right swipe Read/Unread and Pin/Unpin, left swipe Mute/Unmute, Delete
// and Archive; a full swipe does the first action of its side. Read is the core's `mark_read` without `seen` (a list
// action sends no read receipt, CONTROL §44), mute is `chat_set {notify}`, an agent chat's archive is `chat_set
// {archived}`; pin, a person chat's archive and "marked unread" are the phone's own (ChatListRows). Delete removes the
// contact with the usual confirmation and the PIN (`revoke`); an agent chat has no Delete of its own (it is part of the
// contact).

import SwiftUI

@MainActor
@Observable
final class ChatListActions {
    @ObservationIgnored let state: AppState
    @ObservationIgnored let rows: ChatListRows
    /// The chats a Delete asks about (the confirmation dialog).
    var deleting: [Chat] = []
    /// The PIN for Delete.
    var ask: OwnerAsk?
    var error: String?
    /// Bumps on every done action (haptics).
    var done = 0

    init(state: AppState, rows: ChatListRows = .shared) {
        self.state = state
        self.rows = rows
    }

    private var core: any CoreCalling { state.core }

    func isUnread(_ chat: Chat) -> Bool { chat.unread > 0 || rows.isMarkedUnread(chat) }
    func isPinned(_ chat: Chat) -> Bool { rows.isPinned(chat) }
    func isArchived(_ chat: Chat) -> Bool { rows.isArchived(chat) }
    func canDelete(_ chat: Chat) -> Bool { chat.agent == nil }

    /// Read: the unread messages turn read here (no receipt) and the mark goes; a read chat gets the mark.
    func toggleRead(_ chat: Chat) async {
        if isUnread(chat) {
            rows.setMarkedUnread(chat, false)
            if chat.unread > 0 { await markRead([chat]) }
        } else {
            rows.setMarkedUnread(chat, true)
        }
        done += 1
    }

    /// The core's `mark_read` up to each chat's latest message, without `seen`.
    func markRead(_ chats: [Chat]) async {
        for chat in chats {
            rows.setMarkedUnread(chat, false)
            guard chat.unread > 0, let seq = chat.last?.seq, seq > 0 else { continue }
            try? await core.markRead(contact: chat.contact.id, agent: chat.agent, upTo: seq, seen: false)
        }
        await state.reload()
    }

    func togglePin(_ chat: Chat) {
        rows.setPinned(chat, !isPinned(chat))
        done += 1
    }

    func toggleMute(_ chat: Chat) async {
        await setMuted([chat], !chat.muted)
    }

    func setMuted(_ chats: [Chat], _ muted: Bool) async {
        for chat in chats {
            do {
                try await core.chatSet(contact: chat.contact.id, agent: chat.agent, notify: muted ? "off" : "default")
            } catch {
                self.error = contactsErrorText(error)
            }
        }
        await state.reload()
        done += 1
    }

    func toggleArchive(_ chat: Chat) async {
        await setArchived([chat], !isArchived(chat))
    }

    /// A person chat in the phone's own list; an agent chat in the core.
    func setArchived(_ chats: [Chat], _ on: Bool) async {
        var core = false
        for chat in chats {
            if chat.agent != nil {
                core = true
                do {
                    try await self.core.chatSet(contact: chat.contact.id, agent: chat.agent, archived: on)
                } catch {
                    self.error = contactsErrorText(error)
                }
            } else {
                rows.setArchived(chat, on)
            }
        }
        if core { await state.reload() }
        done += 1
    }

    /// Asks first (a dialog: the contact alone, or with its history), then the PIN.
    func askDelete(_ chats: [Chat]) {
        let people = chats.filter(canDelete)
        guard !people.isEmpty else { return }
        deleting = people
    }

    var deleteTitle: String {
        if deleting.count == 1, let c = deleting.first { return tr("cardRevokeTitle", ["name": c.contact.label]) }
        return tr("msgSelectedCount", ["count": deleting.count])
    }

    func delete(history: Bool) {
        let chats = deleting
        deleting = []
        guard !chats.isEmpty else { return }
        ask = OwnerAsk(action: deleteTitleFor(chats)) { [weak self] pw in
            guard let self else { return nil }
            var failure: String?
            for chat in chats {
                do {
                    try await self.core.contactRevoke(chat.contact.id, deleteHistory: history, password: pw)
                    self.rows.forget(contact: chat.contact.id)
                } catch {
                    failure = contactsErrorText(error)
                    break
                }
            }
            await self.state.reload()
            self.done += 1
            return failure
        }
    }

    private func deleteTitleFor(_ chats: [Chat]) -> String {
        if chats.count == 1, let c = chats.first { return tr("cardRevokeTitle", ["name": c.contact.label]) }
        return tr("msgSelectedCount", ["count": chats.count])
    }
}

extension View {
    /// The row's swipes and its long-press menu with the peek (a preview of the last messages, nothing marked read).
    func chatRowActions(_ chat: Chat, _ actions: ChatListActions, core: any CoreCalling) -> some View {
        modifier(ChatRowActionsModifier(chat: chat, actions: actions, core: core))
    }

    /// Delete's question and the PIN on the screen that shows rows; [active]: it is the one on top (the list under a
    /// pushed Archived page stays quiet, so one dialog shows).
    func chatDeleteConfirmation(_ actions: ChatListActions, active: Bool = true) -> some View {
        modifier(ChatDeleteConfirmation(actions: actions, active: active))
    }
}

private struct ChatRowActionsModifier: ViewModifier {
    let chat: Chat
    let actions: ChatListActions
    let core: any CoreCalling

    func body(content: Content) -> some View {
        let unread = actions.isUnread(chat)
        let pinned = actions.isPinned(chat)
        let archived = actions.isArchived(chat)
        content
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { Task { await actions.toggleRead(chat) } } label: {
                    Label(tr(unread ? "chatActionRead" : "listFilterUnread"),
                          systemImage: unread ? "message" : "message.badge")
                }
                .tint(.blue)
                .accessibilityIdentifier(unread ? "row-action-read" : "row-action-unread")
                Button { actions.togglePin(chat) } label: {
                    Label(tr(pinned ? "chatMenuUnpin" : "chatMenuPin"), systemImage: pinned ? "pin.slash" : "pin")
                }
                .tint(.orange)
                .accessibilityIdentifier(pinned ? "row-action-unpin" : "row-action-pin")
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { Task { await actions.toggleMute(chat) } } label: {
                    Label(tr(chat.muted ? "chatActionUnmute" : "chatActionMute"),
                          systemImage: chat.muted ? "bell" : "bell.slash")
                }
                .tint(.indigo)
                .accessibilityIdentifier(chat.muted ? "row-action-unmute" : "row-action-mute")
                if actions.canDelete(chat) {
                    Button { actions.askDelete([chat]) } label: {
                        Label(tr("chatActionDelete"), systemImage: "trash")
                    }
                    .tint(.red)
                    .accessibilityIdentifier("row-action-delete")
                }
                Button { Task { await actions.toggleArchive(chat) } } label: {
                    Label(tr(archived ? "chatMenuUnarchive" : "chatMenuArchive"),
                          systemImage: archived ? "tray.and.arrow.up" : "archivebox")
                }
                .tint(.gray)
                .accessibilityIdentifier(archived ? "row-action-unarchive" : "row-action-archive")
            }
            .contextMenu {
                Button { Task { await actions.toggleRead(chat) } } label: {
                    Label(tr(unread ? "chatActionRead" : "listFilterUnread"),
                          systemImage: unread ? "message" : "message.badge")
                }
                .accessibilityIdentifier(unread ? "menu-read" : "menu-unread")
                Button { actions.togglePin(chat) } label: {
                    Label(tr(pinned ? "chatMenuUnpin" : "chatMenuPin"), systemImage: pinned ? "pin.slash" : "pin")
                }
                .accessibilityIdentifier(pinned ? "menu-unpin" : "menu-pin")
                Button { Task { await actions.toggleMute(chat) } } label: {
                    Label(tr(chat.muted ? "chatActionUnmute" : "chatActionMute"),
                          systemImage: chat.muted ? "bell" : "bell.slash")
                }
                .accessibilityIdentifier(chat.muted ? "menu-unmute" : "menu-mute")
                Button { Task { await actions.toggleArchive(chat) } } label: {
                    Label(tr(archived ? "chatMenuUnarchive" : "chatMenuArchive"),
                          systemImage: archived ? "tray.and.arrow.up" : "archivebox")
                }
                .accessibilityIdentifier(archived ? "menu-unarchive" : "menu-archive")
                if actions.canDelete(chat) {
                    Divider()
                    Button(role: .destructive) { actions.askDelete([chat]) } label: {
                        Label(tr("chatActionDelete"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("menu-delete")
                }
            } preview: {
                ChatPeek(chat: chat, core: core)
            }
    }
}

private struct ChatDeleteConfirmation: ViewModifier {
    @Bindable var actions: ChatListActions
    let active: Bool

    func body(content: Content) -> some View {
        content
            .confirmationDialog(actions.deleteTitle,
                                isPresented: Binding(get: { active && !actions.deleting.isEmpty },
                                                     set: { if !$0 { actions.deleting = [] } }),
                                titleVisibility: .visible)
            {
                Button(tr("cardRevoke"), role: .destructive) { actions.delete(history: false) }
                    .accessibilityIdentifier("row-delete-confirm")
                Button(tr("cardRevokeHistory"), role: .destructive) { actions.delete(history: true) }
                    .accessibilityIdentifier("row-delete-history")
                Button(tr("commonCancel"), role: .cancel) { actions.deleting = [] }
            } message: {
                Text(tr("cardRevokeBody"))
            }
            .ownerPrompt(Binding(get: { active ? actions.ask : nil }, set: { actions.ask = $0 }),
                         error: Binding(get: { actions.error }, set: { actions.error = $0 }))
            .alert(actions.error ?? "", isPresented: Binding(get: { active && actions.error != nil },
                                                             set: { if !$0 { actions.error = nil } }))
            {
                Button(tr("commonClose"), role: .cancel) { actions.error = nil }
            }
            .sensoryFeedback(.success, trigger: actions.done)
    }
}

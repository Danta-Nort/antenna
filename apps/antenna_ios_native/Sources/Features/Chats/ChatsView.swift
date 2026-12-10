// SPDX-License-Identifier: AGPL-3.0-only
// The chat list as Messages, Signal and Telegram draw it on iOS: a large title that shrinks on scroll, the system
// search field, pull to refresh, rows with the picture, the contact's name (never the core's placeholder label), the
// time, two lines of the last message and the unread count. Note to Self is pinned first (D-196), then the Archived
// row when anything is archived, then the pinned chats and the rest. Swipes, the long-press menu with its peek and
// Select (several rows at once) share one set of actions (ChatRowActions.swift). The search field finds chats, a person
// by @name and messages through the core (ChatsSearch.swift). The top bar's QR button scans an invite. The list is
// AppState's, kept current by the subscription.

import SwiftUI

struct ChatsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ChatsList(state: state)
    }
}

/// A person a typed @name found, to add.
private struct FoundName: Identifiable {
    let name: String
    var id: String { name }
}

private struct ChatsList: View {
    let state: AppState
    @Environment(\.core) private var core
    @Environment(Folders.self) private var folders: Folders?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var actions: ChatListActions
    @State private var notes = NotesModel()
    @State private var search = ChatsSearch()
    @State private var query = ""
    @State private var unreadOnly = false
    @State private var folder = FolderID.all
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<String>()
    @State private var notesOpen = false
    @State private var archivedOpen = false
    @State private var scanning = false
    @State private var scanSaid: String?
    @State private var selfNotice: [ChatsAPI.ContactInfo]?
    @State private var found: FoundName?

    init(state: AppState) {
        self.state = state
        _actions = State(initialValue: ChatListActions(state: state))
    }

    private var rows: ChatListRows { actions.rows }
    private var editing: Bool { editMode.isEditing }

    /// Every chat the list may show (a contact the phone hid is gone).
    private var all: [Chat] { state.chats.filter { !rows.isHidden($0) } }

    private var archived: [Chat] { all.filter { actions.isArchived($0) } }

    /// The list's rows: not archived, the filter's, the folder's; pinned ones first in All, the latest pinned on top.
    private var shown: [Chat] {
        let list = all.filter { chat in
            !actions.isArchived(chat) && (!unreadOnly || actions.isUnread(chat))
        }
        let inFolder = folders?.filter(list, in: folder) { "link:\($0.contact.id)" } ?? list
        guard folder == FolderID.all else { return inFolder }
        let order = Dictionary(rows.pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let pinned = inFolder.filter { order[ChatListRows.row(of: $0)] != nil }
            .sorted { order[ChatListRows.row(of: $0)]! < order[ChatListRows.row(of: $1)]! }
        return pinned + inFolder.filter { order[ChatListRows.row(of: $0)] == nil }
    }

    private var selected: [Chat] { all.filter { selection.contains($0.id) } }

    var body: some View {
        // Selection only while choosing chats: outside it a tap opens the chat with the system's brief highlight,
        // which fades on the way back (owner, build 264450000: the last chat stayed grey in the list)
        List(selection: editing ? $selection : nil) {
            if !query.isEmpty {
                ChatsSearchResults(search: search, chats: all) { found = FoundName(name: $0.username) }
            } else {
                top
                ForEach(shown) { chat in
                    // No disclosure chevron, as in Messages, Signal and WhatsApp: the row is the link, its indicator hidden
                    ZStack {
                        NavigationLink(value: chat) { EmptyView() }.opacity(0)
                        ChatListRow(chat: chat, pinned: rows.isPinned(chat), markedUnread: rows.isMarkedUnread(chat))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("chat-row")
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .chatRowActions(chat, actions, core: core)
                }
            }
        }
        .listStyle(.plain)
        .environment(\.editMode, $editMode)
        .animation(reduceMotion ? nil : .default, value: shown.map(\.id))
        .overlay {
            if state.loaded && state.chats.isEmpty && query.isEmpty && notes.supported != true {
                ContentUnavailableView(tr("listEmptyTitle"), systemImage: "bubble.left.and.bubble.right",
                                       description: Text(tr("listEmptyBody")))
            }
        }
        .refreshable {
            await state.reload()
            await notes.load(core: core)
        }
        .safeAreaInset(edge: .top) {
            if folders != nil, query.isEmpty, !editing {
                VStack(spacing: 6) {
                    FoldersBar(selection: $folder)
                    ApprovalsBanner()
                }
            }
        }
        .onChange(of: state.chats, initial: true) { _, chats in
            folders?.setUnread(Dictionary(chats.map { ("link:\($0.contact.id)", $0.muted ? 0 : $0.unread) }, uniquingKeysWith: { $0 + $1 }))
            // A selected chat that is gone (deleted) leaves the selection
            let ids = Set(chats.map(\.id))
            if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
        }
        // Opening a chat ends its "marked unread"
        .onChange(of: state.openChatID) { _, id in
            if let id { rows.opened(id) }
        }
        .onChange(of: editMode.isEditing) { _, on in
            if !on { selection = [] }
        }
        .navigationTitle(editing ? tr("msgSelectedCount", ["count": selection.count]) : tr("navChats"))
        .searchable(text: $query, prompt: tr("listSearchHint"))
        .task(id: query) { await search.changed(query, core: core) }
        .toolbar { toolbar }
        .toolbar(editing ? .hidden : .automatic, for: .tabBar)
        .navigationDestination(isPresented: $notesOpen) { NotesView(model: notes) }
        .navigationDestination(isPresented: $archivedOpen) { ArchivedChatsView(actions: actions) }
        .chatDeleteConfirmation(actions, active: !archivedOpen)
        .qrScanner(isPresented: $scanning, prompt: tr("addContactScanHint")) { text in
            guard let text else { return }
            if !LinkRouter.shared.handle(text: text, scanned: true) { scanSaid = tr("phoneScanNotInvite") }
        }
        .alert(scanSaid ?? "", isPresented: Binding(get: { scanSaid != nil }, set: { if !$0 { scanSaid = nil } })) {
            Button(tr("commonClose"), role: .cancel) { scanSaid = nil }
        }
        .sheet(item: $found) { f in AddContactView(username: f.name, asSheet: true, onOpenChat: nil) }
        .sheet(isPresented: Binding(get: { selfNotice != nil }, set: { if !$0 { selfNotice = nil } })) {
            SelfNoticeSheet(contacts: selfNotice ?? [])
        }
        .task {
            notes.follow(core: core)
            await notes.load(core: core)
        }
        .task(id: state.loaded) {
            guard state.loaded, let list = await SelfNoticeStore.check(core: core) else { return }
            selfNotice = list
        }
    }

    /// Note to Self, then the Archived row: in All only, not while selecting.
    @ViewBuilder private var top: some View {
        // The phone's offline delivery waits for one Face ID touch (opened with Face ID, no PIN to confirm it)
        if PushRegistration.shared.mailboxDefaultPending {
            Button {
                Task { _ = await PushRegistration.shared.turnOnMailboxDefault(reason: tr("mailboxEnable")) }
            } label: {
                Label(tr("mailboxEnable"), systemImage: "faceid")
            }
            .accessibilityIdentifier("mailbox-default")
            .selectionDisabled()
        }
        if folder == FolderID.all, !editing, !unreadOnly {
            if notes.supported == true {
                Button { notesOpen = true } label: { NotesRow(model: notes).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .accessibilityIdentifier("notes-row")
                    .selectionDisabled()
            }
            if !archived.isEmpty {
                Button { archivedOpen = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "archivebox")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 54)
                        Text(tr("chatsArchivedSection", ["count": archived.count]))
                            .font(.body.weight(.semibold))
                        Spacer(minLength: 0)
                        let unread = archived.reduce(0) { $0 + ($1.muted ? 0 : $1.unread) }
                        if unread > 0 {
                            Text("\(unread)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chats-archived-row")
                .selectionDisabled()
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if editing {
                Button(tr("commonDone")) { editMode = .inactive }
                    .accessibilityIdentifier("chats-select-done")
            } else {
                Menu {
                    Toggle(isOn: $unreadOnly) { Label(tr("listFilterUnread"), systemImage: "message.badge") }
                    Button { editMode = .active } label: {
                        Label(tr("msgActionSelect"), systemImage: "checkmark.circle")
                    }
                    .accessibilityIdentifier("chats-select")
                } label: {
                    Image(systemName: unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                }
                .accessibilityLabel(tr("chatMenuTooltip"))
                .accessibilityIdentifier("chats-menu")
            }
        }
        if !editing {
            ToolbarItem(placement: .topBarTrailing) {
                Button { scanning = true } label: { Image(systemName: "qrcode.viewfinder") }
                    .accessibilityLabel(tr("phoneScanQr"))
                    .accessibilityIdentifier("chats-scan")
            }
        }
        if editing {
            ToolbarItemGroup(placement: .bottomBar) {
                let chosen = selected
                // Symbols (their words for VoiceOver and a long press): four words did not fit the bar at the larger
                // default text, and Delete went into its overflow menu
                Button(tr("chatActionRead"), systemImage: "envelope.open") {
                    Task { await actions.markRead(chosen); editMode = .inactive }
                }
                    .disabled(!chosen.contains { actions.isUnread($0) })
                    .accessibilityIdentifier("bulk-read")
                Spacer()
                Button(tr("chatActionMute"), systemImage: "bell.slash") {
                    Task { await actions.setMuted(chosen, true); editMode = .inactive }
                }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("bulk-mute")
                Spacer()
                Button(tr("chatMenuArchive"), systemImage: "archivebox") {
                    Task { await actions.setArchived(chosen, true); editMode = .inactive }
                }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("bulk-archive")
                Spacer()
                Button(tr("chatActionDelete"), systemImage: "trash", role: .destructive) {
                    actions.askDelete(chosen)
                    editMode = .inactive
                }
                .disabled(!chosen.contains(where: actions.canDelete))
                .accessibilityIdentifier("bulk-delete")
            }
        }
    }
}

struct ChatListRow: View {
    let chat: Chat
    var pinned = false
    /// Marked unread by the owner: a dot until the chat is opened.
    var markedUnread = false
    /// At the accessibility sizes the name gets the whole line and the time goes under it (Mail, Messages), so neither
    /// is cut to a letter or two.
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let large = textSize.isAccessibilitySize
        HStack(alignment: .top, spacing: 12) {
            Avatar(picture: chat.contact.picture, size: 54)
            VStack(alignment: .leading, spacing: 2) {
                if large {
                    Text(chat.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                    HStack(alignment: .firstTextBaseline) {
                        mutedMark
                        timeText
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(chat.title)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        mutedMark
                        Spacer(minLength: 8)
                        timeText
                    }
                }
                HStack(alignment: .top) {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(large ? 3 : 2, reservesSpace: !large)
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 4) {
                        if chat.unread > 0 {
                            Text("\(chat.unread)")
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(chat.muted ? Color.gray : Color.accentColor))
                                .accessibilityIdentifier("unread-badge")
                        } else if markedUnread {
                            Circle().fill(Color.accentColor).frame(width: 12, height: 12)
                                .accessibilityLabel(tr("listFilterUnread"))
                                .accessibilityIdentifier("row-marked-unread")
                        }
                        if pinned {
                            Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                                .accessibilityLabel(tr("chatMenuPin"))
                                .accessibilityIdentifier("row-pinned")
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var mutedMark: some View {
        if chat.muted {
            Image(systemName: "bell.slash.fill").font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel(tr("chatActionMute"))
                .accessibilityIdentifier("row-muted")
        }
    }

    @ViewBuilder private var timeText: some View {
        if let at = chat.last?.at {
            Text(Self.time(at))
                .font(.subheadline)
                .foregroundStyle(chat.unread > 0 || markedUnread ? Color.accentColor : .secondary)
        }
    }

    private var preview: String {
        // A person chat with an unsent draft shows it first, as the Flutter list does (Features/Chat/ChatDrafts.swift)
        if chat.agent == nil, let draft = ChatDrafts.shared.line(contact: chat.contact.id) { return draft }
        guard let m = chat.last else { return "" }
        let text = m.kind == "file" ? tr("listPreviewFile", ["name": m.text]) : m.text
        if let agent = m.viaAgent, !m.outgoing { return "\(agent): \(text)" }
        return m.outgoing ? tr("listPreviewYou", ["text": text]) : text
    }

    static func time(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return tr("dateYesterdayShort") }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

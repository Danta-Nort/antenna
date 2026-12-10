// SPDX-License-Identifier: AGPL-3.0-only
// The contact page (phone_card.dart, closeness_picker.dart), as a native page in the look of Contacts and Signal's
// card: one card for anyone (ProfileSubject.swift), never an empty screen. The big picture, the name (Edit renames: the
// nickname only the owner sees, no PIN), the @name (tap copies, Share passes it on), the verified mark, then the round
// actions the person's state allows: a contact gets Message, Voice, Video, Mute and Search; a message request Accept,
// Decline and Block; someone with no link here Add to contacts. Under them what is known: how the link was made, since
// when, the groups in common. For a contact then "Verify security code", All media, how close the person is (Family,
// Close, Normal, Limited, Blocked: one tap, no PIN, CONTROL §42), the trust level (1–4 for people; 5, the owner's own
// computer, is shown as it is and chosen when pairing), then Block and Delete contact. A level change takes the PIN;
// closeness does not (it decides what the person may do to the owner's attention, never what their agents may do).

import SwiftUI
import UIKit

struct ContactPage: View {
    /// The contact's link ID (or its label, or a message request's ID); for someone with no link, any ID.
    let contactID: String
    /// What the screen that opened the card shows of the person: the card of someone with no link is made of it.
    var known: ProfileKnown?
    /// Opens the contact's media and files; `nil`: pushes the media area's `MediaPage`.
    var openMedia: ((String) -> Void)?
    /// The contact was deleted: the integrator closes its chat.
    var onDeleted: (() -> Void)?
    /// Message: opens the contact's chat (its link ID); `nil`: closes the page (it was opened from the chat).
    var onOpenChat: ((String) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var book = ContactsBook()
    @State private var ask: OwnerAsk?
    @State private var error: String?
    @State private var toast: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmBlock = false
    @State private var confirmDelete = false
    @State private var closenessBusy: ClosenessLevel?
    @State private var trustBusy: Int?
    @State private var success = 0
    @State private var copied = 0
    /// The person chat's notifications are off (`chats` → `notify`); nil until read.
    @State private var muted: Bool?
    /// The groups the owner is in with the person, by name; nil until read.
    @State private var groups: [String]?
    /// The message request behind a `request` contact (`requests`): how they came and when.
    @State private var request: PeerRequest?
    @State private var dropRequest: Bool?
    @State private var adding = false
    @State private var searching = false

    var body: some View {
        let subject = ProfileSubject.resolve(contactID, in: book.contacts)
        Group {
            switch subject {
            case .contact(let c): page(c)
            case .request(let c, let id): requestPage(c, requestID: id)
            case .stranger:
                if book.loaded { strangerPage } else { ProgressView() }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await book.load(core) }
        .task { await book.follow(core) }
        .task(id: subject.contact?.linkId) { await loadFacts(subject) }
        .ownerPrompt($ask, error: $error)
        .sensoryFeedback(.success, trigger: success)
        .sensoryFeedback(.selection, trigger: copied)
        .overlay(alignment: .bottom) { ContactsToast(text: $toast) }
        .onChange(of: error) { if let error { toast = error } }
        .sheet(isPresented: $adding) {
            AddContactView(username: known?.username, asSheet: true, onOpenChat: onOpenChat)
        }
        .navigationDestination(isPresented: $searching) {
            if let c = subject.contact {
                ContactSearchPage(contactID: c.linkId, name: c.displayName) { openChat(c.linkId) }
            }
        }
    }

    // MARK: The header every card has

    /// The picture, the name, the @name and one line of where the person stands, then the round actions.
    private func header<Actions: View>(picture: Picture, photo: UIImage?, name: String, username: String?,
                                       unknownName: Bool = false,
                                       @ViewBuilder status: () -> some View,
                                       @ViewBuilder actions: () -> Actions) -> some View
    {
        Section {
            VStack(spacing: 8) {
                ContactPicture(picture: picture, photo: photo, size: 104)
                Text(name)
                    .font(.title.weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("contact-name")
                if let u = username {
                    Button {
                        UIPasteboard.general.string = "@\(u)"
                        copied += 1
                        toast = tr("bubbleCopied")
                    } label: {
                        Label("@\(u)", systemImage: "doc.on.doc").labelStyle(TrailingIconLabel())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .accessibilityIdentifier("contact-username")
                } else if !unknownName {
                    Text(tr("usernameAtNotSet")).foregroundStyle(.tertiary)
                }
                status()
                QuickActionsRow { actions() }
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            // The round actions get the whole width, so five fit in one row as on Signal's card
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
        }
    }

    /// What is known: how the link was made, since when, the groups in common.
    @ViewBuilder
    private func facts(via: (text: String, symbol: String)?, since: Date?, sinceKey: String) -> some View {
        Section {
            if let via {
                Label(via.text, systemImage: via.symbol)
                    .accessibilityIdentifier("contact-via")
            }
            if let since {
                Label(tr(sinceKey, ["date": since.formatted(date: .long, time: .omitted)]), systemImage: "calendar")
                    .accessibilityIdentifier("contact-since")
            }
            if let groups {
                Label(groups.isEmpty ? tr("chatCardNoGroups")
                      : tr("chatCardGroups", ["groups": groups.joined(separator: ", ")]),
                      systemImage: "person.3")
                    .accessibilityIdentifier("contact-groups")
            }
        }
    }

    // MARK: A contact

    private func page(_ c: PeerContact) -> some View {
        let blocked = c.level == .blocked
        return List {
            header(picture: book.picture(c), photo: book.photo(c.linkId), name: c.displayName,
                   username: c.shownUsername)
            {
                ContactVerifiedMark(verified: c.isVerified, scanned: c.via == "qr")
                    .accessibilityIdentifier("contact-verified")
                if c.state == "requested" {
                    Text(c.shownName.map { tr("chatAwaitingAcceptance", ["name": $0]) }
                         ?? tr("chatAwaitingAcceptanceNoName"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("contact-awaiting")
                }
            } actions: {
                // Signal's and Contacts' quick actions: Message, the calls (not to an agent), Mute, Search
                QuickAction(symbol: "message.fill", title: tr("foundMessage"), id: "contact-message") {
                    openChat(c.linkId)
                }
                if c.peerKind != "agent" && c.isActive {
                    QuickAction(symbol: "phone.fill", title: tr("cardVoice"), id: "contact-voice") {
                        startCall(c, video: false)
                    }
                    QuickAction(symbol: "video.fill", title: tr("cardVideo"), id: "contact-video") {
                        startCall(c, video: true)
                    }
                }
                QuickAction(symbol: muted == true ? "bell.slash.fill" : "bell.fill",
                            title: tr(muted == true ? "chatActionUnmute" : "chatActionMute"), id: "contact-mute") {
                    Task { await toggleMute(c) }
                }
                QuickAction(symbol: "magnifyingglass", title: tr("cardSearch"), id: "contact-search") {
                    searching = true
                }
            }

            // "Scanned in person" is already the verified mark's line
            facts(via: c.via == "qr" && c.isVerified ? nil : c.viaLine, since: c.since, sinceKey: "contactSince")

            Section {
                NavigationLink {
                    VerifyView(contactID: c.linkId, name: c.displayName,
                               onChanged: { Task { await book.load(core) } },
                               onDelete: { confirmDelete = true })
                } label: {
                    LabeledContent {
                        Text(c.isVerified ? tr("verifyVerified") : tr("verifyNotVerified"))
                    } label: {
                        Label(tr("verifyTitle"), systemImage: "checkmark.shield")
                    }
                }
                .accessibilityIdentifier("contact-verify")
                if let u = c.shownUsername {
                    ShareLink(item: "@\(u)") {
                        Label(tr("myQrShare"), systemImage: "square.and.arrow.up")
                    }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("contact-share")
                }
                Group {
                    if let openMedia {
                        Button { openMedia(c.linkId) } label: {
                            Label(tr("cardAllMedia"), systemImage: "photo.on.rectangle")
                        }
                        .foregroundStyle(.primary)
                    } else {
                        NavigationLink {
                            MediaPage(contactID: c.linkId, trusted: c.trust >= 3)
                        } label: {
                            Label(tr("cardAllMedia"), systemImage: "photo.on.rectangle")
                        }
                    }
                }
                .accessibilityIdentifier("contact-media")
            }

            if c.isActive && c.closeness != nil {
                Section {
                    ForEach(ClosenessLevel.picker) { level in
                        LevelPickRow(name: level.name, line: level.line, symbol: level.symbol,
                                     selected: c.level == level, busy: closenessBusy == level,
                                     danger: level == .blocked)
                        {
                            Task { await setCloseness(c, level) }
                        }
                        .accessibilityIdentifier("closeness-\(level.rawValue)")
                    }
                } header: {
                    Text(tr("closenessTitle"))
                }
            }

            Section {
                if c.trust == 5 {
                    LevelPickRow(name: tr("trustSelfName"), line: tr("trustSelfMeaning"), symbol: "infinity",
                                 selected: true, busy: false, danger: false, action: nil)
                }
                ForEach(TrustLevels.people, id: \.self) { level in
                    LevelPickRow(name: TrustLevels.name(level), line: TrustLevels.line(level), symbol: "\(level).circle",
                                 selected: c.trust == level, busy: trustBusy == level, danger: false)
                    {
                        setTrust(c, level)
                    }
                    .accessibilityIdentifier("trust-\(level)")
                }
            } header: {
                Text(tr("cardTrust"))
            }

            // An own computer (level 5): what it may save here and where (Features/Media/FilePrefs.swift)
            if c.trust >= 5 { FilePrefsSection(contactID: c.linkId) }

            Section {
                Button(blocked ? tr("cardUnblockUser") : tr("cardBlockUser"), systemImage: "nosign",
                       role: blocked ? nil : .destructive)
                {
                    if blocked { Task { await setCloseness(c, .normal) } } else { confirmBlock = true }
                }
                .accessibilityIdentifier(blocked ? "contact-unblock" : "contact-block")
                Button(tr("cardDeleteContact"), systemImage: "person.badge.minus", role: .destructive) {
                    confirmDelete = true
                }
                .accessibilityIdentifier("contact-delete")
            }
        }
        .accessibilityIdentifier("contact-card")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(tr("commonEdit")) {
                    newName = c.ownerNamed ? c.label : ""
                    renaming = true
                }
                .accessibilityIdentifier("contact-edit")
            }
        }
        .alert(tr("cardRename"), isPresented: $renaming) {
            TextField(tr("cardContactName"), text: $newName)
                .accessibilityIdentifier("contact-rename-field")
            Button(tr("commonCancel"), role: .cancel) {}
            Button(tr("commonSave")) { Task { await rename(c) } }
                .accessibilityIdentifier("contact-rename-save")
        } message: {
            Text(tr("cardRenameTooltip"))
        }
        .confirmationDialog(tr("cardBlockUser"), isPresented: $confirmBlock, titleVisibility: .hidden) {
            Button(tr("cardBlockUser"), role: .destructive) { Task { await setCloseness(c, .blocked) } }
                .accessibilityIdentifier("contact-block-confirm")
        } message: {
            Text(tr("closenessBlockedLine"))
        }
        .confirmationDialog(tr("cardRevokeTitle", ["name": c.displayName]), isPresented: $confirmDelete,
                            titleVisibility: .visible)
        {
            Button(tr("cardRevoke"), role: .destructive) { delete(c, history: false) }
                .accessibilityIdentifier("contact-delete-confirm")
            Button(tr("cardRevokeHistory"), role: .destructive) { delete(c, history: true) }
        } message: {
            Text(tr("cardRevokeBody"))
        }
    }

    // MARK: A message request

    private func requestPage(_ c: PeerContact, requestID: String) -> some View {
        let name = request?.shownName ?? c.shownName ?? tr("requestNoName")
        return List {
            header(picture: book.picture(c), photo: book.photo(c.linkId), name: name,
                   username: request?.username ?? c.shownUsername, unknownName: true)
            {
                Label(tr("requestTitle"), systemImage: "tray")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("contact-request")
            } actions: {
                QuickAction(symbol: "person.crop.circle.badge.checkmark", title: tr("requestAccept"),
                            id: "contact-accept") { accept(requestID, name: name) }
                QuickAction(symbol: "xmark", title: tr("requestDecline"), id: "contact-decline") {
                    dropRequest = false
                }
                QuickAction(symbol: "nosign", title: tr("requestBlock"), id: "contact-request-block") {
                    dropRequest = true
                }
            }
            if let r = request {
                Section {
                    Text(r.whoLine).font(.subheadline).foregroundStyle(.secondary)
                    if r.nameLikeContact == true {
                        Label(tr("requestNotYourContact", ["name": r.shownName]),
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            }
            facts(via: request.map { r in (text: r.howLine, symbol: r.via == "username" ? "at" : "link") } ?? c.viaLine,
                  since: request.map { Date(timeIntervalSince1970: Double($0.createdMs) / 1000) } ?? c.since,
                  sinceKey: "contactRequestSince")
            Section {
                Text(tr("requestSilent")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("contact-card")
        .confirmationDialog(dropRequest == true ? tr("requestBlockTitle", ["name": name])
                            : tr("requestDeclineTitle", ["name": name]),
                            isPresented: Binding(get: { dropRequest != nil }, set: { if !$0 { dropRequest = nil } }),
                            titleVisibility: .visible)
        {
            let block = dropRequest == true
            Button(block ? tr("requestBlock") : tr("requestDecline"), role: .destructive) {
                Task { await drop(requestID, block: block) }
            }
            .accessibilityIdentifier("contact-request-drop-confirm")
        } message: {
            Text(dropRequest == true ? tr("requestBlockBody") : tr("requestDeclineBody"))
        }
    }

    // MARK: Someone with no link here

    private var strangerPage: some View {
        let name = known?.name.flatMap { $0.isEmpty ? nil : $0 } ?? tr("requestNoName")
        return List {
            header(picture: known?.picture ?? .contactsPicture(drawn: nil, name: name), photo: nil, name: name,
                   username: known?.username, unknownName: true)
            {
                Label(tr("groupNotContact"), systemImage: "person.crop.circle.badge.questionmark")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("contact-not-contact")
            } actions: {
                QuickAction(symbol: "person.crop.circle.badge.plus", title: tr("contactAddToContacts"),
                            id: "contact-add") { adding = true }
            }
            if let known, !known.groups.isEmpty {
                Section {
                    Label(tr("chatCardGroups", ["groups": known.groups.joined(separator: ", ")]),
                          systemImage: "person.3")
                        .accessibilityIdentifier("contact-groups")
                }
            }
            Section {
                Text(tr("contactStrangerLine")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("contact-card")
    }

    // MARK: Actions

    private func openChat(_ linkId: String) {
        if let onOpenChat { onOpenChat(linkId) } else { dismiss() }
    }

    /// The mute state of the person chat, the groups in common and, for a request, the request itself.
    private func loadFacts(_ subject: ProfileSubject) async {
        guard let c = subject.contact else { return }
        if case .request(_, let id) = subject {
            request = (try? await core.requestsList())?.requests.first { $0.id == id }
        } else if let chat = (try? await core.chats())?.first(where: { $0.linkId == c.linkId && $0.agent == nil }) {
            muted = chat.notify == "off"
        } else {
            muted = false
        }
        if let list = try? await core.groupList() {
            groups = list.filter { $0.isMember && $0.members.contains { $0.linkId == c.linkId } }.map(\.name)
        }
    }

    /// The person chat's notifications off, or back to the default (as the chat list's Mute).
    private func toggleMute(_ c: PeerContact) async {
        let on = !(muted ?? false)
        do {
            try await core.chatSet(contact: c.linkId, notify: on ? "off" : "default")
            muted = on
            success += 1
        } catch {
            self.error = contactsErrorText(error)
        }
    }

    private func accept(_ requestID: String, name: String) {
        ask = OwnerAsk(action: tr("requestAcceptAction", ["name": name])) { pw in
            do {
                let linked = try await core.requestAccept(requestID, trust: 2, password: pw)
                success += 1
                await book.load(core)
                if let onOpenChat { onOpenChat(linked.linkId) }
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }

    private func drop(_ requestID: String, block: Bool) async {
        do {
            _ = block ? try await core.requestBlock(requestID) : try await core.requestDecline(requestID)
            success += 1
            onDeleted?()
            dismiss()
        } catch {
            self.error = contactsErrorText(error)
        }
    }

    /// The same request the chat header's call buttons make: CallManager starts the call.
    private func startCall(_ c: PeerContact, video: Bool) {
        let conversation = Conversation.contact(id: c.linkId, name: c.displayName, picture: book.picture(c))
        NotificationCenter.default.post(name: .chatStartCall, object: conversation, userInfo: ["video": video])
    }

    private func setCloseness(_ c: PeerContact, _ level: ClosenessLevel) async {
        guard c.level != level else { return }
        closenessBusy = level
        defer { closenessBusy = nil }
        do {
            let r = try await core.closenessSet(c.linkId, level: level)
            if let updated = r.contacts.first(where: { $0.linkId == c.linkId }) {
                book.replace(updated)
            } else {
                var copy = c
                copy.closeness = level.rawValue
                book.replace(copy)
            }
            success += 1
        } catch {
            self.error = contactsErrorText(error)
        }
    }

    private func setTrust(_ c: PeerContact, _ level: Int) {
        guard level != c.trust else { return }
        let action = tr("trustChangeAction", ["name": c.displayName, "before": c.trust, "after": level])
        ask = OwnerAsk(action: action) { pw in
            trustBusy = level
            defer { trustBusy = nil }
            do {
                try await core.contactTrust(c.linkId, level: level, password: pw)
                var copy = c
                copy.trust = level
                book.replace(copy)
                success += 1
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }

    private func rename(_ c: PeerContact) async {
        let label = newName.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label != c.label else { return }
        do {
            try await core.contactRename(c.linkId, label: label)
            var copy = c
            copy.label = label
            book.replace(copy)
            success += 1
        } catch {
            self.error = contactsErrorText(error)
        }
    }

    private func delete(_ c: PeerContact, history: Bool) {
        ask = OwnerAsk(action: tr("cardRevokeTitle", ["name": c.displayName])) { pw in
            do {
                try await core.contactRevoke(c.linkId, deleteHistory: history, password: pw)
                book.remove(c.linkId)
                success += 1
                onDeleted?()
                dismiss()
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }
}

/// One level of a list where one is chosen (the closeness and trust levels): its name and one line, a checkmark on the
/// chosen one, a spinner while the core works.
struct LevelPickRow: View {
    let name: String
    let line: String
    let symbol: String
    let selected: Bool
    let busy: Bool
    let danger: Bool
    let action: (() -> Void)?

    var body: some View {
        Button {
            if !selected { action?() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(danger ? Color.red : Color.accentColor)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .foregroundStyle(danger && selected ? Color.red : Color.primary)
                        .fontWeight(selected ? .semibold : .regular)
                    Text(line).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if busy {
                    ProgressView()
                } else if selected {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The title, then the icon (the @name with its copy mark).
struct TrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon.font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// A round quick action under the name, in glass, with its word under it (Signal's Message · Video · Audio). The circle
/// grows with the text size, up to half again.
struct QuickAction: View {
    let symbol: String
    let title: String
    let id: String
    let action: () -> Void
    @ScaledMetric(relativeTo: .title3) private var circle: CGFloat = 52

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: min(circle, 84), height: min(circle, 84))
                    .glassEffect(.regular.interactive(), in: .circle)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(minWidth: 56, maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }
}

/// The round actions in one row when they fit (Signal's card), else three to a row, so no word is cut at the largest
/// text sizes.
struct QuickActionsRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 6) { content }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 3),
                      spacing: 14) { content }
        }
    }
}

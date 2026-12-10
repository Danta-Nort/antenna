// SPDX-License-Identifier: AGPL-3.0-only
// A group's info (GROUPS.md §7; group_info.dart, group_info_members.dart, group_info_actions.dart, group_photo.dart),
// as Messages' and Signal's group details: its picture and name with the member count, All media, then the members
// with "You", "Creator", "Admin" and "Not in your contacts", then Mute, Leave and Block. Any admin renames the group
// (Edit), changes its photo (tap the picture), makes and unmakes admins and removes members (tap a member, D-197);
// only the creator (the group's sequencer) adds people, from the contacts or with a link for one person not in the
// contacts yet (D-155, D-197), and sees the requests to join under it. The core refuses anyone else anyway. The photo
// is picked and cropped in a circle (GroupPhotoPicker.swift). The page follows the `group` events.

import SwiftUI
import UIKit

struct GroupInfoView: View {
    let groupID: String
    /// Opens the group's media; `nil`: pushes the media area's `MediaPage`.
    var openMedia: ((String) -> Void)?
    /// Opens a member's contact page (its link ID); `nil`: pushes `ContactPage`.
    var openContact: ((String) -> Void)?

    @Environment(\.core) private var core
    @State private var group: GroupRecord?
    @State private var loaded = false
    @State private var book = ContactsBook()
    @State private var photo: UIImage?
    @State private var error: String?
    @State private var toast: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var photoMenu = false
    @State private var picking = false
    @State private var member: GroupMemberRecord?
    @State private var confirmRemove: GroupMemberRecord?
    @State private var confirmLeave = false
    @State private var confirmBlock = false
    @State private var adding = false
    @State private var share: ContactsSharedText?
    @State private var ask: OwnerAsk?
    @State private var success = 0
    @State private var pushed: ContactRoute?

    var body: some View {
        Group {
            if let g = group {
                page(g)
            } else if loaded {
                ContentUnavailableView(tr("groupInfoTitle"), systemImage: "person.3",
                                       description: error.map { Text($0) })
            } else {
                ProgressView()
            }
        }
        .navigationTitle(tr("groupInfoTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await load()
            await book.load(core)
        }
        .task {
            for await line in core.events() where line.kind == "group" {
                if line.body["group_id"]?.string == group?.groupId || group == nil { await load() }
            }
        }
        .ownerPrompt($ask, error: $error)
        .sensoryFeedback(.success, trigger: success)
        .overlay(alignment: .bottom) { ContactsToast(text: $toast) }
        .onChange(of: error) { if let error { toast = error } }
        .navigationDestination(item: $pushed) { r in ContactPage(contactID: r.id, known: r.known) }
    }

    /// A member's card: their contact page, or for one who is not a contact the card of what this group shows of them.
    private func showMember(_ m: GroupMemberRecord, in g: GroupRecord) {
        if let l = m.linkId, let openContact { openContact(l); return }
        pushed = ContactRoute(id: m.linkId ?? m.memberId,
                              known: ProfileKnown(name: m.linkId == nil ? (m.contact ?? tr("groupSomeone")) : nil,
                                                  groups: [g.name]))
    }

    private func page(_ g: GroupRecord) -> some View {
        let me = g.members.first(where: \.you)
        let admin = g.isMember && (g.isAdmin || (me?.isAdmin ?? false))
        return List {
            Section {
                VStack(spacing: 8) {
                    Button { if admin { photoMenu = true } } label: {
                        GroupCirclePicture(name: g.name, photo: photo, size: 104)
                    }
                    .buttonStyle(.plain)
                    .disabled(!admin)
                    .accessibilityLabel(tr("groupPhotoTitle"))
                    .accessibilityIdentifier("group-info-photo")
                    Text(g.name)
                        .font(.title.weight(.bold))
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("group-info-name")
                    Text(tr("groupMembersCount", ["count": g.members.count]))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("group-info-count")
                    if g.status == "joining" { Text(tr("groupJoining")).font(.footnote).foregroundStyle(.secondary) }
                    if g.status == "left" {
                        Text(tr("groupLeftNote")).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("group-info-left")
                    }
                    if g.isBlocked { Text(tr("groupBlockedNote")).font(.footnote).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            Section {
                Group {
                    if let openMedia {
                        Button { openMedia(g.groupId) } label: {
                            Label(tr("groupMediaTitle"), systemImage: "photo.on.rectangle")
                        }
                        .foregroundStyle(.primary)
                    } else {
                        NavigationLink {
                            MediaPage(groupID: g.groupId)
                        } label: {
                            Label(tr("groupMediaTitle"), systemImage: "photo.on.rectangle")
                        }
                    }
                }
                .accessibilityIdentifier("group-info-media")
                Toggle(isOn: Binding(get: { g.isMuted }, set: { on in Task { await set(g, muted: on) } })) {
                    Label(tr("groupMute"), systemImage: "bell.slash")
                }
                .accessibilityIdentifier("group-info-mute")
            }

            Section {
                if g.isMember && g.sequencer {
                    Button { adding = true } label: {
                        Label(tr("groupAddMembers"), systemImage: "person.badge.plus")
                    }
                    .accessibilityIdentifier("group-info-add")
                }
                ForEach(g.members) { m in
                    Button {
                        if admin && !m.you { member = m } else if !m.you { showMember(m, in: g) }
                    } label: {
                        MemberRow(m: m, book: book)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("group-member-\(m.memberId.prefix(8))")
                }
            } header: {
                Text(tr("groupMembersCount", ["count": g.members.count]))
            } footer: {
                if g.isMember && !g.sequencer, let c = g.creator {
                    Text(tr("groupOnlyCreatorAdds", ["name": memberName(c)]))
                }
            }

            if g.isMember && g.sequencer {
                Section {
                    Button { inviteLink(g) } label: {
                        Label(tr("groupInviteLink"), systemImage: "link")
                    }
                    .accessibilityIdentifier("group-info-link")
                    NavigationLink {
                        RequestsView(groupID: g.groupId)
                    } label: {
                        Label(tr("groupJoinRequests"), systemImage: "tray")
                    }
                    .accessibilityIdentifier("group-info-requests")
                } footer: {
                    Text(tr("groupInviteLinkHint"))
                }
            }

            Section {
                if g.isMember {
                    Button(tr("groupLeave"), systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        confirmLeave = true
                    }
                    .accessibilityIdentifier("group-info-leave")
                }
                Button(g.isBlocked ? tr("groupUnblock") : tr("groupBlock"), systemImage: "nosign",
                       role: g.isBlocked ? nil : .destructive)
                {
                    if g.isBlocked { Task { await set(g, blocked: false) } } else { confirmBlock = true }
                }
                .accessibilityIdentifier("group-info-block")
            }
        }
        .toolbar {
            if admin {
                ToolbarItem(placement: .primaryAction) {
                    Button(tr("commonEdit")) {
                        newName = g.name
                        renaming = true
                    }
                    .accessibilityIdentifier("group-info-edit")
                }
            }
        }
        .alert(tr("groupRename"), isPresented: $renaming) {
            TextField(tr("groupNameLabel"), text: $newName)
                .accessibilityIdentifier("group-rename-field")
            Button(tr("commonCancel"), role: .cancel) {}
            Button(tr("commonSave")) { Task { await rename(g) } }
                .accessibilityIdentifier("group-rename-save")
        }
        .confirmationDialog(tr("groupPhotoTitle"), isPresented: $photoMenu, titleVisibility: .visible) {
            Button(tr("groupPhotoChoose")) { picking = true }
                .accessibilityIdentifier("group-photo-choose")
            if g.photo != nil {
                Button(tr("groupPhotoRemove"), role: .destructive) { Task { await setPhoto(g, nil) } }
                    .accessibilityIdentifier("group-photo-remove")
            }
        }
        .croppedPhotoPicker(isPresented: $picking) { image in Task { await setPhoto(g, image) } }
        .confirmationDialog(member.map(memberName) ?? "", isPresented: Binding(get: { member != nil },
                                                                             set: { if !$0 { member = nil } }),
                            titleVisibility: .visible, presenting: member)
        { m in
            Button(tr("settingsSectionProfile")) { showMember(m, in: g) }
            if !m.isCreator {
                Button(m.isAdmin ? tr("groupDismissAdmin") : tr("groupMakeAdmin")) {
                    Task { await makeAdmin(g, m, !m.isAdmin) }
                }
                .accessibilityIdentifier("group-member-admin")
                Button(tr("groupRemove"), role: .destructive) { confirmRemove = m }
                    .accessibilityIdentifier("group-member-remove")
            }
        }
        .confirmationDialog(confirmRemove.map { tr("groupRemoveConfirm", ["name": memberName($0)]) } ?? "",
                            isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            titleVisibility: .visible, presenting: confirmRemove)
        { m in
            Button(tr("groupRemove"), role: .destructive) { Task { await remove(g, m) } }
                .accessibilityIdentifier("group-member-remove-confirm")
        }
        .confirmationDialog(tr("groupLeaveConfirm", ["name": g.name]), isPresented: $confirmLeave,
                            titleVisibility: .visible)
        {
            Button(tr("groupLeave"), role: .destructive) { Task { await leave(g) } }
                .accessibilityIdentifier("group-info-leave-confirm")
        }
        .confirmationDialog(tr("groupBlockConfirm", ["name": g.name]), isPresented: $confirmBlock,
                            titleVisibility: .visible)
        {
            Button(tr("groupBlock"), role: .destructive) { Task { await set(g, blocked: true) } }
        }
        .sheet(isPresented: $adding) {
            AddGroupMembers(group: g, book: book) { updated in
                group = updated
                success += 1
            }
        }
        .sheet(item: $share) { s in ContactsShareSheet(text: s.text).presentationDetents([.medium, .large]) }
    }

    private func memberName(_ m: GroupMemberRecord) -> String {
        if m.you { return tr("groupYou") }
        if let l = m.linkId, let c = book.contact(l) { return c.displayName }
        return m.contact ?? tr("groupSomeone")
    }

    private func load() async {
        do {
            let all = try await core.groupList()
            group = all.first { $0.groupId == groupID || $0.groupId.hasPrefix(groupID) }
            error = nil
        } catch {
            self.error = groupErrorText(error)
        }
        loaded = true
        if let id = group?.photo, let r = try? await core.picturePhoto(id: id),
           let data = Data(base64Encoded: r.dataBase64)
        {
            photo = UIImage(data: data)
        } else if group?.photo == nil {
            photo = nil
        }
    }

    private func apply(_ op: () async throws -> GroupRecord) async {
        do {
            group = try await op()
            error = nil
            success += 1
        } catch {
            self.error = groupErrorText(error)
        }
    }

    private func set(_ g: GroupRecord, muted: Bool? = nil, blocked: Bool? = nil) async {
        await apply { try await core.groupSet(g.groupId, muted: muted, blocked: blocked) }
    }

    private func rename(_ g: GroupRecord) async {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n.count <= 64, n != g.name else {
            if n.count > 64 { error = tr("groupNameInvalid") }
            return
        }
        await apply { try await core.groupRename(g.groupId, name: n) }
    }

    private func setPhoto(_ g: GroupRecord, _ image: UIImage?) async {
        if let image {
            guard let path = GroupPhotoFile.write(image) else { return }
            await apply { try await core.groupPhoto(g.groupId, path: path) }
            GroupPhotoFile.remove(path)
            photo = image
        } else {
            await apply { try await core.groupPhoto(g.groupId, path: nil) }
            photo = nil
        }
    }

    private func makeAdmin(_ g: GroupRecord, _ m: GroupMemberRecord, _ on: Bool) async {
        await apply { try await core.groupAdmin(g.groupId, member: m.memberId, admin: on) }
    }

    private func remove(_ g: GroupRecord, _ m: GroupMemberRecord) async {
        await apply { try await core.groupRemove(g.groupId, member: m.memberId) }
    }

    private func leave(_ g: GroupRecord) async {
        await apply { try await core.groupLeave(g.groupId) }
    }

    /// A link for one person who is not a contact yet: once added, the core invites them to this group.
    private func inviteLink(_ g: GroupRecord) {
        ask = OwnerAsk(action: tr("groupInviteLinkAction")) { pw in
            do {
                let invite = try await core.inviteCreate(kind: "link", group: g.groupId, password: pw)
                share = ContactsSharedText(text: tr("groupLinkShareText", ["name": g.name, "link": invite.link]))
                return nil
            } catch {
                return contactsErrorText(error)
            }
        }
    }
}

/// A member: picture, name or "You", and the role.
private struct MemberRow: View {
    let m: GroupMemberRecord
    let book: ContactsBook

    var body: some View {
        let c = m.linkId.flatMap { book.contact($0) }
        let name = m.you ? tr("groupYou") : (c?.displayName ?? m.contact ?? tr("groupSomeone"))
        HStack(spacing: 12) {
            if let c {
                ContactPicture(picture: book.picture(c), photo: book.photo(c.linkId), size: 40)
            } else {
                Avatar(picture: .contactsPicture(drawn: nil, name: name), size: 40)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).foregroundStyle(.primary)
                if !m.you && m.linkId == nil {
                    Text(tr("groupNotContact")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if m.isCreator {
                Text(tr("groupCreator")).font(.footnote).foregroundStyle(.secondary)
            } else if m.isAdmin {
                Text(tr("groupAdmin")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The creator adds people: ticks on the contacts not in the group yet, then Invite.
private struct AddGroupMembers: View {
    let group: GroupRecord
    let book: ContactsBook
    let updated: (GroupRecord) -> Void

    @Environment(\.core) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var busy = false
    @State private var failed: String?

    private var candidates: [PeerContact] {
        let inGroup = Set(group.members.compactMap(\.linkId))
        let q = query.trimmingCharacters(in: .whitespaces)
        return book.active.filter { !inGroup.contains($0.linkId) }
            .filter { q.isEmpty || $0.displayName.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List(candidates) { c in
                Button {
                    if picked.contains(c.linkId) { picked.remove(c.linkId) } else { picked.insert(c.linkId) }
                } label: {
                    HStack(spacing: 12) {
                        ContactPicture(picture: book.picture(c), photo: book.photo(c.linkId), size: 40)
                        Text(c.displayName).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: picked.contains(c.linkId) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(picked.contains(c.linkId) ? Color.accentColor : Color.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(picked.contains(c.linkId) ? .isSelected : [])
            }
            .searchable(text: $query)
            .navigationTitle(tr("groupAddMembers"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(tr("groupInvite"), role: .confirm) { Task { await invite() } }
                            .disabled(picked.isEmpty)
                    }
                }
            }
            .alert(tr("groupAddMembers"), isPresented: Binding(get: { failed != nil }, set: { if !$0 { dismiss() } })) {
                Button(tr("commonDone")) { dismiss() }
            } message: {
                Text(tr("groupInviteFailed", ["list": failed ?? ""]))
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func invite() async {
        busy = true
        defer { busy = false }
        var notInvited: [String] = []
        for c in candidates where picked.contains(c.linkId) {
            do { updated(try await core.groupInvite(group.groupId, contact: c.linkId)) } catch {
                notInvited.append("\(c.displayName): \(groupErrorText(error))")
            }
        }
        if notInvited.isEmpty { dismiss() } else { failed = notInvited.joined(separator: "\n") }
    }
}

/// A member's contact page pushed from the group's info.
struct ContactRoute: Identifiable, Hashable {
    let id: String
    var known: ProfileKnown?
}

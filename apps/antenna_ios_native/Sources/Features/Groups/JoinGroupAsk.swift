// SPDX-License-Identifier: AGPL-3.0-only
// "Join group X?" (D-197 as amended 2026-12-07; join_group_ask.dart): an invitation that came as the group of a link
// the owner opened is asked about at once, with the group's name, who invites and how many members the invitation
// says, and one tap to join, as Telegram's and WhatsApp's group links ask. Nothing joins without that tap: Decline, or
// closing the question, leaves the invitation in the list, and the next start of the app asks again. Another
// contact's invitation that claimed the same group is named first (only one of them can be real). The app shell puts
// `.joinGroupAsk()` once on its root view.

import SwiftUI

extension View {
    /// Asks "Join group X?" for each invitation that came through a link the owner opened.
    func joinGroupAsk(onJoined: ((String) -> Void)? = nil) -> some View {
        modifier(JoinGroupAskModifier(onJoined: onJoined))
    }
}

private struct JoinGroupAskModifier: ViewModifier {
    var onJoined: ((String) -> Void)?
    @Environment(\.core) private var core
    @State private var asking: GroupRecord?
    @State private var asked: Set<String> = []

    func body(content: Content) -> some View {
        content
            .sheet(item: $asking) { g in
                JoinGroupAskView(group: g) { joined in
                    asking = nil
                    if joined { onJoined?(g.groupId) }
                }
                .presentationDetents([.medium])
            }
            .task { await check() }
            .task {
                for await line in core.events() where line.kind == "group" && line.body["change"]?.string == "invited" {
                    await check()
                }
            }
    }

    private func check() async {
        guard asking == nil, let groups = try? await core.groupList() else { return }
        if let g = groups.first(where: { $0.status == "invited" && ($0.byLink ?? false) && !asked.contains($0.groupId) }) {
            asked.insert(g.groupId)
            asking = g
        }
    }
}

struct JoinGroupAskView: View {
    let group: GroupRecord
    let done: (Bool) -> Void

    @Environment(\.core) private var core
    @State private var busy = false
    @State private var error: String?
    @State private var success = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                GroupCirclePicture(name: group.name, size: 84)
                Text(tr("groupJoinAskTitle", ["name": group.name]))
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("join-group-title")
                Text(tr("groupInvitedBy", ["name": group.invitedBy ?? tr("groupSomeone")]))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let n = group.invitedMembers, n > 0 {
                    Text(tr("groupMembersCount", ["count": n])).font(.subheadline).foregroundStyle(.secondary)
                }
                if let others = group.alsoInvitedBy, !others.isEmpty {
                    Label(tr("groupInviteConflict", ["names": others.joined(separator: ", ")]),
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                Spacer(minLength: 0)
                HStack(spacing: 12) {
                    Button(tr("groupDecline")) { Task { await answer(false) } }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("join-group-decline")
                    Button(tr("groupJoin")) { Task { await answer(true) } }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("join-group-join")
                }
                .controlSize(.large)
                .disabled(busy)
            }
            .padding(24)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { done(false) }
                }
            }
            .sensoryFeedback(.success, trigger: success)
        }
    }

    private func answer(_ join: Bool) async {
        busy = true
        defer { busy = false }
        do {
            _ = join ? try await core.groupAccept(group.groupId) : try await core.groupDecline(group.groupId)
            if join { success += 1 }
            done(join)
        } catch {
            self.error = groupErrorText(error)
        }
    }
}

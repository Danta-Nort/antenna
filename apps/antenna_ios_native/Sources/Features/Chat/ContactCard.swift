// SPDX-License-Identifier: AGPL-3.0-only
// The top of a chat, where its history starts: the contact's big picture, the name with › (opens the contact), the
// verification state and the groups in common, as Signal shows it, instead of a "Contact added" pill. For a group:
// its picture, name and member count.

import SwiftUI

struct ContactCard: View {
    let conversation: Conversation
    let verified: Bool?
    let username: String?
    let groupsInCommon: [String]?
    let memberCount: Int?
    var onOpen: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            ConversationPicture(conversation: conversation, size: 84)
            Button(action: onOpen) {
                HStack(spacing: 4) {
                    Text(conversation.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("card.name")
            if let username {
                Text("@\(username)").font(.subheadline).foregroundStyle(.secondary)
            }
            if conversation.isGroup {
                if let memberCount {
                    Label(tr("groupMembersCount", ["count": memberCount]), systemImage: "person.2")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                if let verified {
                    Label(verified ? tr("verifyVerified") : tr("verifyNotVerified"),
                          systemImage: verified ? "checkmark.seal.fill" : "person.badge.shield.exclamationmark")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(verified ? Color.green : Color.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background((verified ? Color.green : Color.orange).opacity(0.14), in: .capsule)
                        .accessibilityIdentifier("card.verification")
                }
                if let groupsInCommon {
                    Label(groupsInCommon.isEmpty ? tr("chatCardNoGroups")
                          : tr("chatCardGroups", ["groups": groupsInCommon.prefix(3).joined(separator: ", ")]),
                          systemImage: "person.3")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 28)
        .frame(maxWidth: 300)
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1))
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.card")
    }
}

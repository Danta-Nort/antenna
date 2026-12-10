// SPDX-License-Identifier: AGPL-3.0-only
// Groups (docs/CONTROL.md §40), typed, in the shapes of `crates/antenna-proto` control/groups.rs (`GroupView` →
// `GroupRecord`, `GroupMemberView` → `GroupMemberRecord`, `GroupMessageStatus` → `GroupStatusRecord`,
// `GroupRecipientView` → `GroupRecipientRecord`), named so they never meet the generated protocol types. Owner
// commands within the owner session: none takes the password. A group is named by its ID in hex.

import Foundation
import SwiftUI

struct GroupMemberRecord: Decodable, Identifiable, Hashable, Sendable {
    var memberId: String
    var contact: String?
    var linkId: String?
    var you: Bool
    var sequencer: Bool
    var admin: Bool?
    var creator: Bool?

    var id: String { memberId }
    var isAdmin: Bool { (admin ?? false) || (creator ?? false) }
    var isCreator: Bool { creator ?? false }
}

struct GroupRecord: Decodable, Identifiable, Hashable, Sendable {
    var groupId: String
    var name: String
    /// `invited`, `joining`, `member`, `left`, `declined`.
    var status: String
    var invitedBy: String?
    var epoch: Int64
    var sequencer: Bool
    var members: [GroupMemberRecord]
    var photo: String?
    var admin: Bool?
    var muted: Bool?
    var blocked: Bool?
    var alsoInvitedBy: [String]?
    var byLink: Bool?
    var invitedMembers: Int?

    var id: String { groupId }
    var isMember: Bool { status == "member" }
    var isAdmin: Bool { admin ?? sequencer }
    var isMuted: Bool { muted ?? false }
    var isBlocked: Bool { blocked ?? false }
    var creator: GroupMemberRecord? { members.first(where: \.isCreator) ?? members.first(where: \.sequencer) }
}

struct GroupRecordsReply: Decodable, Sendable {
    var groups: [GroupRecord]
}

struct GroupRecipientRecord: Decodable, Identifiable, Hashable, Sendable {
    var memberId: String
    var contact: String?
    var linkId: String?
    /// `delivered`, `read`, `with_admin`, `sending` (the vocabulary may grow).
    var state: String
    var at: Int64?
    var readAt: Int64?
    var sequencer: Bool?

    var id: String { memberId }
}

struct GroupStatusRecord: Decodable, Sendable {
    var groupId: String
    var id: String
    var deliveredTo: Int
    var recipients: Int
    var readBy: Int?
    var members: [GroupRecipientRecord]
}

extension CoreCalling {
    func groupList() async throws -> [GroupRecord] {
        try await call("group_list", [:], as: GroupRecordsReply.self).groups
    }

    func groupCreate(name: String) async throws -> GroupRecord {
        try await call("group_create", ["name": .string(name)], as: GroupRecord.self)
    }

    func groupInvite(_ group: String, contact: String) async throws -> GroupRecord {
        try await call("group_invite", ["group": .string(group), "contact": .string(contact)], as: GroupRecord.self)
    }

    func groupAccept(_ group: String) async throws -> GroupRecord {
        try await call("group_accept", ["group": .string(group)], as: GroupRecord.self)
    }

    func groupDecline(_ group: String) async throws -> GroupRecord {
        try await call("group_decline", ["group": .string(group)], as: GroupRecord.self)
    }

    func groupLeave(_ group: String) async throws -> GroupRecord {
        try await call("group_leave", ["group": .string(group)], as: GroupRecord.self)
    }

    /// Any admin; the creator cannot be removed. [member]: a member ID (hex) or a bound contact.
    func groupRemove(_ group: String, member: String) async throws -> GroupRecord {
        try await call("group_remove", ["group": .string(group), "member": .string(member)], as: GroupRecord.self)
    }

    func groupRename(_ group: String, name: String) async throws -> GroupRecord {
        try await call("group_rename", ["group": .string(group), "name": .string(name)], as: GroupRecord.self)
    }

    /// An image file at the absolute [path] (checked and rebuilt by the core), or `nil` to remove the photo.
    func groupPhoto(_ group: String, path: String?) async throws -> GroupRecord {
        var args: [String: CoreValue] = ["group": .string(group)]
        if let path { args["path"] = .string(path) } else { args["remove"] = true }
        return try await call("group_photo", args, as: GroupRecord.self)
    }

    func groupAdmin(_ group: String, member: String, admin: Bool) async throws -> GroupRecord {
        try await call("group_admin", ["group": .string(group), "member": .string(member), "admin": .bool(admin)],
                       as: GroupRecord.self)
    }

    /// The owner's wish for notifications, or block (leaves, then refuses its invitations).
    func groupSet(_ group: String, muted: Bool? = nil, blocked: Bool? = nil) async throws -> GroupRecord {
        var args: [String: CoreValue] = ["group": .string(group)]
        if let muted { args["muted"] = .bool(muted) }
        if let blocked { args["blocked"] = .bool(blocked) }
        return try await call("group_set", args, as: GroupRecord.self)
    }

    /// Who has one of this node's own messages (its ID, or the latest when `nil`).
    func groupMessageStatus(_ group: String, id: String?) async throws -> GroupStatusRecord {
        var args: [String: CoreValue] = ["group": .string(group)]
        if let id { args["id"] = .string(id) }
        return try await call("group_message_status", args, as: GroupStatusRecord.self)
    }
}

/// A group's picture: the core's rebuilt photo, or its initials on the system's monogram gradient.
struct GroupCirclePicture: View {
    let name: String
    var photo: UIImage?
    var size: CGFloat = 52

    var body: some View {
        if let photo {
            Image(uiImage: photo).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            ZStack {
                Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.52)], startPoint: .top,
                                             endPoint: .bottom))
                Image(systemName: "person.3.fill")
                    .font(.system(size: size * 0.34))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }
}

/// A refusal of a group command in words.
func groupErrorText(_ error: Error) -> String {
    guard let e = error as? CoreError else { return tr("groupActionFailed", ["reason": error.localizedDescription]) }
    switch e.code {
    case "network": return tr("groupInviteOffline")
    case "bad_request" where e.message.contains("groups"): return tr("groupInviteOldApp")
    default: return tr("groupActionFailed", ["reason": e.message.isEmpty ? e.code : e.message])
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// The contacts requests (docs/CONTROL.md §6, §9, §28, §41, §42), typed, in the exact shapes of `crates/antenna-proto`
// (control.rs `Request`): field names, optionals left out when absent. Requests that make a link or set a level carry
// the owner's password (the phone's PIN, Q-12a); the rest need only the owner session the app holds.

import Foundation

extension CoreCalling {
    // MARK: Contacts

    func contactsList() async throws -> PeerContactsReply {
        try await call("contacts", [:], as: PeerContactsReply.self)
    }

    /// The pictures the core shows: the owner's own and each contact's (`set1/fox`, or a rebuilt photo's id).
    func picturesList() async throws -> PeerPictures {
        try await call("pictures", [:], as: PeerPictures.self)
    }

    func picturePhoto(id: String) async throws -> PeerPicturePhoto {
        try await call("picture_photo", ["id": .string(id)], as: PeerPicturePhoto.self)
    }

    /// Rename a contact: the label only this node sees; no password.
    func contactRename(_ contact: String, label: String) async throws {
        _ = try await call("rename", ["contact": .string(contact), "label": .string(label)])
    }

    /// Delete the link: its keys are wiped and the channel closed.
    func contactRevoke(_ contact: String, deleteHistory: Bool, password: String) async throws {
        _ = try await call("revoke", [
            "contact": .string(contact), "delete_history": .bool(deleteHistory), "password": .string(password),
        ])
    }

    /// The contact's trust level, 1–5 (it changes the network mode too: 1–2 are relay only).
    func contactTrust(_ contact: String, level: Int, password: String) async throws {
        _ = try await call("trust", [
            "contact": .string(contact), "level": .int(Int64(level)), "password": .string(password),
        ])
    }

    /// How close the owner keeps the contact (§42); no password. Reply: `contacts` with that contact.
    func closenessSet(_ contact: String, level: ClosenessLevel) async throws -> PeerContactsReply {
        try await call("closeness_set", ["contact": .string(contact), "level": .string(level.rawValue)],
                       as: PeerContactsReply.self)
    }

    // MARK: Verification

    func verifyCode(_ contact: String) async throws -> PeerVerifyCode {
        try await call("verify_code", ["contact": .string(contact)], as: PeerVerifyCode.self)
    }

    /// `code` after the people compared the codes; `qr` with the scanned `antenna://verify#…`.
    func verifyMark(_ contact: String, how: String, value: String? = nil) async throws {
        var args: [String: CoreValue] = ["contact": .string(contact), "how": .string(how)]
        if let value { args["value"] = .string(value) }
        _ = try await call("verify_mark", args)
    }

    // MARK: Usernames

    func contactsUsernameGet() async throws -> OwnUsername {
        try await call("username_get", [:], as: OwnUsername.self)
    }

    /// Who `@name` is before adding them; nothing is added or sent.
    func usernameLookup(_ name: String) async throws -> PeerLookup {
        try await call("username_lookup", ["username": .string(name)], as: PeerLookup.self)
    }

    /// Add the owner of `@name`: `linked` (a request is on its way) or `pending` (not reachable yet).
    func contactAdd(username: String, trust: Int = 2, name: String?, password: String) async throws -> CoreValue {
        var args: [String: CoreValue] = [
            "username": .string(username), "trust": .int(Int64(trust)), "password": .string(password),
        ]
        if let name, !name.isEmpty { args["name"] = .string(name) }
        return try await call("contact_add", args)
    }

    // MARK: Invites and joining

    /// A new invite: `link` (7 days, once), `qr` (10 minutes; `short` asks for the short code too). [group]: a group
    /// this node is the sequencer of; the person is invited to it once added.
    func inviteCreate(kind: String, trust: Int = 2, short: Bool = false, group: String? = nil,
                      password: String) async throws -> PeerInvite
    {
        var args: [String: CoreValue] = [
            "trust": .int(Int64(trust)), "ttl_secs": 0, "kind": .string(kind), "label": .null,
            "auto_confirm": false, "follow": false, "password": .string(password),
        ]
        if short { args["short"] = true }
        if let group { args["group"] = .string(group) }
        return try await call("invite", args, as: PeerInvite.self)
    }

    /// Join by a link: `linked`, or `pending` when the inviter cannot be reached yet and the node keeps trying.
    /// [scanned]: read from the other person's screen just now (verified on this side).
    func join(link: String, trust: Int, label: String?, scanned: Bool, name: String?,
              password: String) async throws -> CoreValue
    {
        var args: [String: CoreValue] = [
            "link": .string(link), "trust": .int(Int64(trust)),
            "label": label.map { .string($0) } ?? .null, "sas_code": .null, "connect_timeout_ms": 15_000,
            "keep_trying": true, "password": .string(password),
        ]
        if scanned { args["scanned"] = true }
        if let name, !name.isEmpty { args["name"] = .string(name) }
        return try await call("join", args)
    }

    // MARK: Message requests

    func requestsList() async throws -> PeerRequestsReply {
        try await call("requests", [:], as: PeerRequestsReply.self)
    }

    func requestOpen(_ id: String) async throws -> [PeerRequestMessage] {
        try await call("request_open", ["id": .string(id)], as: PeerRequestMessages.self).messages
    }

    func requestAccept(_ id: String, trust: Int, password: String) async throws -> PeerLinked {
        try await call("request_accept", [
            "id": .string(id), "trust": .int(Int64(trust)), "password": .string(password),
        ], as: PeerLinked.self)
    }

    func requestDecline(_ id: String) async throws -> PeerRequestsReply {
        try await call("request_decline", ["id": .string(id)], as: PeerRequestsReply.self)
    }

    func requestBlock(_ id: String) async throws -> PeerRequestsReply {
        try await call("request_block", ["id": .string(id)], as: PeerRequestsReply.self)
    }

    // MARK: Pending contacts

    /// Stop trying to reach a pending contact; what was written to it goes.
    func pendingCancel(_ id: String) async throws {
        _ = try await call("pending_cancel", ["id": .string(id)])
    }
}

/// What a `join` or `contact_add` answered: the new contact, or a pending one that keeps trying.
enum AddOutcome {
    case linked(PeerLinked)
    case pending(PeerPending)

    init(_ ok: CoreValue) throws {
        let data = try JSONEncoder().encode(ok)
        if ok["type"]?.string == "pending" {
            self = .pending(try JSONDecoder.core.decode(PeerPending.self, from: data))
        } else {
            self = .linked(try JSONDecoder.core.decode(PeerLinked.self, from: data))
        }
    }
}

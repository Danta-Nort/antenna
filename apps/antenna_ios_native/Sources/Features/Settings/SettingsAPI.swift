// SPDX-License-Identifier: AGPL-3.0-only
// The control commands the Settings screens use, as typed wrappers over `CoreCalling.call`. Shapes are the ones in
// crates/antenna-proto (control/contacts.rs, control/pictures.rs, control/mailbox.rs, control/folders.rs, control.rs);
// the Flutter app's requests (lib/protocol/src/requests_*.dart) send the same fields.

import Foundation

/// `username`: the owner's `@name` (`username_get`, `username_set`, `username_hide`, `username_remove`, `username_profile`).
struct UsernameInfo: Decodable, Equatable, Sendable {
    var name: String?
    /// `shown` (published), `hidden` (kept here, not in the directory) or `none`.
    var state: String
    var heldUntilMs: Int64?
    var directory: String?
    var pending: Bool?
    /// Whether the name and picture show to anyone who looks the `@name` up; nil from a daemon without it.
    var profileShared: Bool?

    var isShown: Bool { state == "shown" }
    var isHidden: Bool { state == "hidden" }
}

/// One entry of `pictures`: the owner's own has no `contact` and no `agent`.
struct PictureEntry: Decodable, Equatable, Sendable {
    var contact: String?
    var linkId: String?
    var agent: String?
    /// `set1/fox`.
    var drawn: String?
    /// A photo the core rebuilt: its id; `picture_photo` returns the bytes.
    var photo: String?
    var withheld: String?
    var updatedMs: Int64?
}

struct PicturesReply: Decodable, Sendable {
    var pictures: [PictureEntry]
    var mine: PictureEntry? { pictures.first { $0.contact == nil && $0.agent == nil } }
}

struct PicturePhotoReply: Decodable, Sendable {
    var id: String
    var mime: String
    var dataBase64: String
}

struct ReadReceiptsInfo: Decodable, Sendable { var enabled: Bool }

struct MailboxInfo: Decodable, Equatable, Sendable {
    struct Push: Decodable, Equatable, Sendable { var state: String }
    struct Failure: Decodable, Equatable, Sendable { var server: String?; var code: String? }
    var enabled: Bool
    var servers: [String] = []
    var failing: [Failure] = []
    var push: Push?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        servers = (try? c.decode([String].self, forKey: .servers)) ?? []
        failing = (try? c.decode([Failure].self, forKey: .failing)) ?? []
        push = try? c.decode(Push.self, forKey: .push)
    }

    private enum CodingKeys: String, CodingKey { case enabled, servers, failing, push }
}

struct FolderView: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var builtin: Bool?
    var name: String?
    var icon: String?
    var hidden: Bool?
}

struct FoldersInfo: Decodable, Equatable, Sendable {
    var folders: [FolderView]
    var main: String?
}

struct InviteInfo: Decodable, Sendable {
    var id: String
    var link: String
    var linkApp: String?
}

extension CoreCalling {
    // Profile
    func profileNameSet(_ name: String) async throws {
        _ = try await call("profile_name_set", ["name": .string(name)])
    }

    func usernameGet() async throws -> UsernameInfo { try await call("username_get", as: UsernameInfo.self) }

    func usernameSet(_ name: String) async throws -> UsernameInfo {
        try await call("username_set", ["name": .string(name)], as: UsernameInfo.self)
    }

    func usernameHide() async throws -> UsernameInfo { try await call("username_hide", as: UsernameInfo.self) }
    func usernameRemove() async throws -> UsernameInfo { try await call("username_remove", as: UsernameInfo.self) }

    func usernameProfile(shared: Bool) async throws -> UsernameInfo {
        try await call("username_profile", ["shared": .bool(shared)], as: UsernameInfo.self)
    }

    // Pictures
    func profilePictures() async throws -> PicturesReply { try await call("pictures", as: PicturesReply.self) }

    func pictureSet(drawn id: String) async throws -> PicturesReply {
        try await call("picture_set", ["drawn": .string(id)], as: PicturesReply.self)
    }

    /// `path`: a JPEG file the core can read (the app's own temporary folder); the core checks and rebuilds it.
    func pictureSet(photoPath path: String) async throws -> PicturesReply {
        try await call("picture_set", ["photo": .string(path)], as: PicturesReply.self)
    }

    func pictureRemove() async throws -> PicturesReply {
        try await call("picture_set", ["remove": .bool(true)], as: PicturesReply.self)
    }

    func ownPicturePhoto(id: String) async throws -> PicturePhotoReply {
        try await call("picture_photo", ["id": .string(id)], as: PicturePhotoReply.self)
    }

    // Privacy, network, chats
    func readReceipts() async throws -> ReadReceiptsInfo { try await call("read_receipts", as: ReadReceiptsInfo.self) }

    func readReceiptsSet(_ on: Bool) async throws -> ReadReceiptsInfo {
        try await call("read_receipts_set", ["enabled": .bool(on)], as: ReadReceiptsInfo.self)
    }

    func mailboxStatus() async throws -> MailboxInfo { try await call("mailbox_status", as: MailboxInfo.self) }

    /// Turning it on needs the owner (the password, or an owner proof with an empty `password`): a refusal comes back as
    /// `CoreError`. `servers`: only when none are stored yet.
    func mailboxSet(enabled: Bool, servers: [String]? = nil) async throws -> MailboxInfo {
        var args: [String: CoreValue] = ["enabled": .bool(enabled)]
        if enabled { args["password"] = .string("") }
        if let servers { args["servers"] = .array(servers.map { .string($0) }) }
        return try await call("mailbox_set", args, as: MailboxInfo.self)
    }

    func folders() async throws -> FoldersInfo { try await call("folders", as: FoldersInfo.self) }

    func foldersMain(_ id: String?) async throws -> FoldersInfo {
        try await call("folders_main", ["id": id.map { .string($0) } ?? .null], as: FoldersInfo.self)
    }

    /// A link invite (7 days, one use) for the share sheet.
    func inviteLink() async throws -> InviteInfo {
        try await call("invite", ["trust": .int(2), "kind": .string("link"), "follow": .bool(false),
                                  "auto_confirm": .bool(false), "label": .null], as: InviteInfo.self)
    }
}

/// The default mailbox server of the Flutter app (lib/state/mailbox.dart `defaultMailboxServer`).
let defaultMailboxServer = "https://sync.antennachat.com/"

/// What the owner may type as an `@name` (the same rules as the directory and lib/state/username.dart).
enum UsernameRules {
    static let minLength = 5
    static let maxLength = 32
    static let reserved: Set<String> = [
        "abuse", "account", "accounts", "admin", "administrator", "admins", "agent", "agents", "anonymous", "antenna", "api",
        "billing", "bot", "bots", "ceo", "contact", "contacts", "customer_service", "customer_support", "daemon", "developer",
        "developers", "directory", "everyone", "founder", "help", "helpdesk", "hostmaster", "info", "legal", "mailer_daemon",
        "mailbox", "moderator", "moderators", "news", "no_reply", "nobody", "noreply", "notifications", "null", "official",
        "operator", "owner", "payment", "payments", "postmaster", "privacy", "relay", "report", "reports", "root", "safety",
        "security", "server", "service", "settings", "staff", "status", "support", "sysadmin", "system", "team", "terms",
        "trust", "undefined", "unknown", "update", "updates", "username", "verification", "verified", "verify", "webmaster",
    ]

    /// The name without a leading `@` and surrounding spaces.
    static func typed(_ input: String) -> String {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("@") ? String(t.dropFirst()) : t
    }

    /// The arb key (and its arguments) of what is wrong with `input`, nil when it is acceptable.
    static func problem(_ input: String) -> (key: String, args: [String: Int])? {
        let typed = typed(input)
        if typed.isEmpty { return ("usernameRules", [:]) }
        if typed.unicodeScalars.contains(where: { $0.value > 0x7f }) { return ("usernameBadCharacter", [:]) }
        let name = typed.lowercased()
        if name.count < minLength { return ("usernameTooShort", ["min": minLength]) }
        if name.count > maxLength { return ("usernameTooLong", ["max": maxLength]) }
        if !name.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "_" }) {
            return ("usernameBadCharacter", [:])
        }
        if !(name.first.map { $0 >= "a" && $0 <= "z" } ?? false) { return ("usernameBadStart", [:]) }
        if name.hasSuffix("_") { return ("usernameBadEnd", [:]) }
        if name.contains("__") { return ("usernameDoubleUnderscore", [:]) }
        if reserved.contains(name) || name.contains("antenna") { return ("usernameReserved", [:]) }
        return nil
    }

    /// The canonical form, nil when `problem` finds something.
    static func normalized(_ input: String) -> String? { problem(input) == nil ? typed(input).lowercased() : nil }
}

extension CoreError {
    /// The error in the person's words: the directory's answers have their own strings, the rest is the core's message.
    func settingsText(name: String? = nil) -> String {
        switch code {
        case "name_taken": return tr("usernameTaken", ["name": name ?? ""])
        case "name_held": return tr("usernameHeld")
        case "bad_name": return tr("usernameInvalid")
        default: return message.isEmpty ? tr("commonFailed") : message
        }
    }
}

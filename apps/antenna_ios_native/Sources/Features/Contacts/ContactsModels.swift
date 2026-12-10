// SPDX-License-Identifier: AGPL-3.0-only
// The shapes the contacts screens read, as `crates/antenna-proto` has them (control.rs `ContactInfo` → `PeerContact`,
// `LinkedReply` → `PeerLinked`, `InviteInfo` → `PeerInvite`; control/contacts.rs `RequestInfo` → `PeerRequest`,
// `PendingInfo`, `VerifyInfo`, `UsernameInfo`, `UsernameLookupInfo`; control/pictures.rs `PictureEntry`), named so they
// never meet the generated protocol types. Only the fields these screens use; every field the core may omit is
// optional. Keys arrive in snake_case and map to these camelCase names (`JSONDecoder.core`). Also here: the rules a
// typed @name follows (`antenna_proto::directory::normalize_name`, as lib/state/username.dart), the closeness and trust
// levels, the security code's animals (`antenna_proto::sas::EMOJI`), and what a contact is called (D-185).

import Foundation

// MARK: - Contacts

struct PeerContact: Decodable, Identifiable, Hashable, Sendable {
    var label: String
    var linkId: String
    var trust: Int
    var netMode: String?
    var presence: String?
    var peerKind: String?
    var unread: Int?
    /// `requested`, `request`, `active` (v9).
    var state: String?
    var verified: Bool?
    /// `code`, `link`, `qr`, `username`.
    var via: String?
    /// The proven `@name`.
    var username: String?
    /// `blocked`, `limited`, `normal`, `close`, `family` (CONTROL §42).
    var closeness: String?
    var mayRing: Bool?
    /// The name the contact gives itself (CONTROL §44).
    var peerName: String?
    /// The `@name` the contact says it shows (not checked).
    var peerUsername: String?
    var createdMs: Int64?

    var id: String { linkId }
    var isVerified: Bool { verified ?? false }
    var isActive: Bool { (state ?? "active") == "active" }
    var level: ClosenessLevel { ClosenessLevel(rawValue: closeness ?? "normal") ?? .normal }

    /// The owner named the contact: its label is not the core's placeholder (`contact-<8 hex>[-n]`).
    var ownerNamed: Bool {
        let l = label.trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty else { return false }
        guard linkId.count >= 8 else { return true }
        let base = "contact-\(linkId.prefix(8).lowercased())"
        if l == base { return false }
        if l.hasPrefix(base + "-"), l.dropFirst(base.count + 1).allSatisfy(\.isNumber), l.count > base.count + 1 {
            return false
        }
        return true
    }

    /// What the contact is called: the owner's name for them, their own name, their @name; `nil`: "New contact".
    var shownName: String? {
        if ownerNamed { return label }
        if let own = peerName?.trimmingCharacters(in: .whitespaces), !own.isEmpty { return own }
        if let at = username ?? peerUsername, !at.isEmpty { return "@\(at)" }
        return nil
    }

    var displayName: String { shownName ?? tr("contactNewName") }

    /// The @name to show under the name: the proven one, else the one they say.
    var shownUsername: String? { username ?? peerUsername }
}

struct PeerContactsReply: Decodable, Sendable {
    var contacts: [PeerContact]
    var pending: [PeerPending]?
}

/// A contact this node is adding that could not be reached yet and keeps trying.
struct PeerPending: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var contact: String
    var trust: Int
    var createdMs: Int64
    var nextMs: Int64?
    var expiresMs: Int64?
    var waiting: Int
}

// MARK: - Message requests

struct PeerRequestGroup: Decodable, Hashable, Sendable {
    var groupId: String
    var name: String
}

struct PeerRequest: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var contact: String
    var name: String
    var username: String?
    /// `link`, `username` (and `qr`).
    var via: String
    var createdMs: Int64
    var messages: Int
    var group: PeerRequestGroup?
    var nameLikeContact: Bool?

    /// The name the sender gave, or "Someone".
    var shownName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? tr("requestNoName") : n
    }

    /// How they came, in a few words.
    var howLine: String {
        if let g = group { return tr("requestWantsJoin", ["name": g.name]) }
        switch via {
        case "qr": return tr("verifyScannedInPerson")
        case "username": return tr("requestViaUsername")
        default: return tr("requestViaLink")
        }
    }

    /// Who this is, as far as Antenna knows it.
    var whoLine: String {
        if let g = group { return tr("requestWhoGroup", ["name": g.name]) }
        switch via {
        case "qr": return tr("requestWhoQr")
        case "username": return username != nil ? tr("requestWhoUsernameProven") : tr("requestWhoUsername")
        default: return tr("requestWhoLink")
        }
    }
}

struct PeerRequestsReply: Decodable, Sendable {
    var requests: [PeerRequest]
    var held: Int?
}

struct PeerRequestMessage: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var text: String
    var tsMs: Int64
}

struct PeerRequestMessages: Decodable, Sendable {
    var id: String
    var messages: [PeerRequestMessage]
}

// MARK: - Pairing and invites

/// `linked`: a contact was made (join, contact_add, request_accept).
struct PeerLinked: Decodable, Sendable {
    var type: String?
    var contact: String
    var linkId: String
    var trust: Int
    var via: String?
    var verified: Bool?
    var state: String?
}

/// `invite_created`: an invite in the core (CONTROL §6, §41).
struct PeerInvite: Decodable, Sendable {
    var id: String
    /// `https://antenna.contact/#…` (a secret until used).
    var link: String
    var linkApp: String?
    /// The short QR code's text (PROTOCOL §29.9), when the directory took the record.
    var qr: String?
    var trust: Int
    var kind: String?
    var createdMs: Int64
    var expiresMs: Int64

    /// What the QR code carries: the short code when there is one, else the whole link.
    var qrPayload: String { (qr?.isEmpty == false ? qr : nil) ?? link }
}

/// `verify_code`: what the two people compare (CONTACTS §5).
struct PeerVerifyCode: Decodable, Sendable {
    var contact: String
    var verified: Bool
    var via: String
    var sas: String?
    var sasEmoji: String?
    /// `antenna://verify#…`
    var qr: String?
}

/// The owner's `@name`.
struct OwnUsername: Decodable, Sendable {
    var name: String?
    /// `shown`, `hidden`, `none`.
    var state: String
    var pending: Bool?
}

/// Who an `@name` is before adding them (D-204, D-207).
struct PeerLookup: Decodable, Sendable {
    var username: String
    var found: Bool
    var linkId: String?
    var pending: String?
    var own: Bool?
    var display: String?
    /// `person` or `agent`.
    var kind: String?
    /// `set1/fox`
    var drawn: String?
    var pictureBase64: String?
}

// MARK: - Pictures

struct PeerPictureEntry: Decodable, Sendable {
    var contact: String?
    var linkId: String?
    var agent: String?
    var drawn: String?
    var photo: String?
}

struct PeerPictures: Decodable, Sendable {
    var pictures: [PeerPictureEntry]
}

struct PeerPicturePhoto: Decodable, Sendable {
    var id: String
    var mime: String
    var dataBase64: String
}

extension Picture {
    /// A picture from a drawn id of the catalog (`set1/fox`) and a name for the initials.
    static func contactsPicture(drawn: String?, name: String) -> Picture {
        let animal = drawn.map { String($0.split(separator: "/", omittingEmptySubsequences: false).last ?? "") }.flatMap { $0.isEmpty ? nil : $0 }
        return Picture(drawn: animal, initials: contactsInitials(of: name))
    }

    static func contactsInitials(of name: String) -> String {
        let words = name.replacingOccurrences(of: "@", with: "")
            .split(whereSeparator: { $0 == " " || $0 == "·" || $0 == "_" }).filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }
}

// MARK: - Levels

/// How close the owner keeps a contact (CONTROL §42).
enum ClosenessLevel: String, CaseIterable, Identifiable, Sendable {
    case blocked, limited, normal, close, family
    var id: String { rawValue }

    var name: String {
        switch self {
        case .blocked: tr("closenessBlocked")
        case .limited: tr("closenessLimited")
        case .normal: tr("closenessNormal")
        case .close: tr("closenessClose")
        case .family: tr("closenessFamily")
        }
    }

    var line: String {
        switch self {
        case .blocked: tr("closenessBlockedLine")
        case .limited: tr("closenessLimitedLine")
        case .normal: tr("closenessNormalLine")
        case .close: tr("closenessCloseLine")
        case .family: tr("closenessFamilyLine")
        }
    }

    var symbol: String {
        switch self {
        case .blocked: "nosign"
        case .limited: "speaker.slash"
        case .normal: "person"
        case .close: "heart"
        case .family: "house"
        }
    }

    /// Most personal first, as the picker lists them.
    static let picker: [ClosenessLevel] = [.family, .close, .normal, .limited, .blocked]
}

/// The trust levels (SPEC §9): 1–4 are people levels, 5 is the owner's own computer.
enum TrustLevels {
    static let people = [1, 2, 3, 4]

    static func name(_ level: Int) -> String {
        switch level {
        case 1: tr("trust1Name")
        case 2: tr("trust2Name")
        case 3: tr("trust3Name")
        case 4: tr("trust4Name")
        default: tr("trust5Name")
        }
    }

    /// What the level lets the contact do, in one line (the phone's wording).
    static func line(_ level: Int) -> String {
        switch level {
        case 1: tr("phoneTrust1")
        case 2: tr("phoneTrust2")
        case 3: tr("phoneTrust3")
        case 4: tr("phoneTrust4")
        default: tr("trustSelfMeaning")
        }
    }
}

// MARK: - The security code

/// The code's 6 digits as animals, one per digit (`antenna_proto::sas::EMOJI`).
enum SasCode {
    static let emoji = ["🐶", "🐱", "🦁", "🐎", "🦄", "🐷", "🐘", "🐰", "🐼", "🐓"]

    static func animalName(_ digit: Int) -> String { tr("sasAnimal\(digit)") }

    /// The animals of a 6-digit code; `nil` when it is not 6 digits.
    static func glyphs(_ digits: String) -> [(digit: Int, emoji: String)]? {
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return digits.compactMap { $0.wholeNumberValue }.map { (digit: $0, emoji: Self.emoji[$0]) }
    }
}

// MARK: - Usernames

/// What is wrong with a typed @name, in the order the directory checks it (CONTACTS §7.1).
enum AtNameProblem: Equatable {
    case empty, tooShort, tooLong, badCharacter, badStart, badEnd, doubleUnderscore, reserved

    var text: String {
        switch self {
        case .empty: tr("usernameRules")
        case .tooShort: tr("usernameTooShort", ["min": AtName.min])
        case .tooLong: tr("usernameTooLong", ["max": AtName.max])
        case .badCharacter: tr("usernameBadCharacter")
        case .badStart: tr("usernameBadStart")
        case .badEnd: tr("usernameBadEnd")
        case .doubleUnderscore: tr("usernameDoubleUnderscore")
        case .reserved: tr("usernameReserved")
        }
    }
}

enum AtName {
    static let min = 5
    static let max = 32

    /// `antenna_proto::directory::RESERVED`; every name that contains `antenna` is reserved too.
    static let reserved: Set<String> = [
        "abuse", "account", "accounts", "admin", "administrator", "admins", "agent", "agents", "anonymous", "antenna",
        "api", "billing", "bot", "bots", "ceo", "contact", "contacts", "customer_service", "customer_support", "daemon",
        "developer", "developers", "directory", "everyone", "founder", "help", "helpdesk", "hostmaster", "info", "legal",
        "mailer_daemon", "mailbox", "moderator", "moderators", "news", "no_reply", "nobody", "noreply", "notifications",
        "null", "official", "operator", "owner", "payment", "payments", "postmaster", "privacy", "relay", "report",
        "reports", "root", "safety", "security", "server", "service", "settings", "staff", "status", "support",
        "sysadmin", "system", "team", "terms", "trust", "undefined", "unknown", "update", "updates", "username",
        "verification", "verified", "verify", "webmaster",
    ]

    /// The name without its leading `@` and surrounding spaces, as typed.
    static func asTyped(_ input: String) -> String {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("@") ? String(t.dropFirst()) : t
    }

    /// Only ASCII is lower-cased: Unicode case mapping would turn look-alikes into a real name.
    static func problem(_ input: String) -> AtNameProblem? {
        let typed = asTyped(input)
        if typed.isEmpty { return .empty }
        if typed.unicodeScalars.contains(where: { $0.value > 0x7f }) { return .badCharacter }
        let name = typed.lowercased()
        if name.count < Self.min { return .tooShort }
        if name.count > Self.max { return .tooLong }
        if !name.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "_" }) {
            return .badCharacter
        }
        if let f = name.first, !(f >= "a" && f <= "z") { return .badStart }
        if name.hasSuffix("_") { return .badEnd }
        if name.contains("__") { return .doubleUnderscore }
        if Self.reserved.contains(name) || name.contains("antenna") { return .reserved }
        return nil
    }

    /// The canonical form (lower case), or `nil` when the name breaks a rule.
    static func normalize(_ input: String) -> String? {
        problem(input) == nil ? asTyped(input).lowercased() : nil
    }
}

// MARK: - Errors in words

extension CoreError {
    /// A contacts command's refusal in words; [name]: the `@name` it was about.
    func contactsText(name: String? = nil) -> String {
        switch code {
        case "name_taken": tr("usernameTaken", ["name": name ?? ""])
        case "name_held": tr("usernameHeld")
        case "bad_name": tr("usernameInvalid")
        case "not_found" where name != nil: tr("addContactNoSuchName", ["name": name ?? ""])
        case "directory_unreachable": tr("contactsDirectoryUnreachable")
        case "directory_not_served": tr("contactsDirectoryNotServed")
        case "rate_limited": tr("contactsTooManyTries")
        case "unknown_command": tr("contactsNeedNewer")
        case "not_accepted": tr("contactsNotAccepted")
        case "wrong_password", "wrong_pin": tr("pinWrong")
        default: tr("groupActionFailed", ["reason": message.isEmpty ? code : message])
        }
    }
}

/// Any error from a call, in words.
func contactsErrorText(_ error: Error, name: String? = nil) -> String {
    if let e = error as? CoreError { return e.contactsText(name: name) }
    return tr("groupActionFailed", ["reason": error.localizedDescription])
}

// SPDX-License-Identifier: AGPL-3.0-only
// The built-in "Antenna Support" chat (D-180, lib/state/support_contact.dart): everybody has it from the first run.
// After every unlock the app sends `contact_add` with the reserved name `antenna_support` (no password: the core pairs
// with the address pinned in its build, at a fixed level that keeps the person's address hidden), unless Support is
// already a contact or still pending. The name Support sees is the profile's name with the platform, the app's
// version and the language, so a report says which build it came from. Settings → Help opens its chat.

import Foundation

extension Notification.Name {
    /// Opens the chat of a contact (`object`: its link ID) on the Chats tab; the root view listens (Settings → Help's
    /// Support chat, Settings → Invite friends' Add contact).
    static let antennaOpenChat = Notification.Name("antennaOpenChat")
}

@MainActor
enum SupportContact {
    /// The reserved `@name` (antenna_proto::directory::SUPPORT_NAME).
    static let username = "antenna_support"
    /// The label a new Support contact gets (the core's `SUPPORT_LABEL`).
    static let label = "Antenna Support"

    private static var running = false

    /// Support's link ID when it is a contact.
    static func linkID(core: any CoreCalling) async -> String? {
        guard let list = try? await core.contactsList() else { return nil }
        return list.contacts.first { $0.username?.lowercased() == username }?.linkId
    }

    /// Makes sure Support is there: quietly, once at a time; a core without Support in its build refuses and nothing
    /// is shown. Returns Support's link ID when it is (or just became) a contact.
    @discardableResult
    static func ensure(core: any CoreCalling) async -> String? {
        guard !running else { return nil }
        running = true
        defer { running = false }
        guard let list = try? await core.contactsList() else { return nil }
        if let c = list.contacts.first(where: { $0.username?.lowercased() == username }) { return c.linkId }
        if (list.pending ?? []).contains(where: { $0.contact == label }) { return nil }
        do {
            let ok = try await core.call("contact_add", [
                "username": .string(username), "trust": 2, "password": "", "label": .string(label),
                "name": .string(requestName(UserDefaults.standard.string(forKey: "profileName"))),
            ])
            return ok["type"]?.string == "linked" ? ok["link_id"]?.string : nil
        } catch {
            // Only the kind: nothing of the person's goes into the log
            NSLog("support: %@", (error as? CoreError)?.code ?? "error")
            return nil
        }
    }

    /// What Support sees as the person's name: the name, then the platform, the version and the language; at most 64
    /// bytes reach the core, the name is cut first (`supportRequestName`).
    static func requestName(_ name: String?, language: String? = nil) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let lang = language ?? AppLanguage.current.locale.language.languageCode?.identifier ?? "en"
        let tail = " · ios \(version) (\(build)) · \(lang)"
        var who = (name ?? "").trimmingCharacters(in: .whitespaces)
            .map { $0 == "·" || $0.unicodeScalars.allSatisfy({ $0.value < 0x20 }) ? " " : String($0) }.joined()
        if who.isEmpty { who = "?" }
        while !who.isEmpty, (who + tail).utf8.count > 64 { who.removeLast() }
        return who + tail
    }
}

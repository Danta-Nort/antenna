// SPDX-License-Identifier: AGPL-3.0-only
// "Files from this computer" on the card of an own computer (PARITY 63; trust level 5, D-130), as the Flutter app's
// lib/ui/contact/file_prefs_section.dart: where its files and each of its agents' files are saved (Choose folder…,
// Default), and which of its programs and installers are saved without waiting for Keep anyway. Setting a folder or
// letting something through takes the owner's PIN (the password, Q-12a); going back to the default or taking an entry
// off does not (D-84). The core checks every rule; the section shows what `contacts` lists and what each change answers
// (`file_allow`, `file_save_dirs`).
//
// The contact page shows it for a contact at level 5: `FilePrefsSection(contactID:)` reads the contact itself.

import SwiftUI
import UniformTypeIdentifiers

/// One save folder (control.rs `FileSaveDir`).
struct FilePrefsDir: Codable, Hashable, Sendable {
    var agent: String?
    var path: String
}

/// What the section needs of a contact (control.rs `ContactInfo`: `label`, `link_id`, `trust`, `file_allow`,
/// `save_dirs`, `agents`).
struct FilePrefsContact: Codable, Hashable, Sendable {
    struct Agent: Codable, Hashable, Sendable {
        var name: String
        var state: String?
    }

    var label: String
    var linkId: String
    var trust: Int
    var fileAllow: [String]?
    var saveDirs: [FilePrefsDir]?
    var agents: [Agent]?

    /// The agents whose files may get a folder of their own.
    var activeAgents: [String] { (agents ?? []).filter { ($0.state ?? "active") == "active" }.map(\.name) }

    /// Where files from it (or from its [agent]) are saved: the folder set for them, else `nil` (the default).
    func saveDir(agent: String?) -> String? { saveDirs?.first { $0.agent == agent }?.path }
}

private struct FilePrefsContactsReply: Decodable { var contacts: [FilePrefsContact] }

/// `file_allow` / `file_disallow` (control.rs `FileAllowInfo`).
struct FilePrefsAllowReply: Codable, Sendable {
    var contact: String
    var linkId: String
    var entries: [String]
}

/// `file_save_dir` (control.rs `FileSaveDirs`).
struct FilePrefsDirsReply: Codable, Sendable {
    var contact: String
    var linkId: String
    var dirs: [FilePrefsDir]
}

enum FilePrefsRules {
    /// An allowlist entry for all programs (ELF, Mach-O, PE).
    static let executables = "executables"
    /// An allowlist entry for all installers and disk images.
    static let installers = "installers"

    /// An extension as the core takes it: a dot and 1–16 letters or digits; the dot is added when typed without one.
    static func normalizedExtension(_ typed: String) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = t.hasPrefix(".") ? t : ".\(t)"
        let body = ext.dropFirst()
        guard (1...16).contains(body.count), body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return ext
    }

    static func label(_ entry: String) -> String {
        switch entry {
        case executables: return tr("cardAllowExecutables")
        case installers: return tr("cardAllowInstallers")
        default: return entry
        }
    }
}

extension CoreCalling {
    /// `file_allow`: let [entries] from [contact] through without waiting; the owner's password every time.
    func fileAllow(contact: String, entries: [String], password: String) async throws -> FilePrefsAllowReply {
        try await call(
            "file_allow",
            ["contact": .string(contact), "entries": .array(entries.map { .string($0) }), "password": .string(password)],
            as: FilePrefsAllowReply.self)
    }

    /// `file_disallow`: take [entries] off (no password: it only makes the core ask again).
    func fileDisallow(contact: String, entries: [String]) async throws -> FilePrefsAllowReply {
        try await call(
            "file_disallow", ["contact": .string(contact), "entries": .array(entries.map { .string($0) })],
            as: FilePrefsAllowReply.self)
    }

    /// `file_save_dir`: save files from [contact] (or its [agent]) into [path] with the password; without a path, back
    /// to the default (no password).
    func fileSaveDir(contact: String, agent: String?, path: String?, password: String?) async throws -> FilePrefsDirsReply {
        var args: [String: CoreValue] = ["contact": .string(contact)]
        if let agent { args["agent"] = .string(agent) }
        if let path { args["path"] = .string(path) }
        if let password { args["password"] = .string(password) }
        return try await call("file_save_dir", args, as: FilePrefsDirsReply.self)
    }

    /// The contact [id] (label or link ID) as the file settings need it, from `contacts`.
    func filePrefsContact(_ id: String) async throws -> FilePrefsContact? {
        try await call("contacts", [:], as: FilePrefsContactsReply.self).contacts
            .first { $0.linkId == id || $0.label == id }
    }
}

struct FilePrefsSection: View {
    @State private var contact: FilePrefsContact?
    private let contactID: String
    @Environment(\.core) private var core
    @State private var ask: OwnerAsk?
    @State private var error: String?
    @State private var choosingFor: ChooseTarget?
    @State private var addingExtension = false
    @State private var typedExtension = ""

    private struct ChooseTarget: Identifiable {
        var agent: String?
        var id: String { agent ?? "" }
    }

    /// The contact read from `contacts`.
    init(contactID: String) {
        self.contactID = contactID
    }

    /// A contact already read (the media lab's fixture).
    init(contact: FilePrefsContact) {
        contactID = contact.linkId
        _contact = State(initialValue: contact)
    }

    var body: some View {
        if let c = contact {
            if c.trust >= 5 { sections(c) }
        } else {
            // Inside the contact page's list: a row of its own while the contact is read
            ProgressView()
                .frame(maxWidth: .infinity)
                .task(id: contactID) { contact = try? await core.filePrefsContact(contactID) }
        }
    }

    @ViewBuilder
    private func sections(_ c: FilePrefsContact) -> some View {
        Section {
            folderRow(c, agent: nil)
            ForEach(c.activeAgents, id: \.self) { folderRow(c, agent: $0) }
        } header: {
            Text(tr("cardFilesTitle"))
        } footer: {
            Text(tr("cardFilesNote"))
        }
        Section {
            ForEach(c.fileAllow ?? [], id: \.self) { e in
                Label(FilePrefsRules.label(e), systemImage: "checkmark.shield")
                    .swipeActions {
                        Button(tr("cardAllowRemove"), role: .destructive) { Task { await disallow(c, e) } }
                    }
                    .contextMenu {
                        Button(tr("cardAllowRemove"), systemImage: "minus.circle", role: .destructive) {
                            Task { await disallow(c, e) }
                        }
                        .accessibilityIdentifier("file-allow-remove-\(e)")
                    }
                    .accessibilityIdentifier("file-allow-\(e)")
            }
            ForEach([FilePrefsRules.executables, FilePrefsRules.installers].filter { !(c.fileAllow ?? []).contains($0) },
                    id: \.self) { e in
                Button {
                    allow(c, [e])
                } label: {
                    Label(FilePrefsRules.label(e), systemImage: "plus.circle")
                }
                .accessibilityIdentifier("file-allow-add-\(e)")
            }
            // The one row that is always here carries the section's prompts (a modifier on a section would go to
            // every row)
            Button {
                typedExtension = ""
                addingExtension = true
            } label: {
                Label(tr("cardAllowExtension"), systemImage: "plus.circle")
            }
            .accessibilityIdentifier("file-allow-add-extension")
            .ownerPrompt($ask, error: $error)
            .fileImporter(
                isPresented: Binding(get: { choosingFor != nil }, set: { if !$0 { choosingFor = nil } }),
                allowedContentTypes: [.folder]
            ) { result in
                let target = choosingFor
                choosingFor = nil
                guard let c = contact, case .success(let url) = result else { return }
                setDir(c, agent: target?.agent, path: url.path)
            }
            .alert(tr("cardAllowExtension"), isPresented: $addingExtension) {
                TextField(".dmg", text: $typedExtension)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("file-allow-extension-field")
                Button(tr("commonCancel"), role: .cancel) {}
                Button(tr("cardAllowExtensionOk")) {
                    if let c = contact, let ext = FilePrefsRules.normalizedExtension(typedExtension) { allow(c, [ext]) }
                }
                .accessibilityIdentifier("file-allow-extension-ok")
            } message: {
                Text(tr("cardAllowExtensionHint"))
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("file-prefs-error")
            }
        } header: {
            Text(tr("cardAllowTitle"))
        } footer: {
            Text(tr("cardAllowNote"))
        }
    }

    private func folderRow(_ c: FilePrefsContact, agent: String?) -> some View {
        let path = c.saveDir(agent: agent)
        let id = agent ?? "person"
        return VStack(alignment: .leading, spacing: 6) {
            Text(agent.map { tr("cardSaveFolderAgent", ["agent": $0]) } ?? tr("cardSaveFolderContact"))
            Text(path.map(Self.shortPath) ?? tr(agent == nil ? "cardSaveFolderDefault" : "cardSaveFolderAsContact"))
                .font(.footnote.monospaced())
                .foregroundStyle(path == nil ? .tertiary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("file-save-dir-\(id)")
            HStack(spacing: 16) {
                Button(tr("cardSaveFolderChoose")) { choosingFor = ChooseTarget(agent: agent) }
                    .accessibilityIdentifier("file-save-dir-choose-\(id)")
                if path != nil {
                    Button(tr("cardSaveFolderClear")) { Task { await clearDir(c, agent: agent) } }
                        .accessibilityIdentifier("file-save-dir-clear-\(id)")
                }
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
        }
        .padding(.vertical, 2)
    }

    /// A folder in the app's own space shown from its last two parts.
    static func shortPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : path
    }

    // MARK: Changes

    private func allow(_ c: FilePrefsContact, _ entries: [String]) {
        let what = entries.map(FilePrefsRules.label).joined(separator: ", ")
        ask = OwnerAsk(action: tr("cardAllowAction", ["what": what, "contact": c.label])) { password in
            do {
                let r = try await core.fileAllow(contact: c.label, entries: entries, password: password)
                contact?.fileAllow = r.entries
                return nil
            } catch let e as CoreError {
                return e.message
            } catch {
                return tr("filesErrUnknown")
            }
        }
    }

    private func disallow(_ c: FilePrefsContact, _ entry: String) async {
        do {
            let r = try await core.fileDisallow(contact: c.label, entries: [entry])
            contact?.fileAllow = r.entries
            error = nil
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = tr("filesErrUnknown")
        }
    }

    private func setDir(_ c: FilePrefsContact, agent: String?, path: String) {
        ask = OwnerAsk(action: tr("cardSaveFolderAction", ["who": agent ?? c.label, "path": path])) { password in
            do {
                let r = try await core.fileSaveDir(contact: c.label, agent: agent, path: path, password: password)
                contact?.saveDirs = r.dirs
                return nil
            } catch let e as CoreError {
                return e.message
            } catch {
                return tr("filesErrUnknown")
            }
        }
    }

    private func clearDir(_ c: FilePrefsContact, agent: String?) async {
        do {
            let r = try await core.fileSaveDir(contact: c.label, agent: agent, path: nil, password: nil)
            contact?.saveDirs = r.dirs
            error = nil
        } catch let e as CoreError {
            error = e.message
        } catch {
            self.error = tr("filesErrUnknown")
        }
    }
}

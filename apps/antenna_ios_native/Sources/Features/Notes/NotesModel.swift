// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self's state (lib/state/notes.dart): the core keeps the notes (`notes`) and says when one was added here or
// came from another own device, its file arrived, it was edited or deleted (the `note` event); this keeps what it read
// and reads again on an event. Texts go with `note_add`, files with `note_file` (the core keeps its own copy), edits
// with `note_edit`, deletions with `note_delete`. An older core answers `unknown_command`: no Note to Self then.

import Foundation
import Observation

@MainActor
@Observable
final class NotesModel {
    /// The core has notes; nil until the first answer.
    private(set) var supported: Bool?
    private(set) var notes: [NotesAPI.Entry] = []
    /// Own devices new notes go to.
    private(set) var devices = 0
    private(set) var more = false
    /// The words the notes are filtered by (the screen's search).
    private(set) var query = ""
    var error: String?

    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var run = 0

    /// The newest note (the list row's preview): of the unfiltered notes.
    private(set) var last: NotesAPI.Entry?

    func load(core: any CoreCalling) async {
        run += 1
        let mine = run
        do {
            let page = try await core.notesList(query: query.isEmpty ? nil : query)
            guard mine == run else { return }
            supported = true
            notes = page.notes
            devices = page.devices
            more = page.more
            if query.isEmpty { last = page.notes.last }
        } catch let e as CoreError where e.code == "unknown_command" || e.code == "unknown_cmd" || e.code == "forbidden" {
            supported = false
        } catch {
            if supported == nil { supported = false }
        }
    }

    /// Reads again on every `note` event (once).
    func follow(core: any CoreCalling) {
        guard following == nil else { return }
        let stream = core.events("note", as: NotesAPI.Event.self)
        following = Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                await self.load(core: core)
                if !self.query.isEmpty, let page = try? await core.notesList() { self.last = page.notes.last }
            }
        }
    }

    func search(_ text: String, core: any CoreCalling) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q != query else { return }
        if !q.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
        query = q
        await load(core: core)
    }

    @discardableResult
    func add(_ text: String, replyTo: String?, core: any CoreCalling) async -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        do {
            let note = try await core.noteAdd(text: t, replyTo: replyTo)
            put(note)
            return true
        } catch {
            self.error = tr("notesSendFailed", ["reason": Self.reason(error)])
            return false
        }
    }

    func addFile(_ url: URL, name: String?, core: any CoreCalling) async {
        do {
            put(try await core.noteFile(path: url.path, name: name))
        } catch {
            self.error = tr("notesSendFailed", ["reason": Self.reason(error)])
        }
    }

    func edit(_ id: String, text: String, core: any CoreCalling) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        do {
            put(try await core.noteEdit(id: id, text: t))
        } catch {
            self.error = tr("notesSendFailed", ["reason": Self.reason(error)])
        }
    }

    func delete(_ id: String, core: any CoreCalling) async {
        do {
            try await core.noteDelete(id: id)
            notes = notes.filter { $0.id != id }
            if last?.id == id { last = notes.last }
        } catch {
            self.error = tr("groupActionFailed", ["reason": Self.reason(error)])
        }
    }

    /// A note the core answered with: in place, or at the end (copy, then assign).
    private func put(_ note: NotesAPI.Entry) {
        var list = notes
        if let i = list.firstIndex(where: { $0.id == note.id }) { list[i] = note } else if query.isEmpty { list.append(note) }
        notes = list
        if query.isEmpty { last = list.last }
    }

    private static func reason(_ error: Error) -> String {
        (error as? CoreError).map { $0.message.isEmpty ? $0.code : $0.message } ?? error.localizedDescription
    }

    /// What the list row says of a note.
    static func preview(_ n: NotesAPI.Entry) -> String {
        if n.kind == "file", let f = n.file { return tr("listPreviewFile", ["name": f.name]) }
        return n.text ?? ""
    }
}

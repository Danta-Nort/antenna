// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self's requests (CONTROL §46, D-196, D-216), in the shapes of crates/antenna-proto/src/control/notes.rs
// (`NoteView`, `NoteFileView`, `NoteReplyView`, `NotesReply`, `NoteEventBody`). All of them are the owner's: no agent
// request touches notes.

import Foundation

enum NotesAPI {
    /// `NoteFileView`: a note's file.
    struct File: Decodable, Hashable, Sendable {
        var name: String
        var size: Int64
        var mime: String
        /// `saved` (`path` holds it), `arriving`, `held` (waits in Files), `gone`.
        var state: String
        var path: String?
        var fileId: String?
        var durationMs: Int64?
    }

    /// `NoteReplyView`: the note a note answers, as a quote.
    struct Reply: Decodable, Hashable, Sendable {
        var id: String
        var snippet: String
        var found: Bool?
    }

    /// `NoteView`: one note.
    struct Entry: Decodable, Hashable, Sendable, Identifiable {
        var id: String
        var seq: Int64
        var ts: Int64
        /// `text` or `file`.
        var kind: String
        var text: String?
        var file: File?
        /// The own device it was written on; nil: this one.
        var from: String?
        /// How many own devices a note written here went to.
        var synced: Int?
        var editedMs: Int64?
        var reply: Reply?
    }

    /// `notes`: oldest first.
    struct Page: Decodable, Sendable {
        var notes: [Entry]
        var more: Bool
        var devices: Int
        var changes: Bool?
    }

    /// The `note` event.
    struct Event: Decodable, Sendable {
        /// `added`, `file`, `edited`, `deleted`.
        var change: String
        var id: String
        var note: Entry?
    }
}

extension CoreCalling {
    /// `notes`: the owner's notes, oldest first, only those with `query` when given.
    func notesList(query: String? = nil, before: Int64? = nil, limit: Int = 200) async throws -> NotesAPI.Page {
        var args: [String: CoreValue] = ["limit": .int(Int64(limit))]
        if let query, !query.isEmpty { args["query"] = .string(query) }
        if let before { args["before"] = .int(before) }
        return try await call("notes", args, as: NotesAPI.Page.self)
    }

    /// `note_add`: a text note, maybe answering another.
    func noteAdd(text: String, replyTo: String? = nil) async throws -> NotesAPI.Entry {
        var args: [String: CoreValue] = ["text": .string(text)]
        if let replyTo { args["reply_to"] = .string(replyTo) }
        return try await call("note_add", args, as: NotesAPI.Entry.self)
    }

    /// `note_file`: a file as a note; the core keeps its own copy, so `path` may be a temporary file.
    func noteFile(path: String, name: String? = nil) async throws -> NotesAPI.Entry {
        var args: [String: CoreValue] = ["path": .string(path)]
        if let name { args["name"] = .string(name) }
        return try await call("note_file", args, as: NotesAPI.Entry.self)
    }

    /// `note_edit`: a text note's new words, on every own device (D-216).
    func noteEdit(id: String, text: String) async throws -> NotesAPI.Entry {
        try await call("note_edit", ["id": .string(id), "text": .string(text)], as: NotesAPI.Entry.self)
    }

    /// `note_delete`: here and on every own device that takes note changes.
    func noteDelete(id: String) async throws {
        _ = try await call("note_delete", ["id": .string(id)])
    }
}

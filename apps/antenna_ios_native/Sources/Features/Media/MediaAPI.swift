// SPDX-License-Identifier: AGPL-3.0-only
// The media and files requests of the control protocol (docs/CONTROL.md §14 "Files" and "Media"), typed in the exact
// shapes of crates/antenna-proto (control.rs `FileInfo`, `FilePreviewView`, control/media.rs, control/groups.rs). The
// window never reads a contact's file itself: it asks the core for the safe preview, the rebuilt poster or the
// verified ranges, and hands a saved original only to the OS's out-of-process decoders (MediaLoader).

import Foundation

/// A file in quarantine or a sent file (`FileInfo`, v3 and later).
struct FileInfo: Codable, Hashable, Sendable {
    var id: String
    var contact: String
    var linkId: String
    /// `in` / `out`.
    var direction: String
    /// The manifest's name: the contact's data.
    var name: String
    var size: Int64
    var senderMime: String
    var senderVerdict: String
    /// `offered` / `downloaded` / `checked` / `accepted` / `rejected` / `refused` / `sent` / `withdrawn` / `held` /
    /// `blocked`.
    var state: String
    var verdict: String?
    var mime: String?
    var findings: [FileFinding]?
    var dest: String?
    var savedAs: String?
    var savedPath: String?
    var blake3: String
    var sha256: String?
    var messageId: String?
    var createdMs: Int64
    var expiresMs: Int64?
    var reason: String?
    var withdrawal: String?
    var duplicate: Bool?
    var held: FileHeld?
    /// The JSON field is `class`.
    var fileClass: String?
    var labels: [String]?
    var media: FileMedia?
    var fetchOnTap: Bool?
    var mailbox: FileMailbox?
    /// A file this node sent, what its own check found it to be: `photo`, `video` or `voice` (D-222).
    var mediaKind: String?

    enum CodingKeys: String, CodingKey {
        case id, contact, linkId, direction, name, size, senderMime, senderVerdict, state, verdict, mime, findings, dest,
            savedAs, savedPath, blake3, sha256, messageId, createdMs, expiresMs, reason, withdrawal, duplicate, held,
            labels, media, fetchOnTap, mailbox, mediaKind
        case fileClass = "class"
    }

    var incoming: Bool { direction == "in" }
}

struct FileFinding: Codable, Hashable, Sendable {
    var code: String
    var severity: String
    var detail: String
}

struct FileHeld: Codable, Hashable, Sendable {
    var code: String
    var message: String
    var rules: [String]?
}

struct FileMailbox: Codable, Hashable, Sendable {
    var state: String
    var done: Int
    var total: Int
}

/// What a contact said a file looks like (control/media.rs `FileMedia`).
struct FileMedia: Codable, Hashable, Sendable {
    var width: Int
    var height: Int
    var durationMs: Int64?
    var poster: Bool?
    var waveform: [Int]?
    var transcript: FileTranscript?
}

struct FileTranscript: Codable, Hashable, Sendable {
    var text: String
    var lang: String
}

/// The safe preview (`FilePreviewView`): text sanitized, images a PNG the daemon assembled from the pixels.
struct FilePreviewView: Codable, Hashable, Sendable {
    /// `image` / `pdf` / `document` / `text` / `archive` / `none`.
    var kind: String
    var text: String?
    var imagesPngBase64: [String]?
    var truncated: Bool
}

struct FilePreviewReply: Codable, Sendable {
    var file: FileInfo
    var preview: FilePreviewView?
}

struct FilesReply: Codable, Sendable {
    var files: [FileInfo]
}

struct FileMediaReply: Codable, Sendable {
    var sent: Bool
    /// `sent` / `not_taken` / `secret`.
    var transcript: String?
}

struct FilePosterReply: Codable, Sendable {
    var id: String
    var mime: String
    var dataBase64: String
}

struct FilePlayReply: Codable, Sendable {
    var id: String
    var size: Int64
    var mime: String
}

struct FileRangeReply: Codable, Sendable {
    var id: String
    var offset: Int64
    var dataBase64: String
}

/// `file_name_check`: whether a received file can be accepted under a name (preview.8, control/updates.rs).
struct FileNameCheck: Codable, Sendable {
    var name: String
    /// `ok`, or why not (`taken`, `invalid`, `special`, …).
    var state: String
    /// A free name the daemon proposes.
    var suggestion: String?
    var message: String?
}

/// A file in a group message (control/groups.rs `GroupFileView`, D-172).
struct GroupFileView: Codable, Hashable, Sendable {
    var id: String
    var size: Int64
    var senderMime: String
    var original: Bool
    var width: Int?
    var height: Int?
    var durationMs: Int64?
    var linkId: String?
}

/// One message of `group_messages` (only what media needs).
struct GroupMessageView: Codable, Hashable, Sendable {
    var id: String
    var author: String
    var contact: String?
    var own: Bool
    var ts: Int64
    var kind: String
    var text: String?
    var fileName: String?
    var file: GroupFileView?
}

struct GroupMessagesReply: Codable, Sendable {
    var groupId: String
    var messages: [GroupMessageView]
}

/// The `file` event: a file's record changed (downloaded, checked, accepted, withdrawn, its fate from the contact).
struct FileEvent: Codable, Sendable {
    var contact: String
    var linkId: String
    var file: FileInfo
}

/// Where media goes: a contact's chat or a group.
enum MediaChat: Hashable, Sendable {
    case contact(String)
    case group(String)
}

extension CoreCalling {
    /// `share_file`: send the file at the absolute [path] to [contact] (checked, encrypted, offered). Reply: `file`.
    func shareFile(contact: String, path: String, name: String? = nil) async throws -> FileInfo {
        var args: [String: CoreValue] = ["contact": .string(contact), "path": .string(path)]
        if let name { args["name"] = .string(name) }
        return try await call("share_file", args, as: FileInfo.self)
    }

    /// `group_send_file`: the file to the group (D-172), with what it looks like for a photo or a video.
    func groupSendFile(
        group: String, path: String, name: String? = nil, original: Bool = true, width: Int? = nil, height: Int? = nil,
        durationMs: Int64? = nil, posterBase64: String? = nil
    ) async throws -> CoreValue {
        var args: [String: CoreValue] = ["group": .string(group), "path": .string(path), "original": .bool(original)]
        if let name { args["name"] = .string(name) }
        if let width, let height, width > 0, height > 0 {
            args["width"] = .int(Int64(width))
            args["height"] = .int(Int64(height))
            if let posterBase64 { args["poster_base64"] = .string(posterBase64) }
        }
        if let durationMs { args["duration_ms"] = .int(durationMs) }
        return try await call("group_send_file", args)
    }

    /// `files_pending`: the files in quarantine, of one contact; with [all] the accepted ones too.
    func filesPending(contact: String? = nil, all: Bool = false) async throws -> [FileInfo] {
        var args: [String: CoreValue] = [:]
        if let contact { args["contact"] = .string(contact) }
        if all { args["all"] = .bool(true) }
        return try await call("files_pending", args, as: FilesReply.self).files
    }

    /// `files_sent` (x-control/9, D-222): this node's sent files from its own record, oldest first.
    func filesSent(contact: String? = nil) async throws -> [FileInfo] {
        var args: [String: CoreValue] = [:]
        if let contact { args["contact"] = .string(contact) }
        return try await call("files_sent", args, as: FilesReply.self).files
    }

    /// `file_preview`: the daemon's safe preview; the original never leaves quarantine.
    func filePreview(id: String) async throws -> FilePreviewReply {
        try await call("file_preview", ["id": .string(id)], as: FilePreviewReply.self)
    }

    /// `file_accept`: save a received file, under [name] when the contact's name is taken or not allowed (rename).
    /// [force] with the owner's [password]: Keep anyway on a file the check held, or a threat or an unchecked file.
    func fileAccept(id: String, name: String? = nil, force: Bool = false, password: String? = nil) async throws -> FileInfo {
        var args: [String: CoreValue] = ["id": .string(id)]
        if let name { args["name"] = .string(name) }
        if force { args["force"] = .bool(true) }
        if let password { args["password"] = .string(password) }
        return try await call("file_accept", args, as: FileInfo.self)
    }

    /// `file_name`: can a received file be saved under [name]?
    func fileNameCheck(id: String, name: String?) async throws -> FileNameCheck {
        var args: [String: CoreValue] = ["id": .string(id)]
        if let name { args["name"] = .string(name) }
        return try await call("file_name_check", args, as: FileNameCheck.self)
    }

    /// `file_reject`: the record and its key are erased; the contact gets a rejection receipt.
    func fileReject(id: String) async throws -> FileInfo {
        try await call("file_reject", ["id": .string(id)], as: FileInfo.self)
    }

    /// `file_fetch` (D-174): download a file from a contact kept at `limited`, on the owner's tap.
    func fileFetch(id: String) async throws -> FileInfo {
        try await call("file_fetch", ["id": .string(id)], as: FileInfo.self)
    }

    /// `file_withdraw`: take back a sent file the contact has not answered yet.
    func fileWithdraw(id: String) async throws -> FileInfo {
        try await call("file_withdraw", ["id": .string(id)], as: FileInfo.self)
    }

    /// `file_media` (D-165): what a sent photo, video or voice message looks like, for the contact's placeholder.
    func fileMedia(
        id: String, width: Int, height: Int, durationMs: Int64? = nil, posterBase64: String? = nil,
        waveform: [Int]? = nil, transcript: FileTranscript? = nil
    ) async throws -> FileMediaReply {
        var args: [String: CoreValue] = [
            "id": .string(id), "width": .int(Int64(width)), "height": .int(Int64(height)),
        ]
        if let durationMs { args["duration_ms"] = .int(durationMs) }
        if let posterBase64 { args["poster_base64"] = .string(posterBase64) }
        if let waveform { args["waveform"] = .array(waveform.map { .int(Int64($0)) }) }
        if let transcript {
            args["transcript"] = ["text": .string(transcript.text), "lang": .string(transcript.lang)]
        }
        return try await call("file_media", args, as: FileMediaReply.self)
    }

    /// `file_poster`: the poster of a received file as the daemon's check rebuilt it (JPEG bytes).
    func filePoster(id: String) async throws -> Data {
        let r = try await call("file_poster", ["id": .string(id)], as: FilePosterReply.self)
        guard let data = Data(base64Encoded: r.dataBase64) else {
            throw CoreError(code: "bad_reply", message: "poster is not base64")
        }
        return data
    }

    /// `file_play` (D-166): a contact's video before all of it has arrived, once its index passed the check.
    func filePlay(id: String) async throws -> FilePlayReply {
        try await call("file_play", ["id": .string(id)], as: FilePlayReply.self)
    }

    /// `file_range`: verified, decrypted bytes of a video `file_play` opened (at most 1 MiB).
    func fileRange(id: String, offset: Int64, len: Int) async throws -> Data {
        let r = try await call(
            "file_range", ["id": .string(id), "offset": .int(offset), "len": .int(Int64(len))], as: FileRangeReply.self)
        return Data(base64Encoded: r.dataBase64) ?? Data()
    }

    /// `group_messages`: a group's messages, oldest first (files among them).
    func groupMessages(group: String, limit: Int? = nil) async throws -> GroupMessagesReply {
        var args: [String: CoreValue] = ["group": .string(group)]
        if let limit { args["limit"] = .int(Int64(limit)) }
        return try await call("group_messages", args, as: GroupMessagesReply.self)
    }

    /// The caption after an album: the next text message of the chat (T-29), as the send review sends it.
    func sendCaption(_ text: String, to chat: MediaChat) async throws {
        switch chat {
        case .contact(let c):
            _ = try await call("send", ["contact": .string(c), "text": .string(text), "wait_ms": 0])
        case .group(let g):
            _ = try await call("group_send", ["group": .string(g), "text": .string(text)])
        }
    }

    /// The `file` events of the subscription.
    func fileEvents() -> AsyncStream<FileEvent> { events("file", as: FileEvent.self) }
}

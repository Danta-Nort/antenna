// SPDX-License-Identifier: Apache-2.0
//! Note to Self (x-control/9 addition, `docs/CONTROL.md` §46, `docs/PROTOCOL.md` §33, D-196; experimental): the owner's
//! commands `notes`, `note_add`, `note_file`, `note_edit`, `note_delete`, their replies and the `note` event.
//!
//! All of them live in [`super::Request`] only: a note is the owner's own and reaches no agent, so no agent request,
//! MCP tool or agent CLI command touches notes. A note is named by its ID in hex (32 characters).

use serde::{Deserialize, Serialize};

/// `notes`: the owner's notes, newest last, optionally only those that match a search.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NotesReq {
    /// Only notes whose text or file name contains this (case-insensitive for ASCII letters); empty or absent: all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    /// Only notes older than this position (`seq` of a note); absent: the newest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub before: Option<i64>,
    /// At most this many (default 200, at most 1000).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
}

/// `note_add`: a text note.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteAdd {
    /// The text: 1…65536 bytes.
    pub text: String,
    /// The note this one answers (hex ID), quoted on every own device (D-216 addition).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
}

/// `note_edit` (D-216 addition): a note's new words and/or the note it answers, on every own device. At least one of
/// `text` and `reply_to`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteEdit {
    /// The note's ID (hex).
    pub id: String,
    /// Its new words, 1…65536 bytes (a text note only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    /// The note it answers (hex ID), when it has none yet: a quote kept on one device before D-216 moves here once.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
}

/// `note_file`: a file, photo or voice message as a note. The daemon keeps its own copy, so the source may be a
/// temporary file the window removes afterwards.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteFile {
    /// The file: an absolute path, a regular file.
    pub path: String,
    /// The name to keep (default: the file's own name).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// `note_delete`: removes a note from this device and, since D-216, from every own device that takes note changes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteRef {
    /// The note's ID (hex).
    pub id: String,
}

/// A note's file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteFileView {
    /// The name.
    pub name: String,
    /// Size, bytes.
    pub size: u64,
    /// The content's type as this device knows it (by its own look at the bytes, or the check's).
    pub mime: String,
    /// `saved`: [`Self::path`] holds it; `arriving`: it comes from another own device and is not here yet; `held`: it
    /// came, and this device's check held it (the file waits in Files for the owner); `gone`: the copy was removed.
    pub state: String,
    /// Where the file is on this device, while `saved`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The file's record in `files` on this device, for a note that came from another own device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_id: Option<String>,
    /// A voice or video message's length, ms, as this device's check read it from the file's container (D-218), for a
    /// note that came from another own device; the device that wrote the note knows its own recording.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
}

/// One note.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteView {
    /// The note's ID (hex), the same on every own device that has it.
    pub id: String,
    /// Its position on this device (ascending), for paging with `before`.
    pub seq: i64,
    /// When it was written, the writing device's clock, Unix ms.
    pub ts: u64,
    /// `text` or `file`.
    pub kind: String,
    /// The text, for `kind = "text"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    /// The file, for `kind = "file"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<NoteFileView>,
    /// The own device it was written on (its contact label); absent: this device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
    /// For a note written here: how many of the owner's own devices it went to (their nodes have `note/0`).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub synced: u32,
    /// When its words were last edited, on any own device, that device's clock (D-216 addition); `text` is the newest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_ms: Option<u64>,
    /// The note it answers (D-216 addition).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<NoteReplyView>,
}

/// The note a note answers, as a quote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteReplyView {
    /// Its ID (hex).
    pub id: String,
    /// Its start as this device has it now (its newest words, or its file's name), or the start sent with the quote
    /// when it is not here.
    pub snippet: String,
    /// The note is here, so a tap can go to it.
    #[serde(default)]
    pub found: bool,
}

fn is_zero(v: &u32) -> bool {
    *v == 0
}

/// `notes` reply.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotesReply {
    /// The notes, oldest first.
    pub notes: Vec<NoteView>,
    /// There are older ones than the first.
    pub more: bool,
    /// The owner's own devices notes go to now (contacts at level 5 whose nodes have `note/0`).
    pub devices: u32,
    /// This daemon keeps edits, quotes and deletions of notes and sends them to the own devices that take them
    /// (`note_edit`, `note_add.reply_to`; D-216 addition). Absent from an older daemon.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub changes: bool,
}

/// The `note` event: a note was added here or came from another own device (`change` `added`), its file arrived or was
/// held (`file`), its words or quote changed here or on another own device (`edited`, D-216), or it was deleted here or
/// on another own device (`deleted`, with only the ID).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteEventBody {
    /// `added`, `file`, `edited`, `deleted`; the vocabulary may grow.
    pub change: String,
    /// The note's ID (hex).
    pub id: String,
    /// The note as it is now (absent for `deleted`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<NoteView>,
}

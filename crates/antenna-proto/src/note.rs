// SPDX-License-Identifier: Apache-2.0
//! Note to Self between the owner's own devices (`docs/PROTOCOL.md` §33; D-196, experimental).
//!
//! A note is the owner's message to themselves. Each device keeps its notes in its own encrypted database; a new note
//! also goes, as a `control` / `note` message of the history from the side's link-root, to every contact the device
//! holds at trust level 5 (the owner's own devices, D-99) whose node announced [`FEATURE_NOTE`]. A note with a file
//! names the file offer that follows it in the same link by the manifest's `file_id`: the file itself travels as any
//! file offer does (PROTOCOL §19, through the mailbox with D-187). Nothing new is encrypted or signed: the body rides
//! the link's ratchet and the history's signature like every other control body.

use serde::{Deserialize, Serialize};

use crate::link::MAX_TEXT;

/// Feature that announces the `note` control body. A node without it refuses an unknown body, so it gets none: the
/// note stays on the devices that know it.
pub const FEATURE_NOTE: &str = "note/0";

/// Feature that announces the `note_change` control body (D-216): a note's edit, the note it answers and its deletion
/// reach every own device. A node with only [`FEATURE_NOTE`] refuses the unknown body, so it gets none: it shows the
/// note as written and keeps it until its owner deletes it there.
pub const FEATURE_NOTE_CHANGE: &str = "note-change/0";

/// `{"note": {"id": bstr .size 16, "ts": uint, "text"?: tstr, "file"?: bstr .size 16}}`: one note of the side's owner.
/// Exactly one of `text` and `file`: a text note, or the file offer with that `file_id` that comes next in the link.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteBody {
    /// The note's ID, random, the same on every device that has the note.
    #[serde(with = "serde_bytes")]
    pub id: [u8; 16],
    /// When the note was written, the writing device's clock, Unix ms: the same on every device (a message's own `ts`
    /// differs per link).
    pub ts: u64,
    /// The note's text, 1…[`MAX_TEXT`] bytes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    /// The `file_id` of the manifest of this side's next file offer in the link, which carries the note's file.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "serde_bytes_opt16"
    )]
    pub file: Option<[u8; 16]>,
}

impl NoteBody {
    /// Exactly one of the text and the file; the text not empty and within [`MAX_TEXT`].
    pub fn valid(&self) -> bool {
        match (&self.text, &self.file) {
            (Some(t), None) => !t.is_empty() && t.len() <= MAX_TEXT,
            (None, Some(_)) => true,
            _ => false,
        }
    }
}

/// `{"note_change": {"id": bstr .size 16, "ts": uint, "text"?: tstr, "reply"?: {"id": bstr .size 16, "snippet": tstr},
/// "deleted"?: true}}`: the owner changed a note on one device (D-216). Exactly one of: new words (`text`), the note it
/// answers (`reply`), or `deleted`; `text` and `reply` may come together.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteChangeBody {
    /// The note changed.
    #[serde(with = "serde_bytes")]
    pub id: [u8; 16],
    /// When it was changed, the changing device's clock, Unix ms: the newest edit wins on every device.
    pub ts: u64,
    /// The note's new words, 1…[`MAX_TEXT`] bytes (a text note only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    /// The note this one answers (set once; a later one changes nothing).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply: Option<NoteReply>,
    /// The note is deleted on every own device; `false` is never written.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub deleted: bool,
}

/// The note a note answers, with a short start of it for a device that does not have that note.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoteReply {
    /// The note answered.
    #[serde(with = "serde_bytes")]
    pub id: [u8; 16],
    /// Its start (or its file's name): at most [`crate::msgaction::MAX_SNIPPET`] bytes, no control characters but
    /// line breaks.
    pub snippet: String,
}

impl NoteChangeBody {
    /// A deletion alone, or new words and/or a quote within their bounds.
    pub fn valid(&self) -> bool {
        if self.deleted {
            return self.text.is_none() && self.reply.is_none();
        }
        let text_ok = self
            .text
            .as_ref()
            .is_none_or(|t| !t.is_empty() && t.len() <= MAX_TEXT);
        let reply_ok = self
            .reply
            .as_ref()
            .is_none_or(|r| crate::msgaction::valid_snippet(&r.snippet) && r.id != self.id);
        (self.text.is_some() || self.reply.is_some()) && text_ok && reply_ok
    }
}

/// `Option<[u8; 16]>` as a CBOR byte string (serde_bytes has no fixed-size `Option`).
mod serde_bytes_opt16 {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(v: &Option<[u8; 16]>, s: S) -> Result<S::Ok, S::Error> {
        match v {
            Some(b) => s.serialize_bytes(b),
            None => s.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<[u8; 16]>, D::Error> {
        let v: Option<serde_bytes::ByteBuf> = Option::deserialize(d)?;
        match v {
            None => Ok(None),
            Some(b) => <[u8; 16]>::try_from(b.as_slice())
                .map(Some)
                .map_err(|_| serde::de::Error::invalid_length(b.len(), &"16 bytes")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Body, EnvelopeCore, MessageId, MessageType, from_cbor, to_cbor};

    fn core(body: Body) -> EnvelopeCore {
        EnvelopeCore {
            salt: [2; 32],
            author: [3; 32],
            parents: vec![MessageId([4; 32])],
            lamport: 9,
            ts: 1_790_000_000_000,
            n: 3,
            kind: MessageType::Control,
            body,
            to: None,
            topic: None,
            urgent: None,
            reply: None,
            fwd: None,
        }
    }

    fn body_of(bytes: &[u8]) -> ciborium::Value {
        let v: ciborium::Value = from_cbor(bytes).unwrap();
        v.as_map()
            .unwrap()
            .iter()
            .find(|(k, _)| k.as_text() == Some("body"))
            .map(|(_, v)| v.clone())
            .unwrap()
    }

    #[test]
    fn a_note_travels_as_its_id_and_one_field() {
        let text = core(Body::Note(NoteBody {
            id: [7; 16],
            ts: 1_790_000_000_000,
            text: Some("Buy milk".into()),
            file: None,
        }));
        let bytes = to_cbor(&text).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), text);
        let body = body_of(&bytes);
        let (k, inner) = &body.as_map().unwrap()[0];
        assert_eq!(k.as_text(), Some("note"));
        let inner = inner.as_map().unwrap();
        assert_eq!(inner.len(), 3);
        assert_eq!(inner[0].0.as_text(), Some("id"));
        assert_eq!(inner[0].1.as_bytes().map(Vec::len), Some(16));

        let file = core(Body::Note(NoteBody {
            id: [7; 16],
            ts: 1_790_000_000_000,
            text: None,
            file: Some([9; 16]),
        }));
        let bytes = to_cbor(&file).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), file);
        let body = body_of(&bytes);
        let inner = body.as_map().unwrap()[0].1.as_map().unwrap().clone();
        let f = inner
            .iter()
            .find(|(k, _)| k.as_text() == Some("file"))
            .unwrap();
        // A byte string, never an array of numbers
        assert_eq!(f.1.as_bytes().map(Vec::len), Some(16));
    }

    #[test]
    fn unknown_fields_and_wrong_sizes_are_refused() {
        #[derive(Serialize)]
        struct Wider {
            #[serde(with = "serde_bytes")]
            id: [u8; 16],
            text: String,
            trust: u8,
        }
        let b = to_cbor(&Wider {
            id: [1; 16],
            text: "x".into(),
            trust: 5,
        })
        .unwrap();
        assert!(from_cbor::<NoteBody>(&b).is_err());
        #[derive(Serialize)]
        struct Short {
            #[serde(with = "serde_bytes")]
            id: [u8; 15],
        }
        assert!(from_cbor::<NoteBody>(&to_cbor(&Short { id: [1; 15] }).unwrap()).is_err());
    }

    #[test]
    fn a_change_is_its_id_and_what_changed() {
        let edit = NoteChangeBody {
            id: [7; 16],
            ts: 5,
            text: Some("Buy oat milk".into()),
            ..NoteChangeBody::default()
        };
        assert!(edit.valid());
        let bytes = to_cbor(&core(Body::NoteChange(edit.clone()))).unwrap();
        assert_eq!(
            from_cbor::<EnvelopeCore>(&bytes).unwrap().body,
            Body::NoteChange(edit)
        );
        let body = body_of(&bytes);
        let (k, inner) = &body.as_map().unwrap()[0];
        assert_eq!(k.as_text(), Some("note_change"));
        // `deleted: false` and the absent quote are not written
        assert_eq!(inner.as_map().unwrap().len(), 3);
        let gone = NoteChangeBody {
            id: [7; 16],
            ts: 6,
            deleted: true,
            ..NoteChangeBody::default()
        };
        assert!(gone.valid());
        let quote = NoteChangeBody {
            id: [7; 16],
            ts: 6,
            reply: Some(NoteReply {
                id: [8; 16],
                snippet: "Passport".into(),
            }),
            ..NoteChangeBody::default()
        };
        assert!(quote.valid());
        // Nothing changed, a deletion with words, empty or too long words, a bad snippet, a note answering itself
        assert!(
            !NoteChangeBody {
                id: [7; 16],
                ts: 1,
                ..NoteChangeBody::default()
            }
            .valid()
        );
        assert!(
            !NoteChangeBody {
                text: Some("x".into()),
                ..gone.clone()
            }
            .valid()
        );
        assert!(
            !NoteChangeBody {
                text: Some(String::new()),
                ..quote.clone()
            }
            .valid()
        );
        assert!(
            !NoteChangeBody {
                text: Some("x".repeat(MAX_TEXT + 1)),
                ..quote.clone()
            }
            .valid()
        );
        assert!(
            !NoteChangeBody {
                reply: Some(NoteReply {
                    id: [8; 16],
                    snippet: "a\u{7}b".into(),
                }),
                ..quote.clone()
            }
            .valid()
        );
        assert!(
            !NoteChangeBody {
                reply: Some(NoteReply {
                    id: [7; 16],
                    snippet: String::new(),
                }),
                ..quote
            }
            .valid()
        );
        // An older body's shape with an unknown field is refused, as `note` is
        #[derive(Serialize)]
        struct Wider {
            #[serde(with = "serde_bytes")]
            id: [u8; 16],
            ts: u64,
            deleted: bool,
            from: u8,
        }
        let b = to_cbor(&Wider {
            id: [1; 16],
            ts: 1,
            deleted: true,
            from: 2,
        })
        .unwrap();
        assert!(from_cbor::<NoteChangeBody>(&b).is_err());
    }

    #[test]
    fn exactly_one_of_text_and_file() {
        let n = |text: Option<&str>, file: Option<[u8; 16]>| NoteBody {
            id: [1; 16],
            ts: 1,
            text: text.map(str::to_string),
            file,
        };
        assert!(n(Some("a"), None).valid());
        assert!(n(None, Some([2; 16])).valid());
        assert!(!n(None, None).valid());
        assert!(!n(Some("a"), Some([2; 16])).valid());
        assert!(!n(Some(""), None).valid());
        assert!(!n(Some(&"x".repeat(MAX_TEXT + 1)), None).valid());
    }
}

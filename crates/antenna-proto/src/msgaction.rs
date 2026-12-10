// SPDX-License-Identifier: Apache-2.0
//! Message actions: reply, forward, edit and delete (`docs/PROTOCOL.md` §34; D-215).
//!
//! - **Reply**: a `text` message carries `reply {id, snippet}` in its core, the message it answers and a short piece
//!   of it, so the receiver can show the quote even when it no longer has that message (Signal's quote carries its
//!   text too).
//! - **Forward**: a `text` or `file` message carries `fwd: true`. Nothing says who wrote the original.
//! - **Edit**: a `control` message `{"edit": {"ref": id, "text": tstr}}` from the original's own author key, within
//!   [`EDIT_WINDOW_MS`] of the original by the author's clock. The newest by the author's counter `n` is shown.
//! - **Delete for everyone**: a `tombstone` message `{"delete": {"ref": id}}` (SPEC §8: the text and attachments are
//!   erased, the ID and the chain stay) from the original's author side, within [`DELETE_WINDOW_MS`].
//!
//! All four go only to a node that announced [`FEATURE_MSG_ACTIONS`]: an older node refuses unknown fields and bodies,
//! so it gets a reply or a forward as a plain message and never an edit or a deletion. Groups carry the same bodies
//! inside their MLS application messages (§28.4).

use serde::{Deserialize, Serialize};

use crate::MessageId;

/// Feature that announces the `reply` and `fwd` fields and the `edit` and `delete` bodies.
pub const FEATURE_MSG_ACTIONS: &str = "msg-actions/0";

/// How long after the original its author may edit it: 24 hours, as Signal allows.
pub const EDIT_WINDOW_MS: u64 = 24 * 60 * 60 * 1000;
/// How long after the original its author may delete it for everyone: 24 hours, as Signal allows.
pub const DELETE_WINDOW_MS: u64 = 24 * 60 * 60 * 1000;
/// The longest quote snippet, bytes.
pub const MAX_SNIPPET: usize = 200;

/// `reply` of a message's core: the message it answers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReplyRef {
    /// The message answered: an ID of the same chat (the link's history, or the group's).
    pub id: MessageId,
    /// The start of that message as the author saw it: at most [`MAX_SNIPPET`] bytes, no control characters except
    /// line breaks. Display only: the receiver shows its own copy when it has one.
    pub snippet: String,
}

impl ReplyRef {
    /// The snippet fits ([`valid_snippet`]).
    pub fn valid(&self) -> bool {
        valid_snippet(&self.snippet)
    }
}

/// A snippet: at most [`MAX_SNIPPET`] bytes, no control characters but `\n`. It may be empty (a file without a name).
pub fn valid_snippet(s: &str) -> bool {
    s.len() <= MAX_SNIPPET && !s.chars().any(|c| c.is_control() && c != '\n')
}

/// The snippet of a text: its start, cut on a character boundary to at most [`MAX_SNIPPET`] bytes, control
/// characters other than `\n` made spaces.
pub fn snippet_of(text: &str) -> String {
    let mut out = String::new();
    for c in text.chars() {
        let c = if c.is_control() && c != '\n' { ' ' } else { c };
        if out.len() + c.len_utf8() > MAX_SNIPPET {
            break;
        }
        out.push(c);
    }
    out
}

/// `control` body `{"edit": {"ref": bstr .size 32, "text": tstr}}`: the new text of a `text` message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EditBody {
    /// The message edited.
    #[serde(rename = "ref")]
    pub reference: MessageId,
    /// Its new text: 1…`max` bytes ([`crate::link::MAX_TEXT`] in a link, [`crate::group::MAX_GROUP_TEXT`] in a group).
    pub text: String,
}

impl EditBody {
    /// The text is not empty and at most `max` bytes.
    pub fn valid(&self, max: usize) -> bool {
        !self.text.is_empty() && self.text.len() <= max
    }
}

/// `tombstone` body `{"delete": {"ref": bstr .size 32}}`: the author takes a message back for everyone.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeleteBody {
    /// The message deleted.
    #[serde(rename = "ref")]
    pub reference: MessageId,
}

/// Whether an action written at `action_ts` on a message written at `original_ts` (both the same author's clock) is in
/// time for `window`.
pub fn in_time(original_ts: u64, action_ts: u64, window: u64) -> bool {
    action_ts.saturating_sub(original_ts) <= window
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Body, EnvelopeCore, MessageType, from_cbor, to_cbor};

    fn core(kind: MessageType, body: Body) -> EnvelopeCore {
        EnvelopeCore {
            salt: [2; 32],
            author: [3; 32],
            parents: vec![],
            lamport: 1,
            ts: 1,
            n: 1,
            kind,
            body,
            to: None,
            topic: None,
            urgent: None,
            reply: None,
            fwd: None,
        }
    }

    fn keys(c: &EnvelopeCore) -> Vec<String> {
        let v: ciborium::Value = from_cbor(&to_cbor(c).unwrap()).unwrap();
        v.as_map()
            .unwrap()
            .iter()
            .filter_map(|(k, _)| k.as_text().map(str::to_string))
            .collect()
    }

    /// Without the fields the bytes are exactly those an older node writes; with them they round-trip.
    #[test]
    fn reply_and_forward_are_absent_unless_set() {
        let mut c = core(MessageType::Text, Body::Text("hi".into()));
        assert!(!keys(&c).iter().any(|k| k == "reply" || k == "fwd"));
        c.reply = Some(ReplyRef {
            id: MessageId([7; 32]),
            snippet: "the question".into(),
        });
        c.fwd = Some(true);
        let k = keys(&c);
        assert!(k.contains(&"reply".to_string()) && k.contains(&"fwd".to_string()));
        let back: EnvelopeCore = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        assert_eq!(back, c);
    }

    #[test]
    fn edit_and_delete_wire_shape() {
        let c = core(
            MessageType::Control,
            Body::Edit(EditBody {
                reference: MessageId([1; 32]),
                text: "fixed".into(),
            }),
        );
        let back: EnvelopeCore = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        assert_eq!(back, c);
        let c = core(
            MessageType::Tombstone,
            Body::Delete(DeleteBody {
                reference: MessageId([1; 32]),
            }),
        );
        let v: ciborium::Value = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        let get = |k: &str| {
            v.as_map()
                .unwrap()
                .iter()
                .find(|(kk, _)| kk.as_text() == Some(k))
                .map(|(_, v)| v.clone())
                .unwrap()
        };
        assert_eq!(get("type").as_text(), Some("tombstone"));
        assert_eq!(get("body").as_map().unwrap()[0].0.as_text(), Some("delete"));
        let back: EnvelopeCore = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        assert_eq!(back, c);
    }

    #[test]
    fn snippets_are_short_and_plain() {
        let long = "\u{1F600}".repeat(100);
        let s = snippet_of(&long);
        assert!(s.len() <= MAX_SNIPPET && valid_snippet(&s));
        assert_eq!(s.chars().count(), MAX_SNIPPET / 4);
        assert_eq!(snippet_of("a\u{202E}b\tc\nd"), "a\u{202E}b c\nd");
        assert!(!valid_snippet("a\u{0007}"));
        assert!(!valid_snippet(&"x".repeat(MAX_SNIPPET + 1)));
        assert!(valid_snippet(""));
    }

    #[test]
    fn time_windows() {
        assert!(in_time(1_000, 1_000 + EDIT_WINDOW_MS, EDIT_WINDOW_MS));
        assert!(!in_time(1_000, 1_001 + EDIT_WINDOW_MS, EDIT_WINDOW_MS));
        assert!(
            in_time(5_000, 1_000, DELETE_WINDOW_MS),
            "a clock that went back"
        );
    }
}

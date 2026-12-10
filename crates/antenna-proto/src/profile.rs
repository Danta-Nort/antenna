// SPDX-License-Identifier: Apache-2.0
//! The side's own name and read receipts (`docs/PROTOCOL.md` §31; D-185).
//!
//! - **A name** ([`NameBody`], feature [`FEATURE_NAME`]): the name the side's owner gave themselves and the `@name`
//!   they show, as a `control` message of the history from the side's link-root. It is the contact's own word, shown
//!   when the receiving owner has not named the contact; it never decides anything.
//! - **Read** (feature [`FEATURE_READ`]): the side's owner read the contact's messages. It travels as the existing
//!   receipt of PROTOCOL §18 with `actor` [`READ_ACTOR`], `action` [`READ_ACTION`] and `decision` `allowed`; the
//!   feature only says the contact's node shows it as a message status rather than as a line of the chat.

use serde::{Deserialize, Serialize};

/// Feature that announces the `name` control body (`docs/PROTOCOL.md` §21 `features`). A node without it refuses an
/// unknown body, so it gets nothing and keeps showing its own label for the contact.
pub const FEATURE_NAME: &str = "name/0";
/// Feature that announces the owner's read receipts as message statuses (`docs/PROTOCOL.md` §31.2). A node without it
/// would show each receipt as a line of the chat, so it gets none.
pub const FEATURE_READ: &str = "read/0";

/// Longest name, bytes (as a pairing request's name, PROTOCOL §29.4).
pub const MAX_NAME: usize = 64;
/// Longest `@name`, bytes (`directory::NAME_MAX`).
pub const MAX_USERNAME: usize = crate::directory::NAME_MAX;

/// The receipt's `actor` of a read by the side's owner.
pub const READ_ACTOR: &str = "owner";
/// The receipt's `action` of a read.
pub const READ_ACTION: &str = "read_messages";
/// The receipt's `decision` of a read.
pub const READ_DECISION: &str = "allowed";

/// `{"name": {"name"?: tstr, "username"?: tstr}}`: what the side's owner calls themselves now. Both empty: the side
/// has no name any more (the contact falls back to its own label).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NameBody {
    /// The display name, 1…[`MAX_NAME`] bytes; empty (absent) when the owner gave none.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// The `@name` the side shows, as typed (without `@`); empty (absent) when it shows none.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub username: String,
}

impl NameBody {
    /// The size and character rules: a name without control or direction-override characters, no space at either
    /// end; an `@name` that is a valid directory name in its canonical form when lower-cased.
    pub fn valid(&self) -> bool {
        valid_name(&self.name) && (self.username.is_empty() || valid_username(&self.username))
    }
}

/// A display name: at most [`MAX_NAME`] bytes, no control characters, no bidirectional overrides or isolates (they
/// would let a name reorder the text around it), no space at either end. Empty is valid: no name.
pub fn valid_name(name: &str) -> bool {
    name.len() <= MAX_NAME && name.trim() == name && !name.chars().any(not_in_names)
}

/// A name someone else gave (a message request's, PROTOCOL §29.4, §29.8) as it may be stored and shown: the
/// characters [`valid_name`] refuses taken out (control characters, bidirectional overrides and isolates) and the
/// spaces at either end trimmed. A name that only reordered or hid text around it becomes empty.
pub fn strip_name(name: &str) -> String {
    let kept: String = name.chars().filter(|c| !not_in_names(*c)).collect();
    kept.trim().to_string()
}

/// The characters a shown name never holds: control characters, and the bidirectional overrides and isolates that
/// would let it reorder the text around it (U+202A–U+202E, U+2066–U+2069).
pub(crate) fn not_in_names(c: char) -> bool {
    c.is_control() || matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// An `@name` as shown (ASCII letters in any case, digits, `_`), valid by the directory's rules once lower-cased.
pub fn valid_username(u: &str) -> bool {
    u.len() <= MAX_USERNAME
        && u.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && crate::directory::normalize_name(u).is_ok()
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

    #[test]
    fn the_name_travels_as_its_two_fields() {
        let c = core(Body::Name(NameBody {
            name: "Maria Silva".into(),
            username: "Maria_S".into(),
        }));
        let bytes = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), c);
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let body = v
            .as_map()
            .unwrap()
            .iter()
            .find(|(k, _)| k.as_text() == Some("body"))
            .map(|(_, v)| v)
            .unwrap();
        let (k, inner) = &body.as_map().unwrap()[0];
        assert_eq!(k.as_text(), Some("name"));
        assert_eq!(inner.as_map().unwrap().len(), 2);
        // No name at all: an empty map
        let empty = to_cbor(&Body::Name(NameBody::default())).unwrap();
        let v: ciborium::Value = from_cbor(&empty).unwrap();
        assert!(v.as_map().unwrap()[0].1.as_map().unwrap().is_empty());
    }

    #[test]
    fn unknown_fields_are_refused() {
        #[derive(Serialize)]
        struct Wider {
            name: String,
            trust: u8,
        }
        let b = to_cbor(&Wider {
            name: "A".into(),
            trust: 5,
        })
        .unwrap();
        assert!(from_cbor::<NameBody>(&b).is_err());
    }

    #[test]
    fn the_rules() {
        let ok = |n: &str, u: &str| {
            NameBody {
                name: n.into(),
                username: u.into(),
            }
            .valid()
        };
        assert!(ok("Maria", ""));
        assert!(ok(
            "\u{41c}\u{430}\u{440}\u{438}\u{44f} \u{418}\u{432}\u{430}\u{43d}\u{43e}\u{432}\u{430}",
            "maria_ivanova"
        ));
        assert!(ok("", ""));
        assert!(ok("", "Maria_S"));
        assert!(ok(&"é".repeat(32), ""));
        assert!(!ok(&"é".repeat(33), ""));
        assert!(!ok(" Maria", ""));
        assert!(!ok("Maria\n", ""));
        assert!(!ok("Ma\u{202E}ria", ""));
        assert!(!ok("Ma\u{2067}ria", ""));
        assert!(!ok("Maria", "@maria"));
        assert!(!ok("Maria", "mar"));
        assert!(!ok("Maria", "maria-s"));
        assert!(!ok("Maria", "antenna_team"));
        assert!(!ok("Maria", "maria\u{212A}"));
    }

    /// What `valid_name` refuses, `strip_name` takes out, so a stripped name is always a valid one (within the size).
    #[test]
    fn a_name_from_someone_else_loses_what_could_reorder_the_text() {
        assert_eq!(strip_name("Maria"), "Maria");
        assert_eq!(strip_name("Mom\u{202E}\u{2066}"), "Mom");
        assert_eq!(strip_name("\u{202E}evaD"), "evaD");
        assert_eq!(strip_name(" Ma\nria\u{0007} "), "Maria");
        assert_eq!(strip_name("\u{2067}\u{2069}"), "");
        // An emoji sequence keeps its joiners: they are not direction characters
        assert_eq!(
            strip_name("A\u{1F468}\u{200D}\u{1F467}"),
            "A\u{1F468}\u{200D}\u{1F467}"
        );
        for n in ["Ma\u{202E}ria", " x\u{2068} ", "a\tb"] {
            assert!(valid_name(&strip_name(n)), "{n:?}");
        }
    }
}

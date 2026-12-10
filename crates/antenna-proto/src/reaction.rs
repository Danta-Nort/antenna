// SPDX-License-Identifier: Apache-2.0
//! Reactions to a message (`docs/PROTOCOL.md` §32; D-195).
//!
//! A side's person puts one emoji under a message of the link's history, replaces it with another or takes it back:
//! a `control` message of the history from the side's link-root, `{"react": {"ref": <message ID>, "emoji": tstr /
//! null}}`, sent only to a node that announced [`FEATURE_REACT`]. The newest reaction of a side to a message (by the
//! author's counter `n`) is the one shown; `null` takes it back. Display only: a reaction never decides anything.

use serde::{Deserialize, Serialize};

use crate::MessageId;

/// Feature that announces the `react` control body (`docs/PROTOCOL.md` §21 `features`). A node without it refuses an
/// unknown body, so it gets nothing.
pub const FEATURE_REACT: &str = "react/0";

/// Longest emoji, bytes: the longest emoji ZWJ sequences with skin tones are 35 bytes.
pub const MAX_EMOJI: usize = 64;
/// Most emoji joined by U+200D ZERO WIDTH JOINER in one reaction (the longest standard sequences join four).
pub const MAX_ELEMENTS: usize = 8;

/// The reactions offered first, in the bar's order (like the leaders' default bars). Any other single emoji is valid.
pub const QUICK: &[&str] = &[
    "\u{1F44D}",        // 👍
    "\u{2764}\u{FE0F}", // ❤️
    "\u{1F602}",        // 😂
    "\u{1F62E}",        // 😮
    "\u{1F622}",        // 😢
    "\u{1F44E}",        // 👎
];

/// `control` body `{"react": {"ref": bstr .size 32, "emoji": tstr / null}}` (PROTOCOL §32).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReactBody {
    /// The message reacted to: an ID of the link's history (either side's text or file message).
    #[serde(rename = "ref")]
    pub reference: MessageId,
    /// The emoji; `None` (CBOR `null`) takes the side's reaction back.
    pub emoji: Option<String>,
}

impl ReactBody {
    /// The emoji, when present, is one emoji ([`valid_emoji`]).
    pub fn valid(&self) -> bool {
        self.emoji.as_deref().is_none_or(valid_emoji)
    }
}

const ZWJ: char = '\u{200D}';
const VS16: char = '\u{FE0F}';
const KEYCAP: char = '\u{20E3}';
const TAG_END: char = '\u{E007F}';

fn regional_indicator(c: char) -> bool {
    ('\u{1F1E6}'..='\u{1F1FF}').contains(&c)
}

fn skin_tone(c: char) -> bool {
    ('\u{1F3FB}'..='\u{1F3FF}').contains(&c)
}

fn tag(c: char) -> bool {
    ('\u{E0020}'..='\u{E007E}').contains(&c)
}

/// The blocks of Unicode's `Extended_Pictographic` property, a slight superset: every emoji base is in it, and nothing
/// in it reorders or hides text (no controls, format characters or letters).
fn pictographic(c: char) -> bool {
    if regional_indicator(c) || skin_tone(c) {
        return false;
    }
    matches!(c as u32,
        0x00A9 | 0x00AE | 0x203C | 0x2049 | 0x2122 | 0x2139
        | 0x2194..=0x2199 | 0x21A9..=0x21AA | 0x231A..=0x231B | 0x2328 | 0x2388 | 0x23CF
        | 0x23E9..=0x23F3 | 0x23F8..=0x23FA | 0x24C2 | 0x25AA..=0x25AB | 0x25B6 | 0x25C0
        | 0x25FB..=0x25FE | 0x2600..=0x27BF | 0x2934..=0x2935 | 0x2B05..=0x2B07
        | 0x2B1B..=0x2B1C | 0x2B50 | 0x2B55 | 0x3030 | 0x303D | 0x3297 | 0x3299
        | 0x1F000..=0x1FAFF | 0x1FC00..=0x1FFFD)
}

/// One emoji, as the emoji ZWJ sequence grammar of Unicode TS #51 §1.4.9 describes it: elements joined by U+200D,
/// each a flag (two regional indicators), a keycap (`0-9#*`, optional U+FE0F, U+20E3), or a pictographic character
/// with an optional U+FE0F or skin tone and an optional tag sequence (subdivision flags); every element after a joiner
/// starts with a pictographic character, so the whole is one grapheme cluster. At most [`MAX_EMOJI`] bytes and
/// [`MAX_ELEMENTS`] elements. A text, a letter, a control or direction character is never valid.
pub fn valid_emoji(s: &str) -> bool {
    if s.is_empty() || s.len() > MAX_EMOJI {
        return false;
    }
    let mut it = s.chars().peekable();
    let mut elements = 0;
    loop {
        let Some(c) = it.next() else { return false };
        elements += 1;
        if elements > MAX_ELEMENTS {
            return false;
        }
        if regional_indicator(c) && elements == 1 {
            // A flag: exactly two regional indicators, nothing joined to it
            return it.next().is_some_and(regional_indicator) && it.next().is_none();
        } else if matches!(c, '0'..='9' | '#' | '*') && elements == 1 {
            // A keycap: nothing joined to it either
            if it.peek() == Some(&VS16) {
                it.next();
            }
            return it.next() == Some(KEYCAP) && it.next().is_none();
        } else if pictographic(c) {
            match it.peek() {
                Some(&VS16) => {
                    it.next();
                }
                Some(&m) if skin_tone(m) => {
                    it.next();
                }
                _ => {}
            }
            if it.peek().is_some_and(|&t| tag(t)) {
                while it.peek().is_some_and(|&t| tag(t)) {
                    it.next();
                }
                if it.next() != Some(TAG_END) {
                    return false;
                }
            }
        } else {
            return false;
        }
        match it.next() {
            None => return true,
            Some(ZWJ) => {}
            Some(_) => return false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Body, EnvelopeCore, MessageType, from_cbor, to_cbor};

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
    fn a_reaction_travels_as_ref_and_emoji_and_a_removal_as_null() {
        let set = core(Body::React(ReactBody {
            reference: MessageId([7; 32]),
            emoji: Some("\u{2764}\u{FE0F}".into()),
        }));
        let bytes = to_cbor(&set).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), set);
        let body = body_of(&bytes);
        let (k, inner) = &body.as_map().unwrap()[0];
        assert_eq!(k.as_text(), Some("react"));
        let fields = inner.as_map().unwrap();
        assert_eq!(fields.len(), 2);
        assert_eq!(fields[0].0.as_text(), Some("ref"));
        assert_eq!(fields[0].1.as_bytes().map(Vec::len), Some(32));
        assert_eq!(fields[1].1.as_text(), Some("\u{2764}\u{FE0F}"));

        let off = core(Body::React(ReactBody {
            reference: MessageId([7; 32]),
            emoji: None,
        }));
        let bytes = to_cbor(&off).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), off);
        let body = body_of(&bytes);
        let fields = body.as_map().unwrap()[0].1.as_map().unwrap().clone();
        assert!(fields[1].1.is_null(), "a removal is an explicit null");
    }

    #[test]
    fn unknown_fields_and_short_refs_are_refused() {
        #[derive(Serialize)]
        struct Wider {
            #[serde(rename = "ref", with = "serde_bytes")]
            reference: [u8; 32],
            emoji: String,
            count: u8,
        }
        let b = to_cbor(&Wider {
            reference: [1; 32],
            emoji: "\u{1F44D}".into(),
            count: 9,
        })
        .unwrap();
        assert!(from_cbor::<ReactBody>(&b).is_err());
        #[derive(Serialize)]
        struct Short {
            #[serde(rename = "ref", with = "serde_bytes")]
            reference: [u8; 16],
            emoji: String,
        }
        let b = to_cbor(&Short {
            reference: [1; 16],
            emoji: "\u{1F44D}".into(),
        })
        .unwrap();
        assert!(from_cbor::<ReactBody>(&b).is_err());
    }

    #[test]
    fn one_emoji_and_nothing_else() {
        for ok in QUICK {
            assert!(valid_emoji(ok), "{ok}");
        }
        for ok in [
            "\u{1F525}",                                                       // 🔥
            "\u{2764}",                                                        // ❤ without VS16
            "\u{1F44D}\u{1F3FD}",                                              // 👍🏽
            "\u{1F1FA}\u{1F1E6}",                                              // a flag
            "1\u{FE0F}\u{20E3}",                                               // 1️⃣
            "#\u{20E3}",                                                       // #⃣
            "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}",    // a family
            "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}", // Scotland
            // A kiss with two skin tones, 35 bytes
            "\u{1F9D1}\u{1F3FB}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F9D1}\u{1F3FC}",
            "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}", // 🏳️‍🌈
        ] {
            assert!(valid_emoji(ok), "{ok:?}");
        }
        for bad in [
            "",
            "a",
            "ok",
            "1",
            "\u{1F44D}\u{1F44D}",                  // two
            "\u{1F44D} ",                          // a space
            " \u{1F44D}",                          //
            "\u{1F44D}\u{200D}",                   // a dangling joiner
            "\u{200D}\u{1F44D}",                   //
            "\u{1F3FB}",                           // a skin tone alone
            "\u{1F1FA}",                           // half a flag
            "\u{1F1FA}\u{1F1E6}\u{1F1EC}",         // a flag and a half
            "\u{1F44D}\u{202E}",                   // a direction override
            "\u{202E}\u{1F44D}",                   //
            "\u{1F44D}\n",                         //
            "\u{1F44D}\u{0301}",                   // a combining mark
            "\u{1F44D}\u{FE0E}",                   // text presentation
            "\u{1F44D}\u{200D}\u{1F1FA}\u{1F1E6}", // a flag after a joiner
            "\u{1F3F4}\u{E0067}\u{E0062}",         // an open tag sequence
            "\u{1F44D}\u{FE0F}\u{FE0F}",           //
            "\u{2764}\u{FE0F}\u{1F3FB}",           //
        ] {
            assert!(!valid_emoji(bad), "{bad:?}");
        }
        // Bounded: nine joined, and a long one
        let nine = ["\u{1F600}"; 9].join("\u{200D}");
        assert!(!valid_emoji(&nine));
        let toned = ["\u{1F44D}\u{1F3FB}"; 8].join("\u{200D}");
        assert!(toned.len() > MAX_EMOJI && !valid_emoji(&toned));
        let five = ["\u{1F600}"; 5].join("\u{200D}");
        assert!(valid_emoji(&five));
    }

    #[test]
    fn a_body_is_valid_with_one_emoji_or_none() {
        let r = |e: Option<&str>| ReactBody {
            reference: MessageId([1; 32]),
            emoji: e.map(str::to_string),
        };
        assert!(r(None).valid());
        assert!(r(Some("\u{1F44D}")).valid());
        assert!(!r(Some("yes")).valid());
        assert!(!r(Some("")).valid());
    }
}

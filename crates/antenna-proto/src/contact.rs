// SPDX-License-Identifier: Apache-2.0
//! Message requests between two contacts after pairing v2 (PROTOCOL §29.4, CONTACTS §6.3; D-171, experimental): the
//! `contact` link request, E2E like `call` (§26), outside the history.

use serde::{Deserialize, Serialize};

/// Feature that announces message requests (PROTOCOL §21 `features`). A node without it never pairs with v2, so it
/// never meets these frames.
pub const FEATURE_CONTACT: &str = "contact/0";

/// Longest name in a request, bytes.
pub const MAX_NAME: usize = 64;
/// Longest `@name` in a request, bytes (`directory::NAME_MAX`).
pub const MAX_USERNAME: usize = 32;
/// Messages the adder sends and the receiver keeps before acceptance (CONTACTS §6.2, §6.4).
pub const MAX_WAITING: u64 = 3;
/// Largest text before acceptance, bytes (CONTACTS §6.2).
pub const MAX_WAITING_TEXT: usize = 4096;
/// Label of the `proof` in a request: an Ed25519 signature by the adder's address key over this label, the link ID and
/// `TH` (CONTACTS §6.3).
pub const PROOF_LABEL: &[u8] = b"x/contact/v1/request";

/// The plaintext of a `contact` link request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum ContactMsg {
    /// Adder → receiver, once after pairing.
    Request(ContactRequest),
    /// Receiver → adder: the request was accepted.
    Accepted {},
    /// A courtesy after a scan of the verify code (§29.3): never proof, each side trusts only its own check.
    Verified {},
    /// An app's error report to the built-in Support contact (D-183): content-free by construction, sealed and sent live
    /// like the other frames, never written to either side's history; a node that is not a Support node drops it.
    Diag(DiagReport),
}

/// Most entries in a report's `steps`, `counters` and `frames`.
pub const DIAG_MAX_ENTRIES: usize = 24;
/// Longest stack location in `frames`, bytes.
pub const DIAG_MAX_FRAME: usize = 160;

/// What went wrong, for the Support team, with nothing about the person (D-183, the maintainer's privacy rule): no text,
/// no names or `@name`s, no addresses, no keys, no contact or link IDs. Every field is a closed vocabulary, a number,
/// or ASCII from a narrow alphabet, and the receiver checks it ([`DiagReport::valid`]) before it is kept.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DiagReport {
    /// A random ID of this report only (8…32 of `[0-9a-z]`): two reports of one person cannot be linked by it.
    pub id: String,
    /// What happened: `crash`, `app_error`, `call_failed`, `call_dropped`, `message_stuck`, `upload_failed`,
    /// `unlock_failed`, `push_failed`, `other`.
    pub kind: String,
    /// An error code or type (`[A-Za-z0-9_.:-]`, ≤ 64), never an error's message.
    pub code: String,
    /// When, unix seconds, rounded to the minute.
    pub at: u64,
    /// The app's version and build (`0.1.3 (263540000)`).
    pub build: String,
    /// The system and its version (`iOS 26.1`).
    pub os: String,
    /// The device model identifier (`iPhone17,2`), never its name.
    pub device: String,
    /// `wifi`, `cellular`, `ethernet`, `none` or `unknown`.
    pub net: String,
    /// Step timings, milliseconds, by step name (`[a-z0-9_]`, ≤ 32).
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub steps: std::collections::BTreeMap<String, u64>,
    /// Counters by name (`[a-z0-9_]`, ≤ 32).
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub counters: std::collections::BTreeMap<String, u64>,
    /// Stack locations (`package:…/file.dart 12:5 Class.method`, `libantenna_mobile 0x1f2c`): printable ASCII, no
    /// message text.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub frames: Vec<String>,
}

/// The kinds a report may have.
pub const DIAG_KINDS: &[&str] = &[
    "crash",
    "app_error",
    "call_failed",
    "call_dropped",
    "message_stuck",
    "upload_failed",
    "unlock_failed",
    "push_failed",
    "other",
];

fn diag_word(s: &str, max: usize, extra: &str) -> bool {
    !s.is_empty()
        && s.len() <= max
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || extra.as_bytes().contains(&b))
}

impl DiagReport {
    /// Shape and alphabet rules: what does not fit is refused whole, never trimmed into something else.
    pub fn valid(&self) -> bool {
        let names = |m: &std::collections::BTreeMap<String, u64>| {
            m.len() <= DIAG_MAX_ENTRIES
                && m.keys()
                    .all(|k| diag_word(k, 32, "_") && !k.bytes().any(|b| b.is_ascii_uppercase()))
        };
        self.id.len() >= 8
            && diag_word(&self.id, 32, "")
            && !self.id.bytes().any(|b| b.is_ascii_uppercase())
            && DIAG_KINDS.contains(&self.kind.as_str())
            && diag_word(&self.code, 64, "_.:-")
            && diag_word(&self.build, 64, " ._,()+-")
            && diag_word(&self.os, 64, " ._,()+-")
            && diag_word(&self.device, 64, " ._,()+-")
            && ["wifi", "cellular", "ethernet", "none", "unknown"].contains(&self.net.as_str())
            && names(&self.steps)
            && names(&self.counters)
            && self.frames.len() <= DIAG_MAX_ENTRIES
            && self.frames.iter().all(|f| {
                !f.is_empty()
                    && f.len() <= DIAG_MAX_FRAME
                    && f.bytes().all(|b| (0x20..0x7f).contains(&b))
                    // A home folder names its owner; an `@` may be an address or an @name
                    && !["/Users/", "/home/", "@"].iter().any(|x| f.contains(x))
            })
    }
}

/// `contact-request` (PROTOCOL §29.4).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ContactRequest {
    /// The name the adder gives, 0…64 bytes.
    pub name: String,
    /// The adder's `@name`, lower case; shown only when `proof` checks against the directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    /// Ed25519 by the adder's address key `ek_U` over `PROOF_LABEL ‖ link_id ‖ TH`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "crate::contact::opt_bytes64"
    )]
    pub proof: Option<[u8; 64]>,
}

impl ContactMsg {
    /// Size and shape rules (unknown fields are refused by the decoder).
    pub fn valid(&self) -> bool {
        match self {
            ContactMsg::Request(r) => {
                r.name.len() <= MAX_NAME
                    && !r.name.chars().any(char::is_control)
                    && r.username.as_ref().is_none_or(|u| {
                        !u.is_empty()
                            && u.len() <= MAX_USERNAME
                            && u.bytes()
                                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
                    })
                    && (r.proof.is_none() || r.username.is_some())
            }
            ContactMsg::Accepted {} | ContactMsg::Verified {} => true,
            ContactMsg::Diag(d) => d.valid(),
        }
    }
}

/// The bytes the request's `proof` signs.
pub fn proof_bytes(link_id: &[u8; 32], th: &[u8; 32]) -> Vec<u8> {
    [PROOF_LABEL, &link_id[..], &th[..]].concat()
}

mod opt_bytes64 {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(v: &Option<[u8; 64]>, s: S) -> Result<S::Ok, S::Error> {
        match v {
            Some(b) => serde_bytes::serialize(&b[..], s),
            None => s.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<[u8; 64]>, D::Error> {
        let v: Option<serde_bytes::ByteBuf> = Option::deserialize(d)?;
        match v {
            None => Ok(None),
            Some(b) => <[u8; 64]>::try_from(b.as_slice())
                .map(Some)
                .map_err(|_| serde::de::Error::custom("proof must be 64 bytes")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{from_cbor, to_cbor};

    #[test]
    fn frames_roundtrip_and_refuse_unknown_fields() {
        let msgs = [
            ContactMsg::Request(ContactRequest {
                name: "Alice".into(),
                username: Some("alice_1".into()),
                proof: Some([7; 64]),
            }),
            ContactMsg::Request(ContactRequest {
                name: String::new(),
                username: None,
                proof: None,
            }),
            ContactMsg::Accepted {},
            ContactMsg::Verified {},
        ];
        for m in msgs {
            assert!(m.valid());
            let b = to_cbor(&m).unwrap();
            assert_eq!(from_cbor::<ContactMsg>(&b).unwrap(), m);
        }
        let mut v: ciborium::Value =
            from_cbor(&to_cbor(&ContactMsg::Accepted {}).unwrap()).unwrap();
        if let ciborium::Value::Map(m) = &mut v
            && let ciborium::Value::Map(inner) = &mut m[0].1
        {
            inner.push(("x".into(), 1.into()));
        }
        assert!(from_cbor::<ContactMsg>(&to_cbor(&v).unwrap()).is_err());
    }

    fn diag() -> DiagReport {
        DiagReport {
            id: "k3j9x0q2m1".into(),
            kind: "call_failed".into(),
            code: "turn_403".into(),
            at: 1_796_140_800,
            build: "0.1.3 (263540000)".into(),
            os: "iOS 26.1".into(),
            device: "iPhone17,2".into(),
            net: "cellular".into(),
            steps: [("ice_ms".to_string(), 4100)].into(),
            counters: [("retries".to_string(), 2)].into(),
            frames: vec!["package:antenna_desktop/state/calls.dart 225:12 CallsMixin.start".into()],
        }
    }

    #[test]
    fn a_diag_report_is_content_free_by_shape() {
        let ok = ContactMsg::Diag(diag());
        assert!(ok.valid());
        assert_eq!(from_cbor::<ContactMsg>(&to_cbor(&ok).unwrap()).unwrap(), ok);
        type Mutation = Box<dyn Fn(&mut DiagReport)>;
        let bad: Vec<Mutation> = vec![
            Box::new(|d| d.id = "short".into()),
            Box::new(|d| d.id = "ABCDEFGHIJ".into()),
            Box::new(|d| d.kind = "chat_text".into()),
            Box::new(|d| d.code = "no answer from \u{41c}\u{430}\u{448}\u{430}".into()),
            Box::new(|d| d.code = "a b".into()),
            Box::new(|d| d.device = "\u{41c}\u{430}\u{448}\u{438}\u{43d} iPhone".into()),
            Box::new(|d| d.net = "192.168.1.4".into()),
            Box::new(|d| {
                d.steps.insert("Bob's call".into(), 1);
            }),
            Box::new(|d| {
                d.frames
                    .push("\u{41f}\u{440}\u{438}\u{432}\u{435}\u{442}".into())
            }),
            Box::new(|d| d.frames.push("/Users/masha/app/main.dart 3:1".into())),
            Box::new(|d| d.frames.push("send to @masha_k".into())),
            Box::new(|d| d.frames.push("x".repeat(DIAG_MAX_FRAME + 1))),
            Box::new(|d| d.frames = vec!["f".into(); DIAG_MAX_ENTRIES + 1]),
        ];
        for (i, f) in bad.iter().enumerate() {
            let mut d = diag();
            f(&mut d);
            assert!(!ContactMsg::Diag(d).valid(), "case {i}");
        }
    }

    #[test]
    fn requests_are_bounded() {
        let req = |name: &str, user: Option<&str>, proof: bool| {
            ContactMsg::Request(ContactRequest {
                name: name.into(),
                username: user.map(str::to_string),
                proof: proof.then_some([1; 64]),
            })
        };
        assert!(!req(&"x".repeat(65), None, false).valid());
        assert!(!req("a\u{1b}[2J", None, false).valid());
        assert!(!req("a", Some("Alice"), false).valid());
        assert!(!req("a", None, true).valid(), "a proof without a name");
        assert!(req("a", Some("alice"), true).valid());
    }
}

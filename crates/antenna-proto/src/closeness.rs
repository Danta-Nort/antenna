// SPDX-License-Identifier: Apache-2.0
//! Closeness and the wake signal (`docs/PROTOCOL.md` §30, feature `closeness/0`; D-174, experimental).
//!
//! Each side keeps a closeness level per contact (blocked, limited, normal, close, family). The level itself never
//! crosses the link: what does is one bit derived from it ([`ClosenessBody`], "you may wake me") and the signal that
//! bit allows ([`WakeBody`]). Both are `control` messages of the history from the side's link-root, so a phone that
//! sleeps gets them through its mailbox. The receiving node decides whether a wake rings, by its own level and limits.

use serde::{Deserialize, Serialize};

use crate::MessageId;

/// Feature that announces §30 (`docs/PROTOCOL.md` §21 `features`). Nothing of §30 goes to a node without it: an older
/// node parses `control` bodies strictly and refuses an unknown one.
pub const FEATURE_CLOSENESS: &str = "closeness/0";

/// A wake older than this when it arrives (the sender's `ts` against the receiver's clock) does not ring: it is shown
/// as a missed wake.
pub const WAKE_FRESH_MS: u64 = 5 * 60 * 1000;
/// After a wake from a contact was dismissed, that contact's wakes do not ring for this long.
pub const WAKE_DISMISS_COOLDOWN_MS: u64 = 10 * 60 * 1000;
/// Wakes from one contact that may ring within [`WAKE_WINDOW_MS`].
pub const WAKES_PER_WINDOW: usize = 3;
/// The window of [`WAKES_PER_WINDOW`].
pub const WAKE_WINDOW_MS: u64 = 60 * 60 * 1000;
/// One SOS from a contact rings at most this often.
pub const SOS_EVERY_MS: u64 = 2 * 60 * 1000;

/// A closeness level (CIRCLES §2). Local to the side that keeps it; never sent.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, Default,
)]
#[serde(rename_all = "snake_case")]
pub enum Closeness {
    /// Can't reach me; they aren't told.
    Blocked,
    /// Messages only, silently; no calls.
    Limited,
    /// Like any messenger (the default for every contact).
    #[default]
    Normal,
    /// Calls and messages may break Focus.
    Close,
    /// May wake me (PROTOCOL §30.3).
    Family,
}

impl Closeness {
    /// Every level, from the farthest to the closest.
    pub const ALL: [Closeness; 5] = [
        Closeness::Blocked,
        Closeness::Limited,
        Closeness::Normal,
        Closeness::Close,
        Closeness::Family,
    ];

    /// The name on the control socket and in the store.
    pub fn as_str(self) -> &'static str {
        match self {
            Closeness::Blocked => "blocked",
            Closeness::Limited => "limited",
            Closeness::Normal => "normal",
            Closeness::Close => "close",
            Closeness::Family => "family",
        }
    }

    /// The level with this name; `None` for anything else.
    pub fn parse(s: &str) -> Option<Closeness> {
        Closeness::ALL.into_iter().find(|c| c.as_str() == s)
    }

    /// The level as one byte (for an atomic), and back.
    pub fn to_u8(self) -> u8 {
        self as u8
    }

    /// [`Closeness::to_u8`] back; an unknown byte is [`Closeness::Normal`].
    pub fn from_u8(b: u8) -> Closeness {
        Closeness::ALL
            .get(usize::from(b))
            .copied()
            .unwrap_or_default()
    }

    /// What the contact is told: it may wake this side.
    pub fn lets_wake(self) -> bool {
        self == Closeness::Family
    }
}

/// `control` body `{"closeness": {"wake": bool}}` (PROTOCOL §30.2): the author lets the contact wake it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ClosenessBody {
    /// True only while the author keeps the contact at `family`.
    pub wake: bool,
}

/// What a wake message says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WakeKind {
    /// "<Name> is calling you".
    Wake,
    /// "<Name> needs help".
    Sos,
    /// "I'm OK", the answer to the wake named by `ref`.
    Ok,
}

impl WakeKind {
    /// The name on the wire and on the control socket.
    pub fn as_str(self) -> &'static str {
        match self {
            WakeKind::Wake => "wake",
            WakeKind::Sos => "sos",
            WakeKind::Ok => "ok",
        }
    }

    /// The kind with this name.
    pub fn parse(s: &str) -> Option<WakeKind> {
        [WakeKind::Wake, WakeKind::Sos, WakeKind::Ok]
            .into_iter()
            .find(|k| k.as_str() == s)
    }

    /// A signal that may ring (not an answer).
    pub fn rings(self) -> bool {
        matches!(self, WakeKind::Wake | WakeKind::Sos)
    }
}

/// `control` body `{"wake": …}` (PROTOCOL §30.3).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WakeBody {
    /// `wake`, `sos` or `ok`.
    pub kind: WakeKind,
    /// With `ok` only: the wake it answers.
    #[serde(rename = "ref", default, skip_serializing_if = "Option::is_none")]
    pub reference: Option<MessageId>,
}

impl WakeBody {
    /// `ref` with `ok` and only with it.
    pub fn valid(&self) -> bool {
        (self.kind == WakeKind::Ok) == self.reference.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Body, from_cbor, to_cbor};

    #[test]
    fn bodies_roundtrip_inside_a_control_body() {
        let bodies = [
            Body::Closeness(ClosenessBody { wake: true }),
            Body::Closeness(ClosenessBody { wake: false }),
            Body::Wake(WakeBody {
                kind: WakeKind::Wake,
                reference: None,
            }),
            Body::Wake(WakeBody {
                kind: WakeKind::Sos,
                reference: None,
            }),
            Body::Wake(WakeBody {
                kind: WakeKind::Ok,
                reference: Some(MessageId([9; 32])),
            }),
        ];
        for b in bodies {
            let bytes = to_cbor(&b).unwrap();
            assert_eq!(from_cbor::<Body>(&bytes).unwrap(), b);
        }
    }

    #[test]
    fn unknown_fields_and_kinds_are_refused() {
        let with_extra = |key: &str, inner: ciborium::Value| {
            let mut v: ciborium::Value = from_cbor(
                &to_cbor(&Body::Wake(WakeBody {
                    kind: WakeKind::Wake,
                    reference: None,
                }))
                .unwrap(),
            )
            .unwrap();
            if let ciborium::Value::Map(m) = &mut v
                && let ciborium::Value::Map(w) = &mut m[0].1
            {
                w.push((key.into(), inner));
            }
            to_cbor(&v).unwrap()
        };
        assert!(from_cbor::<Body>(&with_extra("x", 1.into())).is_err());
        let mut v: ciborium::Value =
            from_cbor(&to_cbor(&Body::Closeness(ClosenessBody { wake: true })).unwrap()).unwrap();
        if let ciborium::Value::Map(m) = &mut v
            && let ciborium::Value::Map(w) = &mut m[0].1
        {
            w.push(("level".into(), "family".into()));
        }
        assert!(
            from_cbor::<Body>(&to_cbor(&v).unwrap()).is_err(),
            "the level itself never travels"
        );
        let bad_kind = ciborium::Value::Map(vec![(
            "wake".into(),
            ciborium::Value::Map(vec![("kind".into(), "alarm".into())]),
        )]);
        assert!(from_cbor::<Body>(&to_cbor(&bad_kind).unwrap()).is_err());
    }

    #[test]
    fn a_reference_goes_with_ok_only() {
        let w = |kind, r: Option<MessageId>| WakeBody { kind, reference: r };
        assert!(w(WakeKind::Wake, None).valid());
        assert!(w(WakeKind::Sos, None).valid());
        assert!(w(WakeKind::Ok, Some(MessageId([1; 32]))).valid());
        assert!(!w(WakeKind::Ok, None).valid());
        assert!(!w(WakeKind::Wake, Some(MessageId([1; 32]))).valid());
    }

    #[test]
    fn levels_have_stable_names_and_bytes() {
        for c in Closeness::ALL {
            assert_eq!(Closeness::parse(c.as_str()), Some(c));
            assert_eq!(Closeness::from_u8(c.to_u8()), c);
        }
        assert_eq!(Closeness::default(), Closeness::Normal);
        assert_eq!(Closeness::parse("Family"), None);
        assert_eq!(Closeness::from_u8(200), Closeness::Normal);
        assert!(Closeness::Family.lets_wake());
        assert!(!Closeness::Close.lets_wake());
    }
}

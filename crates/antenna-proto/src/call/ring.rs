// SPDX-License-Identifier: Apache-2.0
//! A call to a device that sleeps (`docs/PROTOCOL.md` §26.9, D-178; feature `call-ring/0`, experimental).
//!
//! A call's signalling travels only over a live connection (§26.1). A phone whose app is closed has no running node,
//! so an offer has nowhere to go. When the caller's node cannot hand the offer over, it writes one signed `control`
//! message into the history instead, [`CallRingBody`], which goes the way every message goes when the contact is
//! away: into the contact's mailbox, which asks the push gateway for the same content-free wake-up as a text
//! (MAILBOX §6.4). The phone's notification extension decrypts it and rings by its own closeness rules (§30.1). When
//! the person opens the app, its node connects and the caller's node hands over the offer and every step since, in
//! order. If the caller gives up or hangs up before that, a second message with `end` tells the phone to stop ringing.
//!
//! ```text
//! envelope-core.type = "control"
//! envelope-core.body = { "call_ring": { "call": bstr .size 16, "media": "audio" / "video", ? "end": true } }
//! ```

use serde::{Deserialize, Serialize};

use super::{CallMedia, RING_SECS};

/// Node feature: the `call_ring` control body (PROTOCOL §26.9). Nothing of it goes to a node without the feature: an
/// older node parses `control` bodies strictly and refuses an unknown one.
pub const FEATURE_CALL_RING: &str = "call-ring/0";

/// A `call_ring` older than this when it arrives (the caller's `ts` against the receiver's clock) does not ring: the
/// caller has given up by then ([`RING_SECS`]), so it is shown as a missed call.
pub const CALL_RING_FRESH_MS: u64 = RING_SECS * 1000;

/// `control` body `{"call_ring": …}` (PROTOCOL §26.9): the author is calling, or (`end`) stopped calling, and could
/// not reach the contact's node directly.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallRingBody {
    /// The call's id: the same as in its `call` signalling (§26.1).
    #[serde(with = "serde_bytes")]
    pub call: [u8; 16],
    /// Voice or video, as offered.
    pub media: CallMedia,
    /// The caller stopped calling (hung up, or nobody answered within [`RING_SECS`]) before the offer reached the
    /// contact's node: stop ringing. Absent (`false`): the call rings.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub end: bool,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Body, from_cbor, to_cbor};

    #[test]
    fn a_ring_and_its_end_roundtrip_inside_a_control_body() {
        for end in [false, true] {
            let b = Body::CallRing(CallRingBody {
                call: [7; 16],
                media: CallMedia::Video,
                end,
            });
            let bytes = to_cbor(&b).unwrap();
            assert_eq!(from_cbor::<Body>(&bytes).unwrap(), b);
        }
        // `end: false` is not written: the ring itself is the short form
        let v: ciborium::Value = from_cbor(
            &to_cbor(&Body::CallRing(CallRingBody {
                call: [1; 16],
                media: CallMedia::Audio,
                end: false,
            }))
            .unwrap(),
        )
        .unwrap();
        let ciborium::Value::Map(m) = v else {
            panic!("a map")
        };
        assert_eq!(m[0].0, "call_ring".into());
        let ciborium::Value::Map(inner) = &m[0].1 else {
            panic!("a map")
        };
        assert_eq!(inner.len(), 2, "call and media only: {inner:?}");
    }

    #[test]
    fn unknown_fields_wrong_ids_and_kinds_are_refused() {
        let body = |fields: Vec<(ciborium::Value, ciborium::Value)>| {
            to_cbor(&ciborium::Value::Map(vec![(
                "call_ring".into(),
                ciborium::Value::Map(fields),
            )]))
            .unwrap()
        };
        let good = || {
            vec![
                ("call".into(), ciborium::Value::Bytes(vec![3; 16])),
                ("media".into(), "audio".into()),
            ]
        };
        assert!(from_cbor::<Body>(&body(good())).is_ok());
        let mut extra = good();
        extra.push(("from".into(), "alice".into()));
        assert!(from_cbor::<Body>(&body(extra)).is_err(), "unknown field");
        let mut short = good();
        short[0].1 = ciborium::Value::Bytes(vec![3; 15]);
        assert!(from_cbor::<Body>(&body(short)).is_err(), "a 15-byte id");
        let mut kind = good();
        kind[1].1 = "hologram".into();
        assert!(from_cbor::<Body>(&body(kind)).is_err(), "unknown media");
        let mut no_media = good();
        no_media.pop();
        assert!(
            from_cbor::<Body>(&body(no_media)).is_err(),
            "media is required"
        );
    }
}

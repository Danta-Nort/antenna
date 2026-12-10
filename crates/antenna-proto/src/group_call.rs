// SPDX-License-Identifier: Apache-2.0
//! Group call signalling (`docs/PROTOCOL.md` §28.11, D-210; experimental): the `call` group message that starts a call
//! of a group, joins it and leaves it. It is an ordinary group message (§28.4): signed by the author's group key,
//! encrypted once under the group's MLS epoch and delivered like a text, so only the group's current members can write
//! or read it. The media goes through an SFU that sees none of it: every frame is encrypted with keys of the group's
//! MLS epoch (D-202), and the SFU learns only the room (the call's random ID) and each join's random identity.

use serde::{Deserialize, Serialize};

/// The link feature of nodes that take group calls (§28.11, D-210; experimental): the `call` group message. A node
/// without it would refuse the unknown body, so the frame goes only over links whose node lists it; such a member
/// neither rings nor shows the call until it updates.
pub const FEATURE_GROUPS_CALL: &str = "groups-call/1";
/// Length of a group call's ID.
pub const CALL_ID_LEN: usize = 16;
/// The most participants of one group call (FAMILY F8; the SFU's room is capped the same way).
pub const MAX_GROUP_CALL: usize = 4;
/// The longest SFU URL.
pub const MAX_SFU_URL: usize = 256;
/// Length of a join's SFU identity: 16 lowercase hex characters (8 random bytes).
pub const SID_LEN: usize = 16;
/// The largest KID context of a join (RFC 9605 §5.2): 31 bits, so the KID fits in 64 bits for any group of up to
/// 2^28 leaves.
pub const MAX_CTX: u64 = (1 << 31) - 1;
/// A call with no step for this long is over, whoever is still listed (a node that went away without `leave`).
pub const CALL_STALE_MS: u64 = 3 * 60 * 60 * 1000;

/// What a `call` group message does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CallStep {
    /// The author starts a call and is in it: the other members' devices ring.
    Start,
    /// The author joins a running call (again, after a reconnect, with a new identity and context).
    Join,
    /// The author left the call. When nobody is left, the call is over.
    Leave,
}

/// The body of a `call` group message (§28.11).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GroupCall {
    /// The call's ID: random, chosen by the member who starts it. The SFU's room is its hex.
    #[serde(with = "serde_bytes")]
    pub call: [u8; CALL_ID_LEN],
    /// What this message does.
    pub step: CallStep,
    /// With `start` only: the SFU every participant connects to (`wss://`, at most [`MAX_SFU_URL`] bytes).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sfu: Option<String>,
    /// With `start` and `join`: the author's SFU identity for this join, [`SID_LEN`] lowercase hex characters, random
    /// per join. Receivers map the SFU's tracks to the member by it; the SFU never learns a name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sid: Option<String>,
    /// With `start` and `join`: the KID context of this join, 1…[`MAX_CTX`] (RFC 9605 §5.2), random per join. The
    /// author encrypts its frames only under its own KID with this context, so two joins in one epoch (two calls, or
    /// a rejoin) never share a key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ctx: Option<u64>,
    /// With `start` only: a video call (the others' devices offer to answer with the camera on).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub video: bool,
}

impl std::fmt::Debug for GroupCall {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "GroupCall({:02x}{:02x}…, {:?}, video: {})",
            self.call[0], self.call[1], self.step, self.video
        )
    }
}

/// An SFU URL a `start` may name: `wss://` with a host of letters, digits, `.`, `-`, an optional port and an optional
/// path of URL-safe characters; nothing that could be a credential (`@`), a query or a fragment.
pub fn valid_sfu_url(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("wss://") else {
        return false;
    };
    if url.len() > MAX_SFU_URL {
        return false;
    }
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, ""),
    };
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (authority, None),
    };
    !host.is_empty()
        && host
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'.' || c == b'-')
        && port
            .is_none_or(|p| !p.is_empty() && p.len() <= 5 && p.bytes().all(|c| c.is_ascii_digit()))
        && path
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"/-._~".contains(&c))
}

/// A join's SFU identity: exactly [`SID_LEN`] lowercase hex characters.
pub fn valid_sid(sid: &str) -> bool {
    sid.len() == SID_LEN && sid.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
}

impl GroupCall {
    /// The fields each step carries, and nothing else: `start` an SFU, an identity, a context and maybe `video`;
    /// `join` an identity and a context; `leave` nothing.
    pub fn valid(&self) -> bool {
        let joins = |sid: &Option<String>, ctx: Option<u64>| {
            sid.as_deref().is_some_and(valid_sid) && ctx.is_some_and(|c| (1..=MAX_CTX).contains(&c))
        };
        match self.step {
            CallStep::Start => {
                self.sfu.as_deref().is_some_and(valid_sfu_url) && joins(&self.sid, self.ctx)
            }
            CallStep::Join => self.sfu.is_none() && !self.video && joins(&self.sid, self.ctx),
            CallStep::Leave => {
                self.sfu.is_none() && self.sid.is_none() && self.ctx.is_none() && !self.video
            }
        }
    }

    /// The SFU room of the call: its ID in lowercase hex.
    pub fn room(call: &[u8; CALL_ID_LEN]) -> String {
        call.iter().map(|b| format!("{b:02x}")).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn start() -> GroupCall {
        GroupCall {
            call: [7; CALL_ID_LEN],
            step: CallStep::Start,
            sfu: Some("wss://sfu.example.com/rtc".into()),
            sid: Some("0123456789abcdef".into()),
            ctx: Some(42),
            video: true,
        }
    }

    #[test]
    fn each_step_carries_its_fields_and_nothing_else() {
        assert!(start().valid());
        let join = GroupCall {
            step: CallStep::Join,
            sfu: None,
            video: false,
            ..start()
        };
        assert!(join.valid());
        let leave = GroupCall {
            call: [7; CALL_ID_LEN],
            step: CallStep::Leave,
            sfu: None,
            sid: None,
            ctx: None,
            video: false,
        };
        assert!(leave.valid());
        // A start without its SFU, a join that names one, a leave with an identity, a video join
        assert!(
            !GroupCall {
                sfu: None,
                ..start()
            }
            .valid()
        );
        assert!(
            !GroupCall {
                sfu: Some("wss://sfu.example.com".into()),
                ..join.clone()
            }
            .valid()
        );
        assert!(
            !GroupCall {
                sid: Some("0123456789abcdef".into()),
                ..leave.clone()
            }
            .valid()
        );
        assert!(
            !GroupCall {
                video: true,
                ..join
            }
            .valid()
        );
        // Context 0 is the KID every member has without a join (GROUP-CALLS-READY §2), never a join's own
        assert!(
            !GroupCall {
                ctx: Some(0),
                ..start()
            }
            .valid()
        );
        assert!(
            !GroupCall {
                ctx: Some(MAX_CTX + 1),
                ..start()
            }
            .valid()
        );
        assert!(
            GroupCall {
                ctx: Some(MAX_CTX),
                ..start()
            }
            .valid()
        );
    }

    #[test]
    fn sfu_urls_are_wss_hosts_without_credentials_or_queries() {
        assert!(valid_sfu_url("wss://sfu.example.com"));
        assert!(valid_sfu_url("wss://sfu.example.com:7880/rtc"));
        for bad in [
            "ws://sfu.example.com",
            "https://sfu.example.com",
            "wss://",
            "wss://user:pw@sfu.example.com",
            "wss://sfu.example.com/?token=x",
            "wss://sfu.example.com/#x",
            "wss://sfu example.com",
            "wss://sfu.example.com:",
            "wss://sfu.example.com:123456",
        ] {
            assert!(!valid_sfu_url(bad), "{bad}");
        }
        assert!(!valid_sfu_url(&format!(
            "wss://{}.com",
            "a".repeat(MAX_SFU_URL)
        )));
    }

    #[test]
    fn identities_are_lowercase_hex_of_one_length() {
        assert!(valid_sid("0123456789abcdef"));
        assert!(!valid_sid("0123456789ABCDEF"));
        assert!(!valid_sid("0123456789abcde"));
        assert!(!valid_sid("0123456789abcdefa"));
        assert!(!valid_sid("Alice-iPhone-1234"));
    }

    #[test]
    fn the_wire_is_strict_cbor_with_short_names() {
        let c = start();
        let b = crate::to_cbor(&c).expect("cbor");
        assert_eq!(crate::from_cbor::<GroupCall>(&b).expect("parse"), c);
        // An unknown field is refused (a newer node sends new things behind a new feature, never a new field)
        #[derive(Serialize)]
        struct Extra<'a> {
            #[serde(with = "serde_bytes")]
            call: &'a [u8],
            step: &'a str,
            name: &'a str,
        }
        let b = crate::to_cbor(&Extra {
            call: &[7; CALL_ID_LEN],
            step: "leave",
            name: "Alice",
        })
        .expect("cbor");
        assert!(crate::from_cbor::<GroupCall>(&b).is_err());
        assert_eq!(
            GroupCall::room(&[0xab; CALL_ID_LEN]),
            "ab".repeat(CALL_ID_LEN)
        );
    }
}

// SPDX-License-Identifier: Apache-2.0
//! Calls (v7, `docs/CONTROL.md` §35, `docs/PROTOCOL.md` §26, D-157; experimental): the window or the phone runs
//! WebRTC; the daemon carries the signalling over the link, checks it and keeps the relay grants. Owner commands only:
//! an agent has none of them, and nothing here reaches an agent.
//!
//! The flow for the app: `call_servers` (ICE servers and the transport policy) → create the peer connection and the
//! offer → `call_start` → `call_ice` while candidates come → events `call_signal` (the answer, the contact's
//! candidates) and `call` (state). The callee gets the `call` event with the offer, asks `call_servers` with the call
//! id, answers with `call_answer`. Either side ends with `call_hangup`.

use serde::{Deserialize, Serialize};

pub use crate::call::{CallCandidate, CallMedia, GrantScope, HangupReason, RelayTicket, SdpKind};

/// `call_servers`: the ICE servers for a call with a contact, as WebRTC takes them (`RTCIceServer`: urls, username,
/// credential), tickets minted for this call from the node's grants, and for an incoming call at level 3 or above the
/// tickets the caller sent. Reply: `call_servers`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallServersReq {
    /// The contact (label or link ID prefix).
    pub contact: String,
    /// An incoming call's ID (32 hex): adds the caller's tickets where the level allows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call: Option<String>,
}

/// Reply `call_servers`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CallServers {
    /// ICE servers; empty when the node holds no grant (then only a direct path can work).
    pub servers: Vec<RelayTicket>,
    /// `all` or `relay` (`RTCIceTransportPolicy`): `relay` for a contact at level 1–2 here, whose node must not learn
    /// this device's addresses (PROTOCOL §26.2). The daemon also drops non-relay candidates itself.
    pub policy: String,
}

/// `call_start`: ring a contact. The offer's SDP comes from the app's peer connection; the daemon checks it, removes
/// non-relay candidates at levels 1–2 and sends it with tickets for the contact (level 3 and above). Reply: `call`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallStart {
    /// The contact (label or link ID prefix).
    pub contact: String,
    /// `audio` or `video`.
    pub media: CallMedia,
    /// The offer (SDP).
    pub sdp: String,
}

/// `call_answer`: accept an incoming call with the app's answer. Reply: `call`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallAnswerReq {
    /// The call (32 hex).
    pub call: String,
    /// The answer (SDP).
    pub sdp: String,
}

/// `call_ice`: this side's ICE candidates as they come (trickle ICE); `end` after the last. Reply: `done`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallIceReq {
    /// The call (32 hex).
    pub call: String,
    /// Candidates (non-relay ones are dropped at levels 1–2).
    #[serde(default)]
    pub candidates: Vec<CallCandidate>,
    /// No more candidates.
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub end: bool,
}

/// `call_renegotiate`: a new offer or the answer to one during a call (an ICE restart after a network change, video
/// on or off). Reply: `done`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallRenegotiateReq {
    /// The call (32 hex).
    pub call: String,
    /// `offer` or `answer`.
    pub kind: SdpKind,
    /// The SDP.
    pub sdp: String,
}

/// `call_hangup`: end, decline or cancel a call. Reply: `call`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallHangupReq {
    /// The call (32 hex).
    pub call: String,
    /// `ended`, `declined`, `busy`, `canceled` or `failed` (`no_answer` is the daemon's own).
    pub reason: HangupReason,
}

/// Which way a call goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallDirection {
    /// This side called.
    Outgoing,
    /// The contact called.
    Incoming,
}

/// Where a call stands, as the daemon knows it (the media's own state is the app's).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallPhase {
    /// Outgoing: the offer went, no answer yet.
    Calling,
    /// Outgoing: the contact's device rings (only from a contact at level 3 or above).
    Ringing,
    /// Incoming: rings here.
    Incoming,
    /// Answered: media flows between the apps.
    Answered,
    /// Over (`reason` says how).
    Ended,
}

/// A call (`call` reply and event, an item of `calls`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CallInfo {
    /// The call's ID (32 hex).
    pub call: String,
    /// Contact label.
    pub contact: String,
    /// Link ID (hex).
    pub link_id: String,
    /// Which way.
    pub direction: CallDirection,
    /// `audio` or `video`, as offered.
    pub media: CallMedia,
    /// Where it stands.
    pub phase: CallPhase,
    /// The contact is at level 1–2 here: relay only, no ringing presence.
    pub relay_only: bool,
    /// When it started (Unix ms, this computer's clock).
    pub started_ms: u64,
    /// When it was answered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered_ms: Option<u64>,
    /// An incoming call's offer, for the app's answer (only while it rings).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offer_sdp: Option<String>,
    /// How it ended (`ended` phase).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<HangupReason>,
    /// The call may be recorded (v9, §43): the contact's node announced `record/0` and the contact is at level 3 or
    /// above here. Without it the app's Record button is off.
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub can_record: bool,
    /// The contact's device says its screen is being captured (v9, §43): "the other person is recording the screen".
    #[serde(default, skip_serializing_if = "crate::control::is_false")]
    pub contact_screen_captured: bool,
    /// The call's 4 emoji from both DTLS certificate fingerprints (PROTOCOL §26.10, experimental), once the call is
    /// answered: the same on both screens exactly when nobody is in the middle. Omitted before the answer, after the
    /// end, and by an older daemon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sas_emoji: Option<Vec<String>>,
}

/// Reply `calls`: the calls this daemon holds now (set up, ringing or running).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CallsReply {
    /// The calls.
    pub calls: Vec<CallInfo>,
}

/// What the contact's side sent, for the app's peer connection (`call_signal` event).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallSignalBody {
    /// The answer to this side's offer.
    Answer {
        /// The SDP.
        sdp: String,
    },
    /// ICE candidates (trickle).
    Ice {
        /// Candidates.
        candidates: Vec<CallCandidate>,
        /// No more from the contact.
        #[serde(default, skip_serializing_if = "crate::control::is_false")]
        end: bool,
    },
    /// A new offer or the answer to one during the call.
    Renegotiate {
        /// `offer` or `answer`.
        kind: SdpKind,
        /// The SDP.
        sdp: String,
    },
}

/// Event `call_signal` (v7, owner only).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CallSignalEvent {
    /// The call (32 hex).
    pub call: String,
    /// Contact label.
    pub contact: String,
    /// What the contact sent.
    pub signal: CallSignalBody,
}

/// `relay_grant_add`: the owner adds a relay of their own: its TURN REST secret (`antenna-relay grant add`), the URLs
/// (`antenna-relay urls`) and an ID. The node mints tickets from it for its own calls and may share it with contacts.
/// The secret stays in the node's encrypted store and is never shown again. Reply: `relay_grants`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RelayGrantAdd {
    /// `[a-z0-9-]{1,32}`.
    pub id: String,
    /// TURN URLs, at most 8.
    pub urls: Vec<String>,
    /// The secret, lowercase hex, 32–128 characters.
    pub secret: String,
}

impl std::fmt::Debug for RelayGrantAdd {
    // The secret never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "RelayGrantAdd({}, {:?}, secret: ..)", self.id, self.urls)
    }
}

/// `relay_grant_share`: give a contact (level 3 or above) the use of an own relay: its node gets the grant over the
/// link and mints tickets itself (PROTOCOL §26.5). Sharing again with new URLs sends a new revision. Reply:
/// `relay_grants`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RelayGrantShare {
    /// The own grant.
    pub id: String,
    /// The contact.
    pub contact: String,
    /// `link` (only for calls with this owner) or `any` (any call of the contact; a family's relay).
    pub scope: GrantScope,
}

/// One grant, without its secret (`relay_grants`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayGrantInfo {
    /// The grant's ID.
    pub id: String,
    /// Received grants: the contact that shared it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
    /// TURN URLs.
    pub urls: Vec<String>,
    /// Revision.
    pub rev: u64,
    /// Received grants: its scope.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<GrantScope>,
    /// Own grants: the contacts it is shared with, and whether each took the current revision.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shared: Vec<RelayGrantShared>,
}

/// A contact an own grant is shared with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayGrantShared {
    /// Contact label.
    pub contact: String,
    /// Link ID (hex).
    pub link_id: String,
    /// `link` or `any`.
    pub scope: GrantScope,
    /// The contact's node took the current revision.
    pub delivered: bool,
}

/// Reply `relay_grants`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayGrants {
    /// The owner's own relays.
    pub own: Vec<RelayGrantInfo>,
    /// Relays contacts shared with this node.
    pub received: Vec<RelayGrantInfo>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::{Event, Reply, Request};

    const SDP: &str = "v=0\r\na=fingerprint:sha-256 AB:CD\r\n";

    /// Every call command parses from the JSON the app sends, round-trips, and has its name.
    #[test]
    fn call_commands_parse_and_round_trip() {
        for (json, name) in [
            (r#"{"cmd":"call_servers","contact":"bob"}"#, "call_servers"),
            (
                r#"{"cmd":"call_servers","contact":"bob","call":"00112233445566778899aabbccddeeff"}"#,
                "call_servers",
            ),
            (
                r#"{"cmd":"call_start","contact":"bob","media":"video","sdp":"v=0"}"#,
                "call_start",
            ),
            (
                r#"{"cmd":"call_answer","call":"00","sdp":"v=0"}"#,
                "call_answer",
            ),
            (
                r#"{"cmd":"call_ice","call":"00","candidates":[{"candidate":"candidate:1 1 udp 1 203.0.113.7 3478 typ relay","mid":"0","index":0}],"end":true}"#,
                "call_ice",
            ),
            (r#"{"cmd":"call_ice","call":"00"}"#, "call_ice"),
            (
                r#"{"cmd":"call_renegotiate","call":"00","kind":"answer","sdp":"v=0"}"#,
                "call_renegotiate",
            ),
            (
                r#"{"cmd":"call_hangup","call":"00","reason":"declined"}"#,
                "call_hangup",
            ),
            (r#"{"cmd":"calls"}"#, "calls"),
            (r#"{"cmd":"relay_grants"}"#, "relay_grants"),
            (
                r#"{"cmd":"relay_grant_add","id":"home","urls":["turns:t.example.net:443?transport=tcp"],"secret":"ab"}"#,
                "relay_grant_add",
            ),
            (
                r#"{"cmd":"relay_grant_remove","id":"home"}"#,
                "relay_grant_remove",
            ),
            (
                r#"{"cmd":"relay_grant_share","id":"home","contact":"bob","scope":"any"}"#,
                "relay_grant_share",
            ),
            (
                r#"{"cmd":"relay_grant_unshare","id":"home","contact":"bob"}"#,
                "relay_grant_unshare",
            ),
        ] {
            let r: Request = serde_json::from_str(json).unwrap_or_else(|e| panic!("{json}: {e}"));
            assert_eq!(r.name(), name);
            let back: Request = serde_json::from_str(&serde_json::to_string(&r).unwrap()).unwrap();
            assert_eq!(back, r);
            // No password: an owner session is enough (they neither widen an agent's power nor weaken a protection)
            assert!(r.owner_password().is_none(), "{name}");
            assert!(!r.allowed_without_session(), "{name}");
        }
        // Unknown fields and unknown values are refused
        for bad in [
            r#"{"cmd":"call_start","contact":"bob","media":"screen","sdp":"v=0"}"#,
            r#"{"cmd":"call_hangup","call":"00","reason":"later"}"#,
            r#"{"cmd":"call_answer","call":"00","sdp":"v=0","extra":1}"#,
            r#"{"cmd":"relay_grant_share","id":"home","contact":"bob","scope":"world"}"#,
        ] {
            assert!(serde_json::from_str::<Request>(bad).is_err(), "{bad}");
        }
    }

    /// The relay's secret is in no `Debug` output, and the call events print no SDP and no candidate (addresses).
    #[test]
    fn secrets_sdp_and_addresses_stay_out_of_the_logs() {
        let secret = "9f".repeat(32);
        let add = RelayGrantAdd {
            id: "home".into(),
            urls: vec!["turns:t.example.net:443?transport=tcp".into()],
            secret: secret.clone(),
        };
        assert!(!format!("{add:?}").contains(&secret));
        assert!(!format!("{:?}", Request::RelayGrantAdd(add)).contains(&secret));

        let info = CallInfo {
            call: "00112233445566778899aabbccddeeff".into(),
            contact: "bob".into(),
            link_id: "ab".into(),
            direction: CallDirection::Incoming,
            media: CallMedia::Audio,
            phase: CallPhase::Incoming,
            relay_only: false,
            started_ms: 1,
            answered_ms: None,
            offer_sdp: Some(SDP.into()),
            reason: None,
            can_record: false,
            contact_screen_captured: false,
            sas_emoji: None,
        };
        let e = format!("{:?}", Event::Call(info.clone()));
        assert!(!e.contains("fingerprint"), "{e}");
        let ice = Event::CallSignal(CallSignalEvent {
            call: info.call.clone(),
            contact: "bob".into(),
            signal: CallSignalBody::Ice {
                candidates: vec![CallCandidate {
                    candidate: "candidate:1 1 udp 1 203.0.113.7 3478 typ host".into(),
                    mid: "0".into(),
                    index: Some(0),
                }],
                end: false,
            },
        });
        assert!(!format!("{ice:?}").contains("203.0.113.7"));

        // The events and replies round-trip as the app reads them
        let j = serde_json::to_string(&ice).unwrap();
        assert!(j.contains(r#""kind":"call_signal""#), "{j}");
        assert!(j.contains(r#""ice":{"candidates""#), "{j}");
        assert_eq!(serde_json::from_str::<Event>(&j).unwrap(), ice);
        let r = Reply::Call(info);
        let j = serde_json::to_string(&r).unwrap();
        assert!(
            j.contains(r#""type":"call""#) && j.contains(r#""phase":"incoming""#),
            "{j}"
        );
        assert_eq!(serde_json::from_str::<Reply>(&j).unwrap(), r);
        let s = Reply::CallServers(CallServers {
            servers: Vec::new(),
            policy: "relay".into(),
        });
        assert_eq!(
            serde_json::from_str::<Reply>(&serde_json::to_string(&s).unwrap()).unwrap(),
            s
        );
    }
}

// SPDX-License-Identifier: Apache-2.0
//! Link protocol after pairing: ALPN `x/link/0` (`docs/PROTOCOL.md` §12, link format v1: §16–§17).
//!
//! Each request is a separate bi-stream: a request frame, then a response frame. A frame is `u32be(len) ‖ CBOR`.
//!
//! What is visible at which layer: `deliver`, `resend`, `rekey_*` carry E2E ciphertext (Triple Ratchet). `sync`,
//! `chain`, `conflict`, `want` are history verification service frames **without message content** (hashes,
//! counters): they travel under the link's TLS 1.3 (pairwise endpoint, the contact's key pinned at pairing) and must
//! work when the ratchet is broken by a state rollback: that is how the contact detects the rollback (SPEC §8).

use serde::{Deserialize, Serialize};

use crate::{MessageId, RoutingBlob, pairing::AddrHints};

/// ALPN of the link's pairwise endpoint.
pub const ALPN_LINK: &[u8] = b"x/link/0";
/// Maximum link frame size.
pub const MAX_FRAME: usize = 1024 * 1024;
/// QUIC close code: the key is not paired with this endpoint (accept list).
pub const CLOSE_NOT_PAIRED: u32 = 403;
/// Maximum message text size in slice 1.
pub const MAX_TEXT: usize = 64 * 1024;

/// libsignal message type inside the `e2e-frame` (`CiphertextMessageType` values).
pub mod e2e_type {
    /// SignalMessage (an ordinary ratchet message).
    pub const WHISPER: u8 = 2;
    /// PreKeySignalMessage (the first message of a session).
    pub const PREKEY: u8 = 3;
}

/// Node feature: agent announcements and messages with `author` = agent key (`docs/PROTOCOL.md` §21).
pub const FEATURE_AGENTS: &str = "agents/0";
/// Node feature: addressing and topics, the `to` and `topic` fields of `envelope-core` (`docs/PROTOCOL.md` §23).
/// A node without it parses `envelope-core` strictly and refuses them, so they go only to a node that has it.
pub const FEATURE_ADDR: &str = "addr/0";
/// Node feature: the sender may withdraw a file offer the recipient has not accepted yet, with a `withdraw_file` /
/// `withdrawn` receipt (`docs/PROTOCOL.md` §19). A node without it refuses the receipt's unknown action, so it goes only
/// to a node that has it.
pub const FEATURE_FILE_WITHDRAW: &str = "file-withdraw/0";
/// Node feature: own-device status and approvals from another own device, the `device` request
/// (`docs/PROTOCOL.md` §24). Sent only to a contact at level 5 whose node has it.
pub const FEATURE_DEVICE: &str = crate::device::FEATURE_DEVICE;
/// Node feature: a message addressed to an agent the recipient's node does not have (for this link) is answered with
/// a `deliver` / `no_such_agent` receipt (`docs/PROTOCOL.md` §23). A node without it refuses the receipt's unknown
/// action, so the receipt goes only to a node that has it; a node that has it learns at once that nobody will read the
/// message instead of seeing it "delivered".
pub const FEATURE_NO_AGENT: &str = "no-agent/0";
/// Node feature: profile pictures, a `control` message with body `picture` (`docs/PROTOCOL.md` §25). A node without it
/// refuses the unknown body, so pictures go only to a node that has it; its owner keeps seeing initials.
pub const FEATURE_PICTURE: &str = "picture/0";
/// Node feature: a stream opening may name the sender's agent that writes (`stream_open`'s `agent`,
/// `docs/PROTOCOL.md` §20), so the live display shows who writes before the final message arrives. A node without it
/// parses the opening strictly and refuses the field, so the name goes only to a node that has it.
pub const FEATURE_STREAM_AGENT: &str = "stream-agent/0";
/// Node feature: a file offer may carry an address (`to` in `envelope-core` of a `file` message, `docs/PROTOCOL.md`
/// §19, §23), so only the addressed agent of the recipient's node sees it. A node without it refuses `to` on anything
/// but text, so the address goes only to a node that has it (and stays in the sender's own history otherwise).
pub const FEATURE_FILE_ADDR: &str = "file-addr/0";
/// Node feature: connections between agents of own computers, inside `device` (`docs/PROTOCOL.md` §24).
pub const FEATURE_AGENT_CONNECT: &str = crate::device::FEATURE_AGENT_CONNECT;
/// Node feature: approver agents' answers and the approver fields of a status, inside `device` (`docs/PROTOCOL.md`
/// §24, PG-57).
pub const FEATURE_AGENT_APPROVE: &str = crate::device::FEATURE_AGENT_APPROVE;
/// Node feature: an `accept_file` / `accepted` receipt may carry `name_number` (`docs/PROTOCOL.md` §19, D-128): the
/// offered name was taken at the recipient, so the file was saved as `<stem> (n).<ext>`. A node without it parses
/// receipts strictly and refuses the field, so the number goes only to a node that has it.
pub const FEATURE_FILE_SAVED_AS: &str = "file-saved-as/0";
/// Node feature: the recipient of a file tells the sender its fate (`docs/PROTOCOL.md` §19 "The file's fate",
/// D-130): a `check_file` / `held` receipt when the file waits for the recipient's owner, and `why` with the matched
/// `rules` on it and on a `reject_file` / `denied`. A node without it refuses the unknown action and fields, so they go
/// only to a node that has it.
pub const FEATURE_FILE_FATE: &str = "file-fate/0";
/// Node feature: the owner's urgent message, the `urgent` field of `envelope-core` (`docs/PROTOCOL.md` §23, PG-58). A
/// node without it parses `envelope-core` strictly and refuses the field, so it goes only to a node that has it; the
/// owner is told the message went as a normal one otherwise.
pub const FEATURE_URGENT: &str = "urgent/0";
/// Node feature: stopping an agent and its processes at the request of an own computer, inside `device`
/// (`docs/PROTOCOL.md` §24, PG-58).
pub const FEATURE_AGENT_STOP: &str = crate::device::FEATURE_AGENT_STOP;
/// Node feature: what a photo or video looks like before it arrives, the `media` control body (`docs/PROTOCOL.md` §27,
/// D-165).
pub const FEATURE_MEDIA: &str = crate::media::FEATURE_MEDIA;
/// Node feature: group conversations on MLS, the `group_*` control bodies and the `group_frame` request
/// (`docs/PROTOCOL.md` §28, D-153…D-156; experimental). A node without it refuses the unknown bodies and request, so
/// nothing of a group goes to it.
pub const FEATURE_GROUPS: &str = crate::group::FEATURE_GROUPS;
/// Node feature: a group outbox per member link, the `group_item` request and group items through the mailbox
/// (`docs/PROTOCOL.md` §28.7, D-177; experimental with [`FEATURE_GROUPS`]).
pub const FEATURE_GROUPS_MBX: &str = crate::group::FEATURE_GROUPS_MBX;
/// Node feature: the group's name and photo as a signed message of its admin (`docs/PROTOCOL.md` §28.8, D-175;
/// experimental with [`FEATURE_GROUPS`]).
pub const FEATURE_GROUPS_DETAILS: &str = crate::group::FEATURE_GROUPS_DETAILS;
/// Node feature: several admins, removal by an admin and per-member read marks in groups (`docs/PROTOCOL.md` §28.9,
/// §28.10, D-197, D-198; experimental with [`FEATURE_GROUPS`]).
pub const FEATURE_GROUPS_INFO: &str = crate::group::FEATURE_GROUPS_INFO;
/// Node feature: the group of a link the node opened is joined at once (`docs/PROTOCOL.md` §28.2, D-197 later
/// 2026-12-02; experimental with [`FEATURE_GROUPS`]).
pub const FEATURE_GROUPS_LINK: &str = crate::group::FEATURE_GROUPS_LINK;
/// Node feature: group calls, the `call` group message (`docs/PROTOCOL.md` §28.11, D-210; experimental).
pub const FEATURE_GROUPS_CALL: &str = crate::group_call::FEATURE_GROUPS_CALL;
/// Node feature: ranges of offered files and the `media_boxes` control body, for playing a video before all of it has
/// arrived (`docs/PROTOCOL.md` §27.2, D-166).
pub const FEATURE_MEDIA_RANGE: &str = crate::media::FEATURE_MEDIA_RANGE;
/// Node feature: the description of a voice message, its length and waveform (`docs/PROTOCOL.md` §27.3, D-165).
pub const FEATURE_MEDIA_VOICE: &str = crate::media::FEATURE_MEDIA_VOICE;
/// Node feature: a voice message's transcript in its description (`docs/PROTOCOL.md` §27.5, D-223).
pub const FEATURE_MEDIA_TEXT: &str = crate::media::FEATURE_MEDIA_TEXT;
/// Node feature: Note to Self between the owner's own devices, the `note` control body (`docs/PROTOCOL.md` §33, D-196;
/// experimental).
pub const FEATURE_NOTE: &str = crate::note::FEATURE_NOTE;
/// Features this node knows (reply to [`LinkRequest::Features`]).
pub const FEATURES: &[&str] = &[
    FEATURE_FILE_FATE,
    FEATURE_FILE_SAVED_AS,
    FEATURE_AGENTS,
    FEATURE_ADDR,
    FEATURE_FILE_WITHDRAW,
    FEATURE_DEVICE,
    FEATURE_NO_AGENT,
    FEATURE_PICTURE,
    FEATURE_STREAM_AGENT,
    FEATURE_FILE_ADDR,
    FEATURE_AGENT_CONNECT,
    FEATURE_AGENT_APPROVE,
    FEATURE_URGENT,
    FEATURE_AGENT_STOP,
    crate::call::FEATURE_CALL,
    crate::call::FEATURE_RECORD,
    crate::call::FEATURE_CALL_RING,
    crate::contact::FEATURE_CONTACT,
    crate::closeness::FEATURE_CLOSENESS,
    FEATURE_MEDIA,
    FEATURE_GROUPS,
    FEATURE_MEDIA_RANGE,
    FEATURE_GROUPS_MBX,
    FEATURE_GROUPS_DETAILS,
    crate::profile::FEATURE_NAME,
    crate::profile::FEATURE_READ,
    FEATURE_MEDIA_VOICE,
];
/// Experimental features (AGENTS principle 1): known to this node, so a contact's are kept, but listed in the node's
/// own `features` only while the owner has them turned on ([`advertised`]).
pub const EXPERIMENTAL_FEATURES: &[&str] = &[
    crate::mailbox::FEATURE_MBX,
    crate::mailbox::FEATURE_MBX_SYNC,
    crate::mailbox::FEATURE_MBX_FILE,
    crate::mailbox::FEATURE_MBX_CALL,
];

/// Features added after the list grew past 32 names (PROTOCOL §21 "The order of the list"). **A new feature is only
/// ever appended here**, never to [`FEATURES`] or [`EXPERIMENTAL_FEATURES`]: nodes of earlier releases keep only the
/// first [`MAX_FEATURES_BEFORE_64`] names of a contact's list, so every name such a node can know must stay within them,
/// and that holds only while those two lists keep their [`FEATURES_BEFORE_64`] names and come first.
pub const FEATURES_LATER: &[&str] = &[
    FEATURE_NOTE,
    // Reactions (PROTOCOL §32, D-195)
    crate::reaction::FEATURE_REACT,
    FEATURE_GROUPS_INFO,
    FEATURE_GROUPS_LINK,
    FEATURE_GROUPS_CALL,
    // Reply, forward, edit and delete (PROTOCOL §34, D-215)
    crate::msgaction::FEATURE_MSG_ACTIONS,
    // A note's edit, quote and deletion on every own device (PROTOCOL §33.1, D-216)
    crate::note::FEATURE_NOTE_CHANGE,
    // A voice message's transcript (PROTOCOL §27.5, D-223)
    FEATURE_MEDIA_TEXT,
    // Group members who are contacts recognise each other (PROTOCOL §28.12, D-224)
    crate::group::FEATURE_GROUPS_CONTACT,
    // Quiet "typing" frames through the mailbox (PROTOCOL §35, D-231)
    crate::quiet::FEATURE_TYPING,
    // Live streams in quiet frames (PROTOCOL §36, D-232)
    crate::quiet::FEATURE_LIVE,
];

/// Node feature: this node is a service node (D-180, `antennad --service-address`): it serves people as an agent or
/// an assistant would. Its own word, which nothing can check (D-206): a contact's window only sorts its chat into the
/// Agents folder by it (D-230), and no node ever changes a request, a level or a permission because of it.
pub const FEATURE_SERVICE: &str = "service/1";

/// Features that say what a node is rather than what it can do: known to every node, so a contact's are kept, but
/// listed in the node's own `features` only by a node in that role ([`advertised_for`]), after every other name.
pub const ROLE_FEATURES: &[&str] = &[FEATURE_SERVICE];

/// How many names a node of an earlier release keeps from a contact's list (it takes the first ones).
pub const MAX_FEATURES_BEFORE_64: usize = 32;

/// How many names [`FEATURES`] and [`EXPERIMENTAL_FEATURES`] hold together: frozen, since a node of an earlier release
/// reads only the first [`MAX_FEATURES_BEFORE_64`] names. A new feature goes into [`FEATURES_LATER`]. 31: `mbx-call/1`
/// (D-201) was already in the field in [`EXPERIMENTAL_FEATURES`] when the limit grew, so it stays there.
pub const FEATURES_BEFORE_64: usize = 31;

const _: () = assert!(
    FEATURES.len() + EXPERIMENTAL_FEATURES.len() == FEATURES_BEFORE_64,
    "a new feature goes at the end of FEATURES_LATER, never into FEATURES or EXPERIMENTAL_FEATURES"
);
const _: () = assert!(FEATURES_BEFORE_64 <= MAX_FEATURES_BEFORE_64);
const _: () =
    assert!(FEATURES_BEFORE_64 + FEATURES_LATER.len() + ROLE_FEATURES.len() <= MAX_FEATURES);

/// The node's own feature list, in this order: [`FEATURES`], the experimental ones that are turned on, then
/// [`FEATURES_LATER`]. The order is a compatibility rule (see [`FEATURES_LATER`]).
pub fn advertised(experimental_on: &[&str]) -> Vec<String> {
    FEATURES
        .iter()
        .chain(
            EXPERIMENTAL_FEATURES
                .iter()
                .filter(|f| experimental_on.contains(f)),
        )
        .chain(FEATURES_LATER.iter())
        .map(|f| f.to_string())
        .collect()
}

/// [`advertised`], and for a service node ([`FEATURE_SERVICE`]) its role last: appended after every other name, so
/// the order rule of [`FEATURES_LATER`] holds for nodes of every release.
pub fn advertised_for(experimental_on: &[&str], service: bool) -> Vec<String> {
    let mut list = advertised(experimental_on);
    if service {
        list.push(FEATURE_SERVICE.to_string());
    }
    list
}

/// Maximum number of features this node keeps from a contact's list (the first ones), and the most it sends. Nodes of
/// earlier releases keep [`MAX_FEATURES_BEFORE_64`].
pub const MAX_FEATURES: usize = 64;
/// Maximum length of a feature name.
pub const MAX_FEATURE_LEN: usize = 32;

/// Maximum number of items in one `chain` reply and in one `want`.
pub const MAX_CHAIN_POINTS: usize = 1024;
/// Maximum number of envelopes in one `resend`.
pub const MAX_RESEND: usize = 64;

/// Request over a link.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum LinkRequest {
    /// The sender's address hints.
    Hello {
        /// Addresses.
        addrs: AddrHints,
    },
    /// Delivery of a new message (E2E: the plaintext is the envelope's CBOR).
    Deliver {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// Resending history during verification (E2E: the plaintext is a CBOR array of envelopes, ≤ [`MAX_RESEND`]).
    Resend {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// History verification: the sender's summary; the reply is [`LinkResponse::Sync`] with the recipient's summary.
    Sync(SyncSummary),
    /// An author's chain values, for finding where the history diverged.
    Chain(ChainQuery),
    /// The divergence point was found: the recipient checks its copy and replies with [`LinkResponse::Conflict`].
    Conflict(ConflictNote),
    /// Please resend the messages with these IDs (missing parents, restoring a damaged copy), ≤ 1024.
    Want {
        /// ID.
        ids: Vec<MessageId>,
    },
    /// Rekey after a rollback: a fresh prekey bundle of the side, signed by its link-root (§17).
    RekeyOffer(RekeyOffer),
    /// Rekey: the first message of the new session (PreKeySignalMessage); the reply is [`LinkResponse::RekeyAck`].
    RekeyInit {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// Rekey: confirmation of the new session (when `rekey_init` came in the reply to `rekey_offer`).
    RekeyAck {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// Streaming message (v0.2, `docs/PROTOCOL.md` §20): E2E stream opening (the plaintext is
    /// the CBOR of a [`crate::stream::StreamOpen`]). An `ok` reply means accepted; then [`crate::stream::StreamFrame`]
    /// frames follow on the **same** QUIC stream up to the last one, and the recipient replies with one more `ok`.
    /// A node without streams replies `rejected` (`malformed`), and the sender simply sends the final message through
    /// the ordinary queue.
    StreamOpen {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// The sender's features (`docs/PROTOCOL.md` §21): on every new connection, after `hello`. The reply is
    /// [`LinkResponse::Features`] with the recipient's features. A node without this request (`0.1.0-preview.1`)
    /// replies `rejected` (`malformed`): it has no features, and nothing new is sent to it.
    Features {
        /// Feature names ([`FEATURES`]); the recipient skips unknown ones.
        list: Vec<String>,
    },
    /// Own devices (`docs/PROTOCOL.md` §24, experimental): E2E, the plaintext is the CBOR of a
    /// [`crate::device::DeviceMsg`], outside the history. Only between contacts at level 5 with
    /// [`FEATURE_DEVICE`]. The reply is `ok`, [`LinkResponse::Device`] or `rejected`.
    Device {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// One MLS frame of a group between two members who share a link (`docs/PROTOCOL.md` §28.3, only to a node with
    /// [`FEATURE_GROUPS`]). The reply is `ok`, `duplicate` or `rejected`.
    GroupFrame(crate::group::GroupFrame),
    /// One item of the sender's group outbox for this link (`docs/PROTOCOL.md` §28.7, D-177; only to a node with
    /// [`crate::group::FEATURE_GROUPS_MBX`]). The reply is `ok` (stored to process in order), `duplicate`, or
    /// `rejected` (`rate_limited` when the receiver's buffer for this link is full: try again later).
    GroupItem(crate::group::GroupItem),
    /// Calls (`docs/PROTOCOL.md` §26, experimental): E2E, the plaintext is the CBOR of a
    /// [`crate::call::CallMessage`], outside the history. Only to a node with [`crate::call::FEATURE_CALL`]; the reply
    /// is `ok` or `rejected`. A node without calls replies `rejected` (`malformed`).
    Call {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// Message requests (`docs/PROTOCOL.md` §29.4, experimental): E2E, the plaintext is the CBOR of a
    /// [`crate::contact::ContactMsg`], outside the history. Only on links paired with v2, whose nodes both have
    /// [`crate::contact::FEATURE_CONTACT`]; the reply is `ok` or `rejected`.
    Contact {
        /// Routing blob.
        blob: RoutingBlob,
    },
}

/// Response over a link.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum LinkResponse {
    /// Accepted and stored.
    Ok,
    /// Already seen (a repeat after a lost acknowledgement).
    Duplicate,
    /// Rejected.
    Rejected {
        /// Reason (without content details).
        reason: String,
    },
    /// The recipient's history summary (reply to `sync`).
    Sync(SyncSummary),
    /// Chain values (reply to `chain`).
    Chain(ChainReply),
    /// Own copy at the divergence point (reply to `conflict`).
    Conflict(ConflictReply),
    /// The rekey is waiting for the recipient owner's confirmation.
    Pending,
    /// Rekey: the first message of the new session (reply to `rekey_offer` if the owner has already confirmed).
    RekeyInit {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// Rekey: confirmation of the new session (reply to `rekey_init`).
    RekeyAck {
        /// Routing blob.
        blob: RoutingBlob,
    },
    /// The recipient's features (reply to [`LinkRequest::Features`]).
    Features {
        /// Feature names.
        list: Vec<String>,
    },
    /// Reply to a [`LinkRequest::Device`] that needs one: E2E, the plaintext is the CBOR of a
    /// [`crate::device::DeviceReply`].
    Device {
        /// Routing blob.
        blob: RoutingBlob,
    },
}

/// Features from the contact's list that this node knows (unknown and excess ones are dropped).
pub fn known_features(list: &[String]) -> Vec<String> {
    let mut out: Vec<String> = list
        .iter()
        .take(MAX_FEATURES)
        .filter(|f| {
            f.len() <= MAX_FEATURE_LEN
                && (FEATURES.contains(&f.as_str())
                    || EXPERIMENTAL_FEATURES.contains(&f.as_str())
                    || FEATURES_LATER.contains(&f.as_str())
                    || ROLE_FEATURES.contains(&f.as_str()))
        })
        .cloned()
        .collect();
    out.sort();
    out.dedup();
    out
}

/// An author's chain in a summary: how many of their consecutive messages (1…`count`) the side has, and the chain
/// value at `count`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AuthorChain {
    /// The author's link-root Ed25519 key.
    #[serde(with = "serde_bytes")]
    pub author: [u8; 32],
    /// The author's consecutive messages, without gaps.
    pub count: u64,
    /// `chain(count)` (`docs/PROTOCOL.md` §16).
    #[serde(with = "serde_bytes")]
    pub tip: [u8; 32],
}

/// A place in the history: the author's message with this counter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Place {
    /// The author's link-root Ed25519 key.
    #[serde(with = "serde_bytes")]
    pub author: [u8; 32],
    /// Counter `n`.
    pub n: u64,
}

/// Result of the local check of one's own copy of the history.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum AuditState {
    /// Checked, no mismatches with the signed content.
    Ok,
    /// Not checked yet.
    Unchecked,
    /// Own copy is damaged at this place (the content does not match its own ID / signature).
    Damaged(Place),
}

/// State of the side, as reported to the contact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LinkState {
    /// Working.
    Ok,
    /// The side's state rolled back: sending is blocked until a rekey.
    RolledBack,
    /// History divergence: the link is read-only until the owner decides.
    ReadOnly,
}

/// The side's history summary (`sync`, §16). No message content: only hashes and counters.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SyncSummary {
    /// Summary version (1).
    pub v: u16,
    /// The side's history heads, in ascending byte order.
    pub heads: Vec<MessageId>,
    /// Author chains (both sides of the link).
    pub authors: Vec<AuthorChain>,
    /// Local check of the own copy.
    pub audit: AuditState,
    /// State of the side.
    pub state: LinkState,
}

/// Request for an author's chain values: `n = from + k·step − 1`…, more precisely, all `n ∈ [from, to]` that are
/// multiples of `step` (with `step = 1`, every `n` in the range, with the ID and the signature check of the own copy).
/// At most [`MAX_CHAIN_POINTS`] points.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChainQuery {
    /// Author.
    #[serde(with = "serde_bytes")]
    pub author: [u8; 32],
    /// From which `n` (≥ 1).
    pub from: u64,
    /// Up to which `n`, inclusive.
    pub to: u64,
    /// Step (≥ 1).
    pub step: u64,
}

/// A chain point.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChainPoint {
    /// Counter.
    pub n: u64,
    /// `chain(n)`.
    #[serde(with = "serde_bytes")]
    pub tip: [u8; 32],
    /// ID of message `n` (with `step = 1`).
    pub id: Option<MessageId>,
    /// The signature of the own copy is valid (with `step = 1`).
    pub sig_ok: Option<bool>,
}

/// Reply to `chain`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChainReply {
    /// Points in ascending `n` (only those the responder has).
    pub points: Vec<ChainPoint>,
}

/// The divergence point found and the own copy at it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConflictNote {
    /// Place.
    pub place: Place,
    /// ID of the own copy.
    pub id: MessageId,
    /// The signature of the own copy is valid.
    pub sig_ok: bool,
}

/// The responder's own copy at the divergence point.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConflictReply {
    /// ID of the own copy (`None`: there is no message with this counter).
    pub id: Option<MessageId>,
    /// The signature of the own copy is valid.
    pub sig_ok: Option<bool>,
}

/// Rekey offer (§17): a fresh libsignal bundle (identity: the one pinned at pairing), signed by the link-root.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RekeyOffer {
    /// CBOR [`crate::pairing::Bundle`]: exactly the signed bytes.
    #[serde(with = "serde_bytes")]
    pub bundle: Vec<u8>,
    /// Creation time, Unix ms (an offer older than 10 minutes is rejected).
    pub ts: u64,
    /// The sender's link-root Ed25519 signature (`docs/PROTOCOL.md` §17).
    #[serde(with = "serde_bytes")]
    pub sig: Vec<u8>,
}

/// Encodes a frame `u32be(len) ‖ payload`.
pub fn frame(payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 4);
    out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    out.extend_from_slice(payload);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{LinkId, ProtocolVersion, from_cbor, to_cbor};

    #[test]
    fn link_frames_roundtrip_and_wire_shape() {
        let req = LinkRequest::Deliver {
            blob: RoutingBlob {
                v: ProtocolVersion::CURRENT,
                link: LinkId([1; 32]),
                ct: vec![0; 256],
            },
        };
        let back: LinkRequest = from_cbor(&to_cbor(&req).unwrap()).unwrap();
        assert_eq!(back, req);
        // A unit variant is encoded as the string "ok" (PROTOCOL.md §12).
        let ok = to_cbor(&LinkResponse::Ok).unwrap();
        let v: ciborium::Value = from_cbor(&ok).unwrap();
        assert_eq!(v.as_text(), Some("ok"));
        for r in [
            LinkResponse::Ok,
            LinkResponse::Duplicate,
            LinkResponse::Rejected { reason: "x".into() },
            LinkResponse::Pending,
            LinkResponse::Sync(SyncSummary {
                v: 1,
                heads: vec![MessageId([1; 32])],
                authors: vec![AuthorChain {
                    author: [2; 32],
                    count: 3,
                    tip: [4; 32],
                }],
                audit: AuditState::Damaged(Place {
                    author: [2; 32],
                    n: 2,
                }),
                state: LinkState::RolledBack,
            }),
        ] {
            assert_eq!(from_cbor::<LinkResponse>(&to_cbor(&r).unwrap()).unwrap(), r);
        }
        assert_eq!(frame(b"abc"), vec![0, 0, 0, 3, b'a', b'b', b'c']);
        // Features (§21): {"features": {"list": [...]}} in both directions.
        let f = LinkRequest::Features {
            list: vec![FEATURE_AGENTS.into()],
        };
        assert_eq!(from_cbor::<LinkRequest>(&to_cbor(&f).unwrap()).unwrap(), f);
        let v: ciborium::Value = from_cbor(&to_cbor(&f).unwrap()).unwrap();
        assert_eq!(v.as_map().unwrap()[0].0.as_text(), Some("features"));
        let r = LinkResponse::Features { list: vec![] };
        assert_eq!(from_cbor::<LinkResponse>(&to_cbor(&r).unwrap()).unwrap(), r);
        assert_eq!(
            known_features(&[
                "agents/0".into(),
                "x".repeat(40),
                "future/1".into(),
                "agents/0".into()
            ]),
            vec!["agents/0".to_string()]
        );
        assert_eq!(
            known_features(&["addr/0".into(), "agents/0".into()]),
            vec!["addr/0".to_string(), "agents/0".to_string()]
        );
        // Profile pictures (§25): a known feature, kept when the contact announces it.
        assert!(FEATURES.contains(&FEATURE_PICTURE));
        assert!(FEATURES.contains(&FEATURE_GROUPS));
        assert_eq!(
            known_features(&["picture/0".into(), "picture/1".into()]),
            vec!["picture/0".to_string()]
        );
        // The mailbox (MAILBOX §4.4, D-144): known, kept from a contact, listed only when turned on
        assert!(!FEATURES.contains(&crate::mailbox::FEATURE_MBX));
        assert_eq!(
            known_features(&["mbx/1".into(), "mbx/2".into()]),
            vec!["mbx/1".to_string()]
        );
        assert!(!advertised(&[]).contains(&"mbx/1".to_string()));
        assert!(advertised(&["mbx/1"]).contains(&"mbx/1".to_string()));
        assert_eq!(advertised(&[]).len(), FEATURES.len() + FEATURES_LATER.len());
        // A service node says so last (D-230); every node keeps the word from a contact, and only a service node says it
        assert!(!advertised(EXPERIMENTAL_FEATURES).contains(&FEATURE_SERVICE.to_string()));
        assert_eq!(
            advertised_for(&[], true).last().map(String::as_str),
            Some(FEATURE_SERVICE)
        );
        assert_eq!(advertised_for(&[], false), advertised(&[]));
        assert_eq!(
            known_features(&[FEATURE_SERVICE.into(), "service/2".into()]),
            vec![FEATURE_SERVICE.to_string()]
        );
        // The unit variant of the rekey reply is a string, like "ok".
        let v: ciborium::Value = from_cbor(&to_cbor(&LinkResponse::Pending).unwrap()).unwrap();
        assert_eq!(v.as_text(), Some("pending"));
        let a: ciborium::Value = from_cbor(&to_cbor(&AuditState::Ok).unwrap()).unwrap();
        assert_eq!(a.as_text(), Some("ok"));
        let st: ciborium::Value = from_cbor(&to_cbor(&LinkState::RolledBack).unwrap()).unwrap();
        assert_eq!(st.as_text(), Some("rolled_back"));
    }

    /// PROTOCOL §28.2–§28.3: the names on the wire.
    #[test]
    fn group_bodies_and_frames_carry_their_wire_names() {
        use crate::group::{GroupDecline, GroupFrame, GroupId};
        let g = GroupId([7; 32]);
        let body = crate::envelope::Body::GroupDecline(GroupDecline { group: g });
        let v: ciborium::Value =
            ciborium::from_reader(&crate::to_cbor(&body).unwrap()[..]).unwrap();
        assert_eq!(v.as_map().unwrap()[0].0.as_text(), Some("group_decline"));
        let req = LinkRequest::GroupFrame(GroupFrame {
            group: g,
            frame: vec![1, 2, 3],
            relay_to: vec![],
        });
        let bytes = crate::to_cbor(&req).unwrap();
        let v: ciborium::Value = ciborium::from_reader(&bytes[..]).unwrap();
        assert_eq!(v.as_map().unwrap()[0].0.as_text(), Some("group_frame"));
        assert_eq!(crate::from_cbor::<LinkRequest>(&bytes).unwrap(), req);
    }

    /// PROTOCOL §21 "The order of the list": a node of an earlier release keeps only the first 32 names of a contact's
    /// list. Our list, however long it grows (up to 64), still gives such a node every feature it can know, because
    /// those come first and new ones are only appended; and a node of this release keeps up to 64.
    #[test]
    fn an_older_node_taking_32_names_still_gets_every_feature_it_knows() {
        let before: Vec<&str> = FEATURES
            .iter()
            .chain(EXPERIMENTAL_FEATURES)
            .copied()
            .collect();
        assert_eq!(before.len(), FEATURES_BEFORE_64);
        // Every experimental feature turned on, and the later list as long as the limit allows: names an older node
        // does not know, appended as later features are
        let mut sent = advertised(EXPERIMENTAL_FEATURES);
        assert_eq!(
            &sent[..before.len()],
            &before.iter().map(|f| f.to_string()).collect::<Vec<_>>()[..]
        );
        let mut k = 0;
        while sent.len() < MAX_FEATURES + 5 {
            sent.push(format!("later-{k}/0"));
            k += 1;
        }
        // An older node: the first 32 names, then the ones it knows (`known_features` as it was)
        let old: Vec<&String> = sent.iter().take(MAX_FEATURES_BEFORE_64).collect();
        for f in &before {
            assert!(
                old.iter().any(|x| x == f),
                "{f} is past the 32 names an older node reads"
            );
        }
        // This node keeps up to 64: a feature it knows at position 63 is kept, at position 64 dropped
        let f = FEATURE_MEDIA_VOICE;
        let mut list: Vec<String> = advertised(EXPERIMENTAL_FEATURES)
            .into_iter()
            .filter(|x| x != f)
            .collect();
        while list.len() < MAX_FEATURES - 1 {
            list.push(format!("unknown-{}/0", list.len()));
        }
        list.push(f.into());
        assert_eq!(list.len(), MAX_FEATURES);
        assert!(known_features(&list).contains(&f.to_string()));
        list.insert(0, "unknown-front/0".into());
        assert!(!known_features(&list).contains(&f.to_string()));
    }
}

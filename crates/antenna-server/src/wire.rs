// SPDX-License-Identifier: AGPL-3.0-only
//! The CBOR bodies of the mailbox API (MAILBOX §4.6), parsed strictly: unknown fields and trailing bytes are
//! `bad_request` (TROUBLESHOOTING "Formats, serde, CBOR"), and every fixed-size byte string is checked here, so the
//! handlers only see well-formed values.

use serde::{Deserialize, Serialize};
use serde_bytes::ByteBuf;

use crate::error::{Error, Result};

/// The mailbox protocol version this server speaks (`v` in every request, `/mbx/v1/`).
pub const VERSION: u64 = 1;

/// Decodes exactly one CBOR value of type `T`; anything else is `bad_request`.
pub fn decode<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> Result<T> {
    antenna_proto::from_cbor(bytes).map_err(|e| Error::bad(format!("cbor: {e}")))
}

/// Encodes a response body.
pub fn encode<T: Serialize>(value: &T) -> Result<Vec<u8>> {
    antenna_proto::to_cbor(value).map_err(|e| Error::internal("cbor", e))
}

/// A byte string that must be exactly 32 bytes (capabilities, IDs, challenges).
pub fn bytes32(b: &ByteBuf, what: &str) -> Result<[u8; 32]> {
    <[u8; 32]>::try_from(b.as_slice()).map_err(|_| Error::bad(format!("{what}: expected 32 bytes")))
}

fn check_version(v: u64) -> Result<()> {
    if v == VERSION {
        Ok(())
    } else {
        Err(Error::bad(format!("unsupported version {v}")))
    }
}

/// `pow = { "challenge": bstr .size 32, "nonce": uint }` (MAILBOX §5.2).
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pow {
    /// The challenge from `info`.
    pub challenge: ByteBuf,
    /// The nonce that makes the digest start with enough zero bits.
    pub nonce: u64,
}

/// `create-req = { "req": bstr, "pow": pow }`: `req` is the CBOR of [`CreateBody`]; its transmitted bytes are what the
/// proof of work covers.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateReq {
    /// The CBOR of [`CreateBody`], exactly as sent.
    pub req: ByteBuf,
    /// The proof of work; absent means `pow_required`.
    #[serde(default)]
    pub pow: Option<Pow>,
}

/// `create-body`: the read and write IDs of a new mailbox and an optional push target.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateBody {
    /// Protocol version, 1.
    pub v: u64,
    /// `H("x/mbx/v1/read-id" ‖ rcap)`.
    pub rid: ByteBuf,
    /// `H("x/mbx/v1/write-id" ‖ wcap)`.
    pub wid: ByteBuf,
    /// The push target of a mobile recipient (MAILBOX §6).
    #[serde(default)]
    pub push: Option<PushTarget>,
    /// A request inbox (PROTOCOL §29.8, D-190): anyone who knows its write capability may write, each write only
    /// through `iput` with a proof of work, within the inbox's small quota. An older server refuses the field
    /// (`bad_request`), which tells the client it has no inboxes.
    #[serde(default)]
    pub inbox: Option<bool>,
}

/// `push-target = { "gateway": tstr, "handle": bstr .size (49..1024) }`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PushTarget {
    /// The gateway's https URL.
    pub gateway: String,
    /// The handle the gateway sealed for itself (MAILBOX §6.3); opaque to this server.
    pub handle: ByteBuf,
}

impl PushTarget {
    /// Checks the shape of MAILBOX §4.6: an https URL (or plain HTTP to a loopback address) of at most 256 ASCII bytes
    /// without userinfo or fragment, and a handle of 49 to 1024 bytes.
    pub fn check(&self) -> Result<()> {
        let g = &self.gateway;
        // `http://` only to a loopback address: a gateway on this machine in the tests (D-163); it is never woken
        // unless it is this server's own or one its operator listed
        let rest = match g.strip_prefix("https://") {
            Some(rest) => rest,
            None => g
                .strip_prefix("http://")
                .filter(|rest| {
                    rest.split('/')
                        .next()
                        .and_then(|a| a.parse::<std::net::SocketAddr>().ok())
                        .is_some_and(|a| a.ip().is_loopback())
                })
                .ok_or_else(|| Error::bad("push gateway: https only"))?,
        };
        if g.len() > 256
            || !g.is_ascii()
            || g.contains('#')
            || g.chars().any(|c| c.is_ascii_control())
        {
            return Err(Error::bad("push gateway: bad URL"));
        }
        let authority = rest.split('/').next().unwrap_or_default();
        if authority.is_empty() || authority.contains('@') {
            return Err(Error::bad("push gateway: bad URL"));
        }
        if !(49..=1024).contains(&self.handle.len()) {
            return Err(Error::bad("push handle: 49 to 1024 bytes"));
        }
        Ok(())
    }
}

/// A checked [`CreateBody`].
#[derive(Debug)]
pub struct Create {
    /// The read ID.
    pub rid: [u8; 32],
    /// The write ID.
    pub wid: [u8; 32],
    /// The checked push target.
    pub push: Option<PushTarget>,
    /// A request inbox.
    pub inbox: bool,
}

impl CreateBody {
    /// Checks the version, the sizes and the push target.
    pub fn check(self) -> Result<Create> {
        check_version(self.v)?;
        let rid = bytes32(&self.rid, "rid")?;
        let wid = bytes32(&self.wid, "wid")?;
        if rid == wid {
            return Err(Error::bad("rid and wid are the same"));
        }
        if let Some(p) = &self.push {
            p.check()?;
        }
        Ok(Create {
            rid,
            wid,
            push: self.push,
            inbox: self.inbox == Some(true),
        })
    }
}

/// `put-req = { "v": 1, "wcap": bstr .size 32, "blob": bstr, "notify": bool, ? "call": true }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The write capability.
    pub wcap: ByteBuf,
    /// The blob under the mailbox's outer AEAD (MAILBOX §4.5); opaque to this server.
    pub blob: ByteBuf,
    /// Whether the recipient's device should be woken (MAILBOX §6.4).
    pub notify: bool,
    /// The blob rings a call (D-209): with `notify`, the device is rung with a VoIP push when its push target allows
    /// it. A server before D-209 refuses the field (`bad_request`), and the sender puts again without it.
    #[serde(default)]
    pub call: bool,
}

impl PutReq {
    /// Checks the version and the capability size.
    pub fn check(&self) -> Result<[u8; 32]> {
        check_version(self.v)?;
        if self.blob.is_empty() {
            return Err(Error::bad("empty blob"));
        }
        bytes32(&self.wcap, "wcap")
    }
}

/// One mailbox of a `get`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GetBox {
    /// The read capability.
    pub rcap: ByteBuf,
    /// Return only blobs with a larger `seq`.
    #[serde(default)]
    pub after: Option<u64>,
}

/// `get-req = { "v": 1, "boxes": [1*64 {…}], ? "max": uint, ? "wait": uint }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GetReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The mailboxes to read.
    pub boxes: Vec<GetBox>,
    /// The most blobs to return in total.
    #[serde(default)]
    pub max: Option<u64>,
    /// Long-poll seconds.
    #[serde(default)]
    pub wait: Option<u64>,
    /// Also the quiet frames held for these mailboxes (MAILBOX §4.11, D-231); a server before it refuses the field.
    #[serde(default)]
    pub quiet: Option<bool>,
}

/// `ack-req = { "v": 1, "rcap": bstr .size 32, "through": uint }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AckReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The read capability.
    pub rcap: ByteBuf,
    /// Delete every blob with `seq ≤ through`.
    pub through: u64,
}

/// `delete-req = { "v": 1, "rcap": bstr .size 32 }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeleteReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The read capability.
    pub rcap: ByteBuf,
}

/// `push-req = { "v": 1, "rcap": bstr .size 32, "target": push-target / null }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PushReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The read capability.
    pub rcap: ByteBuf,
    /// The new push target, or `null` to remove it.
    pub target: Option<PushTarget>,
}

/// Checks a request's version and its read capability.
pub fn rcap_of(v: u64, rcap: &ByteBuf) -> Result<[u8; 32]> {
    check_version(v)?;
    bytes32(rcap, "rcap")
}

/// `server-info` (GET `/mbx/v1/info`).
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServerInfo {
    /// Mailbox protocol versions: `[1]`.
    pub v: Vec<u64>,
    /// The enabled roles.
    pub roles: Vec<String>,
    /// The limits of MAILBOX §4.7.
    pub limits: InfoLimits,
    /// The current proof-of-work challenge.
    pub pow: InfoPow,
    /// The URL of this node's iroh-relay.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay: Option<String>,
    /// The URL of the operator's privacy policy.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<String>,
    /// The push gateways this server wakes devices through (D-163): a push target that names another is kept and
    /// never woken. Absent when none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub gateways: Vec<String>,
}

/// The `limits` of `server-info`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct InfoLimits {
    /// Blob bytes.
    pub blob_max: u64,
    /// Blobs per mailbox.
    pub box_blobs: u64,
    /// Bytes per mailbox.
    pub box_bytes: u64,
    /// Blob lifetime in days.
    pub ttl_days: u64,
    /// A mailbox without reads is deleted after this many days.
    pub idle_days: u64,
    /// Long-poll seconds, at most 30.
    pub wait_max: u64,
    /// Blobs in one `get` response, at most 256.
    pub get_max: u64,
    /// Mailboxes in one `get`, at most 64.
    pub get_boxes: u64,
}

/// The `pow` of `server-info`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InfoPow {
    /// Leading zero bits the digest needs.
    pub bits: u32,
    /// The current challenge.
    pub challenge: ByteBuf,
    /// Seconds the challenge is still accepted.
    pub valid_s: u64,
}

/// `{ "created": { "ttl_days", "idle_days" } }`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreatedResp {
    /// The created mailbox's terms.
    pub created: Created,
}

/// The terms of a created mailbox.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Created {
    /// Blob lifetime in days.
    pub ttl_days: u64,
    /// Days without reads before the mailbox is deleted.
    pub idle_days: u64,
}

/// `{ "stored": { "exp_day": uint } }`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StoredResp {
    /// The stored blob's expiry.
    pub stored: Stored,
}

/// The expiry of a stored blob.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Stored {
    /// The Unix day after which the blob is deleted.
    pub exp_day: u64,
}

/// One stored blob in a `get` response.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Item {
    /// The mailbox counter.
    pub seq: u64,
    /// The blob.
    pub blob: ByteBuf,
}

/// One mailbox of a `get` response.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum BoxResp {
    /// A mailbox that exists (its capability was right).
    Items {
        /// Position in the request.
        i: u64,
        /// Blobs in ascending `seq`.
        items: Vec<Item>,
        /// Whether more blobs wait after these.
        more: bool,
        /// Quiet frames held for this mailbox (MAILBOX §4.11, D-231), only for a `get` that asked: never stored, never
        /// acknowledged.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        quiet: Vec<ByteBuf>,
    },
    /// No such mailbox or a wrong capability.
    Gone {
        /// Position in the request.
        i: u64,
        /// Always `true`.
        gone: bool,
    },
}

/// `get-resp = { "boxes": [* …] }`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GetResp {
    /// One entry per requested mailbox, in request order.
    pub boxes: Vec<BoxResp>,
}

/// `{ "error": tstr }`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ErrorResp {
    /// The error code.
    pub error: String,
}

/// `{ "ok": true }`: the answer to `ack`, `delete` and `push`, which MAILBOX §4.6 leaves without a body.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OkResp {
    /// Always `true`.
    pub ok: bool,
}

// SPDX-License-Identifier: Apache-2.0
//! Voice and video calls (`docs/PROTOCOL.md` §26, `docs/proposals/CALLS.md`; feature `call/0`, experimental).
//!
//! Media is WebRTC between the two devices: ICE, DTLS-SRTP end to end, through a TURN relay when a direct path does
//! not work. This module is the signalling that sets a call up: it travels inside the link, E2E encrypted with the
//! link's Triple Ratchet session (like a stream opening, §20), outside the history. Because the SDP arrives
//! authenticated by the link, the DTLS certificate fingerprint in it is the contact's, and the WebRTC stack refuses a
//! peer whose certificate does not match: a relay or a network in the middle sees only DTLS-SRTP.
//!
//! ```text
//! link-request `call` = Triple Ratchet( CBOR(CallMessage) )   — ephemeral, never in the history
//! CallMessage = signal (offer, answer, ICE candidates, ringing, hangup, renegotiation)
//!             / relay grant (the right to mint credentials for the sender's relays) / relay revoke
//! ```
//!
//! Relays are TURN servers (RFC 8656) that check time-limited TURN REST credentials: the username is
//! `"<expiry unix s>:<label>"` and the password `base64(HMAC-SHA1(secret, username))`. The holder of a relay's secret
//! (the relay's operator, or a contact the operator granted it to) mints a [`RelayTicket`] per call for itself and one
//! for the other side; the HMAC is computed in the AGPL core with an audited crate (no cryptography here).
//!
//! The record of a call in the history ([`CallLogBody`]) has its format fixed here and joins the signed envelope
//! when the daemon writes it (PROTOCOL §26.6).

use serde::{Deserialize, Serialize};

pub mod record;
pub mod ring;

pub use record::{FEATURE_RECORD, RecordStep};
pub use ring::{CALL_RING_FRESH_MS, CallRingBody, FEATURE_CALL_RING};

/// Node feature: the `call` link request (PROTOCOL §26). Experimental: advertised in `link::FEATURES` only once the
/// daemon serves calls, so today no node sends calls and every node refuses them (`malformed`).
pub const FEATURE_CALL: &str = "call/0";
/// Format version of [`CallSignal`].
pub const CALL_VERSION: u8 = 0;
/// The largest SDP, in bytes (a typical audio-and-video offer with a dozen candidates is 4–8 KiB).
pub const MAX_SDP: usize = 32 * 1024;
/// The most ICE candidates in one [`CallIce`].
pub const MAX_CANDIDATES: usize = 64;
/// The longest candidate attribute, in bytes.
pub const MAX_CANDIDATE: usize = 512;
/// The longest media id (`mid`).
pub const MAX_MID: usize = 32;
/// The most relay tickets in one offer or answer.
pub const MAX_TICKETS: usize = 4;
/// The most URLs in one ticket or grant (two transports for each of up to four names).
pub const MAX_URLS: usize = 8;
/// The longest TURN URL.
pub const MAX_URL: usize = 256;
/// The longest TURN username or password.
pub const MAX_CREDENTIAL: usize = 128;
/// The longest relay grant id.
pub const MAX_GRANT_ID: usize = 32;
/// The shortest and longest relay secret, in characters (lowercase hex; the TURN server uses the characters as the
/// HMAC key, so this is the secret exactly as configured there).
pub const SECRET_LEN: std::ops::RangeInclusive<usize> = 32..=128;
/// How long a minted ticket lets its holder use a relay: long enough for any call, short enough that a ticket
/// leaked from one call is soon worthless.
pub const TICKET_TTL_SECS: u64 = 12 * 3600;
/// How long a call rings before the caller gives up (`no_answer`).
pub const RING_SECS: u64 = 60;

/// The plaintext of a `call` link request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum CallMessage {
    /// A step of one call.
    Signal(CallSignal),
    /// The sender lets the recipient mint credentials for the sender's relays, or updates their list (a new `rev`).
    RelayGrant(RelayGrant),
    /// The sender takes a grant back: the recipient forgets it.
    RelayRevoke {
        /// The grant's id.
        id: String,
    },
}

impl CallMessage {
    /// The fields fit the format (PROTOCOL §26.2–§26.5).
    pub fn valid(&self) -> bool {
        match self {
            CallMessage::Signal(s) => s.valid(),
            CallMessage::RelayGrant(g) => g.valid(),
            CallMessage::RelayRevoke { id } => valid_grant_id(id),
        }
    }
}

/// One step of a call. Both sides number their own steps of a call from 1 without gaps (`seq`), so the receiver
/// drops a repeat and notices a gap; `call` is chosen at random by the caller.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallSignal {
    /// Version ([`CALL_VERSION`]).
    pub v: u8,
    /// The call's id, random, chosen by the caller.
    #[serde(with = "serde_bytes")]
    pub call: [u8; 16],
    /// The sender's step number within this call: 1, 2, 3…
    pub seq: u32,
    /// Unix ms, the sender's clock.
    pub ts: u64,
    /// The step.
    pub msg: CallStep,
}

impl CallSignal {
    /// The fields fit the format.
    pub fn valid(&self) -> bool {
        self.v == CALL_VERSION && self.seq >= 1 && self.msg.valid()
    }
}

/// What a step says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum CallStep {
    /// The caller's offer (`seq` 1 of the caller): rings the callee.
    Offer(CallOffer),
    /// The callee picked up: its SDP answer.
    Answer(CallAnswer),
    /// More ICE candidates (trickle ICE, RFC 8838), from either side.
    Ice(CallIce),
    /// The callee's device is ringing (sent only to a contact at level 3 or above: it shows presence, SPEC §4).
    Ringing,
    /// A new offer or answer within the call: an ICE restart after a network change, video turned on or off.
    Renegotiate(CallRenegotiate),
    /// The call ends, or never starts.
    Hangup(CallHangup),
    /// Recording the call with everyone's consent (PROTOCOL §26.8, `record/0`): sent only to a node that announced
    /// it, which an older node would refuse as an unknown step.
    Record(RecordStep),
}

impl CallStep {
    /// The fields fit the format.
    pub fn valid(&self) -> bool {
        match self {
            CallStep::Offer(o) => valid_sdp(&o.sdp) && valid_tickets(&o.relays),
            CallStep::Answer(a) => valid_sdp(&a.sdp) && valid_tickets(&a.relays),
            CallStep::Ice(i) => i.valid(),
            CallStep::Ringing => true,
            CallStep::Renegotiate(r) => valid_sdp(&r.sdp),
            CallStep::Hangup(_) => true,
            CallStep::Record(r) => r.valid(),
        }
    }
}

/// The kind of call the caller starts. Video can be turned on later in an audio call ([`CallStep::Renegotiate`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallMedia {
    /// Voice only.
    Audio,
    /// Voice and video.
    Video,
}

/// The caller's offer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallOffer {
    /// Voice or video.
    pub media: CallMedia,
    /// The SDP offer (RFC 8866, JSEP RFC 8829), with the DTLS fingerprint ([`valid_sdp`]).
    pub sdp: String,
    /// Credentials for the caller's relays that the callee may use for this call; may be empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relays: Vec<RelayTicket>,
}

/// The callee's answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallAnswer {
    /// The SDP answer, with the DTLS fingerprint.
    pub sdp: String,
    /// Credentials for the callee's relays that the caller may use for this call; may be empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relays: Vec<RelayTicket>,
}

/// Trickled ICE candidates.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallIce {
    /// The candidates, at most [`MAX_CANDIDATES`]; may be empty with `end`.
    pub candidates: Vec<CallCandidate>,
    /// The sender has no more candidates for this ICE generation (end-of-candidates).
    #[serde(default, skip_serializing_if = "is_false")]
    pub end: bool,
}

impl CallIce {
    /// The fields fit the format.
    pub fn valid(&self) -> bool {
        self.candidates.len() <= MAX_CANDIDATES && self.candidates.iter().all(CallCandidate::valid)
    }
}

/// One ICE candidate as the WebRTC API hands it over (`RTCIceCandidateInit`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallCandidate {
    /// The candidate attribute without `a=`: `candidate:<foundation> <component> <transport> <priority> <address>
    /// <port> typ <type> …` (RFC 8839 §5.1).
    pub candidate: String,
    /// The media id it belongs to (`sdpMid`).
    pub mid: String,
    /// The media line index (`sdpMLineIndex`), when the sender has it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<u16>,
}

impl CallCandidate {
    /// The fields fit the format: a parsable candidate attribute and a short printable mid.
    pub fn valid(&self) -> bool {
        self.candidate.len() <= MAX_CANDIDATE
            && candidate_type(&self.candidate).is_some()
            && !self.mid.is_empty()
            && self.mid.len() <= MAX_MID
            && self.mid.bytes().all(|b| b.is_ascii_graphic())
    }

    /// The candidate's type (`host`, `srflx`, `prflx`, `relay`).
    pub fn kind(&self) -> Option<&str> {
        candidate_type(&self.candidate)
    }
}

/// Which description a [`CallRenegotiate`] carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SdpKind {
    /// A new offer.
    Offer,
    /// The answer to it.
    Answer,
}

/// A new offer or answer within a running call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallRenegotiate {
    /// Offer or answer.
    pub kind: SdpKind,
    /// The SDP, with the DTLS fingerprint.
    pub sdp: String,
}

/// Why a call ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HangupReason {
    /// One side hung up after the call was answered.
    Ended,
    /// The callee declined.
    Declined,
    /// The callee is in another call.
    Busy,
    /// Nobody answered within [`RING_SECS`].
    NoAnswer,
    /// The caller gave up before an answer.
    Canceled,
    /// The media could not be connected, or the connection was lost and did not come back.
    Failed,
}

/// The end of a call.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallHangup {
    /// Why.
    pub reason: HangupReason,
}

/// Credentials for one relay, minted for one call ([`TICKET_TTL_SECS`]).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RelayTicket {
    /// TURN URLs (RFC 7065): `turn:<host>:<port>?transport=udp`, `turns:<host>:443?transport=tcp`.
    pub urls: Vec<String>,
    /// TURN REST username: `<expiry unix s>:<random label>`.
    pub username: String,
    /// TURN REST password: `base64(HMAC-SHA1(secret, username))`.
    pub credential: String,
    /// When the credential stops working, Unix seconds (the number in `username`).
    pub expires: u64,
}

impl std::fmt::Debug for RelayTicket {
    // The credential never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "RelayTicket({:?}, expires {}, credential: ..)",
            self.urls, self.expires
        )
    }
}

impl RelayTicket {
    /// The fields fit the format, and the expiry is the one in the username.
    pub fn valid(&self) -> bool {
        valid_urls(&self.urls)
            && valid_credential(&self.username)
            && valid_credential(&self.credential)
            && self
                .username
                .split_once(':')
                .and_then(|(exp, _)| exp.parse::<u64>().ok())
                == Some(self.expires)
    }
}

/// Who a grant lets the recipient call through the sender's relays.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GrantScope {
    /// Only calls on this link (with the grant's sender).
    Link,
    /// Any call of the recipient (a family member calling another family member).
    Any,
}

/// The right to mint credentials for the sender's relays: the relay's names and the secret its TURN server checks.
/// The newest `rev` per `id` counts; a domain swap is a new `rev` with new URLs and the same secret.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RelayGrant {
    /// The grant's id, `[a-z0-9-]{1,32}`, chosen by the sender.
    pub id: String,
    /// Revision: a higher one replaces a lower one.
    pub rev: u64,
    /// TURN URLs, in the order to try (all are given to ICE at once; an unreachable name simply yields no candidates).
    pub urls: Vec<String>,
    /// The relay's TURN REST secret, lowercase hex ([`SECRET_LEN`]).
    pub secret: String,
    /// Which calls it may be used for.
    pub scope: GrantScope,
    /// When the grant stops being usable, Unix seconds; absent: until revoked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<u64>,
}

impl std::fmt::Debug for RelayGrant {
    // The secret never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "RelayGrant({} rev {}, {:?}, {:?}, secret: ..)",
            self.id, self.rev, self.urls, self.scope
        )
    }
}

impl RelayGrant {
    /// The fields fit the format.
    pub fn valid(&self) -> bool {
        valid_grant_id(&self.id)
            && !self.urls.is_empty()
            && valid_urls(&self.urls)
            && SECRET_LEN.contains(&self.secret.len())
            && self
                .secret
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }
}

/// How a call ended, as the history records it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallOutcome {
    /// Answered; `secs` is how long it lasted.
    Answered,
    /// Not answered within [`RING_SECS`], or the callee's device was unreachable.
    Missed,
    /// The callee declined.
    Declined,
    /// The callee was in another call.
    Busy,
    /// The caller gave up before an answer.
    Canceled,
    /// Answered, but the media never connected.
    Failed,
}

/// The record of one call in the link's history (`control` body `{"call_log": …}`, PROTOCOL §26.6), written by the
/// caller's side when the call is over, so both feeds show "Missed call" or "Video call, 12 min" in place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallLogBody {
    /// The call's id (the one in its signals).
    #[serde(with = "serde_bytes")]
    pub call: [u8; 16],
    /// Voice or video, as offered.
    pub media: CallMedia,
    /// How it ended.
    pub outcome: CallOutcome,
    /// Seconds from the answer to the end; 0 unless answered.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub secs: u32,
}

impl CallLogBody {
    /// The longest call the record accepts: a day.
    pub const MAX_SECS: u32 = 24 * 3600;

    /// The fields fit the format: a duration only with `answered`.
    pub fn valid(&self) -> bool {
        self.secs <= Self::MAX_SECS && (self.secs == 0 || self.outcome == CallOutcome::Answered)
    }
}

fn is_false(b: &bool) -> bool {
    !*b
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

/// A relay grant id: `[a-z0-9-]{1,32}`.
pub fn valid_grant_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_GRANT_ID
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn valid_credential(s: &str) -> bool {
    !s.is_empty() && s.len() <= MAX_CREDENTIAL && s.bytes().all(|b| b.is_ascii_graphic())
}

fn valid_tickets(t: &[RelayTicket]) -> bool {
    t.len() <= MAX_TICKETS && t.iter().all(RelayTicket::valid)
}

fn valid_urls(urls: &[String]) -> bool {
    urls.len() <= MAX_URLS && urls.iter().all(|u| valid_turn_url(u))
}

/// A TURN URL (RFC 7065): `turn:` or `turns:`, a host name or address, an optional port and an optional
/// `?transport=udp|tcp`; printable ASCII without spaces. `turns:` over UDP (DTLS) is not used by our relays.
pub fn valid_turn_url(url: &str) -> bool {
    if url.len() > MAX_URL || !url.bytes().all(|b| b.is_ascii_graphic()) {
        return false;
    }
    let (secure, rest) = if let Some(r) = url.strip_prefix("turns:") {
        (true, r)
    } else if let Some(r) = url.strip_prefix("turn:") {
        (false, r)
    } else {
        return false;
    };
    let (hostport, query) = match rest.split_once('?') {
        Some((h, q)) => (h, Some(q)),
        None => (rest, None),
    };
    let transport_ok = match query {
        None => true,
        Some("transport=tcp") => true,
        Some("transport=udp") => !secure,
        Some(_) => false,
    };
    let host = match hostport.rsplit_once(':') {
        // An IPv6 address is in brackets; a colon inside them is not the port separator.
        Some((h, port)) if !port.contains(']') => {
            if port.parse::<u16>().map_or(true, |p| p == 0) {
                return false;
            }
            h
        }
        _ => hostport,
    };
    let host_ok = if let Some(v6) = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
        v6.parse::<std::net::Ipv6Addr>().is_ok()
    } else {
        !host.is_empty()
            && host.len() <= 253
            && host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    };
    transport_ok && host_ok
}

/// An SDP the daemon passes on: at most [`MAX_SDP`] bytes, a session (`v=0` first), and DTLS-SRTP with a SHA-256 or
/// stronger certificate fingerprint and no plain RTP profile, so the media can only be end to end encrypted with the
/// certificate this SDP names.
pub fn valid_sdp(sdp: &str) -> bool {
    if sdp.is_empty() || sdp.len() > MAX_SDP || !sdp.starts_with("v=0") {
        return false;
    }
    let mut fingerprint = false;
    for line in sdp.lines() {
        let line = line.trim_end_matches('\r');
        if let Some(fp) = line.strip_prefix("a=fingerprint:") {
            let alg = fp.split(' ').next().unwrap_or("").to_ascii_lowercase();
            if !matches!(alg.as_str(), "sha-256" | "sha-384" | "sha-512") {
                return false;
            }
            fingerprint = true;
        }
        if let Some(m) = line.strip_prefix("m=") {
            // m=<media> <port> <proto> <fmt>…: only the DTLS profiles (RFC 5764, RFC 8841 for data channels)
            let proto = m.split(' ').nth(2).unwrap_or("");
            if !matches!(
                proto,
                "UDP/TLS/RTP/SAVPF" | "UDP/DTLS/SCTP" | "TCP/DTLS/SCTP" | "TCP/TLS/RTP/SAVPF"
            ) {
                return false;
            }
        }
    }
    fingerprint
}

/// The DTLS certificate fingerprint an SDP names (its first `a=fingerprint:` line), normalized so both sides read the
/// same text: the hash function in lower case, the hex digits in upper case, `"sha-256 AB:CD:…"`. `None` without one.
/// The input of a call's emoji check (PROTOCOL §26.10).
pub fn sdp_fingerprint(sdp: &str) -> Option<String> {
    let fp = sdp
        .lines()
        .find_map(|l| l.trim_end_matches('\r').strip_prefix("a=fingerprint:"))?;
    let mut parts = fp.split_whitespace();
    let alg = parts.next()?.to_ascii_lowercase();
    let hex = parts.next()?.to_ascii_uppercase();
    Some(format!("{alg} {hex}"))
}

/// The type of an ICE candidate attribute (with or without `a=`): `host`, `srflx`, `prflx` or `relay`; `None` if it
/// does not parse as RFC 8839 §5.1 `candidate:<foundation> <component> <transport> <priority> <address> <port> typ
/// <type>`.
pub fn candidate_type(attr: &str) -> Option<&str> {
    let attr = attr.strip_prefix("a=").unwrap_or(attr);
    let rest = attr.strip_prefix("candidate:")?;
    let f: Vec<&str> = rest.split(' ').collect();
    if f.len() < 8 || f[6] != "typ" {
        return None;
    }
    f[1].parse::<u8>().ok()?;
    f[3].parse::<u32>().ok()?;
    f[5].parse::<u16>().ok()?;
    match f[7] {
        t @ ("host" | "srflx" | "prflx" | "relay") => Some(t),
        _ => None,
    }
}

/// The SDP with every candidate line that is not `typ relay` removed (and `a=end-of-candidates` kept). The daemon
/// applies this to everything a side sends on a link it keeps at "relay only" (levels 1–2, SPEC §4): a host or
/// server-reflexive candidate would give the contact the device's addresses.
pub fn relay_only_sdp(sdp: &str) -> String {
    let crlf = sdp.contains("\r\n");
    let mut out = String::with_capacity(sdp.len());
    for line in sdp.lines() {
        let l = line.trim_end_matches('\r');
        if l.starts_with("a=candidate:") && candidate_type(l) != Some("relay") {
            continue;
        }
        out.push_str(l);
        out.push_str(if crlf { "\r\n" } else { "\n" });
    }
    out
}

#[cfg(test)]
mod tests;

// SPDX-License-Identifier: Apache-2.0
//! The username directory (`docs/proposals/CONTACTS.md` §7, D-171; experimental): names, the signed record of an
//! address invite, the requests of the directory API (`/dir/v1/`) and the bytes that are signed.
//!
//! A record maps a name to the address invite of CONTACTS §4.1: its long-lived endpoint key `ek_U` and secret `s_U`,
//! and the relay it listens on. The record is signed by `ek_U` itself, so a record cannot point at an endpoint its
//! author does not hold, and only that key changes or deletes it. The directory is not trusted for the key: a client
//! checks the signature and the name of what it gets, and a key from the directory starts `unverified` (CONTACTS §3).
//!
//! This module holds only the formats, their checks and the labels; the signatures are made and verified by the AGPL
//! code (the daemon, `antenna-server`) with `ed25519-dalek` (`verify_strict`).
//!
//! Every record and request is **canonical CBOR**: a map with text keys in the order of the CDDL below, definite
//! lengths, the shortest integer encoding. A decoder here accepts a value only when encoding it again gives the same
//! bytes, so one record has exactly one encoding and what was signed is what is stored and served.

use serde::{Deserialize, Serialize};

use crate::{CodecError, from_cbor, to_cbor};

/// The path prefix of the directory API, after the server's base URL (`https://host[:port]/`).
pub const DIR_API: &str = "/dir/v1/";
/// The path prefix of the name routes: `GET`, `PUT`, `DELETE` `/dir/v1/name/<name>`.
pub const NAME_PATH: &str = "/dir/v1/name/";
/// The path of the directory's `info` (the proof-of-work challenge and the limits).
pub const INFO_PATH: &str = "/dir/v1/info";
/// The path of the agent catalog (JSON, [`crate::catalog::Catalog`]; `docs/DIRECTORY.md` §10, experimental).
pub const CATALOG_PATH: &str = "/dir/v1/catalog";

/// The record version.
pub const RECORD_VERSION: u64 = 1;
/// The shortest name in characters (CONTACTS §7.1).
pub const NAME_MIN: usize = 5;
/// The longest name in characters (CONTACTS §7.1).
pub const NAME_MAX: usize = 32;
/// The longest relay URL in bytes.
pub const MAX_RELAY: usize = 512;
/// The largest CBOR of a [`DirRecord`]: a 32-character name and a 512-byte relay URL encode to 678 bytes.
pub const MAX_RECORD: usize = 768;
/// The largest CBOR of a [`SignedRecord`] (a [`MAX_RECORD`] record, its signature and the keys).
pub const MAX_SIGNED: usize = 896;
/// The largest body of a `PUT` ([`PutRequest`]).
pub const MAX_PUT_BODY: usize = 1024;
/// The largest body of a `DELETE` ([`DeleteRequest`]).
pub const MAX_DELETE_BODY: usize = 128;
/// The size of every lookup answer, a hit ([`LookupHit`]) and a miss ([`LookupMiss`]) alike: the body is padded to
/// exactly this many bytes, so its length does not say whether the name exists.
pub const LOOKUP_BODY: usize = 1024;

/// How long a removed or replaced name stays held for the key that had it, in seconds (CONTACTS §7.1: 14 days).
pub const HOLD_S: u64 = 14 * 24 * 3600;
/// A `PUT` is accepted only while its record's `created` is at most this old (one day): `created` is when this
/// version of the record was signed, so an old record cannot be replayed once the directory has forgotten its key.
pub const PUT_MAX_AGE_S: u64 = 24 * 3600;
/// How far in the future a record's `created` may be (clock skew), in seconds.
pub const MAX_CLOCK_SKEW_S: u64 = 600;

/// Lookups per client per minute without a proof of work (CONTACTS §7.3). A client is one IPv4 address, and mobile
/// carriers put many people behind one address, so beyond the free lookups a lookup carries a light proof of work
/// ([`LookupPow`]) rather than being refused.
pub const LOOKUPS_FREE_PER_MINUTE: u32 = 20;
/// Lookups per client per hour without a proof of work (CONTACTS §7.3).
pub const LOOKUPS_FREE_PER_HOUR: u32 = 120;
/// Lookups per client per hour of any kind, with a proof or without: beyond it the directory refuses
/// (`rate_limited`), so a proof of work buys more lookups but never an enumeration.
pub const LOOKUPS_MAX_PER_HOUR: u32 = 600;
/// The difficulty of a lookup's proof of work in leading zero bits: a quarter of a new name's
/// ([`DirInfo::pow`]`.bits`, at least 18), about 2^16 SHA-256, well under a second on a phone.
pub const LOOKUP_POW_BITS: u32 = 16;
/// The request header that carries a lookup's proof of work: base64url without padding of the CBOR of a
/// [`LookupPow`]. A header, because a `GET` has no body; it holds nothing secret (the name is in the path).
pub const LOOKUP_POW_HEADER: &str = "antenna-pow";
/// The bytes of a lookup's salt.
pub const LOOKUP_SALT: usize = 16;
/// Names created per client per day (CONTACTS §7.3).
pub const CREATES_PER_DAY: u32 = 3;

/// Domain separation labels (the `x/…` family, D-57).
pub mod label {
    /// The signature over a record: `"x/dir/v1/record" ‖ record`.
    pub const RECORD: &[u8] = b"x/dir/v1/record";
    /// The signature over a deletion: `"x/dir/v1/delete" ‖ name ‖ u64be(seq)`.
    pub const DELETE: &[u8] = b"x/dir/v1/delete";
    /// The proof of work on creating a name (MAILBOX §5.2 with this label in place of `x/mbx/v1/pow`).
    pub const POW: &[u8] = b"x/dir/v1/pow";
    /// The proof of work on a lookup past the free ones: the same scheme and challenge, its own label, so a light
    /// lookup proof never counts as a name's.
    pub const LOOKUP_POW: &[u8] = b"x/dir/v1/lookup-pow";
}

/// The built-in Support contact (D-180): a reserved name nobody can publish, so a contact that carries it was added
/// through the address pinned in the build (`contact_add` with this name never asks the directory).
pub const SUPPORT_NAME: &str = "antenna_support";

/// The level this node keeps the Support contact at, whatever the request asked (D-180): relay only, no presence, so
/// the person's address stays hidden from us; text and files go both ways.
pub const SUPPORT_TRUST: u8 = 2;

/// Whether `input` (with or without `@`, in any ASCII case) names the built-in Support contact.
pub fn is_support_name(input: &str) -> bool {
    input
        .trim()
        .strip_prefix('@')
        .unwrap_or(input.trim())
        .eq_ignore_ascii_case(SUPPORT_NAME)
}

/// Names nobody may take (exact match after [`normalize_name`]); in addition, every name that contains `antenna` is
/// reserved, so the product's name cannot be worn by an impersonator (`antenna_support`, `theantennateam`). Names
/// shorter than [`NAME_MIN`] are listed too, so the list stays right if the minimum ever changes.
pub const RESERVED: &[&str] = &[
    "abuse",
    "account",
    "accounts",
    "admin",
    "administrator",
    "admins",
    "agent",
    "agents",
    "anonymous",
    "antenna",
    "api",
    "billing",
    "bot",
    "bots",
    "ceo",
    "contact",
    "contacts",
    "customer_service",
    "customer_support",
    "daemon",
    "developer",
    "developers",
    "directory",
    "everyone",
    "founder",
    "help",
    "helpdesk",
    "hostmaster",
    "info",
    "legal",
    "mailer_daemon",
    "mailbox",
    "moderator",
    "moderators",
    "news",
    "no_reply",
    "nobody",
    "noreply",
    "notifications",
    "null",
    "official",
    "operator",
    "owner",
    "payment",
    "payments",
    "postmaster",
    "privacy",
    "relay",
    "report",
    "reports",
    "root",
    "safety",
    "security",
    "server",
    "service",
    "settings",
    "staff",
    "status",
    "support",
    "sysadmin",
    "system",
    "team",
    "terms",
    "trust",
    "undefined",
    "unknown",
    "update",
    "updates",
    "username",
    "verification",
    "verified",
    "verify",
    "webmaster",
];

/// Why a name is not acceptable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NameError {
    /// Shorter than [`NAME_MIN`] characters.
    TooShort,
    /// Longer than [`NAME_MAX`] characters.
    TooLong,
    /// A character outside `[a-z0-9_]` (after lower-casing ASCII letters).
    BadCharacter,
    /// Does not start with a letter.
    BadStart,
    /// Ends with `_`.
    BadEnd,
    /// Contains `__`.
    DoubleUnderscore,
    /// On the reserved list, or contains `antenna`.
    Reserved,
}

impl std::fmt::Display for NameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::TooShort => "a name has at least 5 characters",
            Self::TooLong => "a name has at most 32 characters",
            Self::BadCharacter => "a name has only letters a-z, digits and _",
            Self::BadStart => "a name starts with a letter",
            Self::BadEnd => "a name does not end with _",
            Self::DoubleUnderscore => "a name has no __",
            Self::Reserved => "this name is reserved",
        })
    }
}

impl std::error::Error for NameError {}

/// The canonical form of a name (CONTACTS §7.1): one leading `@` removed, ASCII letters lower-cased, then 5…32
/// characters of `[a-z0-9_]`, starting with a letter, no `__`, not ending in `_`, and not reserved.
///
/// Only ASCII is lower-cased: Unicode case mapping would turn look-alikes into a real name (the Kelvin sign `K`,
/// U+212A, lower-cases to the ASCII `k`), so any non-ASCII character is [`NameError::BadCharacter`].
pub fn normalize_name(input: &str) -> Result<String, NameError> {
    let name = input.strip_prefix('@').unwrap_or(input);
    if !name.is_ascii() {
        return Err(NameError::BadCharacter);
    }
    let name = name.to_ascii_lowercase();
    if name.len() < NAME_MIN {
        return Err(NameError::TooShort);
    }
    if name.len() > NAME_MAX {
        return Err(NameError::TooLong);
    }
    if !name
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    {
        return Err(NameError::BadCharacter);
    }
    if !name.as_bytes()[0].is_ascii_lowercase() {
        return Err(NameError::BadStart);
    }
    if name.ends_with('_') {
        return Err(NameError::BadEnd);
    }
    if name.contains("__") {
        return Err(NameError::DoubleUnderscore);
    }
    if RESERVED.contains(&name.as_str()) || name.contains("antenna") {
        return Err(NameError::Reserved);
    }
    Ok(name)
}

/// A relay URL fits a record: ASCII without control characters or spaces, at most [`MAX_RELAY`] bytes, `https://`
/// or `http://` (a local test relay), a non-empty authority without user information, no fragment.
pub fn valid_relay(url: &str) -> bool {
    if !url.is_ascii() || url.len() > MAX_RELAY {
        return false;
    }
    if url.bytes().any(|b| b.is_ascii_control() || b == b' ') || url.contains('#') {
        return false;
    }
    let Some(rest) = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
    else {
        return false;
    };
    let authority = rest.split(['/', '?']).next().unwrap_or_default();
    !authority.is_empty() && !authority.contains('@')
}

/// `dir-record` (CONTACTS §7.2): a name and the address invite it points to.
///
/// `Debug` shows neither the name nor the keys (D-160: a server never logs them).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirRecord {
    /// [`RECORD_VERSION`].
    pub v: u64,
    /// The name in its canonical form ([`normalize_name`]).
    pub name: String,
    /// `ek_U`: the public Ed25519 key of the address invite's endpoint, which signs the record.
    #[serde(with = "serde_bytes")]
    pub endpoint: [u8; 32],
    /// `s_U`: the address invite's secret (public by design: a name is an address).
    #[serde(with = "serde_bytes")]
    pub secret: [u8; 32],
    /// The relay URL of the endpoint ([`valid_relay`]).
    pub relay: String,
    /// Increases with every change of this key's record, across names and deletions.
    pub seq: u64,
    /// Unix seconds when this version was signed.
    pub created: u64,
}

impl std::fmt::Debug for DirRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DirRecord")
            .field("v", &self.v)
            .field("seq", &self.seq)
            .field("created", &self.created)
            .finish_non_exhaustive()
    }
}

/// Why a record or request was refused by the format checks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DirError {
    /// Not one well-formed CBOR value of the type: unknown or missing fields, wrong sizes, trailing bytes.
    Codec(String),
    /// Well-formed CBOR, but not the canonical encoding of the value.
    NotCanonical,
    /// Larger than the format allows.
    TooLarge,
    /// The version is not [`RECORD_VERSION`].
    Version,
    /// The name is not in canonical form or not acceptable.
    Name(NameError),
    /// The relay URL does not pass [`valid_relay`].
    Relay,
}

impl std::fmt::Display for DirError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Codec(e) => write!(f, "cbor: {e}"),
            Self::NotCanonical => f.write_str("cbor: not the canonical encoding"),
            Self::TooLarge => f.write_str("too large"),
            Self::Version => f.write_str("unsupported record version"),
            Self::Name(e) => write!(f, "name: {e}"),
            Self::Relay => f.write_str("relay: not an http(s) URL of at most 512 bytes"),
        }
    }
}

impl std::error::Error for DirError {}

impl From<CodecError> for DirError {
    fn from(e: CodecError) -> Self {
        Self::Codec(e.0)
    }
}

/// Decodes exactly one value and accepts it only when it re-encodes to the same bytes.
pub(crate) fn decode_canonical<T: Serialize + serde::de::DeserializeOwned>(
    bytes: &[u8],
    max: usize,
) -> Result<T, DirError> {
    if bytes.len() > max {
        return Err(DirError::TooLarge);
    }
    let value: T = from_cbor(bytes)?;
    if to_cbor(&value)? != bytes {
        return Err(DirError::NotCanonical);
    }
    Ok(value)
}

impl DirRecord {
    /// The canonical CBOR of the record: the bytes that are signed and sent as [`SignedRecord::record`].
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_RECORD {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes a record strictly (canonical CBOR of at most [`MAX_RECORD`] bytes) and checks it ([`Self::check`]).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        let r: Self = decode_canonical(bytes, MAX_RECORD)?;
        r.check()?;
        Ok(r)
    }

    /// The version, the name already in canonical form, the relay URL. Time and `seq` are the directory's and the
    /// client's to judge.
    pub fn check(&self) -> Result<(), DirError> {
        if self.v != RECORD_VERSION {
            return Err(DirError::Version);
        }
        let name = normalize_name(&self.name).map_err(DirError::Name)?;
        if name != self.name {
            return Err(DirError::Name(NameError::BadCharacter));
        }
        if !valid_relay(&self.relay) {
            return Err(DirError::Relay);
        }
        Ok(())
    }
}

/// `signed-record = { "record": bstr, "sig": bstr .size 64 }` (CONTACTS §7.2): the CBOR of a [`DirRecord`] and the
/// Ed25519 signature of its `endpoint` key over [`record_signing_bytes`] of exactly those bytes.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedRecord {
    /// The canonical CBOR of a [`DirRecord`], as signed.
    #[serde(with = "serde_bytes")]
    pub record: Vec<u8>,
    /// The signature.
    #[serde(with = "serde_bytes")]
    pub sig: [u8; 64],
}

impl std::fmt::Debug for SignedRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SignedRecord")
            .field("record_len", &self.record.len())
            .finish_non_exhaustive()
    }
}

impl SignedRecord {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_SIGNED {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly (canonical CBOR of at most [`MAX_SIGNED`] bytes). The record inside is not decoded here:
    /// [`Self::record`] does that; the signature is the caller's to verify.
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        decode_canonical(bytes, MAX_SIGNED)
    }

    /// The record inside, decoded and checked ([`DirRecord::decode`]).
    pub fn record(&self) -> Result<DirRecord, DirError> {
        DirRecord::decode(&self.record)
    }

    /// The bytes the signature covers.
    pub fn signing_bytes(&self) -> Vec<u8> {
        record_signing_bytes(&self.record)
    }
}

/// `"x/dir/v1/record" ‖ record_cbor`: what the endpoint key signs for a record.
pub fn record_signing_bytes(record_cbor: &[u8]) -> Vec<u8> {
    let mut m = Vec::with_capacity(label::RECORD.len() + record_cbor.len());
    m.extend_from_slice(label::RECORD);
    m.extend_from_slice(record_cbor);
    m
}

/// `"x/dir/v1/delete" ‖ name ‖ u64be(seq)`: what the endpoint key signs to delete its name. The name is the canonical
/// one; `seq` is fixed-width at the end, so the boundary between the two is unambiguous.
pub fn delete_signing_bytes(name: &str, seq: u64) -> Vec<u8> {
    let mut m = Vec::with_capacity(label::DELETE.len() + name.len() + 8);
    m.extend_from_slice(label::DELETE);
    m.extend_from_slice(name.as_bytes());
    m.extend_from_slice(&seq.to_be_bytes());
    m
}

/// The proof of work on creating a name: `{ "challenge": bstr .size 32, "nonce": uint }` (MAILBOX §5.2), with
/// `digest = H("x/dir/v1/pow" ‖ challenge ‖ H(req) ‖ u64be(nonce))` over the transmitted bytes of
/// [`PutRequest::req`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pow {
    /// The challenge from `info` ([`DirInfo::pow`]).
    #[serde(with = "serde_bytes")]
    pub challenge: [u8; 32],
    /// The nonce that makes the digest start with enough zero bits.
    pub nonce: u64,
}

/// `PUT /dir/v1/name/<name>`: `dir-put = { "req": bstr, ? "pow": pow }`, where `req` is the CBOR of a
/// [`SignedRecord`]. Creating a name (it has no record now) needs the proof of work; updating one does not.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutRequest {
    /// The CBOR of a [`SignedRecord`], exactly as sent: what the proof of work covers.
    #[serde(with = "serde_bytes")]
    pub req: Vec<u8>,
    /// The proof of work, for a creation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pow: Option<Pow>,
}

impl std::fmt::Debug for PutRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PutRequest")
            .field("req_len", &self.req.len())
            .field("pow", &self.pow.is_some())
            .finish()
    }
}

impl PutRequest {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_PUT_BODY {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly (canonical CBOR of at most [`MAX_PUT_BODY`] bytes).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        decode_canonical(bytes, MAX_PUT_BODY)
    }

    /// The signed record inside ([`SignedRecord::decode`]).
    pub fn signed(&self) -> Result<SignedRecord, DirError> {
        SignedRecord::decode(&self.req)
    }
}

/// `DELETE /dir/v1/name/<name>`: `{ "seq": uint, "sig": bstr .size 64 }`, the signature of the stored record's key
/// over [`delete_signing_bytes`]; `seq` is higher than the stored record's.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeleteRequest {
    /// Higher than the `seq` of the record it deletes.
    pub seq: u64,
    /// The signature.
    #[serde(with = "serde_bytes")]
    pub sig: [u8; 64],
}

impl std::fmt::Debug for DeleteRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DeleteRequest")
            .field("seq", &self.seq)
            .finish_non_exhaustive()
    }
}

impl DeleteRequest {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        Ok(to_cbor(self)?)
    }

    /// Decodes strictly (canonical CBOR of at most [`MAX_DELETE_BODY`] bytes).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        decode_canonical(bytes, MAX_DELETE_BODY)
    }
}

/// The proof of work of a lookup past the free ones, sent in the [`LOOKUP_POW_HEADER`] header:
/// `lookup-pow = { "challenge": bstr .size 32, "nonce": uint, "salt": bstr .size 16 }`, with
/// `digest = H("x/dir/v1/lookup-pow" ‖ challenge ‖ H(salt ‖ name) ‖ u64be(nonce))` at [`PowInfo::lookup_bits`] and
/// `name` the canonical name. The salt is the client's random choice, so two lookups of one name are two proofs; a
/// proof is spent once.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LookupPow {
    /// The challenge from `info` ([`DirInfo::pow`]).
    #[serde(with = "serde_bytes")]
    pub challenge: [u8; 32],
    /// The nonce that makes the digest start with enough zero bits.
    pub nonce: u64,
    /// The client's random salt.
    #[serde(with = "serde_bytes")]
    pub salt: [u8; LOOKUP_SALT],
}

impl LookupPow {
    /// The header value: base64url without padding of the canonical CBOR.
    pub fn to_header(&self) -> Result<String, DirError> {
        Ok(data_encoding::BASE64URL_NOPAD.encode(&to_cbor(self)?))
    }

    /// Parses a header value strictly (base64url without padding, canonical CBOR, at most 128 characters).
    pub fn from_header(value: &str) -> Result<Self, DirError> {
        if value.len() > 128 {
            return Err(DirError::TooLarge);
        }
        let bytes = data_encoding::BASE64URL_NOPAD
            .decode(value.as_bytes())
            .map_err(|e| DirError::Codec(format!("base64url: {e}")))?;
        decode_canonical(&bytes, 96)
    }
}

/// The request a lookup's proof covers: `salt ‖ name` (the canonical name).
pub fn lookup_pow_req(salt: &[u8; LOOKUP_SALT], name: &str) -> Vec<u8> {
    let mut m = Vec::with_capacity(LOOKUP_SALT + name.len());
    m.extend_from_slice(salt);
    m.extend_from_slice(name.as_bytes());
    m
}

/// `GET /dir/v1/info`: what a client needs before it creates a name.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirInfo {
    /// Directory protocol versions: `[1]`.
    pub v: Vec<u64>,
    /// The proof of work in effect.
    pub pow: PowInfo,
    /// The limits in effect.
    pub limits: DirLimits,
}

/// The proof-of-work part of [`DirInfo`] (as the mailbox's `info`, MAILBOX §4.6).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PowInfo {
    /// Leading zero bits the digest of a new name's proof needs.
    pub bits: u32,
    /// Leading zero bits the digest of a lookup's proof needs ([`LookupPow`]).
    pub lookup_bits: u32,
    /// The current challenge.
    #[serde(with = "serde_bytes")]
    pub challenge: [u8; 32],
    /// Seconds the challenge is still accepted.
    pub valid_s: u64,
}

/// The limits part of [`DirInfo`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirLimits {
    /// Lookups per client per minute without a proof of work.
    pub lookups_free_minute: u32,
    /// Lookups per client per hour without a proof of work.
    pub lookups_free_hour: u32,
    /// Lookups per client per hour of any kind; beyond it the directory refuses.
    pub lookups_max_hour: u32,
    /// Names created per client per day.
    pub creates_day: u32,
    /// How long a removed name is held for its key, in days.
    pub hold_days: u64,
}

/// A lookup that found the name (HTTP 200): `{ "signed": signed-record, "pad": bstr }`, [`LOOKUP_BODY`] bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LookupHit {
    /// The record as its key signed it.
    pub signed: SignedRecord,
    /// Zeros that bring the body to [`LOOKUP_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

/// A lookup that found nothing (HTTP 404): `{ "error": "unknown", "pad": bstr }`, [`LOOKUP_BODY`] bytes, the same
/// size as a [`LookupHit`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LookupMiss {
    /// `"unknown"`.
    pub error: String,
    /// Zeros that bring the body to [`LOOKUP_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

/// The CBOR head of a byte string of `n` bytes is 1, 2, 3, 5 or 9 bytes long.
fn bstr_head(n: usize) -> usize {
    match n {
        0..=23 => 1,
        24..=0xff => 2,
        0x100..=0xffff => 3,
        0x1_0000..=0xffff_ffff => 5,
        _ => 9,
    }
}

/// Encodes a value with its `pad` set to as many zeros as bring the whole to exactly `target` bytes. `encode(n)` is
/// the value with `n` zero bytes of padding.
pub fn pad_body<F>(target: usize, encode: F) -> Result<Vec<u8>, DirError>
where
    F: Fn(usize) -> Result<Vec<u8>, DirError>,
{
    let bare = encode(0)?.len();
    // With no padding the pad is a 1-byte head; each step up adds the bytes and possibly a longer head.
    let room = target.checked_sub(bare).ok_or(DirError::TooLarge)?;
    let mut n = room;
    while n > 0 && bstr_head(n) - 1 + n > room {
        n -= 1;
    }
    let out = encode(n)?;
    if out.len() != target {
        // Only reachable when the head grows by more than the room left (a target just above a head boundary).
        return Err(DirError::TooLarge);
    }
    Ok(out)
}

impl LookupHit {
    /// The body of a hit, padded to [`LOOKUP_BODY`] bytes.
    pub fn encode_padded(signed: &SignedRecord) -> Result<Vec<u8>, DirError> {
        pad_body(LOOKUP_BODY, |n| {
            Ok(to_cbor(&LookupHit {
                signed: signed.clone(),
                pad: vec![0; n],
            })?)
        })
    }

    /// Decodes a hit strictly ([`LOOKUP_BODY`] bytes, canonical, a zero pad).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        if bytes.len() != LOOKUP_BODY {
            return Err(DirError::Codec(format!("{} bytes", bytes.len())));
        }
        let h: Self = decode_canonical(bytes, LOOKUP_BODY)?;
        if h.pad.iter().any(|b| *b != 0) {
            return Err(DirError::NotCanonical);
        }
        Ok(h)
    }
}

impl LookupMiss {
    /// The `error` of a miss.
    pub const UNKNOWN: &'static str = "unknown";

    /// The body of a miss, padded to [`LOOKUP_BODY`] bytes.
    pub fn encode_padded() -> Result<Vec<u8>, DirError> {
        pad_body(LOOKUP_BODY, |n| {
            Ok(to_cbor(&LookupMiss {
                error: Self::UNKNOWN.to_string(),
                pad: vec![0; n],
            })?)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(b: &[u8]) -> String {
        data_encoding::HEXLOWER.encode(b)
    }

    fn record() -> DirRecord {
        DirRecord {
            v: 1,
            name: "alice_01".into(),
            endpoint: [0x11; 32],
            secret: [0x22; 32],
            relay: "https://relay.example.com./".into(),
            seq: 7,
            created: 1_800_000_000,
        }
    }

    #[test]
    fn names_are_normalized() {
        assert_eq!(normalize_name("@Alice_01").unwrap(), "alice_01");
        assert_eq!(normalize_name("bob99").unwrap(), "bob99");
        assert_eq!(normalize_name("a_b_c_d").unwrap(), "a_b_c_d");
        assert_eq!(normalize_name(&"x".repeat(32)).unwrap(), "x".repeat(32));
        // Only one `@` is stripped.
        assert_eq!(
            normalize_name("@@alice").unwrap_err(),
            NameError::BadCharacter
        );
    }

    #[test]
    fn bad_names_are_refused() {
        assert_eq!(normalize_name("abcd").unwrap_err(), NameError::TooShort);
        assert_eq!(normalize_name("@abcd").unwrap_err(), NameError::TooShort);
        assert_eq!(
            normalize_name(&"x".repeat(33)).unwrap_err(),
            NameError::TooLong
        );
        assert_eq!(normalize_name("1alice").unwrap_err(), NameError::BadStart);
        assert_eq!(normalize_name("_alice").unwrap_err(), NameError::BadStart);
        assert_eq!(normalize_name("alice_").unwrap_err(), NameError::BadEnd);
        assert_eq!(
            normalize_name("al__ice").unwrap_err(),
            NameError::DoubleUnderscore
        );
        // U+430 is the Cyrillic small a, a look-alike of the Latin one
        for bad in [
            "ali.ce",
            "ali-ce",
            "ali ce",
            "alic\u{e9}",
            "\u{430}lice",
            "alice\0",
        ] {
            assert_eq!(
                normalize_name(bad).unwrap_err(),
                NameError::BadCharacter,
                "{bad:?}"
            );
        }
        // The Kelvin sign lower-cases to ASCII `k` under Unicode rules; here it is refused.
        assert_eq!(
            normalize_name("\u{212A}elvin").unwrap_err(),
            NameError::BadCharacter
        );
    }

    #[test]
    fn reserved_names_are_refused() {
        for r in ["admin", "@Support", "SECURITY", "antenna", "noreply"] {
            assert_eq!(normalize_name(r).unwrap_err(), NameError::Reserved, "{r}");
        }
        for r in ["antenna_support", "theantennateam", "myantenna1"] {
            assert_eq!(normalize_name(r).unwrap_err(), NameError::Reserved, "{r}");
        }
        assert_eq!(normalize_name("administrators").unwrap(), "administrators");
        // Every entry of the list is itself in canonical form, so the exact match can hit it.
        for r in RESERVED {
            assert!(
                r.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'),
                "{r}"
            );
        }
    }

    #[test]
    fn relay_urls() {
        assert!(valid_relay("https://relay.example.com./"));
        assert!(valid_relay("http://127.0.0.1:3340"));
        assert!(valid_relay(&format!(
            "https://example.com/{}",
            "a".repeat(MAX_RELAY - 20)
        )));
        assert!(!valid_relay(&format!(
            "https://example.com/{}",
            "a".repeat(MAX_RELAY - 19)
        )));
        for bad in [
            "",
            "ftp://example.com/",
            "https://",
            "https:///x",
            "https://user@example.com/",
            "https://example.com/#x",
            "https://exa mple.com/",
            "https://example.com/\n",
            "https://exämple.com/",
        ] {
            assert!(!valid_relay(bad), "{bad:?}");
        }
    }

    /// The test vector of the record format: a fixed record, its CBOR and the bytes its key signs. An independent
    /// implementation must produce exactly these bytes.
    #[test]
    fn record_vector() {
        let r = record();
        let cbor = r.encode().unwrap();
        assert_eq!(
            hex(&cbor),
            "a7617601646e616d6568616c6963655f303168656e64706f696e7458201111111111111111111111111111111111111111\
             1111111111111111111111116673656372657458202222222222222222222222222222222222222222222222222222222222\
             2222226572656c6179781b68747470733a2f2f72656c61792e6578616d706c652e636f6d2e2f637365710767637265617465\
             641a6b49d200"
        );
        assert_eq!(DirRecord::decode(&cbor).unwrap(), r);
        let signing = record_signing_bytes(&cbor);
        assert!(signing.starts_with(b"x/dir/v1/record\xa7"));
        assert_eq!(&signing[label::RECORD.len()..], &cbor[..]);
        assert_eq!(
            hex(&delete_signing_bytes("alice_01", 8)),
            "782f6469722f76312f64656c657465616c6963655f30310000000000000008"
        );
    }

    #[test]
    fn the_largest_record_fits_every_limit() {
        let mut r = record();
        r.name = "x".repeat(NAME_MAX);
        r.relay = format!("https://example.com/{}", "a".repeat(MAX_RELAY - 20));
        r.seq = u64::MAX;
        r.created = u64::MAX;
        let cbor = r.encode().unwrap();
        assert_eq!(cbor.len(), 678);
        assert!(cbor.len() <= MAX_RECORD);
        let s = SignedRecord {
            record: cbor,
            sig: [0xff; 64],
        };
        let signed = s.encode().unwrap();
        assert!(signed.len() <= MAX_SIGNED);
        let put = PutRequest {
            req: signed,
            pow: Some(Pow {
                challenge: [0xff; 32],
                nonce: u64::MAX,
            }),
        };
        assert!(put.encode().unwrap().len() <= MAX_PUT_BODY);
        assert_eq!(LookupHit::encode_padded(&s).unwrap().len(), LOOKUP_BODY);
        let del = DeleteRequest {
            seq: u64::MAX,
            sig: [0xff; 64],
        };
        assert!(del.encode().unwrap().len() <= MAX_DELETE_BODY);
    }

    #[test]
    fn decoding_is_strict() {
        let cbor = record().encode().unwrap();
        // A trailing byte.
        let mut b = cbor.clone();
        b.push(0);
        assert!(matches!(DirRecord::decode(&b), Err(DirError::Codec(_))));
        // An unknown field.
        #[derive(Serialize)]
        struct Extra<'a> {
            #[serde(flatten)]
            r: &'a DirRecord,
            more: u8,
        }
        let b = to_cbor(&Extra {
            r: &record(),
            more: 1,
        })
        .unwrap();
        assert!(DirRecord::decode(&b).is_err());
        // A short key.
        #[derive(Serialize)]
        struct Short {
            v: u64,
            name: String,
            #[serde(with = "serde_bytes")]
            endpoint: Vec<u8>,
            #[serde(with = "serde_bytes")]
            secret: Vec<u8>,
            relay: String,
            seq: u64,
            created: u64,
        }
        let r = record();
        let b = to_cbor(&Short {
            v: 1,
            name: r.name.clone(),
            endpoint: vec![0x11; 31],
            secret: r.secret.to_vec(),
            relay: r.relay.clone(),
            seq: r.seq,
            created: r.created,
        })
        .unwrap();
        assert!(matches!(DirRecord::decode(&b), Err(DirError::Codec(_))));
        // A non-shortest integer: seq 7 written as a one-byte-follows uint (0x18 0x07) instead of 0x07.
        let i = cbor
            .windows(4)
            .position(|w| w == b"seq\x07")
            .expect("seq in the vector")
            + 3;
        let mut b = cbor[..i].to_vec();
        b.extend_from_slice(&[0x18, 0x07]);
        b.extend_from_slice(&cbor[i + 1..]);
        assert_eq!(DirRecord::decode(&b), Err(DirError::NotCanonical));
        // Too large before parsing.
        assert_eq!(
            DirRecord::decode(&vec![0u8; MAX_RECORD + 1]),
            Err(DirError::TooLarge)
        );
    }

    #[test]
    fn record_checks() {
        let mut r = record();
        r.v = 2;
        assert_eq!(r.check(), Err(DirError::Version));
        let mut r = record();
        r.name = "Alice_01".into();
        assert!(matches!(r.check(), Err(DirError::Name(_))));
        let mut r = record();
        r.name = "admin".into();
        assert_eq!(r.check(), Err(DirError::Name(NameError::Reserved)));
        let mut r = record();
        r.relay = "ftp://example.com/".into();
        assert_eq!(r.check(), Err(DirError::Relay));
        // `decode` runs the checks too.
        assert_eq!(
            DirRecord::decode(&to_cbor(&r).unwrap()),
            Err(DirError::Relay)
        );
    }

    #[test]
    fn signed_record_and_requests_round_trip() {
        let s = SignedRecord {
            record: record().encode().unwrap(),
            sig: [5; 64],
        };
        let b = s.encode().unwrap();
        assert_eq!(SignedRecord::decode(&b).unwrap(), s);
        assert_eq!(s.record().unwrap(), record());
        let mut t = b.clone();
        t.push(0);
        assert!(SignedRecord::decode(&t).is_err());

        let put = PutRequest {
            req: b.clone(),
            pow: None,
        };
        let pb = put.encode().unwrap();
        assert_eq!(PutRequest::decode(&pb).unwrap().signed().unwrap(), s);
        let put = PutRequest {
            req: b,
            pow: Some(Pow {
                challenge: [1; 32],
                nonce: 99,
            }),
        };
        assert_eq!(PutRequest::decode(&put.encode().unwrap()).unwrap(), put);

        let del = DeleteRequest {
            seq: 9,
            sig: [3; 64],
        };
        let db = del.encode().unwrap();
        assert_eq!(hex(&db[..8]), "a263736571096373");
        assert_eq!(DeleteRequest::decode(&db).unwrap(), del);
        // A 63-byte signature.
        #[derive(Serialize)]
        struct ShortSig {
            seq: u64,
            #[serde(with = "serde_bytes")]
            sig: Vec<u8>,
        }
        let b = to_cbor(&ShortSig {
            seq: 9,
            sig: vec![3; 63],
        })
        .unwrap();
        assert!(DeleteRequest::decode(&b).is_err());
    }

    #[test]
    fn a_lookup_proof_travels_in_a_header() {
        let p = LookupPow {
            challenge: [7; 32],
            nonce: u64::MAX,
            salt: [9; LOOKUP_SALT],
        };
        let h = p.to_header().unwrap();
        assert!(h.len() <= 128);
        assert!(
            h.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        );
        assert_eq!(LookupPow::from_header(&h).unwrap(), p);
        assert!(LookupPow::from_header(&format!("{h}A")).is_err());
        assert!(LookupPow::from_header("not base64!").is_err());
        let short = data_encoding::BASE64URL_NOPAD
            .encode(&to_cbor(&(serde_bytes::ByteBuf::from(vec![0u8; 31]),)).unwrap());
        assert!(LookupPow::from_header(&short).is_err());
        let r = lookup_pow_req(&[1; LOOKUP_SALT], "alice_01");
        assert_eq!(&r[..LOOKUP_SALT], &[1; LOOKUP_SALT]);
        assert_eq!(&r[LOOKUP_SALT..], b"alice_01");
    }

    #[test]
    fn a_hit_and_a_miss_have_the_same_size() {
        let miss = LookupMiss::encode_padded().unwrap();
        assert_eq!(miss.len(), LOOKUP_BODY);
        let m: LookupMiss = from_cbor(&miss).unwrap();
        assert_eq!(m.error, LookupMiss::UNKNOWN);
        // Records of every size between the smallest and the largest pad to the same length.
        for name_len in [NAME_MIN, 20, NAME_MAX] {
            for relay_extra in [0, 1, 200, MAX_RELAY - 20] {
                let mut r = record();
                r.name = "x".repeat(name_len);
                r.relay = format!("https://example.com/{}", "a".repeat(relay_extra));
                let s = SignedRecord {
                    record: r.encode().unwrap(),
                    sig: [9; 64],
                };
                let hit = LookupHit::encode_padded(&s).unwrap();
                assert_eq!(hit.len(), LOOKUP_BODY, "{name_len} {relay_extra}");
                assert_eq!(LookupHit::decode(&hit).unwrap().signed, s);
            }
        }
    }

    #[test]
    fn padding_crosses_head_boundaries() {
        // Targets just around the 23/24 and 255/256 boundaries of the pad's head.
        for target in 10..400 {
            let r = pad_body(target, |n| {
                Ok(to_cbor(&serde_bytes::ByteBuf::from(vec![0; n]))?)
            });
            if let Ok(b) = r {
                assert_eq!(b.len(), target);
            }
        }
        // A bare byte string can hit every length except the one just past each head boundary.
        assert!(
            pad_body(25, |n| Ok(to_cbor(&serde_bytes::ByteBuf::from(vec![
                0;
                n
            ]))?))
            .is_err()
        );
    }
}

// SPDX-License-Identifier: Apache-2.0
//! Short QR invites (`docs/PROTOCOL.md` §29.9, D-192; experimental): a `qr` invite drawn as a QR code of medium
//! density, `https://antenna.contact/#<T>.<F>`, in place of the whole invite link.
//!
//! - `T` is a one-time token `t` of [`TOKEN_LEN`] random bytes. The invite's secret is derived from it,
//!   `s = HKDF(salt = "x/qr/v1/secret-salt", ikm = t, info = "x/qr/v1/invite-secret", L = 32)`, so `s` never leaves
//!   the two devices: only the QR code carries `t`.
//! - `F` is the record's ID and fingerprint: the first [`ID_LEN`] bytes of `SHA-256("x/qr/v1/id" ‖ record)` over the
//!   exact bytes of a [`QrRecord`], which names the invite's endpoint key `E_A`, its relay and its expiry. The
//!   inviter publishes the record, signed by `E_A`, to the directory under `F` (`PUT /dir/v1/qr/<F>`); the scanner
//!   fetches it, recomputes `F` over the bytes it got and refuses on any difference, so the directory cannot swap the
//!   key: the code commits to `E_A` as surely as a code that carried it.
//!
//! With the record and `t` the scanner holds the same `(E_A, s, relay)` as a full link, and pairing runs unchanged
//! (§6–§10). The record carries nothing secret: whoever fetches it without the code cannot pair.
//!
//! Formats and labels only: the hashes, HKDF and signatures are computed by the AGPL code (the daemon,
//! `antenna-server`) with the crates of `docs/STACK.md`. Records are canonical CBOR, as in [`crate::directory`].

use serde::{Deserialize, Serialize};

use crate::directory::{DirError, decode_canonical, valid_relay};
use crate::invite::{InviteError, WEB_PREFIX};
use crate::to_cbor;

/// The bytes of the one-time token `t` (128 bits).
pub const TOKEN_LEN: usize = 16;
/// The bytes of the record ID `F`, a SHA-256 truncated to 128 bits.
pub const ID_LEN: usize = 16;
/// Characters of `T` and of `F` in base32 without padding.
pub const FIELD_CHARS: usize = 26;
/// The route of the records, after the directory's API path (`/dir/v1/`): `GET` and `PUT` `/dir/v1/qr/<F>`.
pub const QR_ROUTE: &str = "qr/";
/// The record version.
pub const RECORD_VERSION: u64 = 1;
/// The largest CBOR of a [`QrRecord`] (a 512-byte relay URL encodes to 586 bytes).
pub const MAX_RECORD: usize = 640;
/// The largest CBOR of a [`SignedQrRecord`]: the body of a `PUT` and of a `GET` answer.
pub const MAX_SIGNED: usize = 768;
/// The longest a record may live ahead of the directory's clock, in seconds: a `qr` invite lives 10 minutes; the
/// rest is clock skew.
pub const MAX_LIFETIME_S: u64 = 1800;
/// How far behind its `expires` a scanner's clock may be before the record counts as expired, in seconds.
pub const CLOCK_SKEW_S: u64 = 600;
/// The prefix of the text drawn as the QR code: the web address in upper case. Upper-case letters, digits and
/// `:/.` are the QR code's alphanumeric set (5.5 bits a character instead of 8), so the code is drawn as three
/// segments, alphanumeric `HTTPS://ANTENNA.CONTACT/`, byte `#`, alphanumeric `<T>.<F>`, and fits version 6 at error
/// correction level H. The scheme and the host are case-insensitive, and so are `T` and `F`.
pub const QR_PREFIX: &str = "HTTPS://ANTENNA.CONTACT/#";

/// Domain separation labels (the `x/…` family, D-57).
pub mod label {
    /// The signature over a record: `"x/qr/v1/record" ‖ record`.
    pub const RECORD: &[u8] = b"x/qr/v1/record";
    /// The record ID: `SHA-256("x/qr/v1/id" ‖ record)[..16]`.
    pub const ID: &[u8] = b"x/qr/v1/id";
    /// The salt of the invite secret's derivation from the token.
    pub const SECRET_SALT: &[u8] = b"x/qr/v1/secret-salt";
    /// The info of the invite secret's derivation from the token.
    pub const SECRET_INFO: &[u8] = b"x/qr/v1/invite-secret";
}

/// A short invite: the token and the record ID. The token is a secret: it is never printed and is erased on drop.
#[derive(Clone, PartialEq, Eq)]
pub struct ShortLink {
    /// `t`.
    pub token: [u8; TOKEN_LEN],
    /// `F`.
    pub id: [u8; ID_LEN],
}

impl std::fmt::Debug for ShortLink {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ShortLink")
            .field("id", &data_encoding::HEXLOWER.encode(&self.id[..4]))
            .field("token", &"<redacted>")
            .finish()
    }
}

impl Drop for ShortLink {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.token);
    }
}

fn b32(bytes: &[u8]) -> String {
    data_encoding::BASE32_NOPAD
        .encode(bytes)
        .to_ascii_lowercase()
}

fn b32_16(s: &str, what: &'static str) -> Result<[u8; 16], InviteError> {
    if s.len() != FIELD_CHARS {
        return Err(InviteError(what));
    }
    let v = data_encoding::BASE32_NOPAD
        .decode(s.to_ascii_uppercase().as_bytes())
        .map_err(|_| InviteError(what))?;
    v.try_into().map_err(|_| InviteError(what))
}

/// `F` as it appears in the directory's path: base32, lower case, no padding.
pub fn id_text(id: &[u8; ID_LEN]) -> String {
    b32(id)
}

/// `F` from the directory's path, in either case.
pub fn parse_id(s: &str) -> Option<[u8; ID_LEN]> {
    b32_16(s, "id").ok()
}

impl ShortLink {
    /// The body `<T>.<F>` in lower case.
    pub fn body(&self) -> String {
        format!("{}.{}", b32(&self.token), b32(&self.id))
    }

    /// The web address `https://antenna.contact/#<T>.<F>`.
    pub fn encode(&self) -> String {
        format!("{WEB_PREFIX}{}", self.body())
    }

    /// The text drawn as the QR code: [`QR_PREFIX`] and the body, all in upper case (78 characters).
    pub fn encode_qr(&self) -> String {
        format!("{QR_PREFIX}{}", self.body().to_ascii_uppercase())
    }

    /// Parses a body `<T>.<F>` (two fields of [`FIELD_CHARS`] base32 characters, either case).
    pub fn parse_body(body: &str) -> Result<Self, InviteError> {
        let (t, f) = body
            .split_once('.')
            .ok_or(InviteError("expected 2 dot-separated fields"))?;
        Ok(Self {
            token: b32_16(t, "token")?,
            id: b32_16(f, "fingerprint")?,
        })
    }

    /// Whether a body has the short form (two fields, the first not a full link's 52-character key).
    pub fn is_short_body(body: &str) -> bool {
        body.split('.').count() == 2
    }
}

/// `qr-record`: what the scanner needs besides the token.
///
/// `Debug` shows no key or relay (D-160: the server never logs them).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QrRecord {
    /// [`RECORD_VERSION`].
    pub v: u64,
    /// `E_A`: the public Ed25519 key of the invite's ephemeral endpoint, which signs the record.
    #[serde(with = "serde_bytes")]
    pub endpoint: [u8; 32],
    /// The relay URL of the endpoint ([`valid_relay`]).
    pub relay: String,
    /// Unix seconds when the invite burns: the directory forgets the record then.
    pub expires: u64,
}

impl std::fmt::Debug for QrRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("QrRecord")
            .field("v", &self.v)
            .field("expires", &self.expires)
            .finish_non_exhaustive()
    }
}

impl QrRecord {
    /// The canonical CBOR: the bytes that are signed and hashed into `F`.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_RECORD {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly (canonical CBOR of at most [`MAX_RECORD`] bytes) and checks the version and the relay.
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        let r: Self = decode_canonical(bytes, MAX_RECORD)?;
        if r.v != RECORD_VERSION {
            return Err(DirError::Version);
        }
        if !valid_relay(&r.relay) {
            return Err(DirError::Relay);
        }
        Ok(r)
    }
}

/// `signed-qr = { "record": bstr, "sig": bstr .size 64 }`: the CBOR of a [`QrRecord`] and the signature of its
/// `endpoint` key over [`record_signing_bytes`] of exactly those bytes.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedQrRecord {
    /// The canonical CBOR of a [`QrRecord`], as signed and hashed.
    #[serde(with = "serde_bytes")]
    pub record: Vec<u8>,
    /// The signature.
    #[serde(with = "serde_bytes")]
    pub sig: [u8; 64],
}

impl std::fmt::Debug for SignedQrRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SignedQrRecord")
            .field("record_len", &self.record.len())
            .finish_non_exhaustive()
    }
}

impl SignedQrRecord {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_SIGNED {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly. The record inside is not decoded and the signature not checked: the caller first compares
    /// `F` over [`Self::record`], then decodes it and verifies the signature.
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        decode_canonical(bytes, MAX_SIGNED)
    }
}

/// `"x/qr/v1/record" ‖ record_cbor`: what the endpoint key signs.
pub fn record_signing_bytes(record_cbor: &[u8]) -> Vec<u8> {
    [label::RECORD, record_cbor].concat()
}

/// `"x/qr/v1/id" ‖ record_cbor`: what SHA-256 hashes into the record ID (its first [`ID_LEN`] bytes).
pub fn id_input(record_cbor: &[u8]) -> Vec<u8> {
    [label::ID, record_cbor].concat()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn link() -> ShortLink {
        ShortLink {
            token: [0x5a; 16],
            id: [0xc3; 16],
        }
    }

    #[test]
    fn the_qr_text_is_78_characters_of_the_alphanumeric_set_and_one_hash() {
        let q = link().encode_qr();
        assert_eq!(q.len(), 78, "{q}");
        let (head, body) = q.split_once('#').unwrap();
        let alnum = |s: &str| {
            s.chars()
                .all(|c| "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:".contains(c))
        };
        assert_eq!(head, "HTTPS://ANTENNA.CONTACT/");
        assert!(alnum(head) && alnum(body), "{q}");
        assert_eq!(body.len(), 53);
    }

    #[test]
    fn a_short_link_round_trips_in_either_case() {
        let l = link();
        assert_eq!(ShortLink::parse_body(&l.body()).unwrap(), l);
        let q = l.encode_qr();
        assert_eq!(
            ShortLink::parse_body(q.split_once('#').unwrap().1).unwrap(),
            l
        );
        assert!(l.encode().starts_with("https://antenna.contact/#"));
        assert_eq!(parse_id(&id_text(&l.id)), Some(l.id));
        assert_eq!(parse_id(&id_text(&l.id).to_ascii_uppercase()), Some(l.id));
    }

    #[test]
    fn wrong_fields_are_refused() {
        let b = link().body();
        let (t, f) = b.split_once('.').unwrap();
        for bad in [
            t.to_string(),
            format!("{t}.{}", &f[..25]),
            format!("{t}.{f}a"),
            format!("{t}.{f}.{f}"),
            format!("{}1.{f}", &t[..25]),
            format!("{t}.."),
            String::new(),
        ] {
            assert!(ShortLink::parse_body(&bad).is_err(), "accepted: {bad}");
        }
        assert!(parse_id("not-an-id").is_none());
    }

    #[test]
    fn debug_does_not_leak_the_token() {
        let d = format!("{:?}", link());
        assert!(d.contains("redacted") && !d.contains("90, 90"), "{d}");
    }

    /// The record has one encoding: re-encoding a decoded record gives the same bytes, and a record in another
    /// encoding of the same value is refused (so `F` and the signature cover exactly one value).
    #[test]
    fn record_vector_and_strict_decoding() {
        let r = QrRecord {
            v: 1,
            endpoint: [0x11; 32],
            relay: "https://relay.example.com./".into(),
            expires: 1_800_000_600,
        };
        let b = r.encode().unwrap();
        assert_eq!(
            data_encoding::HEXLOWER.encode(&b),
            "a461760168656e64706f696e745820111111111111111111111111111111111111111111111111111111111111\
             11116572656c6179781b68747470733a2f2f72656c61792e6578616d706c652e636f6d2e2f67657870697265\
             731a6b49d458"
        );
        assert_eq!(QrRecord::decode(&b).unwrap(), r);
        // A non-shortest integer for `v`: the same value, another encoding
        let mut long = b.clone();
        long.splice(3..4, [0x18, 0x01]);
        assert!(QrRecord::decode(&long).is_err());
        // Trailing bytes, another version, a relay that is not a URL
        assert!(QrRecord::decode(&[b.as_slice(), &[0]].concat()).is_err());
        let mut v2 = r.clone();
        v2.v = 2;
        assert_eq!(
            QrRecord::decode(&v2.encode().unwrap()),
            Err(DirError::Version)
        );
        let mut bad = r.clone();
        bad.relay = "ftp://relay".into();
        assert_eq!(
            QrRecord::decode(&bad.encode().unwrap()),
            Err(DirError::Relay)
        );
        let s = SignedQrRecord {
            record: b.clone(),
            sig: [7; 64],
        };
        assert_eq!(SignedQrRecord::decode(&s.encode().unwrap()).unwrap(), s);
        assert_eq!(record_signing_bytes(&b)[..14], *b"x/qr/v1/record");
        assert_eq!(id_input(&b)[..10], *b"x/qr/v1/id");
    }
}

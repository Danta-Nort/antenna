// SPDX-License-Identifier: Apache-2.0
//! The first message to an `@name` through the server (PROTOCOL §29.8, D-187; experimental): the address card the
//! directory serves next to the name's record, the request inbox's items, and the reply that makes the link.
//!
//! The adder starts a libsignal session from the address's published prekeys (PQXDH: a signed prekey and an
//! ML-KEM-1024 last-resort prekey, no one-time prekeys) and puts its request and its first texts, as
//! `PreKeySignalMessage`s, into the address's request inbox: a mailbox anyone who knows the name may write to, for a
//! proof of work per write. The person's node reads it when it wakes, holds a message request, and answers only when
//! its owner accepts. Formats only: the cryptography is libsignal's and the core's (`antenna-core`).

use serde::{Deserialize, Serialize};

use crate::{
    directory::{self, DirError, NameError, normalize_name},
    mailbox::{MbxCap, MbxServer},
    pairing::Party,
};

/// Version of every format here.
pub const VERSION: u64 = 1;
/// The path of the address card under the directory's API: `GET|PUT /dir/v1/card/<name>`.
pub const CARD_PATH: &str = "/dir/v1/card/";
/// Largest card ([`AddressCard`]) in bytes.
pub const MAX_CARD: usize = 2560;
/// Largest signed card ([`SignedCard`]).
pub const MAX_SIGNED_CARD: usize = 2688;
/// Largest `PUT` body of a card.
pub const MAX_CARD_PUT: usize = 3072;
/// A card lookup's answer, a hit or a miss, is exactly this many bytes.
pub const CARD_BODY: usize = 3072;
/// Texts a request through the inbox carries before the person accepts (D-206: the sender never waits; 50 texts of
/// at most 4 KB, at most 200 KB a request). A node before D-206 keeps the first 3; the adder sends every one again
/// as the link's own messages once the link is made, so none is lost.
pub const MAX_TEXTS: usize = 50;
/// The ML-KEM-1024 public key with its type byte, as libsignal serializes it.
pub const KEM_KEY_LEN: usize = 1569;
/// A libsignal X25519 public key with its type byte.
pub const EC_KEY_LEN: usize = 33;
/// The largest inbox item's libsignal message.
pub const MAX_ITEM_MSG: usize = 16 * 1024;

/// Domain-separation labels.
pub mod label {
    /// What the address key signs for a card: `"x/dir/v1/card" ‖ card`.
    pub const CARD: &[u8] = b"x/dir/v1/card";
    /// The request inbox's pseudo link ID: `SHA-256("x/req/v1/inbox" ‖ ek_U)`, for the mailbox capabilities of
    /// MAILBOX §4.2.
    pub const INBOX: &[u8] = b"x/req/v1/inbox";
    /// The adder's commitment to its nonce: `SHA-256("x/req/v1/commit" ‖ n_J)`.
    pub const COMMIT: &[u8] = b"x/req/v1/commit";
    /// What an adder's `@name` proof binds before `TH` exists: `SHA-256("x/req/v1/bind" ‖ link_id ‖ party_J)`.
    pub const BIND: &[u8] = b"x/req/v1/bind";
    /// The transcript hash of a link made through the inbox.
    pub const TH: &[u8] = b"x/req/v1/th";
    /// The proof of work of an inbox write (MAILBOX §5.2 with its own label).
    pub const INBOX_POW: &[u8] = b"x/mbx/v1/inbox-pow";
}

/// The address's published prekeys and its request inbox (`card`, PROTOCOL §29.8), signed by the address key `ek_U`
/// of the name's record. Canonical CBOR, like the record.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AddressCard {
    /// [`VERSION`].
    pub v: u64,
    /// The name in canonical form; the same as the record's.
    pub name: String,
    /// The address's libsignal `IdentityKey` (33 bytes): the person's identity on every link made through this card.
    #[serde(with = "serde_bytes")]
    pub identity: Vec<u8>,
    /// libsignal registration ID.
    pub reg: u32,
    /// Signed prekey ID.
    pub spk_id: u32,
    /// Signed prekey (X25519, 33 bytes).
    #[serde(with = "serde_bytes")]
    pub spk: Vec<u8>,
    /// Its signature by `identity` (64 bytes).
    #[serde(with = "serde_bytes")]
    pub spk_sig: Vec<u8>,
    /// KEM prekey ID.
    pub kpk_id: u32,
    /// The last-resort KEM prekey (ML-KEM-1024, [`KEM_KEY_LEN`] bytes).
    #[serde(with = "serde_bytes")]
    pub kpk: Vec<u8>,
    /// Its signature by `identity` (64 bytes).
    #[serde(with = "serde_bytes")]
    pub kpk_sig: Vec<u8>,
    /// The mailbox server of the inbox.
    pub inbox: MbxServer,
    /// The inbox's write seed `ws` (MAILBOX §4.2, epoch 0, the pseudo link of [`label::INBOX`]): public by design.
    #[serde(with = "serde_bytes")]
    pub seed: [u8; 32],
    /// Increases with every change of this key's card.
    pub seq: u64,
    /// Unix seconds when this version was signed.
    pub created: u64,
}

impl std::fmt::Debug for AddressCard {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AddressCard")
            .field("seq", &self.seq)
            .field("created", &self.created)
            .finish_non_exhaustive()
    }
}

fn canonical<T: Serialize + serde::de::DeserializeOwned>(
    bytes: &[u8],
    max: usize,
) -> Result<T, DirError> {
    if bytes.len() > max {
        return Err(DirError::TooLarge);
    }
    let v: T = crate::from_cbor(bytes)?;
    if crate::to_cbor(&v)? != bytes {
        return Err(DirError::NotCanonical);
    }
    Ok(v)
}

impl AddressCard {
    /// The canonical CBOR: what is signed and sent.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = crate::to_cbor(self)?;
        if b.len() > MAX_CARD {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly and checks the shape ([`Self::check`]).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        let c: Self = canonical(bytes, MAX_CARD)?;
        c.check()?;
        Ok(c)
    }

    /// The version, the name in canonical form, the key sizes and the inbox's URL. Signatures are the core's.
    pub fn check(&self) -> Result<(), DirError> {
        if self.v != VERSION {
            return Err(DirError::Version);
        }
        let name = normalize_name(&self.name).map_err(DirError::Name)?;
        if name != self.name {
            return Err(DirError::Name(NameError::BadCharacter));
        }
        let sizes = self.identity.len() == crate::pairing::IDENTITY_KEY_LEN
            && self.spk.len() == EC_KEY_LEN
            && self.spk_sig.len() == 64
            && self.kpk.len() == KEM_KEY_LEN
            && self.kpk_sig.len() == 64;
        if !sizes {
            return Err(DirError::Codec("key sizes".into()));
        }
        let pins_ok = self
            .inbox
            .pin
            .as_ref()
            .is_none_or(|p| !p.is_empty() && p.len() <= crate::mailbox::MAX_PINS);
        if !crate::mailbox::valid_url(&self.inbox.url) || !pins_ok {
            return Err(DirError::Relay);
        }
        Ok(())
    }
}

/// `{ "card": bstr, "sig": bstr .size 64 }`: a card and the Ed25519 signature of the record's endpoint key over
/// [`card_signing_bytes`] of exactly those bytes. Also the body of `PUT /dir/v1/card/<name>`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedCard {
    /// The canonical CBOR of an [`AddressCard`].
    #[serde(with = "serde_bytes")]
    pub card: Vec<u8>,
    /// The signature.
    #[serde(with = "serde_bytes")]
    pub sig: [u8; 64],
}

impl std::fmt::Debug for SignedCard {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SignedCard")
            .field("card_len", &self.card.len())
            .finish_non_exhaustive()
    }
}

impl SignedCard {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = crate::to_cbor(self)?;
        if b.len() > MAX_SIGNED_CARD {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly; the card inside is decoded by [`Self::card`].
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        canonical(bytes, MAX_SIGNED_CARD)
    }

    /// The card inside, decoded and checked.
    pub fn card(&self) -> Result<AddressCard, DirError> {
        AddressCard::decode(&self.card)
    }

    /// The bytes the signature covers.
    pub fn signing_bytes(&self) -> Vec<u8> {
        card_signing_bytes(&self.card)
    }
}

/// `"x/dir/v1/card" ‖ card_cbor`.
pub fn card_signing_bytes(card_cbor: &[u8]) -> Vec<u8> {
    let mut m = Vec::with_capacity(label::CARD.len() + card_cbor.len());
    m.extend_from_slice(label::CARD);
    m.extend_from_slice(card_cbor);
    m
}

/// A card lookup that found one (HTTP 200), [`CARD_BODY`] bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CardHit {
    /// The card as its key signed it.
    pub signed: SignedCard,
    /// Zeros to [`CARD_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

/// A card lookup that found none (HTTP 404), the same size.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CardMiss {
    /// `"unknown"`.
    pub error: String,
    /// Zeros to [`CARD_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

impl CardHit {
    /// The body of a hit.
    pub fn encode_padded(signed: &SignedCard) -> Result<Vec<u8>, DirError> {
        directory::pad_body(CARD_BODY, |n| {
            Ok(crate::to_cbor(&CardHit {
                signed: signed.clone(),
                pad: vec![0; n],
            })?)
        })
    }

    /// Decodes a hit strictly.
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        if bytes.len() != CARD_BODY {
            return Err(DirError::Codec(format!("{} bytes", bytes.len())));
        }
        let h: Self = canonical(bytes, CARD_BODY)?;
        if h.pad.iter().any(|b| *b != 0) {
            return Err(DirError::NotCanonical);
        }
        Ok(h)
    }
}

impl CardMiss {
    /// The body of a miss.
    pub fn encode_padded() -> Result<Vec<u8>, DirError> {
        directory::pad_body(CARD_BODY, |n| {
            Ok(crate::to_cbor(&CardMiss {
                error: directory::LookupMiss::UNKNOWN.to_string(),
                pad: vec![0; n],
            })?)
        })
    }
}

/// One blob of the request inbox, inside the mailbox's outer layer (MAILBOX §4.5): the link the adder chose and a
/// libsignal `PreKeySignalMessage` whose plaintext is a [`ReqMsg`].
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InboxItem {
    /// [`VERSION`].
    pub v: u64,
    /// The new link's ID, chosen by the adder at random.
    #[serde(with = "serde_bytes")]
    pub link: [u8; 32],
    /// The `PreKeySignalMessage`, at most [`MAX_ITEM_MSG`] bytes.
    #[serde(with = "serde_bytes")]
    pub msg: Vec<u8>,
}

impl std::fmt::Debug for InboxItem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InboxItem")
            .field("len", &self.msg.len())
            .finish_non_exhaustive()
    }
}

impl InboxItem {
    /// The shape: version and size. Anything else is the libsignal decryption's to refuse.
    pub fn valid(&self) -> bool {
        self.v == VERSION && !self.msg.is_empty() && self.msg.len() <= MAX_ITEM_MSG
    }
}

/// The plaintext of an inbox item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum ReqMsg {
    /// The request itself, first.
    Hello(Box<Hello>),
    /// One of the adder's first texts, after the request.
    Text(ReqText),
}

/// The adder's request: its side of the new link and what the request shows.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hello {
    /// [`VERSION`].
    pub v: u64,
    /// The adder's public data of the link; `identity_key` must be the libsignal identity that sent this message.
    pub party: Party,
    /// The adder's mailbox for the person's answer (epoch 0 of the link, MAILBOX §4.4).
    pub mbx: MbxCap,
    /// The name the adder gives itself, at most [`crate::contact::MAX_NAME`] bytes.
    pub name: String,
    /// The adder's own `@name`, proven by `proof`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    /// Ed25519 by the adder's address key over `"x/contact/v1/request" ‖ link_id ‖ bind` (PROTOCOL §29.8).
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "crate::request::opt64"
    )]
    pub proof: Option<[u8; 64]>,
    /// `SHA-256("x/req/v1/commit" ‖ n_J)`: the adder's commitment to the nonce it reveals after the answer.
    #[serde(with = "serde_bytes")]
    pub commit: [u8; 32],
    /// The adder's features (PROTOCOL §21), as a `features` exchange would give them.
    pub features: Vec<String>,
}

/// One of the adder's first texts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReqText {
    /// Random; a text that arrives twice is kept once.
    #[serde(with = "serde_bytes")]
    pub id: [u8; 16],
    /// Unix milliseconds when it was written.
    pub ts: u64,
    /// At most [`crate::contact::MAX_WAITING_TEXT`] bytes.
    pub text: String,
}

impl Hello {
    /// The shape of a request (sizes, the name, the proof only with a name).
    pub fn valid(&self) -> bool {
        let name_ok =
            self.name.len() <= crate::contact::MAX_NAME && !self.name.chars().any(char::is_control);
        let user_ok = self.username.as_ref().is_none_or(|u| {
            !u.is_empty()
                && u.len() <= crate::contact::MAX_USERNAME
                && u.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        });
        self.v == VERSION
            && self.party.check_lengths()
            && name_ok
            && user_ok
            && (self.proof.is_none() || self.username.is_some())
            && self.features.len() <= 64
            && self.features.iter().all(|f| f.len() <= 64)
            && self.mbx.valid()
            && self.mbx.seed.is_some()
    }
}

impl ReqText {
    /// The size of a text before acceptance.
    pub fn valid(&self) -> bool {
        !self.text.is_empty() && self.text.len() <= crate::contact::MAX_WAITING_TEXT
    }
}

/// The person's answer when its owner accepts, the plaintext of the first message of the link's session from the
/// person's side, put into the adder's mailbox of the link.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Reply {
    /// [`VERSION`].
    pub v: u64,
    /// The person's public data of the link; `identity_key` is the card's identity.
    pub party: Party,
    /// The person's nonce `n_U`, sent before the adder reveals `n_J`.
    #[serde(with = "serde_bytes")]
    pub nonce: [u8; 32],
    /// The person's features (PROTOCOL §21).
    pub features: Vec<String>,
}

/// `control` body `{"reveal": …}` (PROTOCOL §29.8): the adder's nonce `n_J`, after the answer; with it both sides
/// have `TH`. Only on a link made through the inbox, from the adder's link-root, once.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RevealBody {
    /// `n_J`.
    #[serde(with = "serde_bytes")]
    pub n: [u8; 32],
}

/// The body of `POST /mbx/v1/iput`: a `put` request (MAILBOX §4.6) and a proof of work over its transmitted bytes,
/// `digest = H("x/mbx/v1/inbox-pow" ‖ challenge ‖ H(req) ‖ u64be(nonce))`, the challenge from the mailbox's `info`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InboxPut {
    /// CBOR of the `put` request.
    #[serde(with = "serde_bytes")]
    pub req: Vec<u8>,
    /// The proof.
    pub pow: InboxPow,
}

/// A proof of work of an inbox write.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InboxPow {
    /// The challenge of the mailbox's `info`.
    #[serde(with = "serde_bytes")]
    pub challenge: [u8; 32],
    /// The nonce.
    pub nonce: u64,
}

/// Leading zero bits of an inbox write's proof: at least those of a new name (18), above a lookup's (16).
pub const INBOX_POW_BITS: u32 = 18;
/// Blobs an inbox holds on the server (a mailbox holds 1000).
pub const INBOX_BLOBS: u64 = 50;
/// Bytes an inbox holds on the server.
pub const INBOX_BYTES: u64 = 2 * 1024 * 1024;
/// Inbox writes per minute per client address prefix.
pub const INBOX_PUTS_PER_MIN: u64 = 10;

/// `Option<[u8; 64]>` as an optional byte string.
pub mod opt64 {
    use serde::{Deserialize, Deserializer, Serializer};

    /// Serializes.
    pub fn serialize<S: Serializer>(v: &Option<[u8; 64]>, s: S) -> Result<S::Ok, S::Error> {
        match v {
            Some(b) => s.serialize_bytes(b),
            None => s.serialize_none(),
        }
    }

    /// Deserializes.
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<[u8; 64]>, D::Error> {
        let v: Option<serde_bytes::ByteBuf> = Option::deserialize(d)?;
        v.map(|b| {
            <[u8; 64]>::try_from(b.as_slice())
                .map_err(|_| serde::de::Error::custom("expected 64 bytes"))
        })
        .transpose()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pairing::AddrHints;

    fn card() -> AddressCard {
        AddressCard {
            v: VERSION,
            name: "alice_01".into(),
            identity: vec![5; 33],
            reg: 7,
            spk_id: 1,
            spk: vec![5; 33],
            spk_sig: vec![1; 64],
            kpk_id: 2,
            kpk: vec![8; KEM_KEY_LEN],
            kpk_sig: vec![2; 64],
            inbox: MbxServer {
                url: "https://sync.example.com/".into(),
                pin: None,
            },
            seed: [3; 32],
            seq: 1,
            created: 1_800_000_000,
        }
    }

    #[test]
    fn a_card_fits_and_round_trips_and_is_strict() {
        let c = card();
        let b = c.encode().unwrap();
        assert!(b.len() <= MAX_CARD, "{}", b.len());
        assert_eq!(AddressCard::decode(&b).unwrap(), c);
        let s = SignedCard {
            card: b.clone(),
            sig: [9; 64],
        };
        let sb = s.encode().unwrap();
        assert_eq!(SignedCard::decode(&sb).unwrap(), s);
        let hit = CardHit::encode_padded(&s).unwrap();
        assert_eq!(hit.len(), CARD_BODY);
        assert_eq!(CardHit::decode(&hit).unwrap().signed, s);
        assert_eq!(CardMiss::encode_padded().unwrap().len(), CARD_BODY);
        // A wrong size of a key, a name not in canonical form, another version: refused
        let mut bad = card();
        bad.kpk.pop();
        assert!(AddressCard::decode(&bad.encode().unwrap()).is_err());
        let mut bad = card();
        bad.name = "Alice_01".into();
        assert!(AddressCard::decode(&bad.encode().unwrap()).is_err());
        let mut bad = card();
        bad.v = 2;
        assert!(AddressCard::decode(&bad.encode().unwrap()).is_err());
        let mut trailing = b;
        trailing.push(0);
        assert!(AddressCard::decode(&trailing).is_err());
    }

    #[test]
    fn a_hello_is_checked_by_shape() {
        let h = Hello {
            v: VERSION,
            party: Party {
                identity_key: vec![5; 33],
                root_ed25519: [1; 32],
                root_mldsa65: vec![2; crate::pairing::MLDSA65_VK_LEN],
                endpoint: [3; 32],
                addrs: AddrHints {
                    relay: None,
                    direct: vec![],
                },
            },
            mbx: MbxCap {
                v: 1,
                epoch: 0,
                seed: Some([4; 32]),
                servers: vec![MbxServer {
                    url: "https://sync.example.com/".into(),
                    pin: None,
                }],
                grace_until: 0,
            },
            name: "Bob".into(),
            username: Some("bob_builder".into()),
            proof: Some([6; 64]),
            commit: [7; 32],
            features: vec!["mbx/1".into()],
        };
        assert!(h.valid());
        let m = ReqMsg::Hello(Box::new(h.clone()));
        let b = crate::to_cbor(&m).unwrap();
        assert_eq!(crate::from_cbor::<ReqMsg>(&b).unwrap(), m);
        let mut x = h.clone();
        x.proof = Some([6; 64]);
        x.username = None;
        assert!(!x.valid(), "a proof without a name");
        let mut x = h.clone();
        x.name = "a\u{7}".into();
        assert!(!x.valid(), "a control character");
        let mut x = h.clone();
        x.mbx.seed = None;
        x.mbx.servers.clear();
        assert!(!x.valid(), "nowhere to answer");
        let mut x = h;
        x.username = Some("Bob".into());
        assert!(!x.valid(), "a name not in canonical form");
        let t = ReqText {
            id: [1; 16],
            ts: 1,
            text: "x".repeat(crate::contact::MAX_WAITING_TEXT + 1),
        };
        assert!(!t.valid());
    }
}

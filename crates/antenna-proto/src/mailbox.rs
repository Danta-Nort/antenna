// SPDX-License-Identifier: Apache-2.0
//! Offline mailboxes, the client's side of the link format (`docs/MAILBOX.md` §4.4, §9; feature [`FEATURE_MBX`];
//! experimental, D-144).
//!
//! The recipient of a direction creates mailboxes on servers of its choice and tells the contact, inside the
//! end-to-end encrypted history, the write seed of the current epoch and where the servers are: a `control` message
//! with body `{"mailbox": mbx-cap}`. Only the side's link-root authors it. The capabilities derived from the seed, the
//! outer layer of a blob and the server API are the daemon's (`antenna-core`); this module holds only the formats and
//! their limits, so an independent implementation can be written against it.

use serde::{Deserialize, Serialize};

/// Node feature: the node understands mailbox announcements and writes to its contacts' mailboxes (MAILBOX §4.4).
/// MAILBOX writes the negotiation as `features {mbx: [1]}`; the `features` exchange of PROTOCOL §21 is a list of names,
/// so version 1 of the mailbox is the name `mbx/1` (D-144). Experimental: a node lists it only while its owner has the
/// mailbox turned on.
pub const FEATURE_MBX: &str = "mbx/1";

/// Node feature: the node takes a history summary through its mailbox ([`MbxFrame`], MAILBOX §9.3 and §17, D-146):
/// two sides that never meet directly verify their copies and empty their queues through the mailboxes. Experimental,
/// listed together with [`FEATURE_MBX`]; a summary goes only to a node that lists it.
pub const FEATURE_MBX_SYNC: &str = "mbx-sync/1";

/// The announcement version.
pub const CAP_VERSION: u64 = 1;
/// The most servers in one announcement (§4.4).
pub const MAX_SERVERS: usize = 3;
/// The longest server URL in bytes (§4.4).
pub const MAX_URL: usize = 256;
/// The most certificate pins per server (§4.4).
pub const MAX_PINS: usize = 2;
/// The largest epoch (§4.4: `≤ 2^32 − 1`; the epoch is `u32be` inside the derivations of §4.2).
pub const MAX_EPOCH: u64 = u32::MAX as u64;
/// Announcements accepted from one contact per day; the rest are recorded in the history and not applied (§4.4).
pub const MAX_PER_DAY: usize = 10;

/// Domain separation labels of MAILBOX §4.2 and §4.5 (the `x/…` family, D-57).
pub mod label {
    /// HKDF salt of every capability derivation.
    pub const SALT: &[u8] = b"x/mbx/v1";
    /// `ws` from `bs`.
    pub const WRITE_SEED: &[u8] = b"x/mbx/v1/write-seed";
    /// `rcap_i` from `bs`.
    pub const READ_CAP: &[u8] = b"x/mbx/v1/read-cap";
    /// `wcap_i` from `ws`.
    pub const WRITE_CAP: &[u8] = b"x/mbx/v1/write-cap";
    /// `kbox` from `ws`.
    pub const PAYLOAD_KEY: &[u8] = b"x/mbx/v1/payload-key";
    /// `rid = H(READ_ID ‖ rcap)`.
    pub const READ_ID: &[u8] = b"x/mbx/v1/read-id";
    /// `wid = H(WRITE_ID ‖ wcap)`.
    pub const WRITE_ID: &[u8] = b"x/mbx/v1/write-id";
    /// The per-blob key from `kbox` and the blob's salt.
    pub const BLOB_KEY: &[u8] = b"x/mbx/v1/blob-key";
    /// The associated data of the outer AEAD (`‖ link_id ‖ u32be(e)`).
    pub const BLOB_AAD: &[u8] = b"x/mbx/v1/blob";
    /// The proof of work on `create` (§5.2).
    pub const POW: &[u8] = b"x/mbx/v1/pow";
}

/// The first byte of a mailbox blob (§4.5).
pub const BLOB_VERSION: u8 = 1;
/// A blob's bytes besides the ciphertext: version, salt, tag (§4.5: 1 + 32 + 16).
pub const BLOB_OVERHEAD: usize = 1 + 32 + 16;

/// `control` body `{"mailbox": …}` (MAILBOX §4.4): this side's mailboxes for messages from the contact, for one epoch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxCap {
    /// [`CAP_VERSION`].
    pub v: u64,
    /// 0, 1, 2…, strictly increasing at the announcing side within the link, at most [`MAX_EPOCH`].
    pub epoch: u64,
    /// The epoch's write seed `ws`; `null`: the side has no mailbox now, write only directly.
    #[serde(with = "serde_bytes")]
    pub seed: Option<[u8; 32]>,
    /// 0…[`MAX_SERVERS`] servers; the order is the preference, the position is `i` of §4.2; empty exactly when `seed`
    /// is `null`.
    pub servers: Vec<MbxServer>,
    /// Unix milliseconds: until then the side still reads the mailboxes of the previous epoch.
    pub grace_until: u64,
}

/// One server of an announcement.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxServer {
    /// The API base, `https://host[:port]/` ([`valid_url`]).
    pub url: String,
    /// SHA-256 of the server certificate's SubjectPublicKeyInfo, for self-signed servers only; 1…[`MAX_PINS`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pin: Option<Vec<Pin>>,
}

/// The plaintext of an end-to-end frame that is not a history message and travels only through a mailbox (MAILBOX
/// §17, D-146): `{"sync": sync-summary}`, the summary of PROTOCOL §16 inside the link's ratchet. It is not part of the
/// history, has no counter `n` and no receipt; a direct `deliver` carrying one is refused. Unknown fields are refused,
/// so it never parses as an envelope or the other way round.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxFrame {
    /// The side's history summary when it wrote the frame.
    pub sync: crate::link::SyncSummary,
}

/// The plaintext of an end-to-end frame in a mailbox that carries the sender's own feature list (PROTOCOL §21, D-211):
/// `{"features": [names]}`, inside the link's ratchet like [`MbxFrame`]. Not a history message: no counter, no
/// receipt; a direct `deliver` carrying one is refused (the direct path is the `features` request). Sent to every
/// contact with a mailbox, whatever its own list says: a node from before D-211 refuses it as an unknown frame, for
/// good, and acknowledges it, so nothing waits on it. The receiver keeps only the names it knows (`known_features`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxFeatures {
    /// The sender's feature list, as its `features` request would carry it.
    pub features: Vec<String>,
}

/// The plaintext of an end-to-end frame in a mailbox that carries one item of the sender's group outbox (PROTOCOL
/// §28.7, D-177): `{"group": group-item}`, inside the link's ratchet like [`MbxFrame`]. Not a history message: no
/// counter, no receipt; a direct `deliver` carrying one is refused (the direct path is the `group_item` request). Goes
/// only to a node that lists [`crate::group::FEATURE_GROUPS_MBX`] and [`FEATURE_MBX`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxGroup {
    /// The item.
    pub group: crate::group::GroupItem,
}

/// Node feature: the node takes a call's signalling through its mailbox ([`MbxCall`], D-201). Listed with
/// [`FEATURE_MBX`] for what a node can do; the sender does not wait for it (a feature list from before the contact's
/// update must not keep a call on the link, as D-181 for messages).
pub const FEATURE_MBX_CALL: &str = "mbx-call/1";

/// The plaintext of an end-to-end frame in a mailbox that carries one `call` message (PROTOCOL §26.9, D-201):
/// `{"call": call-message}`, inside the link's ratchet like [`MbxFrame`], exactly what the `call` link request carries.
/// Not a history message: no counter, no receipt; a direct `deliver` carrying one is refused (the direct path is the
/// `call` request). The steps of a call keep their own order (`seq`), so the receiver puts them in order whatever
/// order the mailbox gives them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxCall {
    /// The message.
    pub call: crate::call::CallMessage,
}

/// Node feature: the node takes a file's ciphertext through its mailbox ([`MbxFile`], D-187). Listed with
/// [`FEATURE_MBX`] for what a node can do; the sender does not wait for it (as D-181 for messages, a feature list from
/// before the contact's update must not block the mailbox): a node without it refuses the pieces for good, acknowledges
/// them, and the file still comes over the link.
pub const FEATURE_MBX_FILE: &str = "mbx-file/1";

/// Ciphertext bytes in one piece of a file in the mailbox (D-187): with the frame, the ratchet's header and the outer
/// layer of §4.5 a piece is one 81,920-byte padding bucket, a blob of 81,969 bytes, within the server's 98,304.
pub const FILE_PIECE: usize = 72 * 1024;

/// The largest `xfile/0` ciphertext sent through the mailbox (D-187): 25 MiB, 356 pieces. A larger file keeps only
/// the direct path until an attachment store exists.
pub const FILE_MAX: u64 = 25 * 1024 * 1024;

/// The number of pieces of a ciphertext of `size` bytes: `None` for an empty or too large one.
pub fn file_pieces(size: u64) -> Option<u32> {
    if size == 0 || size > FILE_MAX {
        return None;
    }
    u32::try_from(size.div_ceil(FILE_PIECE as u64)).ok()
}

/// The length of piece `i` of a ciphertext of `size` bytes: every piece is [`FILE_PIECE`] long but the last.
pub fn file_piece_len(size: u64, i: u32) -> Option<usize> {
    let n = file_pieces(size)?;
    if i >= n {
        return None;
    }
    let start = u64::from(i) * FILE_PIECE as u64;
    usize::try_from(size.saturating_sub(start).min(FILE_PIECE as u64)).ok()
}

/// The plaintext of an end-to-end frame in a mailbox that carries one piece of a file's `xfile/0` ciphertext (D-187):
/// `{"file": file-piece}`, inside the link's ratchet like [`MbxFrame`]. Not a history message: no counter, no receipt;
/// a direct `deliver` carrying one is refused (the direct path is the blob ALPN of PROTOCOL §19). The file's offer
/// (its signed manifest and secret) is an ordinary message; the receiver joins the pieces and takes them only if they
/// are exactly the manifest's `blob` (BLAKE3) and `blob_size`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MbxFile {
    /// The piece.
    pub file: FilePiece,
}

/// One piece of a file's ciphertext ([`MbxFile`]).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FilePiece {
    /// The manifest's `file_id`.
    #[serde(with = "serde_bytes")]
    pub id: [u8; 16],
    /// The manifest's `blob`: BLAKE3 of the whole ciphertext.
    #[serde(with = "serde_bytes")]
    pub blob: [u8; 32],
    /// The manifest's `blob_size`, at most [`FILE_MAX`].
    pub size: u64,
    /// The piece's number, from 0: bytes `i·FILE_PIECE …` of the ciphertext.
    pub i: u32,
    /// The bytes: [`file_piece_len`] of them.
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

impl std::fmt::Debug for FilePiece {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FilePiece")
            .field("i", &self.i)
            .field("size", &self.size)
            .field("len", &self.data.len())
            .finish_non_exhaustive()
    }
}

impl FilePiece {
    /// The fields agree: a size within [`FILE_MAX`], a number below the count, exactly the piece's length.
    pub fn valid(&self) -> bool {
        file_piece_len(self.size, self.i) == Some(self.data.len())
    }
}

/// A certificate pin.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Pin(#[serde(with = "serde_bytes")] pub [u8; 32]);

/// Where the pins of a server start in its text form ([`MbxServer::to_spec`]): the `pin-sha256` of RFC 7469 (the
/// SHA-256 of the SubjectPublicKeyInfo in standard base64), as a URL fragment, comma-separated when there are two.
pub const PIN_FRAGMENT: &str = "#pin-sha256=";

impl MbxServer {
    /// The text form of a server, as the owner types it and the daemon keeps it: the URL, and for a self-signed
    /// server its pins, `https://host:port/#pin-sha256=BASE64[,BASE64]` (D-148). A server without pins is its URL.
    pub fn to_spec(&self) -> String {
        match &self.pin {
            Some(pins) if !pins.is_empty() => {
                let b64: Vec<String> = pins
                    .iter()
                    .map(|p| data_encoding::BASE64.encode(&p.0))
                    .collect();
                format!("{}{PIN_FRAGMENT}{}", self.url, b64.join(","))
            }
            _ => self.url.clone(),
        }
    }

    /// Parses [`Self::to_spec`]: a [`valid_url`], and after [`PIN_FRAGMENT`] one or two distinct pins of 32 bytes. Any
    /// other fragment, an empty or a third pin is `None`.
    pub fn from_spec(spec: &str) -> Option<Self> {
        let (url, pins) = match spec.split_once('#') {
            Some((url, _)) => {
                let list = spec[url.len()..].strip_prefix(PIN_FRAGMENT)?;
                let mut pins: Vec<Pin> = Vec::new();
                for b64 in list.split(',') {
                    let bytes = data_encoding::BASE64.decode(b64.as_bytes()).ok()?;
                    let pin = Pin(<[u8; 32]>::try_from(bytes).ok()?);
                    if !pins.contains(&pin) {
                        pins.push(pin);
                    }
                }
                if pins.is_empty() || pins.len() > MAX_PINS {
                    return None;
                }
                (url, Some(pins))
            }
            None => (spec, None),
        };
        valid_url(url).then(|| Self {
            url: url.to_string(),
            pin: pins,
        })
    }
}

impl MbxCap {
    /// The fields fit §4.4: the version, the epoch's bounds, `seed = null ⇔ servers = []`, at most three servers, each
    /// URL by [`valid_url`], at most two pins each and no empty pin list. Whether a URL's scheme and host are
    /// acceptable to write to is the daemon's policy, not the format's.
    pub fn valid(&self) -> bool {
        self.v == CAP_VERSION
            && self.epoch <= MAX_EPOCH
            && self.seed.is_none() == self.servers.is_empty()
            && self.servers.len() <= MAX_SERVERS
            && self.servers.iter().all(|s| {
                valid_url(&s.url)
                    && s.pin
                        .as_ref()
                        .is_none_or(|p| !p.is_empty() && p.len() <= MAX_PINS)
            })
    }
}

/// A server URL fits §4.4: ASCII, at most [`MAX_URL`] bytes, `https://` (or `http://`, which only a node's test mode
/// writes to, D-144), a non-empty host of letters, digits, `.`, `-`, `:`, `[`, `]` with an optional port, no user
/// information, query or fragment, and a path that is `/` or ends with `/`.
pub fn valid_url(url: &str) -> bool {
    if !url.is_ascii() || url.len() > MAX_URL {
        return false;
    }
    let Some(rest) = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
    else {
        return false;
    };
    let (host, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => return false,
    };
    !host.is_empty()
        && host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | ':' | '[' | ']'))
        && path.ends_with('/')
        && path
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '-' | '_' | '~'))
        && !path.contains("//")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{from_cbor, to_cbor};

    fn cap() -> MbxCap {
        MbxCap {
            v: 1,
            epoch: 3,
            seed: Some([7; 32]),
            servers: vec![MbxServer {
                url: "https://mbx.example.com/".into(),
                pin: None,
            }],
            grace_until: 1_790_000_000_000,
        }
    }

    #[test]
    fn the_announcement_has_the_wire_names_of_mailbox_4_4() {
        let c = cap();
        let back: MbxCap = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        assert_eq!(back, c);
        let v: ciborium::Value = from_cbor(&to_cbor(&c).unwrap()).unwrap();
        let keys: Vec<&str> = v
            .as_map()
            .unwrap()
            .iter()
            .map(|(k, _)| k.as_text().unwrap())
            .collect();
        assert_eq!(keys, ["v", "epoch", "seed", "servers", "grace_until"]);
        // The seed is a byte string, `null` when there is no mailbox
        let get = |v: &ciborium::Value, k: &str| {
            v.as_map()
                .unwrap()
                .iter()
                .find(|(kk, _)| kk.as_text() == Some(k))
                .map(|(_, v)| v.clone())
                .unwrap()
        };
        assert_eq!(get(&v, "seed").as_bytes().map(Vec::len), Some(32));
        let none = MbxCap {
            seed: None,
            servers: vec![],
            ..cap()
        };
        let v: ciborium::Value = from_cbor(&to_cbor(&none).unwrap()).unwrap();
        assert!(get(&v, "seed").is_null());
        // A missing seed is not the same as `null`, and unknown fields are refused
        assert!(
            from_cbor::<MbxCap>(
                &to_cbor(&ciborium::Value::Map(vec![
                    ("v".into(), 1.into()),
                    ("epoch".into(), 0.into()),
                    ("servers".into(), ciborium::Value::Array(vec![])),
                    ("grace_until".into(), 0.into()),
                ]))
                .unwrap()
            )
            .is_err()
        );
    }

    #[test]
    fn a_summary_frame_and_an_envelope_never_parse_as_each_other() {
        use crate::link::{AuditState, AuthorChain, LinkState, SyncSummary};
        let f = MbxFrame {
            sync: SyncSummary {
                v: 1,
                heads: vec![crate::MessageId([3; 32])],
                authors: vec![AuthorChain {
                    author: [1; 32],
                    count: 2,
                    tip: [9; 32],
                }],
                audit: AuditState::Ok,
                state: LinkState::Ok,
            },
        };
        let bytes = to_cbor(&f).unwrap();
        assert_eq!(from_cbor::<MbxFrame>(&bytes).unwrap(), f);
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let keys: Vec<&str> = v
            .as_map()
            .unwrap()
            .iter()
            .map(|(k, _)| k.as_text().unwrap())
            .collect();
        assert_eq!(keys, ["sync"]);
        assert!(from_cbor::<crate::Envelope>(&bytes).is_err());
        let env = crate::Envelope {
            id: crate::MessageId([4; 32]),
            core: vec![1, 2, 3],
            auth: None,
        };
        assert!(from_cbor::<MbxFrame>(&to_cbor(&env).unwrap()).is_err());
        // Nor does a group item parse as a summary, or the other way round
        let g = MbxGroup {
            group: crate::group::GroupItem {
                seq: 0,
                from: 0,
                frame: None,
                ack: 4,
                want: None,
            },
        };
        let gb = to_cbor(&g).unwrap();
        assert_eq!(from_cbor::<MbxGroup>(&gb).unwrap(), g);
        assert!(from_cbor::<MbxFrame>(&gb).is_err());
        assert!(from_cbor::<crate::Envelope>(&gb).is_err());
        assert!(from_cbor::<MbxGroup>(&bytes).is_err());
        // A resend batch (an array of envelopes) is not a frame either
        assert!(from_cbor::<MbxFrame>(&to_cbor(&vec![env.clone()]).unwrap()).is_err());
        // A file piece parses as none of them, and none of them as a piece
        let p = MbxFile {
            file: FilePiece {
                id: [5; 16],
                blob: [6; 32],
                size: 10,
                i: 0,
                data: vec![1; 10],
            },
        };
        let pb = to_cbor(&p).unwrap();
        assert_eq!(from_cbor::<MbxFile>(&pb).unwrap(), p);
        for other in [&bytes, &gb, &to_cbor(&env).unwrap()] {
            assert!(from_cbor::<MbxFile>(other).is_err());
        }
        assert!(from_cbor::<MbxFrame>(&pb).is_err());
        assert!(from_cbor::<MbxGroup>(&pb).is_err());
        assert!(from_cbor::<crate::Envelope>(&pb).is_err());
        // A call message parses as none of them, and none of them as a call message
        let c = MbxCall {
            call: crate::call::CallMessage::RelayRevoke { id: "r1".into() },
        };
        let cb = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<MbxCall>(&cb).unwrap(), c);
        for other in [&bytes, &gb, &pb, &to_cbor(&env).unwrap()] {
            assert!(from_cbor::<MbxCall>(other).is_err());
        }
        assert!(from_cbor::<MbxFrame>(&cb).is_err());
        assert!(from_cbor::<MbxGroup>(&cb).is_err());
        assert!(from_cbor::<MbxFile>(&cb).is_err());
        assert!(from_cbor::<crate::Envelope>(&cb).is_err());
        // A feature list (D-211) parses as none of them, and none of them as a feature list
        let f = MbxFeatures {
            features: vec!["react/0".into(), "mbx/1".into()],
        };
        let fb = to_cbor(&f).unwrap();
        assert_eq!(from_cbor::<MbxFeatures>(&fb).unwrap(), f);
        for other in [&bytes, &gb, &pb, &cb, &to_cbor(&env).unwrap()] {
            assert!(from_cbor::<MbxFeatures>(other).is_err());
        }
        assert!(from_cbor::<MbxFrame>(&fb).is_err());
        assert!(from_cbor::<MbxGroup>(&fb).is_err());
        assert!(from_cbor::<MbxFile>(&fb).is_err());
        assert!(from_cbor::<MbxCall>(&fb).is_err());
        assert!(from_cbor::<crate::Envelope>(&fb).is_err());
    }

    #[test]
    fn file_pieces_cover_the_ciphertext_and_fit_a_mailbox_blob() {
        assert_eq!(file_pieces(0), None);
        assert_eq!(file_pieces(1), Some(1));
        assert_eq!(file_pieces(FILE_PIECE as u64), Some(1));
        assert_eq!(file_pieces(FILE_PIECE as u64 + 1), Some(2));
        assert_eq!(file_pieces(FILE_MAX), Some(356));
        assert_eq!(file_pieces(FILE_MAX + 1), None);
        assert_eq!(file_piece_len(FILE_PIECE as u64 + 1, 1), Some(1));
        assert_eq!(file_piece_len(FILE_PIECE as u64 + 1, 2), None);
        let full = FilePiece {
            id: [0xff; 16],
            blob: [0xff; 32],
            size: FILE_MAX,
            i: 355,
            data: vec![0xff; file_piece_len(FILE_MAX, 355).unwrap()],
        };
        assert!(full.valid());
        assert!(
            !FilePiece {
                data: vec![0; 3],
                ..full.clone()
            }
            .valid()
        );
        assert!(
            !FilePiece {
                i: 356,
                ..full.clone()
            }
            .valid()
        );
        // The largest frame leaves room for the ratchet's header within the 81,920-byte bucket (4 bytes of padding
        // length and 1 of the e2e type besides): the libsignal message adds about 100 bytes and the post-quantum
        // ratchet's piece a few hundred, checked again on every put
        let big = to_cbor(&MbxFile {
            file: FilePiece {
                data: vec![0xff; FILE_PIECE],
                i: 0,
                ..full
            },
        })
        .unwrap();
        assert!(big.len() + 2048 + 5 <= 81_920, "{}", big.len());
    }

    #[test]
    fn a_server_with_pins_round_trips_through_its_text_form() {
        let plain = MbxServer::from_spec("https://mbx.example.com/").unwrap();
        assert_eq!(plain.pin, None);
        assert_eq!(plain.to_spec(), "https://mbx.example.com/");
        let one = MbxServer {
            url: "https://203.0.113.7:8443/".into(),
            pin: Some(vec![Pin([0xfb; 32])]),
        };
        let spec = one.to_spec();
        assert_eq!(
            spec,
            "https://203.0.113.7:8443/#pin-sha256=+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/v7+/s="
        );
        assert_eq!(MbxServer::from_spec(&spec).unwrap(), one);
        let two = MbxServer {
            pin: Some(vec![Pin([1; 32]), Pin([2; 32])]),
            ..one.clone()
        };
        assert_eq!(MbxServer::from_spec(&two.to_spec()).unwrap(), two);
        let b = data_encoding::BASE64.encode(&[1; 32]);
        for bad in [
            "https://mbx.example.com/#".to_string(),
            "https://mbx.example.com/#pin-sha256=".to_string(),
            "https://mbx.example.com/#other".to_string(),
            format!("https://mbx.example.com/#pin-sha256={b},"),
            format!(
                "https://mbx.example.com/#pin-sha256={b},{b2},{b3}",
                b2 = data_encoding::BASE64.encode(&[2; 32]),
                b3 = data_encoding::BASE64.encode(&[3; 32])
            ),
            format!(
                "https://mbx.example.com/#pin-sha256={}",
                data_encoding::BASE64.encode(&[1; 31])
            ),
            format!("https://mbx.example.com#pin-sha256={b}"),
            "ftp://mbx.example.com/".to_string(),
        ] {
            assert!(MbxServer::from_spec(&bad).is_none(), "{bad}");
        }
        // The same pin twice is one pin
        assert_eq!(
            MbxServer::from_spec(&format!("https://mbx.example.com/#pin-sha256={b},{b}"))
                .unwrap()
                .pin
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn an_announcement_out_of_bounds_is_not_valid() {
        assert!(cap().valid());
        let bad = [
            MbxCap { v: 2, ..cap() },
            MbxCap {
                epoch: MAX_EPOCH + 1,
                ..cap()
            },
            MbxCap {
                seed: None,
                ..cap()
            },
            MbxCap {
                servers: vec![],
                ..cap()
            },
            MbxCap {
                servers: vec![cap().servers[0].clone(); 4],
                ..cap()
            },
            MbxCap {
                servers: vec![MbxServer {
                    url: "https://mbx.example.com/".into(),
                    pin: Some(vec![]),
                }],
                ..cap()
            },
            MbxCap {
                servers: vec![MbxServer {
                    url: "https://mbx.example.com/".into(),
                    pin: Some(vec![Pin([1; 32]); 3]),
                }],
                ..cap()
            },
        ];
        for c in bad {
            assert!(!c.valid(), "{c:?}");
        }
        let none = MbxCap {
            seed: None,
            servers: vec![],
            ..cap()
        };
        assert!(none.valid());
    }

    #[test]
    fn server_urls_are_plain_https_bases() {
        for ok in [
            "https://mbx.example.com/",
            "https://mbx.example.com:8443/antenna/",
            "https://[2001:db8::1]/",
            "http://127.0.0.1:4000/",
        ] {
            assert!(valid_url(ok), "{ok}");
        }
        for bad in [
            "https://mbx.example.com",
            "ftp://mbx.example.com/",
            "https://user@mbx.example.com/",
            "https://mbx.example.com/?q=1",
            "https://mbx.example.com/#x",
            "https:///",
            "https://mbx.exämple.com/",
            "https://mbx.example.com/a b/",
            "https://mbx.example.com//",
            &format!("https://{}.example.com/", "a".repeat(250)),
        ] {
            assert!(!valid_url(bad), "{bad}");
        }
    }
}

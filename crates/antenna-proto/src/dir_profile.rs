// SPDX-License-Identifier: Apache-2.0
//! The public profile of an `@name` (`docs/DIRECTORY.md` §2, D-207; experimental with D-171): the name the person
//! gives themselves, whether the name is a person or an agent, and a small picture, signed by the name's record key
//! `ek_U` and served by the directory next to the record, so "Find by username" can show who someone is before they
//! are a contact (as Telegram shows a public profile photo).
//!
//! The profile is the person's own word, like a contact's name (D-185) or picture (D-115): display only, never an
//! identity check, never a permission. A client checks the signature under the endpoint key of the name's record it
//! already checked; the picture is never shown as sent: the receiving node decodes it in its file check and shows only
//! the JPEG it makes from the rebuilt pixels.
//!
//! Formats and labels only; the signatures are the daemon's and `antenna-server`'s (`ed25519-dalek`, `verify_strict`).
//! Canonical CBOR as everything of the directory ([`crate::directory`]).

use serde::{Deserialize, Serialize};

use crate::directory::{self, DirError, NameError, decode_canonical, normalize_name};
use crate::to_cbor;

/// Version of the profile format.
pub const VERSION: u64 = 1;
/// The path of a profile under the directory's API: `GET|PUT|DELETE /dir/v1/profile/<name>`.
pub const PROFILE_PATH: &str = "/dir/v1/profile/";
/// The longest display name, bytes (the rule of a contact's own name, D-185).
pub const MAX_DISPLAY: usize = crate::profile::MAX_NAME;
/// The largest picture, bytes: a JPEG of about [`PICTURE_SIDE`] pixels.
pub const MAX_PICTURE: usize = 24 * 1024;
/// The side of the picture a node makes for its profile, pixels.
pub const PICTURE_SIDE: u32 = 256;
/// Largest profile ([`DirProfile`]) in bytes.
pub const MAX_PROFILE: usize = 25 * 1024;
/// Largest signed profile ([`SignedProfile`]): also the largest `PUT` body.
pub const MAX_SIGNED_PROFILE: usize = MAX_PROFILE + 128;
/// A profile lookup's answer, a hit or a miss, is exactly this many bytes.
pub const PROFILE_BODY: usize = 26 * 1024;
/// Profile writes (`PUT` and `DELETE`) per client per hour.
pub const WRITES_PER_HOUR: u32 = 30;
/// `kind` of a person's name.
pub const KIND_PERSON: &str = "person";
/// `kind` of an agent's name (a service node, D-180).
pub const KIND_AGENT: &str = "agent";

/// Domain-separation labels.
pub mod label {
    /// What the name's key signs for a profile: `"x/dir/v1/profile" ‖ profile`.
    pub const PROFILE: &[u8] = b"x/dir/v1/profile";
    /// What the name's key signs to delete its profile: `"x/dir/v1/profile-delete" ‖ name ‖ u64be(seq)`.
    pub const DELETE: &[u8] = b"x/dir/v1/profile-delete";
}

/// `dir-profile`: who the owner of a name says they are.
///
/// `Debug` shows neither the name nor the display name nor the picture (D-160: a server never logs them).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirProfile {
    /// [`VERSION`].
    pub v: u64,
    /// The name in canonical form; the same as the record's.
    pub name: String,
    /// The name the person gives themselves, 1…[`MAX_DISPLAY`] bytes (D-185's rules); absent when they gave none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<String>,
    /// [`KIND_PERSON`] or [`KIND_AGENT`].
    pub kind: String,
    /// A drawn picture of the bundled catalog by id (`set1/fox`, PROTOCOL §25); never together with `picture`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub drawn: Option<String>,
    /// A photo: a baseline JPEG of 1…[`MAX_PICTURE`] bytes; never together with `drawn`.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    pub picture: Option<Vec<u8>>,
    /// Increases with every change of this key's profile, its deletions included.
    pub seq: u64,
    /// Unix seconds when this version was signed.
    pub created: u64,
}

impl std::fmt::Debug for DirProfile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DirProfile")
            .field("kind", &self.kind)
            .field("picture_len", &self.picture.as_ref().map(Vec::len))
            .field("seq", &self.seq)
            .field("created", &self.created)
            .finish_non_exhaustive()
    }
}

/// Whether `bytes` look like a whole JPEG: the start-of-image marker and a frame marker at the start, the end-of-image
/// marker at the end. A shape check only: the receiving node decodes it in its file check, never here.
pub fn jpeg_shape(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && bytes.starts_with(&[0xff, 0xd8, 0xff]) && bytes.ends_with(&[0xff, 0xd9])
}

impl DirProfile {
    /// The canonical CBOR: what is signed and sent.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_PROFILE {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly and checks the fields ([`Self::check`]).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        let p: Self = decode_canonical(bytes, MAX_PROFILE)?;
        p.check()?;
        Ok(p)
    }

    /// The version, the name in canonical form, the display name's rules, the kind, at most one picture, a drawn id
    /// of the catalog's shape, a photo's size and JPEG shape. Time and `seq` are the directory's and the client's.
    pub fn check(&self) -> Result<(), DirError> {
        if self.v != VERSION {
            return Err(DirError::Version);
        }
        let name = normalize_name(&self.name).map_err(DirError::Name)?;
        if name != self.name {
            return Err(DirError::Name(NameError::BadCharacter));
        }
        let field = |what: &str| Err(DirError::Codec(format!("profile: {what}")));
        if let Some(d) = &self.display
            && (d.is_empty() || d.len() > MAX_DISPLAY || !crate::profile::valid_name(d))
        {
            return field("display");
        }
        if self.kind != KIND_PERSON && self.kind != KIND_AGENT {
            return field("kind");
        }
        if self.drawn.is_some() && self.picture.is_some() {
            return field("both a drawn picture and a photo");
        }
        if let Some(id) = &self.drawn
            && !crate::picture::valid_drawn_id(id)
        {
            return field("drawn");
        }
        if let Some(p) = &self.picture
            && (p.len() > MAX_PICTURE || !jpeg_shape(p))
        {
            return field("picture");
        }
        Ok(())
    }
}

/// `{ "profile": bstr, "sig": bstr .size 64 }`: a profile and the Ed25519 signature of the name's record key over
/// [`profile_signing_bytes`] of exactly those bytes. Also the body of `PUT /dir/v1/profile/<name>`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedProfile {
    /// The canonical CBOR of a [`DirProfile`].
    #[serde(with = "serde_bytes")]
    pub profile: Vec<u8>,
    /// The signature.
    #[serde(with = "serde_bytes")]
    pub sig: [u8; 64],
}

impl std::fmt::Debug for SignedProfile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SignedProfile")
            .field("profile_len", &self.profile.len())
            .finish_non_exhaustive()
    }
}

impl SignedProfile {
    /// The canonical CBOR.
    pub fn encode(&self) -> Result<Vec<u8>, DirError> {
        let b = to_cbor(self)?;
        if b.len() > MAX_SIGNED_PROFILE {
            return Err(DirError::TooLarge);
        }
        Ok(b)
    }

    /// Decodes strictly; the profile inside is decoded by [`Self::profile`].
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        decode_canonical(bytes, MAX_SIGNED_PROFILE)
    }

    /// The profile inside, decoded and checked.
    pub fn profile(&self) -> Result<DirProfile, DirError> {
        DirProfile::decode(&self.profile)
    }

    /// The bytes the signature covers.
    pub fn signing_bytes(&self) -> Vec<u8> {
        profile_signing_bytes(&self.profile)
    }
}

/// `"x/dir/v1/profile" ‖ profile_cbor`.
pub fn profile_signing_bytes(profile_cbor: &[u8]) -> Vec<u8> {
    let mut m = Vec::with_capacity(label::PROFILE.len() + profile_cbor.len());
    m.extend_from_slice(label::PROFILE);
    m.extend_from_slice(profile_cbor);
    m
}

/// `"x/dir/v1/profile-delete" ‖ name ‖ u64be(seq)`: what the name's key signs to delete its profile. The body of the
/// `DELETE` is a [`directory::DeleteRequest`] with this signature; `seq` is higher than the stored profile's.
pub fn delete_signing_bytes(name: &str, seq: u64) -> Vec<u8> {
    let mut m = Vec::with_capacity(label::DELETE.len() + name.len() + 8);
    m.extend_from_slice(label::DELETE);
    m.extend_from_slice(name.as_bytes());
    m.extend_from_slice(&seq.to_be_bytes());
    m
}

/// A profile lookup that found one (HTTP 200), [`PROFILE_BODY`] bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProfileHit {
    /// The profile as its key signed it.
    pub signed: SignedProfile,
    /// Zeros to [`PROFILE_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

/// A profile lookup that found none (HTTP 404), the same size.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProfileMiss {
    /// `"unknown"`.
    pub error: String,
    /// Zeros to [`PROFILE_BODY`] bytes.
    #[serde(with = "serde_bytes")]
    pub pad: Vec<u8>,
}

impl ProfileHit {
    /// The body of a hit.
    pub fn encode_padded(signed: &SignedProfile) -> Result<Vec<u8>, DirError> {
        directory::pad_body(PROFILE_BODY, |n| {
            Ok(to_cbor(&ProfileHit {
                signed: signed.clone(),
                pad: vec![0; n],
            })?)
        })
    }

    /// Decodes a hit strictly ([`PROFILE_BODY`] bytes, canonical, a zero pad).
    pub fn decode(bytes: &[u8]) -> Result<Self, DirError> {
        if bytes.len() != PROFILE_BODY {
            return Err(DirError::Codec(format!("{} bytes", bytes.len())));
        }
        let h: Self = decode_canonical(bytes, PROFILE_BODY)?;
        if h.pad.iter().any(|b| *b != 0) {
            return Err(DirError::NotCanonical);
        }
        Ok(h)
    }
}

impl ProfileMiss {
    /// The body of a miss.
    pub fn encode_padded() -> Result<Vec<u8>, DirError> {
        directory::pad_body(PROFILE_BODY, |n| {
            Ok(to_cbor(&ProfileMiss {
                error: directory::LookupMiss::UNKNOWN.to_string(),
                pad: vec![0; n],
            })?)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::directory::DeleteRequest;

    fn jpeg(n: usize) -> Vec<u8> {
        let mut b = vec![0x42; n];
        b[..3].copy_from_slice(&[0xff, 0xd8, 0xff]);
        b[n - 2..].copy_from_slice(&[0xff, 0xd9]);
        b
    }

    fn profile() -> DirProfile {
        DirProfile {
            v: 1,
            name: "alice_01".into(),
            display: Some("Alice Liddell".into()),
            kind: KIND_PERSON.into(),
            drawn: None,
            picture: Some(jpeg(1000)),
            seq: 3,
            created: 1_800_000_000,
        }
    }

    #[test]
    fn the_largest_profile_fits_every_limit() {
        let p = DirProfile {
            name: "x".repeat(directory::NAME_MAX),
            display: Some("é".repeat(MAX_DISPLAY / 2)),
            kind: KIND_AGENT.into(),
            picture: Some(jpeg(MAX_PICTURE)),
            seq: u64::MAX >> 1,
            created: u64::MAX,
            ..profile()
        };
        let b = p.encode().unwrap();
        assert_eq!(DirProfile::decode(&b).unwrap(), p);
        let s = SignedProfile {
            profile: b,
            sig: [9; 64],
        };
        let sb = s.encode().unwrap();
        assert!(sb.len() <= MAX_SIGNED_PROFILE, "{}", sb.len());
        let hit = ProfileHit::encode_padded(&s).unwrap();
        assert_eq!(hit.len(), PROFILE_BODY);
        assert_eq!(ProfileHit::decode(&hit).unwrap().signed, s);
        assert_eq!(ProfileMiss::encode_padded().unwrap().len(), PROFILE_BODY);
        // A hit of a profile with nothing but the kind is as long as the largest
        let bare = DirProfile {
            display: None,
            picture: None,
            ..profile()
        };
        let s = SignedProfile {
            profile: bare.encode().unwrap(),
            sig: [9; 64],
        };
        assert_eq!(ProfileHit::encode_padded(&s).unwrap().len(), PROFILE_BODY);
    }

    #[test]
    fn the_fields_keep_their_rules() {
        assert!(profile().check().is_ok());
        let drawn = DirProfile {
            drawn: Some("set1/fox".into()),
            picture: None,
            ..profile()
        };
        assert!(drawn.check().is_ok());
        let bad = |p: DirProfile| {
            p.check().is_err() && DirProfile::decode(&to_cbor(&p).unwrap()).is_err()
        };
        assert!(bad(DirProfile { v: 2, ..profile() }));
        assert!(bad(DirProfile {
            name: "Alice_01".into(),
            ..profile()
        }));
        assert!(bad(DirProfile {
            name: "admin".into(),
            ..profile()
        }));
        let long = "x".repeat(MAX_DISPLAY + 1);
        for d in ["", " Alice", "a\u{202E}b", "line\nbreak", long.as_str()] {
            assert!(
                bad(DirProfile {
                    display: Some(d.into()),
                    ..profile()
                }),
                "{d:?}"
            );
        }
        assert!(bad(DirProfile {
            kind: "robot".into(),
            ..profile()
        }));
        assert!(bad(DirProfile {
            drawn: Some("set1/fox".into()),
            ..profile()
        }));
        assert!(bad(DirProfile {
            drawn: Some("../fox".into()),
            picture: None,
            ..profile()
        }));
        assert!(bad(DirProfile {
            picture: Some(jpeg(MAX_PICTURE + 1)),
            ..profile()
        }));
        // A PNG is not a JPEG; a JPEG cut short has no end marker
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.extend_from_slice(&[0; 100]);
        assert!(bad(DirProfile {
            picture: Some(png),
            ..profile()
        }));
        assert!(bad(DirProfile {
            picture: Some(jpeg(1000)[..900].to_vec()),
            ..profile()
        }));
    }

    #[test]
    fn decoding_is_strict() {
        let b = profile().encode().unwrap();
        assert_eq!(DirProfile::decode(&b).unwrap(), profile());
        let mut t = b.clone();
        t.push(0);
        assert!(DirProfile::decode(&t).is_err());
        #[derive(Serialize)]
        struct Extra<'a> {
            #[serde(flatten)]
            p: &'a DirProfile,
            more: u8,
        }
        let e = to_cbor(&Extra {
            p: &profile(),
            more: 1,
        })
        .unwrap();
        assert!(DirProfile::decode(&e).is_err());
        assert_eq!(
            DirProfile::decode(&vec![0; MAX_PROFILE + 1]),
            Err(DirError::TooLarge)
        );
        assert!(
            DirProfile {
                picture: Some(jpeg(MAX_PROFILE)),
                ..profile()
            }
            .encode()
            .is_err()
        );
        let s = SignedProfile {
            profile: b,
            sig: [5; 64],
        };
        let sb = s.encode().unwrap();
        assert_eq!(SignedProfile::decode(&sb).unwrap(), s);
        assert_eq!(s.profile().unwrap(), profile());
        let mut t = sb.clone();
        t.push(0);
        assert!(SignedProfile::decode(&t).is_err());
        // A padded hit with a non-zero pad byte
        let mut hit = ProfileHit::encode_padded(&s).unwrap();
        let last = hit.len() - 1;
        hit[last] = 1;
        assert!(ProfileHit::decode(&hit).is_err());
    }

    /// The labels differ from the record's and the card's, so no signature of one is ever valid for another.
    #[test]
    fn signing_bytes_are_domain_separated() {
        let p = profile().encode().unwrap();
        let m = profile_signing_bytes(&p);
        assert!(m.starts_with(b"x/dir/v1/profile") && m.ends_with(&p));
        assert_ne!(m, directory::record_signing_bytes(&p));
        assert_ne!(m, crate::request::card_signing_bytes(&p));
        assert_eq!(
            delete_signing_bytes("alice_01", 8),
            [&b"x/dir/v1/profile-deletealice_01"[..], &8u64.to_be_bytes()].concat()
        );
        assert_ne!(
            delete_signing_bytes("alice_01", 8),
            directory::delete_signing_bytes("alice_01", 8)
        );
        let del = DeleteRequest {
            seq: 8,
            sig: [1; 64],
        }
        .encode()
        .unwrap();
        assert!(del.len() <= directory::MAX_DELETE_BODY);
    }
}

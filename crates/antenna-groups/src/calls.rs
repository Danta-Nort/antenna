// SPDX-License-Identifier: AGPL-3.0-only
//! Keys for group calls: SFrame (RFC 9605) keyed from the group's MLS exporter (RFC 9420 §8.5) exactly as RFC 9605
//! §5.2 says, and the exporter itself under this application's own label namespace (D-202,
//! `docs/proposals/GROUP-CALLS-READY.md`).
//!
//! The key schedule only: no frame is encrypted here, and nothing here decides who may join a call. Per epoch:
//! - `base_key = MLS-Exporter("SFrame 1.0 Base Key", "", AEAD.Nk)` (RFC 9605 §5.2), the same on every member that
//!   holds the epoch, and on nobody else: a member removed by a commit, or one that never received the epoch, cannot
//!   compute it (RFC 9420 §8);
//! - each member's KIDs: `KID = (context << (S + E)) + (leaf_index << E) + (epoch % (1 << E))` with [`KID_EPOCH_BITS`]
//!   as `E` and `S` the bits of the tree's width ([`CallKeys::index_bits`]);
//! - the key and salt of one KID: `derive_key_salt(KID, base_key)` of RFC 9605 §4.4.2 ([`derive_key_salt`]), checked
//!   against the RFC's own test vectors (Appendix C.3).
//!
//! Every KDF call goes to the group's openmls crypto provider (RustCrypto `hkdf`, `sha2`), the same code that runs
//! the MLS key schedule: nothing cryptographic is written here (SPEC §7, §15).

use openmls_traits::OpenMlsProvider;
use openmls_traits::crypto::OpenMlsCrypto;
use openmls_traits::types::HashType;
use zeroize::Zeroizing;

use crate::error::{Error, Result, code};
use crate::group::{Group, member_id_of};
use crate::{MemberId, provider};

/// The exporter label of RFC 9605 §5.2.
pub const SFRAME_BASE_KEY_LABEL: &str = "SFrame 1.0 Base Key";
/// Every label [`Group::export_secret`] takes starts with this, so no caller can export a secret under a label a
/// standard gives a meaning to (RFC 9605's above, or any other protocol's that rides on MLS).
pub const EXPORT_NAMESPACE: &str = "antenna/";
/// The longest secret [`Group::export_secret`] returns, in bytes.
pub const EXPORT_MAX: usize = 64;
/// `E` of RFC 9605 §5.2: the low bits of the epoch in a KID. 16 epochs can be told apart at a time, so a receiver
/// drops an epoch's keys when a new epoch with the same low bits arrives, as the RFC says.
pub const KID_EPOCH_BITS: u32 = 4;
/// Length of [`CallKeys::fingerprint`] in bytes: enough to compare two nodes' keys, too short to matter as key
/// material.
pub const FINGERPRINT_LEN: usize = 8;
/// The HKDF `info` of [`CallKeys::fingerprint`]. RFC 9605 §4.4.2 expands the same PRK only with labels that start
/// with `SFrame 1.0 Secret `, so this output is independent of every key and salt.
const FINGERPRINT_INFO: &[u8] = b"antenna/sframe/0 fingerprint";

/// The SFrame cipher suites of RFC 9605 §4.5 (registry of §8.1). The key schedule supports all five; which one a call
/// uses is the call's choice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SframeSuite {
    /// `AES_128_CTR_HMAC_SHA256_80` (0x0001).
    Aes128CtrHmacSha256_80,
    /// `AES_128_CTR_HMAC_SHA256_64` (0x0002).
    Aes128CtrHmacSha256_64,
    /// `AES_128_CTR_HMAC_SHA256_32` (0x0003).
    Aes128CtrHmacSha256_32,
    /// `AES_128_GCM_SHA256_128` (0x0004): the default here (full-length tag, AES-GCM in every WebRTC stack).
    Aes128GcmSha256_128,
    /// `AES_256_GCM_SHA512_128` (0x0005).
    Aes256GcmSha512_128,
}

impl SframeSuite {
    /// The suite a call uses when it names none.
    pub const DEFAULT: SframeSuite = SframeSuite::Aes128GcmSha256_128;

    /// The registry code point.
    pub fn code(self) -> u16 {
        match self {
            SframeSuite::Aes128CtrHmacSha256_80 => 0x0001,
            SframeSuite::Aes128CtrHmacSha256_64 => 0x0002,
            SframeSuite::Aes128CtrHmacSha256_32 => 0x0003,
            SframeSuite::Aes128GcmSha256_128 => 0x0004,
            SframeSuite::Aes256GcmSha512_128 => 0x0005,
        }
    }

    /// The suite with this code point.
    pub fn from_code(code: u16) -> Result<Self> {
        let all = [
            SframeSuite::Aes128CtrHmacSha256_80,
            SframeSuite::Aes128CtrHmacSha256_64,
            SframeSuite::Aes128CtrHmacSha256_32,
            SframeSuite::Aes128GcmSha256_128,
            SframeSuite::Aes256GcmSha512_128,
        ];
        all.into_iter().find(|s| s.code() == code).ok_or_else(|| {
            Error::new(
                code::UNSUPPORTED_SUITE,
                format!("SFrame cipher suite {code:#06x}"),
            )
        })
    }

    /// `AEAD.Nk`, the key length (RFC 9605 Table 1; for the CTR suites the encryption and the HMAC key together).
    pub fn nk(self) -> usize {
        match self {
            SframeSuite::Aes128CtrHmacSha256_80
            | SframeSuite::Aes128CtrHmacSha256_64
            | SframeSuite::Aes128CtrHmacSha256_32 => 48,
            SframeSuite::Aes128GcmSha256_128 => 16,
            SframeSuite::Aes256GcmSha512_128 => 32,
        }
    }

    /// `AEAD.Nn`, the nonce length.
    pub fn nn(self) -> usize {
        12
    }

    fn hash(self) -> HashType {
        match self {
            SframeSuite::Aes256GcmSha512_128 => HashType::Sha2_512,
            _ => HashType::Sha2_256,
        }
    }
}

/// The key and salt of one KID (RFC 9605 §4.4.2). Zeroized on drop; `Debug` shows neither.
pub struct SframeKeys {
    /// `sframe_key`, `AEAD.Nk` bytes.
    pub key: Zeroizing<Vec<u8>>,
    /// `sframe_salt`, `AEAD.Nn` bytes.
    pub salt: Zeroizing<Vec<u8>>,
}

impl std::fmt::Debug for SframeKeys {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SframeKeys(..)")
    }
}

/// `derive_key_salt(KID, base_key)` of RFC 9605 §4.4.2: `sframe_secret = HKDF-Extract("", base_key)`, then the key and
/// the salt expanded under `"SFrame 1.0 Secret key " + KID + cipher_suite` and `"SFrame 1.0 Secret salt " + KID +
/// cipher_suite` (the KID as 8 bytes and the suite as 2 bytes, big-endian), with the suite's hash.
pub fn derive_key_salt(suite: SframeSuite, kid: u64, base_key: &[u8]) -> Result<SframeKeys> {
    let crypto = provider::crypto();
    let secret = crypto
        .hkdf_extract(suite.hash(), b"", base_key)
        .map_err(|e| Error::internal("hkdf extract", e))?;
    let label = |prefix: &[u8]| {
        let mut l = prefix.to_vec();
        l.extend_from_slice(&kid.to_be_bytes());
        l.extend_from_slice(&suite.code().to_be_bytes());
        l
    };
    let expand = |info: &[u8], len: usize| {
        crypto
            .hkdf_expand(suite.hash(), secret.as_slice(), info, len)
            .map(|okm| Zeroizing::new(okm.as_slice().to_vec()))
            .map_err(|e| Error::internal("hkdf expand", e))
    };
    Ok(SframeKeys {
        key: expand(&label(b"SFrame 1.0 Secret key "), suite.nk())?,
        salt: expand(&label(b"SFrame 1.0 Secret salt "), suite.nn())?,
    })
}

/// The parts of an MLS sender's KID (RFC 9605 §5.2, Figure 8).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KidParts {
    /// The sender's context value (0 gives the shortest KID).
    pub context: u64,
    /// The sender's MLS leaf index.
    pub index: u32,
    /// The low [`KID_EPOCH_BITS`] bits of the epoch.
    pub epoch_low: u64,
}

fn check_bits(index_bits: u32) -> Result<()> {
    if index_bits > 32 {
        return Err(Error::new(code::NOT_ALLOWED, "KID index bits over 32"));
    }
    Ok(())
}

/// `KID = (context << (S + E)) + (index << E) + (epoch % (1 << E))` (RFC 9605 §5.2) with `S = index_bits` and
/// `E =` [`KID_EPOCH_BITS`]. Refuses an index that does not fit in `S` bits and a context that does not fit in the
/// remaining `64 - S - E`: either would make two senders' KIDs collide.
pub fn kid(context: u64, index: u32, epoch: u64, index_bits: u32) -> Result<u64> {
    check_bits(index_bits)?;
    let e = KID_EPOCH_BITS;
    if u64::from(index) >> index_bits != 0 {
        return Err(Error::new(
            code::NOT_ALLOWED,
            "leaf index does not fit the KID's index bits",
        ));
    }
    // At most 36 bits (check_bits): the shifts below stay inside a u64
    let shift = index_bits + e;
    if context >> (64 - shift) != 0 {
        return Err(Error::new(
            code::NOT_ALLOWED,
            "KID context does not fit the bits left",
        ));
    }
    Ok((context << shift) | (u64::from(index) << e) | (epoch & ((1 << e) - 1)))
}

/// Splits a KID made by [`kid`] with the same `index_bits`.
pub fn split_kid(kid: u64, index_bits: u32) -> Result<KidParts> {
    check_bits(index_bits)?;
    let e = KID_EPOCH_BITS;
    let index = (kid >> e) & ((1u64 << index_bits) - 1);
    Ok(KidParts {
        context: kid >> (index_bits + e),
        index: u32::try_from(index).map_err(|_| Error::new(code::MALFORMED, "KID index"))?,
        epoch_low: kid & ((1 << e) - 1),
    })
}

/// `S` of RFC 9605 §5.2: the smallest number of bits with `width <= 1 << S`. `width` is the tree's leaf count (the
/// highest leaf index + 1), not the member count: a removed member leaves a blank leaf, and the indices of those after
/// it do not move.
fn index_bits(width: u64) -> u32 {
    if width <= 1 {
        0
    } else {
        64 - (width - 1).leading_zeros()
    }
}

/// One member in [`CallKeys`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallMember {
    /// The member ID.
    pub member: MemberId,
    /// Its MLS leaf index: the `index` of its KIDs.
    pub index: u32,
    /// Its KID with context 0 in this epoch.
    pub kid: u64,
}

/// A group's call keys for the current epoch: the public part (epoch, members, KIDs) and the SFrame `base_key`.
/// Holds a secret: not `Clone`, zeroized on drop, and `Debug` shows only the epoch.
pub struct CallKeys {
    /// The group ID.
    pub group_id: Vec<u8>,
    /// The MLS epoch these keys belong to.
    pub epoch: u64,
    /// The SFrame cipher suite the key was derived for.
    pub suite: SframeSuite,
    /// `S`: the bits of the leaf index in a KID this epoch.
    pub index_bits: u32,
    /// This node's leaf index: it encrypts only with KIDs of this index (RFC 9605 §4.4.1: a key encrypts for one
    /// sender only).
    pub own_index: u32,
    /// The members of the epoch in leaf order, this node included.
    pub members: Vec<CallMember>,
    base_key: Zeroizing<Vec<u8>>,
}

impl std::fmt::Debug for CallKeys {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "CallKeys(epoch {}, ..)", self.epoch)
    }
}

impl CallKeys {
    /// The SFrame `base_key` of the epoch. A secret: it goes to the process that encrypts frames, never into a log, a
    /// command line or an event.
    pub fn base_key(&self) -> &[u8] {
        &self.base_key
    }

    /// A member's KID with `context` in this epoch.
    pub fn kid(&self, index: u32, context: u64) -> Result<u64> {
        kid(context, index, self.epoch, self.index_bits)
    }

    /// True when `kid` is one of this node's in this epoch: the keys this node may encrypt with. Every other KID of
    /// the epoch is decrypt-only here.
    pub fn is_own_kid(&self, kid: u64) -> bool {
        split_kid(kid, self.index_bits).is_ok_and(|p| {
            p.index == self.own_index && p.epoch_low == self.epoch & ((1 << KID_EPOCH_BITS) - 1)
        })
    }

    /// The key and salt of `kid` (RFC 9605 §4.4.2).
    pub fn sender_keys(&self, kid: u64) -> Result<SframeKeys> {
        derive_key_salt(self.suite, kid, &self.base_key)
    }

    /// A short value two nodes compare to see that they hold the same `base_key` (the same group, epoch and suite):
    /// `HKDF-Expand(HKDF-Extract("", base_key), "antenna/sframe/0 fingerprint", 8)` with the suite's hash. Safe to
    /// show and log; it reveals nothing usable about the key.
    pub fn fingerprint(&self) -> Result<[u8; FINGERPRINT_LEN]> {
        let crypto = provider::crypto();
        let prk = crypto
            .hkdf_extract(self.suite.hash(), b"", &self.base_key)
            .map_err(|e| Error::internal("hkdf extract", e))?;
        let okm = crypto
            .hkdf_expand(
                self.suite.hash(),
                prk.as_slice(),
                FINGERPRINT_INFO,
                FINGERPRINT_LEN,
            )
            .map_err(|e| Error::internal("hkdf expand", e))?;
        okm.as_slice()
            .try_into()
            .map_err(|_| Error::internal("fingerprint", "length"))
    }
}

impl Group {
    /// RFC 9420 §8.5 `MLS-Exporter(label, context', len)` of the current epoch, for this application's own uses.
    /// `label` must start with [`EXPORT_NAMESPACE`]; `context'` is `len(group_id) (u16) || group_id || epoch (u64) ||
    /// context`, all big-endian, so the purpose, the group and the epoch are named in the input as well as in the
    /// exporter secret itself. A node that left or was removed gets `group_inactive`.
    pub fn export_secret(
        &self,
        label: &str,
        context: &[u8],
        len: usize,
    ) -> Result<Zeroizing<Vec<u8>>> {
        if !label.starts_with(EXPORT_NAMESPACE) || label.len() > 255 {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "exporter labels are antenna/… and at most 255 bytes",
            ));
        }
        if len == 0 || len > EXPORT_MAX {
            return Err(Error::new(
                code::NOT_ALLOWED,
                "exported secrets are 1 to 64 bytes",
            ));
        }
        let id = self.id();
        let id_len = u16::try_from(id.len()).map_err(|_| Error::internal("group id", "length"))?;
        let mut bound = Vec::with_capacity(2 + id.len() + 8 + context.len());
        bound.extend_from_slice(&id_len.to_be_bytes());
        bound.extend_from_slice(&id);
        bound.extend_from_slice(&self.epoch().to_be_bytes());
        bound.extend_from_slice(context);
        self.exporter(label, &bound, len)
    }

    /// The call keys of the current epoch for `suite` (RFC 9605 §5.2). A node that left or was removed gets
    /// `group_inactive`: it holds no secret of any later epoch.
    pub fn call_keys(&self, suite: SframeSuite) -> Result<CallKeys> {
        let base_key = self.exporter(SFRAME_BASE_KEY_LABEL, b"", suite.nk())?;
        let epoch = self.epoch();
        let leaves: Vec<(MemberId, u32)> = self
            .group
            .members()
            .map(|m| {
                Ok((
                    member_id_of(m.credential.serialized_content())?,
                    m.index.u32(),
                ))
            })
            .collect::<Result<_>>()?;
        let width = leaves
            .iter()
            .map(|(_, i)| u64::from(*i) + 1)
            .max()
            .unwrap_or(1);
        let bits = index_bits(width);
        let me = self.member_id();
        let own_index = leaves
            .iter()
            .find(|(id, _)| *id == me)
            .map(|(_, i)| *i)
            .ok_or_else(|| Error::new(code::INACTIVE, "this node has no leaf in the epoch"))?;
        let members = leaves
            .into_iter()
            .map(|(member, index)| {
                Ok(CallMember {
                    member,
                    index,
                    kid: kid(0, index, epoch, bits)?,
                })
            })
            .collect::<Result<_>>()?;
        Ok(CallKeys {
            group_id: self.id(),
            epoch,
            suite,
            index_bits: bits,
            own_index,
            members,
            base_key,
        })
    }

    /// RFC 9420 §8.5 `MLS-Exporter` of the current epoch with any label; crate-internal, so only the labels above
    /// reach it.
    fn exporter(&self, label: &str, context: &[u8], len: usize) -> Result<Zeroizing<Vec<u8>>> {
        if !self.is_active() {
            return Err(Error::new(code::INACTIVE, "not a member any more"));
        }
        self.group
            .export_secret(self.provider.crypto(), label, context, len)
            .map(Zeroizing::new)
            .map_err(|e| Error::internal("export", e))
    }
}

#[cfg(test)]
#[path = "calls_tests.rs"]
mod tests;

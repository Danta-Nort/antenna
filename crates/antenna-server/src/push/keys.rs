// SPDX-License-Identifier: AGPL-3.0-only
//! The gateway's own keys (MAILBOX §6.3): the handle sealing keys `K_G` by `kid`, rotated every 30 days, and the code
//! key `K_V`. The gateway keeps no token database: a handle carries its push target sealed for the gateway itself,
//! like a stateless TLS session ticket.
//!
//! ```text
//! k      = HKDF(salt = salt, ikm = K_G[kid], info = "x/push/v1/handle-key", 32)
//! handle = u8(kid) ‖ salt ‖ ChaCha20-Poly1305-Seal(k, 0¹², aad = "x/push/v1/handle" ‖ u8(kid), CBOR(target))
//! code   = HMAC(K_V, "x/push/v1/verify" ‖ lp(p) ‖ lp(t) ‖ u32be(day))[0..16]
//! ```
//!
//! Only HKDF-SHA256, HMAC-SHA256 and ChaCha20-Poly1305 from the crates the core already uses (`hkdf`, `hmac`,
//! `chacha20poly1305`, SPEC §14), each under its own label. A fresh random salt per handle derives a fresh key, so the
//! zero nonce never repeats under one key, and two handles of one device look unrelated to the mailbox servers that
//! keep them (the technique of the mailbox blobs, MAILBOX §4.5, and of `xfile/0`, D-F-2).
//!
//! The keys live in the data directory (`push-keys.cbor`, 0600) so handles survive a restart: a gateway that forgot
//! its keys would leave every phone asleep until it registered again. Without a data directory (tests) they live in
//! memory.

use std::path::{Path, PathBuf};

use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{ChaCha20Poly1305, KeyInit, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::TryRngCore;
use serde::{Deserialize, Serialize};
use serde_bytes::ByteBuf;
use sha2::Sha256;
use zeroize::Zeroizing;

use super::wire::{CODE_LEN, Target};
use crate::error::{Error, Result};

/// A sealing key issues handles for this many days, then the next one takes over (§6.3).
pub const ROTATE_DAYS: u64 = 30;
/// A handle is refused this many days after it was issued; the device asks for new ones before (§6.3: ≤ 90).
pub const HANDLE_DAYS: u64 = 60;
/// A sealing key is kept until the last handle it issued has expired.
pub const KEEP_DAYS: u64 = ROTATE_DAYS + HANDLE_DAYS;
/// The file of the keys in the data directory.
pub const KEYS_FILE: &str = "push-keys.cbor";

const HANDLE_KEY: &[u8] = b"x/push/v1/handle-key";
const HANDLE_AAD: &[u8] = b"x/push/v1/handle";
const VERIFY: &[u8] = b"x/push/v1/verify";
/// `u8(kid) ‖ salt`.
const HEADER: usize = 1 + 32;
/// The Poly1305 tag.
const TAG: usize = 16;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct StoredKey {
    kid: u8,
    day: u64,
    key: ByteBuf,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    v: u64,
    code_key: ByteBuf,
    seal: Vec<StoredKey>,
}

struct SealKey {
    kid: u8,
    /// The day it began issuing.
    day: u64,
    key: Zeroizing<[u8; 32]>,
}

/// The gateway's keys.
pub struct Keys {
    code_key: Zeroizing<[u8; 32]>,
    /// Newest last.
    seal: Vec<SealKey>,
    path: Option<PathBuf>,
}

fn random32() -> Result<Zeroizing<[u8; 32]>> {
    let mut k = Zeroizing::new([0u8; 32]);
    rand::rngs::OsRng
        .try_fill_bytes(k.as_mut())
        .map_err(|e| Error::internal("rng", e))?;
    Ok(k)
}

fn key32(b: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    let k = <[u8; 32]>::try_from(b).map_err(|_| Error::bad("push keys: a key is not 32 bytes"))?;
    Ok(Zeroizing::new(k))
}

fn handle_key(kg: &[u8; 32], salt: &[u8]) -> Zeroizing<[u8; 32]> {
    let mut k = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(salt), kg)
        .expand(HANDLE_KEY, k.as_mut())
        .expect("32 bytes is a valid HKDF-SHA256 output length");
    k
}

fn code_mac(key: &[u8; 32], p: &str, t: &str, day: u64) -> Hmac<Sha256> {
    let mut m =
        <Hmac<Sha256> as hmac::KeyInit>::new_from_slice(key).expect("HMAC accepts any key length");
    m.update(VERIFY);
    for part in [p.as_bytes(), t.as_bytes()] {
        m.update(&u32::try_from(part.len()).unwrap_or(u32::MAX).to_be_bytes());
        m.update(part);
    }
    m.update(&u32::try_from(day).unwrap_or(u32::MAX).to_be_bytes());
    m
}

impl Keys {
    /// The keys kept at `path` (created owner-only when missing), or fresh ones in memory; rotated for `today`.
    pub fn load(path: Option<&Path>, today: u64) -> Result<Self> {
        let mut keys = match path.map(std::fs::read) {
            None => Self {
                code_key: random32()?,
                seal: Vec::new(),
                path: None,
            },
            Some(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => Self {
                code_key: random32()?,
                seal: Vec::new(),
                path: path.map(Path::to_path_buf),
            },
            Some(Err(e)) => return Err(Error::internal("push keys: read", e)),
            Some(Ok(bytes)) => {
                let s: Stored = antenna_proto::from_cbor(&bytes)
                    .map_err(|e| Error::bad(format!("push keys: {e}")))?;
                if s.v != 1 {
                    return Err(Error::bad("push keys: unknown version"));
                }
                let mut seal = Vec::with_capacity(s.seal.len());
                for k in s.seal {
                    seal.push(SealKey {
                        kid: k.kid,
                        day: k.day,
                        key: key32(&k.key)?,
                    });
                }
                seal.sort_by_key(|k| k.day);
                Self {
                    code_key: key32(&s.code_key)?,
                    seal,
                    path: path.map(Path::to_path_buf),
                }
            }
        };
        if keys.rotate(today)? || keys.path.as_deref().is_some_and(|p| !p.exists()) {
            keys.save()?;
        }
        Ok(keys)
    }

    /// A new sealing key when the newest is [`ROTATE_DAYS`] old (or there is none), and the keys whose handles have all
    /// expired forgotten. Returns whether anything changed (the caller saves).
    pub fn rotate(&mut self, today: u64) -> Result<bool> {
        let before = self.seal.len();
        self.seal
            .retain(|k| k.day.saturating_add(KEEP_DAYS) >= today);
        let mut changed = self.seal.len() != before;
        let due = self
            .seal
            .last()
            .is_none_or(|k| today >= k.day.saturating_add(ROTATE_DAYS));
        if due {
            let kid = self.seal.last().map(|k| k.kid.wrapping_add(1)).unwrap_or(0);
            self.seal.push(SealKey {
                kid,
                day: today,
                key: random32()?,
            });
            changed = true;
        }
        Ok(changed)
    }

    /// Rotates for `today` and saves when something changed.
    pub fn rotate_and_save(&mut self, today: u64) -> Result<()> {
        if self.rotate(today)? {
            self.save()?;
        }
        Ok(())
    }

    fn save(&self) -> Result<()> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        let stored = Stored {
            v: 1,
            code_key: ByteBuf::from(self.code_key.to_vec()),
            seal: self
                .seal
                .iter()
                .map(|k| StoredKey {
                    kid: k.kid,
                    day: k.day,
                    key: ByteBuf::from(k.key.to_vec()),
                })
                .collect(),
        };
        let bytes = Zeroizing::new(
            antenna_proto::to_cbor(&stored).map_err(|e| Error::internal("push keys: encode", e))?,
        );
        crate::private_file::replace(path, &bytes)
            .map_err(|e| Error::internal("push keys: write", e))
    }

    /// The kid of the key that issues handles now.
    pub fn current_kid(&self) -> Option<u8> {
        self.seal.last().map(|k| k.kid)
    }

    /// Seals `target` with the newest key.
    pub fn seal(&self, target: &Target) -> Result<Vec<u8>> {
        let k = self
            .seal
            .last()
            .ok_or_else(|| Error::internal("push keys", "no sealing key"))?;
        let salt = random32()?;
        let hk = handle_key(&k.key, salt.as_ref());
        let cipher = ChaCha20Poly1305::new_from_slice(hk.as_ref()).expect("32-byte key");
        let msg = Zeroizing::new(
            antenna_proto::to_cbor(target)
                .map_err(|e| Error::internal("push handle: encode", e))?,
        );
        let aad = [HANDLE_AAD, &[k.kid]].concat();
        let sealed = cipher
            .encrypt(
                &Nonce::from([0u8; 12]),
                Payload {
                    msg: &msg,
                    aad: &aad,
                },
            )
            .map_err(|_| Error::internal("push handle", "seal"))?;
        let mut out = Vec::with_capacity(HEADER + sealed.len());
        out.push(k.kid);
        out.extend_from_slice(salt.as_ref());
        out.extend_from_slice(&sealed);
        Ok(out)
    }

    /// Opens a handle; `None` for anything this gateway did not seal with a key it still keeps: another gateway's, a
    /// forged or damaged one, one whose key was dropped (all its handles had expired). The expiry itself is the
    /// caller's to check.
    pub fn open(&self, handle: &[u8]) -> Option<Target> {
        if handle.len() < HEADER + TAG {
            return None;
        }
        let kid = handle[0];
        let k = self.seal.iter().find(|k| k.kid == kid)?;
        let hk = handle_key(&k.key, &handle[1..HEADER]);
        let cipher = ChaCha20Poly1305::new_from_slice(hk.as_ref()).expect("32-byte key");
        let aad = [HANDLE_AAD, &[kid]].concat();
        let msg = Zeroizing::new(
            cipher
                .decrypt(
                    &Nonce::from([0u8; 12]),
                    Payload {
                        msg: &handle[HEADER..],
                        aad: &aad,
                    },
                )
                .ok()?,
        );
        antenna_proto::from_cbor(&msg).ok()
    }

    /// The verification code of `(p, t)` on `day` (§6.3).
    pub fn code(&self, p: &str, t: &str, day: u64) -> [u8; CODE_LEN] {
        let tag = code_mac(&self.code_key, p, t, day).finalize().into_bytes();
        let mut out = [0u8; CODE_LEN];
        out.copy_from_slice(&tag[..CODE_LEN]);
        out
    }

    /// The code is the one of `today` or of the day before (it is valid on its day and the next, §6.3); compared in
    /// constant time (`hmac`'s own truncated check).
    pub fn code_valid(&self, p: &str, t: &str, code: &[u8; CODE_LEN], today: u64) -> bool {
        [today, today.saturating_sub(1)].into_iter().any(|d| {
            code_mac(&self.code_key, p, t, d)
                .verify_truncated_left(code)
                .is_ok()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target(exp: u64) -> Target {
        Target {
            p: "apns".into(),
            t: "ab".repeat(32),
            k: None,
            app: "com.example.app".into(),
            exp,
            v: None,
        }
    }

    #[test]
    fn a_handle_opens_only_with_its_gateways_key_and_unchanged() {
        let a = Keys::load(None, 100).unwrap();
        let b = Keys::load(None, 100).unwrap();
        let h = a.seal(&target(160)).unwrap();
        assert_eq!(a.open(&h), Some(target(160)));
        assert_eq!(b.open(&h), None, "another gateway's key");
        for i in 0..h.len() {
            let mut bad = h.clone();
            bad[i] ^= 1;
            assert_eq!(a.open(&bad), None, "byte {i} changed");
        }
        assert_eq!(a.open(&h[..h.len() - 1]), None);
        assert_eq!(a.open(&[]), None);
    }

    #[test]
    fn two_handles_of_one_device_share_no_bytes_but_the_kid() {
        let k = Keys::load(None, 100).unwrap();
        let x = k.seal(&target(160)).unwrap();
        let y = k.seal(&target(160)).unwrap();
        assert_eq!(x[0], y[0]);
        assert_ne!(x[1..33], y[1..33]);
        assert_ne!(x[33..], y[33..]);
    }

    #[test]
    fn keys_rotate_and_old_handles_open_until_their_key_is_dropped() {
        let mut k = Keys::load(None, 100).unwrap();
        let h = k.seal(&target(160)).unwrap();
        assert!(!k.rotate(129).unwrap());
        assert!(k.rotate(130).unwrap(), "a new key after 30 days");
        assert_ne!(k.current_kid(), Some(h[0]));
        assert_eq!(k.open(&h), Some(target(160)), "the old key still opens");
        k.rotate(190).unwrap();
        assert_eq!(k.open(&h), Some(target(160)), "kept 90 days");
        k.rotate(191).unwrap();
        assert_eq!(k.open(&h), None, "dropped after its last handle expired");
    }

    #[test]
    fn kept_keys_survive_a_restart_owner_only() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(KEYS_FILE);
        let a = Keys::load(Some(&path), 100).unwrap();
        let h = a.seal(&target(160)).unwrap();
        let code = a.code("apns", "ab", 100);
        let b = Keys::load(Some(&path), 101).unwrap();
        assert_eq!(b.open(&h), Some(target(160)));
        assert!(b.code_valid("apns", "ab", &code, 101));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[test]
    fn a_code_is_valid_on_its_day_and_the_next_for_its_token_only() {
        let k = Keys::load(None, 100).unwrap();
        let c = k.code("apns", "abcd", 100);
        assert!(k.code_valid("apns", "abcd", &c, 100));
        assert!(k.code_valid("apns", "abcd", &c, 101));
        assert!(!k.code_valid("apns", "abcd", &c, 102));
        assert!(!k.code_valid("apns", "abce", &c, 100));
        assert!(!k.code_valid("apns-sandbox", "abcd", &c, 100));
        // Length-prefixed: moving bytes between the platform and the token changes the code
        assert_ne!(k.code("ab", "cd", 100), k.code("abc", "d", 100));
    }
}

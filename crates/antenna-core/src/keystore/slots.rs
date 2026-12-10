// SPDX-License-Identifier: AGPL-3.0-only
//! Unlock slots (v7, `docs/CONTROL.md` §22.4, D-102, experimental): the root key wrapped a second time, once per owner
//! key enrolled with `unlock`, under a 32-byte random slot key the window keeps sealed to its Secure Enclave key.
//!
//! The same construction as the password slot, with HKDF-SHA256 in place of Argon2id (the slot key is uniformly random,
//! so it needs no password hardening): `KEK = HKDF-SHA256(salt, slot_key, "antenna/keyslot/v1/kek")`, the root key
//! sealed with ChaCha20-Poly1305 under it, the AAD covering the slot's header and SHA-256 of `keystore.cbor`, so a slot
//! opens only the keystore it was made for. Only `hkdf`, `sha2` and `chacha20poly1305` (`docs/STACK.md`), no new
//! construction.
//!
//! The slots live in their own file, `keyslots.cbor`, and `keystore.cbor` (the password slot, v0) is never rewritten:
//! a daemon before v7, started after `antenna update --rollback`, parses `keystore.cbor` strictly and would refuse any
//! other format, which would lock the owner out of their node. The file is written atomically (a temporary file,
//! `fsync`, rename), so a crash leaves the old set of slots or the new one, never half of one.
//!
//! The **device slot** (a phone, D-164) is the same construction in a file of its own, `deviceslot.cbor`, under a key
//! the phone's keychain keeps (available after the device's first unlock, never synced or backed up): the app's
//! Notification Service Extension opens the node's database with it while the app sleeps, and the app reopens its
//! node with it when it comes back to the front. It is never an owner key's slot: owner proofs and `unlock` by slot
//! do not see it.
//!
//! The **PIN slot** and the **password slot** (a phone, D-170) live in `keyslots.cbor` next to the owner keys' slots,
//! with key IDs no owner key can have (`pin`, `password`; an owner key's ID is 16 hex characters) and KDFs of their
//! own; [`super::pin`] makes and opens them. The functions here that serve owner keys see only owner keys' slots, so
//! `owner_key_remove`, which needs no password, can never take the PIN away.

use std::{
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
};

use antenna_proto::control::code;
use chacha20poly1305::{
    ChaCha20Poly1305, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use super::{KdfParams, RootKey, serde_bytes_12, serde_bytes_vec};
use crate::{
    crypto::{self, Secret32},
    error::{Error, Result},
    owner_only::OwnerOnly,
};

/// The slots file in the data directory.
pub const FILE_NAME: &str = "keyslots.cbor";

const KDF_NAME: &str = "hkdf-sha256";
const AEAD_NAME: &str = "chacha20poly1305";
const AAD_LABEL: &[u8] = b"antenna/keyslot/v1";
const KEK_INFO: &[u8] = b"antenna/keyslot/v1/kek";
/// At most this many slots (one per owner key; `OWNER_KEYS_MAX` is lower).
const SLOTS_MAX: usize = 16;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct SlotsFile {
    v: u16,
    pub(super) slots: Vec<Slot>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Slot {
    /// The owner key this slot belongs to (16 hex), or `pin` / `password` (D-170).
    pub(super) key_id: String,
    pub(super) kdf: String,
    #[serde(with = "serde_bytes_32")]
    pub(super) salt: [u8; 32],
    aead: String,
    #[serde(with = "serde_bytes_12")]
    nonce: [u8; 12],
    #[serde(with = "serde_bytes_vec")]
    ct: Vec<u8>,
    /// Argon2id parameters of a PIN or password slot (D-170), covered by the AAD. Owner keys' slots have none, so
    /// their bytes and AAD are what they were before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) params: Option<KdfParams>,
    /// Wrong PINs in a row (D-170). Outside the AAD: it changes when the root key is not at hand.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub(super) fails: u32,
    /// The next PIN is taken from this moment on (unix ms; D-170).
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub(super) wait_until_ms: u64,
}

fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

impl Slot {
    /// A new header: a fresh salt and nonce, no ciphertext yet.
    pub(super) fn header(key_id: &str, kdf: &str, params: Option<KdfParams>) -> Self {
        Slot {
            key_id: key_id.to_string(),
            kdf: kdf.into(),
            salt: crypto::random::<32>(),
            aead: AEAD_NAME.into(),
            nonce: crypto::random::<12>(),
            ct: Vec::new(),
            params,
            fails: 0,
            wait_until_ms: 0,
        }
    }

    /// An owner key's slot (D-102), not the PIN's or the password's (D-170).
    fn is_owner_key(&self) -> bool {
        self.kdf == KDF_NAME && self.params.is_none()
    }

    /// AAD = label ‖ the header ‖ SHA-256 of the keystore file: a changed header, or a slot moved to another keystore,
    /// does not open. A PIN or password slot's Argon2id parameters are part of the header.
    fn aad(&self, keystore: &[u8]) -> Vec<u8> {
        let mut a = Vec::new();
        a.extend_from_slice(AAD_LABEL);
        a.extend_from_slice(&crypto::lp(self.key_id.as_bytes()));
        a.extend_from_slice(&crypto::lp(self.kdf.as_bytes()));
        a.extend_from_slice(&self.salt);
        a.extend_from_slice(&crypto::lp(self.aead.as_bytes()));
        a.extend_from_slice(&self.nonce);
        if let Some(p) = &self.params {
            a.extend_from_slice(&p.m_kib.to_be_bytes());
            a.extend_from_slice(&p.t.to_be_bytes());
            a.extend_from_slice(&p.p.to_be_bytes());
        }
        a.extend_from_slice(&crypto::sha256(&[keystore]));
        a
    }

    /// `root` sealed under `kek` for the keystore file `keystore`.
    pub(super) fn seal(mut self, kek: &[u8; 32], root: &RootKey, keystore: &[u8]) -> Result<Self> {
        let cipher = ChaCha20Poly1305::new_from_slice(kek).expect("32-byte key");
        let aad = self.aad(keystore);
        self.ct = cipher
            .encrypt(
                &Nonce::from(self.nonce),
                Payload {
                    msg: &root.0,
                    aad: &aad,
                },
            )
            .map_err(|_| Error::internal("unlock slot encryption failed"))?;
        Ok(self)
    }

    /// The root key under `kek`; `None` for a wrong key, a changed header or another keystore.
    pub(super) fn open(&self, kek: &[u8; 32], keystore: &[u8]) -> Option<RootKey> {
        if self.aead != AEAD_NAME {
            return None;
        }
        let cipher = ChaCha20Poly1305::new_from_slice(kek).expect("32-byte key");
        let aad = self.aad(keystore);
        let pt = Zeroizing::new(
            cipher
                .decrypt(
                    &Nonce::from(self.nonce),
                    Payload {
                        msg: &self.ct,
                        aad: &aad,
                    },
                )
                .ok()?,
        );
        let arr: [u8; 32] = pt.as_slice().try_into().ok()?;
        Some(RootKey(arr))
    }
}

fn kek(salt: &[u8; 32], slot_key: &[u8; 32]) -> Secret32 {
    crypto::hkdf32(salt, slot_key, &[KEK_INFO])
}

/// Path to the slots file.
pub fn path(data_dir: &Path) -> PathBuf {
    data_dir.join(FILE_NAME)
}

pub(super) fn load(data_dir: &Path) -> Result<SlotsFile> {
    load_from(&path(data_dir), FILE_NAME)
}

fn load_from(p: &Path, name: &str) -> Result<SlotsFile> {
    match fs::read(p) {
        Ok(b) => {
            let f: SlotsFile = antenna_proto::from_cbor(&b)
                .map_err(|e| Error::new(code::SLOT_INVALID, format!("{name} is corrupt: {e}")))?;
            if f.v != 0 {
                return Err(Error::new(
                    code::SLOT_INVALID,
                    format!("unsupported {name} format"),
                ));
            }
            Ok(f)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(SlotsFile::default()),
        Err(e) => Err(e.into()),
    }
}

pub(super) fn store(data_dir: &Path, f: &SlotsFile) -> Result<()> {
    store_to(data_dir, FILE_NAME, f)
}

/// Atomically: a temporary 0600 file next to it, fsync, rename (as `keystore::create`). No slots: no file.
fn store_to(data_dir: &Path, name: &str, f: &SlotsFile) -> Result<()> {
    let target = data_dir.join(name);
    if f.slots.is_empty() {
        return match fs::remove_file(&target) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e.into()),
        };
    }
    let bytes = antenna_proto::to_cbor(f)?;
    let tmp = data_dir.join(format!("{name}.tmp"));
    let _ = fs::remove_file(&tmp);
    {
        let mut w = OpenOptions::new()
            .write(true)
            .create_new(true)
            .owner_only()
            .open(&tmp)?;
        w.write_all(&bytes)?;
        w.sync_all()?;
    }
    fs::rename(&tmp, &target)?;
    Ok(())
}

/// `root` sealed under `slot_key` for the keystore file `keystore` (an owner key's slot, or the device slot).
fn seal(key_id: &str, slot_key: &[u8; 32], root: &RootKey, keystore: &[u8]) -> Result<Slot> {
    let slot = Slot::header(key_id, KDF_NAME, None);
    let k = kek(&slot.salt, slot_key);
    slot.seal(&k, root, keystore)
}

/// The root key out of an owner key's slot or the device slot; `SLOT_INVALID` for a wrong key, a changed header or
/// another keystore.
fn unseal(slot: &Slot, slot_key: &[u8; 32], keystore: &[u8]) -> Result<RootKey> {
    if !slot.is_owner_key() {
        return Err(Error::new(code::SLOT_INVALID, "unsupported unlock slot"));
    }
    let k = kek(&slot.salt, slot_key);
    slot.open(&k, keystore).ok_or_else(|| {
        Error::new(
            code::SLOT_INVALID,
            "the unlock slot did not open: use the password",
        )
    })
}

/// A phone's device key (D-164): 32 random bytes the phone's keychain keeps. Its `Debug` shows nothing.
#[derive(Clone)]
pub struct DeviceKey(Zeroizing<[u8; 32]>);

impl DeviceKey {
    /// The key's bytes, as the keychain gave them.
    pub fn new(bytes: Zeroizing<[u8; 32]>) -> Self {
        Self(bytes)
    }

    /// The bytes.
    pub fn bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

impl std::fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DeviceKey(<redacted>)")
    }
}

/// The device slot's file (D-164).
pub const DEVICE_FILE: &str = "deviceslot.cbor";
const DEVICE_ID: &str = "device";
/// The receive store's three values in the device slot of a split store (D-164, amended 2026-12-06).
const RECEIVE_DB: &str = "device-db";
const RECEIVE_STATE: &str = "device-state";
const RECEIVE_FP: &str = "device-fp";
/// The unlock slot's file (D-164, amended 2026-12-06): the root key under the unlock key, which a phone's keychain
/// gives only while the phone is unlocked.
pub const UNLOCK_FILE: &str = "unlockslot.cbor";
const UNLOCK_ID: &str = "unlock";

/// Writes the device slot: `root` sealed under the phone's device key for this keystore. Nothing is written when the
/// slot already opens to the same root key, so an unlock does not rewrite the file every time. Only for a store that
/// is one file (every phone before the split, Android): a split store's device slot never holds the root key
/// ([`device_set_receive`]).
pub fn device_set(
    data_dir: &Path,
    device_key: &[u8; 32],
    root: &RootKey,
    keystore: &[u8],
) -> Result<()> {
    if let Ok(r) = device_open(data_dir, device_key, keystore)
        && crypto::ct_eq(&r.0, &root.0)
    {
        return Ok(());
    }
    let f = SlotsFile {
        v: 0,
        slots: vec![seal(DEVICE_ID, device_key, root, keystore)?],
    };
    store_to(data_dir, DEVICE_FILE, &f)
}

/// Opens the root key with the device slot. No slot, or a slot of a split store, which holds no root key, is
/// `LOCKED`; a wrong key or another keystore is `SLOT_INVALID`.
pub fn device_open(data_dir: &Path, device_key: &[u8; 32], keystore: &[u8]) -> Result<RootKey> {
    let f = load_from(&data_dir.join(DEVICE_FILE), DEVICE_FILE)?;
    let slot = f
        .slots
        .iter()
        .find(|s| s.key_id == DEVICE_ID)
        .ok_or_else(|| Error::new(code::LOCKED, "no device slot: unlock with the password"))?;
    unseal(slot, device_key, keystore)
}

/// What opens the receive store of a split store without the history (D-164, amended 2026-12-06): its SQLCipher key,
/// the state counter file's key and the root key's fingerprint (the owner's password is checked against it). Neither
/// gives the root key nor the history's key.
pub struct ReceiveKeys {
    /// The receive store's SQLCipher key (`RootKey::db_key`).
    pub db: Secret32,
    /// The state counter file's key (`RootKey::state_key`).
    pub state: Secret32,
    /// The root key's fingerprint (`RootKey::fingerprint`).
    pub fingerprint: Secret32,
}

impl ReceiveKeys {
    /// The receive store's keys of `root`.
    pub fn of(root: &RootKey) -> Self {
        Self {
            db: root.db_key(),
            state: root.state_key(),
            fingerprint: root.fingerprint(),
        }
    }
}

impl std::fmt::Debug for ReceiveKeys {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ReceiveKeys(<redacted>)")
    }
}

/// What the device slot holds.
#[derive(Debug)]
pub enum DeviceOpened {
    /// The root key (a store that is one file, or a split whose slots were not rewritten yet).
    Root(RootKey),
    /// The receive store's keys only (a split store).
    Receive(ReceiveKeys),
}

/// Writes the device slot of a split store: the receive store's keys of `root` under the device key, and no root key
/// (D-164, amended 2026-12-06). Each value is sealed as an owner key's slot seals the root key (D-102). Nothing is
/// written when the slot already holds these keys.
pub fn device_set_receive(
    data_dir: &Path,
    device_key: &[u8; 32],
    root: &RootKey,
    keystore: &[u8],
) -> Result<()> {
    let want = ReceiveKeys::of(root);
    if let Ok(DeviceOpened::Receive(have)) = device_open_any(data_dir, device_key, keystore)
        && crypto::ct_eq(have.db.as_slice(), want.db.as_slice())
        && crypto::ct_eq(have.state.as_slice(), want.state.as_slice())
        && crypto::ct_eq(have.fingerprint.as_slice(), want.fingerprint.as_slice())
    {
        return Ok(());
    }
    let f = SlotsFile {
        v: 0,
        slots: vec![
            seal(RECEIVE_DB, device_key, &RootKey(*want.db), keystore)?,
            seal(RECEIVE_STATE, device_key, &RootKey(*want.state), keystore)?,
            seal(
                RECEIVE_FP,
                device_key,
                &RootKey(*want.fingerprint),
                keystore,
            )?,
        ],
    };
    store_to(data_dir, DEVICE_FILE, &f)
}

/// Opens the device slot, whichever it holds. No slot is `LOCKED`; a wrong key or another keystore is `SLOT_INVALID`.
pub fn device_open_any(
    data_dir: &Path,
    device_key: &[u8; 32],
    keystore: &[u8],
) -> Result<DeviceOpened> {
    let f = load_from(&data_dir.join(DEVICE_FILE), DEVICE_FILE)?;
    let find = |id: &str| f.slots.iter().find(|s| s.key_id == id);
    if let Some(slot) = find(DEVICE_ID) {
        return Ok(DeviceOpened::Root(unseal(slot, device_key, keystore)?));
    }
    let (Some(db), Some(state), Some(fp)) =
        (find(RECEIVE_DB), find(RECEIVE_STATE), find(RECEIVE_FP))
    else {
        return Err(Error::new(
            code::LOCKED,
            "no device slot: unlock with the password",
        ));
    };
    let value = |s: &Slot| unseal(s, device_key, keystore).map(|k| Zeroizing::new(k.0));
    Ok(DeviceOpened::Receive(ReceiveKeys {
        db: value(db)?,
        state: value(state)?,
        fingerprint: value(fp)?,
    }))
}

/// Removes the device slot (the owner locked the node): until the next unlock nothing opens the database without
/// the password.
pub fn device_remove(data_dir: &Path) -> Result<()> {
    store_to(data_dir, DEVICE_FILE, &SlotsFile::default())
}

/// Writes the unlock slot: `root` under the unlock key for this keystore (D-164, amended 2026-12-06). Nothing is
/// written when it already holds this root key.
pub fn unlock_set(
    data_dir: &Path,
    unlock_key: &[u8; 32],
    root: &RootKey,
    keystore: &[u8],
) -> Result<()> {
    if let Ok(r) = unlock_open(data_dir, unlock_key, keystore)
        && crypto::ct_eq(&r.0, &root.0)
    {
        return Ok(());
    }
    let f = SlotsFile {
        v: 0,
        slots: vec![seal(UNLOCK_ID, unlock_key, root, keystore)?],
    };
    store_to(data_dir, UNLOCK_FILE, &f)
}

/// Opens the root key with the unlock slot. No slot is `LOCKED`; a wrong key or another keystore is `SLOT_INVALID`.
pub fn unlock_open(data_dir: &Path, unlock_key: &[u8; 32], keystore: &[u8]) -> Result<RootKey> {
    let f = load_from(&data_dir.join(UNLOCK_FILE), UNLOCK_FILE)?;
    let slot = f
        .slots
        .iter()
        .find(|s| s.key_id == UNLOCK_ID)
        .ok_or_else(|| Error::new(code::LOCKED, "no unlock slot: unlock with the password"))?;
    unseal(slot, unlock_key, keystore)
}

/// Whether there is an unlock slot.
pub fn unlock_exists(data_dir: &Path) -> bool {
    load_from(&data_dir.join(UNLOCK_FILE), UNLOCK_FILE).is_ok_and(|f| !f.slots.is_empty())
}

/// Removes the unlock slot (the owner locked the node).
pub fn unlock_remove(data_dir: &Path) -> Result<()> {
    store_to(data_dir, UNLOCK_FILE, &SlotsFile::default())
}

/// The phone's unlock key (D-164, amended 2026-12-06): 32 random bytes its keychain gives only while the phone is
/// unlocked. The app hands it to the core when it starts and when it comes to the front, and takes it away when the
/// phone locks. Clones share the one value. Its `Debug` shows nothing.
#[derive(Clone, Default)]
pub struct UnlockKey(std::sync::Arc<std::sync::Mutex<Option<Zeroizing<[u8; 32]>>>>);

impl UnlockKey {
    /// The app handed the key.
    pub fn set(&self, bytes: Zeroizing<[u8; 32]>) {
        *self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(bytes);
    }

    /// The phone locked: the key is gone from the core.
    pub fn clear(&self) {
        *self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }

    /// A copy of the key, while the app has handed it.
    pub fn get(&self) -> Option<Zeroizing<[u8; 32]>> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }
}

impl std::fmt::Debug for UnlockKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("UnlockKey(<redacted>)")
    }
}

/// Adds (or replaces) the slot of `key_id`: a new random slot key wraps `root`. Returns the slot key, which the caller
/// hands to the window once and never keeps.
pub fn add(data_dir: &Path, key_id: &str, root: &RootKey, keystore: &[u8]) -> Result<Secret32> {
    let mut f = load(data_dir)?;
    f.slots
        .retain(|s| !(s.is_owner_key() && s.key_id == key_id));
    if f.slots.len() >= SLOTS_MAX {
        return Err(Error::bad_request("too many unlock slots"));
    }
    let slot_key = crypto::random_secret();
    let slot = seal(key_id, &slot_key, root, keystore)?;
    f.slots.push(slot);
    store(data_dir, &f)?;
    Ok(slot_key)
}

/// Removes the slot of owner key `key_id`; `false` if there was none. The PIN's and the password's slots are not owner
/// keys' slots: this never removes them (`owner_key_remove` takes no password).
pub fn remove(data_dir: &Path, key_id: &str) -> Result<bool> {
    let mut f = load(data_dir)?;
    let before = f.slots.len();
    f.slots
        .retain(|s| !(s.is_owner_key() && s.key_id == key_id));
    if f.slots.len() == before {
        return Ok(false);
    }
    store(data_dir, &f)?;
    Ok(true)
}

/// The owner key IDs that have a slot.
pub fn key_ids(data_dir: &Path) -> Result<Vec<String>> {
    Ok(load(data_dir)?
        .slots
        .into_iter()
        .filter(Slot::is_owner_key)
        .map(|s| s.key_id)
        .collect())
}

/// Opens the root key with the slot of `key_id` and its slot key. `keystore` is the keystore file the slot must belong
/// to (the bytes the daemon reads at unlock).
pub fn open(
    data_dir: &Path,
    key_id: &str,
    slot_key: &[u8; 32],
    keystore: &[u8],
) -> Result<RootKey> {
    let f = load(data_dir)?;
    let slot = f
        .slots
        .iter()
        .find(|s| s.is_owner_key() && s.key_id == key_id)
        .ok_or_else(|| {
            Error::new(
                code::OWNER_KEY_UNKNOWN,
                "no unlock slot for this key: use the password",
            )
        })?;
    unseal(slot, slot_key, keystore)
}

mod serde_bytes_32 {
    pub fn serialize<S: serde::Serializer>(v: &[u8; 32], s: S) -> Result<S::Ok, S::Error> {
        serde_bytes::serialize(v.as_slice(), s)
    }
    pub fn deserialize<'de, D: serde::Deserializer<'de>>(d: D) -> Result<[u8; 32], D::Error> {
        let v: serde_bytes::ByteBuf = serde::Deserialize::deserialize(d)?;
        v.into_vec()
            .try_into()
            .map_err(|_| serde::de::Error::custom("expected 32 bytes"))
    }
}

#[cfg(test)]
mod tests {
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;

    use super::super::{KdfParams, create, read, unlock};
    use super::*;

    const PW: &[u8] = b"correct horse battery";

    fn node() -> (tempfile::TempDir, RootKey, Vec<u8>) {
        let dir = tempfile::tempdir().unwrap();
        let root = create(dir.path(), PW, KdfParams::TEST).unwrap();
        let ks = read(dir.path()).unwrap();
        (dir, root, ks)
    }

    #[test]
    fn a_slot_opens_the_same_root_key_and_leaves_the_password_slot_alone() {
        let (dir, root, ks) = node();
        let k = add(dir.path(), "aaaa", &root, &ks).unwrap();
        let opened = open(dir.path(), "aaaa", &k, &ks).unwrap();
        assert_eq!(opened.bytes(), root.bytes());
        // The password slot: the same bytes as before, and it still opens with the password.
        assert_eq!(read(dir.path()).unwrap(), ks);
        assert_eq!(unlock(dir.path(), PW).unwrap().bytes(), root.bytes());
        // Windows: the data folder's DACL, not a mode (WP-4).
        #[cfg(unix)]
        {
            let mode = fs::metadata(path(dir.path())).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        // The file holds no plain root key and no slot key.
        let bytes = fs::read(path(dir.path())).unwrap();
        assert!(!bytes.windows(32).any(|w| w == root.bytes()));
        assert!(!bytes.windows(32).any(|w| w == k.as_slice()));
    }

    /// Negative control (run once, 2026-10-06): with the AAD reduced to the label, the tampered header and the slot
    /// moved to another keystore both opened.
    #[test]
    fn a_wrong_key_a_removed_slot_a_tampered_header_or_another_keystore_do_not_open() {
        let (dir, root, ks) = node();
        let k = add(dir.path(), "aaaa", &root, &ks).unwrap();
        let k2 = add(dir.path(), "bbbb", &root, &ks).unwrap();
        // Another slot's key does not open this slot.
        assert_eq!(
            open(dir.path(), "aaaa", &k2, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        assert_eq!(
            open(dir.path(), "aaaa", &[7; 32], &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        // A tampered header (the salt) does not open even with the right key.
        let mut f = load(dir.path()).unwrap();
        f.slots[0].salt[0] ^= 1;
        store(dir.path(), &f).unwrap();
        assert_eq!(
            open(dir.path(), "aaaa", &k, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        f.slots[0].salt[0] ^= 1;
        // A key ID moved to another slot does not open either.
        f.slots[0].key_id = "cccc".into();
        store(dir.path(), &f).unwrap();
        assert_eq!(
            open(dir.path(), "cccc", &k, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        f.slots[0].key_id = "aaaa".into();
        store(dir.path(), &f).unwrap();
        assert!(open(dir.path(), "aaaa", &k, &ks).is_ok());
        // Another keystore (a new `init` in the same folder): the slot does not open it.
        let mut other = ks.clone();
        let last = other.len() - 1;
        other[last] ^= 1;
        assert_eq!(
            open(dir.path(), "aaaa", &k, &other).unwrap_err().code,
            code::SLOT_INVALID
        );
        // Removed: no slot.
        assert!(remove(dir.path(), "aaaa").unwrap());
        assert!(!remove(dir.path(), "aaaa").unwrap());
        assert_eq!(
            open(dir.path(), "aaaa", &k, &ks).unwrap_err().code,
            code::OWNER_KEY_UNKNOWN
        );
        assert!(open(dir.path(), "bbbb", &k2, &ks).is_ok());
        assert_eq!(key_ids(dir.path()).unwrap(), vec!["bbbb".to_string()]);
        // The last slot removed: no file at all.
        assert!(remove(dir.path(), "bbbb").unwrap());
        assert!(!path(dir.path()).exists());
    }

    /// A split store's slots (D-164, amended 2026-12-06): the device slot (after first unlock) gives the receive
    /// store's keys and never the root key, the history's key or anything that opens them; the unlock slot gives the
    /// root key only with the unlock key. Negative control (seen failing once): with the device slot sealing the root
    /// key itself for the receive store's key, the root key's bytes came out of it.
    #[test]
    fn a_split_stores_device_slot_never_gives_the_root_key() {
        let (dir, root, ks) = node();
        let d = dir.path();
        let (dk, uk) = ([5u8; 32], [9u8; 32]);
        device_set(d, &dk, &root, &ks).unwrap();
        device_set_receive(d, &dk, &root, &ks).unwrap();
        // The old slot that held the root key is gone with the rewrite
        assert_eq!(device_open(d, &dk, &ks).unwrap_err().code, code::LOCKED);
        let DeviceOpened::Receive(r) = device_open_any(d, &dk, &ks).unwrap() else {
            panic!("the receive keys");
        };
        assert_eq!(*r.db, *root.db_key());
        assert_eq!(*r.state, *root.state_key());
        assert_eq!(*r.fingerprint, *root.fingerprint());
        for v in [&r.db, &r.state, &r.fingerprint] {
            assert_ne!(**v, *root.bytes());
            assert_ne!(**v, *root.history_key());
            assert_ne!(**v, *root.files_key());
        }
        // Unchanged keys: not rewritten
        let before = fs::read(d.join(DEVICE_FILE)).unwrap();
        device_set_receive(d, &dk, &root, &ks).unwrap();
        assert_eq!(fs::read(d.join(DEVICE_FILE)).unwrap(), before);

        assert!(!unlock_exists(d));
        assert_eq!(unlock_open(d, &uk, &ks).unwrap_err().code, code::LOCKED);
        unlock_set(d, &uk, &root, &ks).unwrap();
        assert!(unlock_exists(d));
        assert_eq!(unlock_open(d, &uk, &ks).unwrap().bytes(), root.bytes());
        assert_eq!(
            unlock_open(d, &dk, &ks).unwrap_err().code,
            code::SLOT_INVALID,
            "the device key does not open the unlock slot"
        );
        let raw = fs::read(d.join(UNLOCK_FILE)).unwrap();
        assert!(!raw.windows(32).any(|w| w == root.bytes() || w == uk));
        // Neither is an owner key's slot
        assert!(key_ids(d).unwrap().is_empty());
        unlock_remove(d).unwrap();
        device_remove(d).unwrap();
        assert!(!unlock_exists(d));
        assert_eq!(device_open_any(d, &dk, &ks).unwrap_err().code, code::LOCKED);
    }

    /// The device slot (D-164). Negative control (seen failing once): with `device_remove` a no-op, the slot still
    /// opened after the owner locked.
    #[test]
    fn the_device_slot_opens_only_with_its_key_and_keystore_and_goes_when_removed() {
        let (dir, root, ks) = node();
        let d = dir.path();
        let dk = [5u8; 32];
        assert_eq!(device_open(d, &dk, &ks).unwrap_err().code, code::LOCKED);
        device_set(d, &dk, &root, &ks).unwrap();
        assert_eq!(device_open(d, &dk, &ks).unwrap().bytes(), root.bytes());
        // The same root key again: the file is not rewritten
        let before = fs::read(d.join(DEVICE_FILE)).unwrap();
        device_set(d, &dk, &root, &ks).unwrap();
        assert_eq!(fs::read(d.join(DEVICE_FILE)).unwrap(), before);
        assert!(!before.windows(32).any(|w| w == root.bytes()));
        assert!(!before.windows(32).any(|w| w == dk));
        #[cfg(unix)]
        assert_eq!(
            fs::metadata(d.join(DEVICE_FILE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        // Another key, another keystore: no
        assert_eq!(
            device_open(d, &[6; 32], &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        let mut other = ks.clone();
        let last = other.len() - 1;
        other[last] ^= 1;
        assert_eq!(
            device_open(d, &dk, &other).unwrap_err().code,
            code::SLOT_INVALID
        );
        // Owner keys' slots do not see it, and it does not see theirs
        assert!(key_ids(d).unwrap().is_empty());
        let k = add(d, "aaaa", &root, &ks).unwrap();
        assert_eq!(
            device_open(d, &k, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        // Removed (the owner locked): gone, and removing again is fine
        device_remove(d).unwrap();
        device_remove(d).unwrap();
        assert!(!d.join(DEVICE_FILE).exists());
        assert_eq!(device_open(d, &dk, &ks).unwrap_err().code, code::LOCKED);
        assert!(open(d, "aaaa", &k, &ks).is_ok());
    }

    #[test]
    fn the_v0_keystore_still_opens_and_a_node_without_slots_has_none() {
        let (dir, root, ks) = node();
        assert!(key_ids(dir.path()).unwrap().is_empty());
        assert_eq!(
            open(dir.path(), "aaaa", &[0; 32], &ks).unwrap_err().code,
            code::OWNER_KEY_UNKNOWN
        );
        // keystore.cbor is still the v0 format a daemon before v7 parses (deny_unknown_fields, v = 0).
        add(dir.path(), "aaaa", &root, &ks).unwrap();
        let f: super::super::KeystoreFile =
            antenna_proto::from_cbor(&read(dir.path()).unwrap()).unwrap();
        assert_eq!(f.v, 0);
        assert_eq!(unlock(dir.path(), PW).unwrap().bytes(), root.bytes());
    }

    /// The write is atomic: a temporary file left by a crash is ignored and replaced, and a failed write leaves the
    /// previous file as it was.
    #[test]
    fn writing_the_slots_is_atomic() {
        let (dir, root, ks) = node();
        let k = add(dir.path(), "aaaa", &root, &ks).unwrap();
        let before = fs::read(path(dir.path())).unwrap();
        // A crash between writing the temporary file and the rename: half a file next to the real one.
        let tmp = dir.path().join(format!("{FILE_NAME}.tmp"));
        fs::write(&tmp, b"\xa2half").unwrap();
        assert!(
            open(dir.path(), "aaaa", &k, &ks).is_ok(),
            "the leftover is not read"
        );
        let k2 = add(dir.path(), "bbbb", &root, &ks).unwrap();
        assert!(!tmp.exists(), "replaced and renamed");
        assert!(open(dir.path(), "aaaa", &k, &ks).is_ok());
        assert!(open(dir.path(), "bbbb", &k2, &ks).is_ok());
        // A write that cannot happen (the folder is read-only) leaves the file as it was. (A folder's mode is unix; on
        // Windows a read-only folder is a DACL, WP-4.)
        let after_two = fs::read(path(dir.path())).unwrap();
        assert_ne!(after_two, before);
        #[cfg(unix)]
        {
            fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o500)).unwrap();
            let r = add(dir.path(), "cccc", &root, &ks);
            fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
            if r.is_err() {
                assert_eq!(fs::read(path(dir.path())).unwrap(), after_two);
            } else {
                // Running as root ignores the folder's mode; the write then simply succeeded.
                assert!(key_ids(dir.path()).unwrap().contains(&"cccc".to_string()));
            }
        }
        // A corrupt file is an error with a code, not a panic, and is never taken for "no slots".
        fs::write(path(dir.path()), b"\xff\x00garbage").unwrap();
        assert_eq!(
            open(dir.path(), "aaaa", &k, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
        assert_eq!(
            add(dir.path(), "dddd", &root, &ks).unwrap_err().code,
            code::SLOT_INVALID
        );
    }
}

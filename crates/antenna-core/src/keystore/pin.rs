// SPDX-License-Identifier: AGPL-3.0-only
//! The PIN slot and the password slot (a phone, D-170, `docs/CONTROL.md` §39, experimental).
//!
//! **The PIN slot** opens the root key with four to six digits and the phone's device secret together:
//! `KEK = HKDF-SHA256(salt, device_secret ‖ Argon2id(PIN, salt), "antenna/keyslot/v1/pin")`, the root key sealed with
//! ChaCha20-Poly1305 under it exactly as in the owner keys' slots (the same AAD over the slot's header, its Argon2id
//! parameters and SHA-256 of `keystore.cbor`). The device secret is 32 random bytes the app keeps in the phone's
//! keychain, sealed to a Secure Enclave key, and hands to the core; it is never in the data folder. So the files
//! alone, a backup or another phone never give the digits to guess: every guess goes through this daemon, which
//! counts them.
//!
//! **Wrong PINs** are counted in the slot itself, and the count is written (temporary file, `fsync`, rename) *before*
//! the PIN is tried, so a crash or a killed app never gives a free guess; a right PIN sets it back to zero. From the
//! fifth wrong PIN in a row the next one waits ([`delay_ms`]: 1 min, 15 min, 1 h, then a day each). Nothing is ever
//! erased. The count and the wait are outside the AAD (they change while the root key is not at hand): someone who
//! can write the app's files could reset them, but such a person could also copy the files, and the copy is useless
//! without the device secret.
//!
//! **The password slot** is a password added later (Settings → "Add a password"), so that a node made with a PIN (its
//! `keystore.cbor` password random and never shown) can also be opened with a password: the construction of
//! `keystore.cbor` (`KEK = Argon2id(password, salt)`) in a slot of `keyslots.cbor` with the same AAD binding.
//!
//! Only `argon2`, `hkdf`, `sha2` and `chacha20poly1305` (`docs/STACK.md`); `keystore.cbor` is never rewritten.

use std::{
    path::Path,
    sync::{Arc, Mutex, PoisonError},
};

use antenna_proto::control::{code, is_pin};
use zeroize::Zeroizing;

use super::{
    KdfParams, MIN_PASSWORD_LEN, RootKey, argon2id,
    slots::{self, Slot},
};
use crate::{
    crypto::{self, Secret32},
    error::{Error, Result},
};

/// The PIN slot's key ID in `keyslots.cbor`.
pub const PIN_ID: &str = "pin";
/// The password slot's key ID in `keyslots.cbor`.
pub const PASSWORD_ID: &str = "password";
const PIN_KDF: &str = "argon2id-v19+hkdf-sha256";
const PASSWORD_KDF: &str = "argon2id-v19";
const PIN_INFO: &[u8] = b"antenna/keyslot/v1/pin";

/// How long the next PIN waits after `failures` wrong ones in a row, ms (D-170): none before the fifth, then 1 min,
/// from the tenth 15 min, from the fifteenth an hour, from the twentieth a day each time.
pub fn delay_ms(failures: u32) -> u64 {
    const MIN: u64 = 60_000;
    match failures {
        0..=4 => 0,
        5..=9 => MIN,
        10..=14 => 15 * MIN,
        15..=19 => 60 * MIN,
        _ => 24 * 60 * MIN,
    }
}

/// The phone's device secret for the PIN (D-170): 32 bytes the app gives the core, at start or later (the keychain
/// keeps them only while the phone is unlocked). Shared between the app's side of the core and the node; its `Debug`
/// shows nothing.
#[derive(Clone, Default)]
pub struct PinSecret(Arc<Mutex<Option<Zeroizing<[u8; 32]>>>>);

impl PinSecret {
    /// The app gave the secret.
    pub fn set(&self, bytes: Zeroizing<[u8; 32]>) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(bytes);
    }

    /// A copy of the secret, if the app gave it.
    pub fn get(&self) -> Option<Zeroizing<[u8; 32]>> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

impl std::fmt::Debug for PinSecret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PinSecret(<redacted>)")
    }
}

fn pin_kek(salt: &[u8; 32], secret: &[u8; 32], pin: &str, params: KdfParams) -> Result<Secret32> {
    let a = argon2id(pin.as_bytes(), salt, params)?;
    let mut ikm = Zeroizing::new([0u8; 64]);
    ikm[..32].copy_from_slice(secret);
    ikm[32..].copy_from_slice(a.as_slice());
    Ok(crypto::hkdf32(salt, ikm.as_slice(), &[PIN_INFO]))
}

/// A slot's Argon2id parameters, refused when missing or out of bounds (a file with weakened parameters).
fn params_of(slot: &Slot) -> Result<KdfParams> {
    match slot.params {
        Some(p) if p.sane() => Ok(p),
        _ => Err(Error::new(code::SLOT_INVALID, "unsupported unlock slot")),
    }
}

fn wrong_pin() -> Error {
    Error::new(code::WRONG_PIN, "wrong PIN")
}

/// Sets the PIN: `root` sealed for `keystore` under the PIN and the device secret, replacing a PIN slot that was
/// there (the count of wrong PINs starts at zero). `fresh` (a node being made): the file gets this slot only, and
/// whatever a previous node in the folder left goes.
pub fn set(
    data_dir: &Path,
    secret: &[u8; 32],
    pin: &str,
    root: &RootKey,
    keystore: &[u8],
    params: KdfParams,
    fresh: bool,
) -> Result<()> {
    if !is_pin(pin) {
        return Err(Error::bad_request("a PIN is four to six digits"));
    }
    let mut f = if fresh {
        slots::SlotsFile::default()
    } else {
        slots::load(data_dir)?
    };
    let slot = Slot::header(PIN_ID, PIN_KDF, Some(params));
    let kek = pin_kek(&slot.salt, secret, pin, params)?;
    let slot = slot.seal(&kek, root, keystore)?;
    f.slots.retain(|s| s.key_id != PIN_ID);
    f.slots.push(slot);
    slots::store(data_dir, &f)
}

/// Whether a PIN slot exists.
pub fn exists(data_dir: &Path) -> Result<bool> {
    Ok(slots::load(data_dir)?
        .slots
        .iter()
        .any(|s| s.key_id == PIN_ID))
}

/// The count of wrong PINs and the wait left at `now`, when a PIN slot exists.
pub fn state(data_dir: &Path, now: u64) -> Result<Option<(u32, u64)>> {
    Ok(slots::load(data_dir)?
        .slots
        .iter()
        .find(|s| s.key_id == PIN_ID)
        .map(|s| (s.fails, wait_left(s, now))))
}

/// The wait left at `now`, never longer than the wait the count calls for (a clock set back must not lock the owner
/// out for longer).
fn wait_left(slot: &Slot, now: u64) -> u64 {
    slot.wait_until_ms
        .saturating_sub(now)
        .min(delay_ms(slot.fails))
}

/// Opens the root key with the PIN at `now`. The attempt is counted, and the count written, before the PIN is tried;
/// a right PIN sets the count back to zero. `PIN_WAIT` (nothing tried) while a wait runs, `WRONG_PIN` for a wrong PIN
/// or another device secret (the two cannot be told apart); the wait itself is [`state`]'s. `NOT_FOUND` when there is
/// no PIN.
pub fn open(
    data_dir: &Path,
    secret: &[u8; 32],
    pin: &str,
    keystore: &[u8],
    now: u64,
) -> Result<RootKey> {
    let mut f = slots::load(data_dir)?;
    let i = f
        .slots
        .iter()
        .position(|s| s.key_id == PIN_ID)
        .ok_or_else(|| Error::new(code::NOT_FOUND, "no PIN on this node"))?;
    let params = params_of(&f.slots[i])?;
    let left = wait_left(&f.slots[i], now);
    if left > 0 {
        return Err(Error::new(code::PIN_WAIT, "too many wrong PINs: wait"));
    }
    if !is_pin(pin) {
        return Err(wrong_pin());
    }
    // Counted first: the attempt is on disk before it is tried
    let fails = f.slots[i].fails.saturating_add(1);
    let wait = delay_ms(fails);
    f.slots[i].fails = fails;
    f.slots[i].wait_until_ms = if wait > 0 {
        now.saturating_add(wait)
    } else {
        0
    };
    slots::store(data_dir, &f)?;
    let slot = &f.slots[i];
    let kek = pin_kek(&slot.salt, secret, pin, params)?;
    match slot.open(&kek, keystore) {
        Some(root) => {
            f.slots[i].fails = 0;
            f.slots[i].wait_until_ms = 0;
            if let Err(e) = slots::store(data_dir, &f) {
                // The PIN was right; only the count stays up until the next right PIN
                tracing::warn!("PIN slot: cannot reset the count of wrong PINs: {}", e.code);
            }
            Ok(root)
        }
        None => Err(wrong_pin()),
    }
}

/// Removes the PIN slot; `false` if there was none.
pub fn remove(data_dir: &Path) -> Result<bool> {
    let mut f = slots::load(data_dir)?;
    let before = f.slots.len();
    f.slots.retain(|s| s.key_id != PIN_ID);
    if f.slots.len() == before {
        return Ok(false);
    }
    slots::store(data_dir, &f)?;
    Ok(true)
}

/// Adds the password slot, or replaces it: `root` sealed for `keystore` under Argon2id of `password`.
pub fn password_set(
    data_dir: &Path,
    password: &str,
    root: &RootKey,
    keystore: &[u8],
    params: KdfParams,
) -> Result<()> {
    if password.len() < MIN_PASSWORD_LEN {
        return Err(Error::bad_request(format!(
            "password must be at least {MIN_PASSWORD_LEN} bytes"
        )));
    }
    let mut f = slots::load(data_dir)?;
    let slot = Slot::header(PASSWORD_ID, PASSWORD_KDF, Some(params));
    let kek = argon2id(password.as_bytes(), &slot.salt, params)?;
    let slot = slot.seal(&kek, root, keystore)?;
    f.slots.retain(|s| s.key_id != PASSWORD_ID);
    f.slots.push(slot);
    slots::store(data_dir, &f)
}

/// Whether a password slot exists.
pub fn password_exists(data_dir: &Path) -> Result<bool> {
    Ok(slots::load(data_dir)?
        .slots
        .iter()
        .any(|s| s.key_id == PASSWORD_ID))
}

/// Opens the root key with the password slot; `WRONG_PASSWORD` when there is none or the password does not open it.
pub fn password_open(data_dir: &Path, password: &str, keystore: &[u8]) -> Result<RootKey> {
    let f = slots::load(data_dir)?;
    let slot = f
        .slots
        .iter()
        .find(|s| s.key_id == PASSWORD_ID)
        .ok_or_else(|| Error::new(code::WRONG_PASSWORD, "wrong password"))?;
    if slot.kdf != PASSWORD_KDF {
        return Err(Error::new(code::SLOT_INVALID, "unsupported unlock slot"));
    }
    let kek = argon2id(password.as_bytes(), &slot.salt, params_of(slot)?)?;
    slot.open(&kek, keystore)
        .ok_or_else(|| Error::new(code::WRONG_PASSWORD, "wrong password"))
}

#[cfg(test)]
mod tests;

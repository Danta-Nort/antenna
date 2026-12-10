// SPDX-License-Identifier: AGPL-3.0-only
//! A phone's PIN and an added password on the node (D-170, `docs/CONTROL.md` §39, experimental): which secret opens
//! the root key, the PIN's attempt counter (in the slot, `keystore::pin`), making a node with a PIN, and the settings
//! that change the PIN and the password.
//!
//! The PIN stands in for the password on the phone: a `password` of four to six digits on a node with a PIN slot is checked
//! as the PIN, through the slot and its counter, everywhere the password is checked (`unlock`, `login`, every
//! command that takes the password, `owner_key_add`'s unlock slot). A password is at least eight bytes, so the two
//! never meet.

use std::sync::PoisonError;

use antenna_proto::control::{PinStatus, code, is_pin};
use data_encoding::BASE64URL_NOPAD;
use zeroize::Zeroizing;

use super::{Node, PwRef, State};
use crate::{
    error::{Error, Result},
    keystore::{self, KdfParams, RootKey, pin},
    now_ms,
};

impl Node {
    /// The device secret the app gave the core, or `PIN_UNAVAILABLE` (a computer, or a phone whose keychain could not
    /// give it).
    fn pin_secret(&self) -> Result<Zeroizing<[u8; 32]>> {
        self.cfg.pin_secret.get().ok_or_else(|| {
            Error::new(
                code::PIN_UNAVAILABLE,
                "no PIN on this device: use the password",
            )
        })
    }

    /// Whether `secret` is to be checked as the PIN: four to six digits, and the node has a PIN slot.
    fn is_pin_here(&self, secret: &str) -> bool {
        is_pin(secret) && pin::exists(&self.cfg.data_dir).unwrap_or(false)
    }

    /// The root key from `secret`, the owner's password or PIN, for the keystore bytes `keystore` (D-170). A PIN goes
    /// through the PIN slot and its counter, one try at a time; a password through `keystore.cbor` and then the
    /// password slot, under the D-37 pause.
    pub(super) async fn root_from_secret(
        &self,
        keystore: Vec<u8>,
        secret: &str,
    ) -> Result<RootKey> {
        let dir = self.cfg.data_dir.clone();
        let secret = Zeroizing::new(secret.to_string());
        if self.is_pin_here(&secret) {
            let device = self.pin_secret()?;
            let _one = self
                .pw_gate
                .acquire()
                .await
                .map_err(|_| Error::internal("password gate closed"))?;
            return tokio::task::spawn_blocking(move || {
                pin::open(&dir, &device, &secret, &keystore, now_ms())
            })
            .await
            .map_err(|e| Error::internal(e.to_string()))?;
        }
        self.with_password_limit(move || {
            match keystore::unlock_bytes(&keystore, secret.as_bytes()) {
                Err(e) if e.code == code::WRONG_PASSWORD => {
                    pin::password_open(&dir, &secret, &keystore).map_err(|_| e)
                }
                r => r,
            }
        })
        .await
    }

    /// The root key from the owner's password or PIN, checked against the keystore remembered at unlock and its
    /// fingerprint (D-38: never the file on disk).
    pub(super) async fn root_for_owner(&self, secret: &str) -> Result<RootKey> {
        let (bytes, fp) = {
            let g = self.pw_ref.lock().unwrap_or_else(PoisonError::into_inner);
            match g.as_ref() {
                Some(r) => (r.keystore.clone(), Zeroizing::new(*r.fingerprint)),
                None => {
                    return Err(Error::new(
                        code::LOCKED,
                        "keystore is locked: run `antenna unlock`",
                    ));
                }
            }
        };
        let root = Box::pin(self.root_from_secret(bytes, secret)).await?;
        if crate::crypto::ct_eq(root.fingerprint().as_slice(), fp.as_slice()) {
            Ok(root)
        } else if self.is_pin_here(secret) {
            Err(Error::new(code::WRONG_PIN, "wrong PIN"))
        } else {
            Err(Error::new(code::WRONG_PASSWORD, "wrong password"))
        }
    }

    /// `pin_status`: how this node opens. Any state, no session.
    pub async fn pin_status(&self) -> Result<PinStatus> {
        let dir = self.cfg.data_dir.clone();
        let available = self.cfg.pin_secret.get().is_some();
        let (st, password) = tokio::task::spawn_blocking(move || {
            Ok::<_, Error>((pin::state(&dir, now_ms())?, pin::password_exists(&dir)?))
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        Ok(PinStatus {
            available,
            pin: st.is_some(),
            password,
            failures: st.map_or(0, |(f, _)| f),
            retry_after_ms: st.map(|(_, w)| w).filter(|w| *w > 0),
        })
    }

    /// `init {pin}`: a node opened by a PIN. Its `keystore.cbor` password is 32 random bytes made here, never shown or
    /// kept; the PIN slot is written before `keystore.cbor` appears, so no node exists that only that password opens.
    pub async fn init_pin(&self, pin_code: Zeroizing<String>) -> Result<()> {
        let mut state = self.state.lock().await;
        if !matches!(*state, State::Uninitialized) {
            return Err(Error::new(code::ALREADY_INITIALIZED, "already initialized"));
        }
        if !is_pin(&pin_code) {
            return Err(Error::bad_request("a PIN is four to six digits"));
        }
        let device = self.pin_secret()?;
        let dir = self.cfg.data_dir.clone();
        let root = tokio::task::spawn_blocking(move || {
            let password =
                Zeroizing::new(BASE64URL_NOPAD.encode(crate::crypto::random_secret().as_slice()));
            keystore::create_with(
                &dir,
                password.as_bytes(),
                KdfParams::DEFAULT,
                |root, bytes| {
                    pin::set(
                        &dir,
                        &device,
                        &pin_code,
                        root,
                        bytes,
                        KdfParams::DEFAULT,
                        true,
                    )
                },
            )
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        let bytes = keystore::read(&self.cfg.data_dir)?;
        let fp_root = root.fingerprint();
        let s = Box::pin(self.open_session(root, None)).await?;
        s.note_password();
        *self.pw_ref.lock().unwrap_or_else(PoisonError::into_inner) = Some(PwRef {
            keystore: bytes,
            fingerprint: fp_root,
        });
        *state = State::Unlocked(s);
        tracing::info!("node created with a PIN");
        Ok(())
    }

    /// `pin_set`: `auth` (the password or the current PIN) was checked; the new PIN is sealed for the keystore
    /// remembered at unlock.
    pub(crate) async fn pin_set(&self, auth: &str, new_pin: Zeroizing<String>) -> Result<()> {
        if !is_pin(&new_pin) {
            return Err(Error::bad_request("a PIN is four to six digits"));
        }
        let device = self.pin_secret()?;
        let root = Box::pin(self.root_for_owner(auth)).await?;
        let bytes = self.remembered_keystore()?;
        let dir = self.cfg.data_dir.clone();
        tokio::task::spawn_blocking(move || {
            pin::set(
                &dir,
                &device,
                &new_pin,
                &root,
                &bytes,
                KdfParams::DEFAULT,
                false,
            )
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        tracing::info!("the PIN was set");
        Ok(())
    }

    /// `pin_remove`: `auth` was checked. While the PIN is the only way in that the owner knows (`auth` is the PIN and
    /// no password slot exists; the `keystore.cbor` password of a node made with a PIN is random), it stays.
    pub(crate) async fn pin_remove(&self, auth: &str) -> Result<()> {
        let dir = self.cfg.data_dir.clone();
        if self.is_pin_here(auth) && !pin::password_exists(&dir)? {
            return Err(Error::bad_request(
                "add a password first: the PIN is the only way into this node",
            ));
        }
        if !pin::remove(&dir)? {
            return Err(Error::new(code::NOT_FOUND, "no PIN on this node"));
        }
        tracing::info!("the PIN was removed");
        Ok(())
    }

    /// `password_set`: `auth` was checked; the new password is sealed for the keystore remembered at unlock.
    pub(crate) async fn password_set(
        &self,
        auth: &str,
        new_password: Zeroizing<String>,
    ) -> Result<()> {
        let root = Box::pin(self.root_for_owner(auth)).await?;
        let bytes = self.remembered_keystore()?;
        let dir = self.cfg.data_dir.clone();
        tokio::task::spawn_blocking(move || {
            pin::password_set(&dir, &new_password, &root, &bytes, KdfParams::DEFAULT)
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        tracing::info!("a password slot was set");
        Ok(())
    }

    fn remembered_keystore(&self) -> Result<Vec<u8>> {
        self.pw_ref
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .map(|r| r.keystore.clone())
            .ok_or_else(|| Error::new(code::LOCKED, "keystore is locked"))
    }
}

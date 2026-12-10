// SPDX-License-Identifier: AGPL-3.0-only
//! Parking the node while the phone app is in the background (D-164, `docs/MAILBOX.md` §6.5).
//!
//! On a phone the node's data folder is in the app group's container, shared with the app's Notification Service
//! Extension, which reads the mailboxes and decrypts while the app sleeps. Two rules follow:
//! - one writer at a time: the extension takes the data folder's lock (`data_lock`) and works only when it gets it, so
//!   the app gives the lock up while it is in the background and the ratchets are never advanced by two processes;
//! - iOS terminates an app that is suspended while it holds a file lock in a shared container (`0xdead10cc`), and an
//!   open SQLite connection in WAL mode holds one for as long as it is open.
//!
//! So [`Node::park`] closes the session (links, loops, the database connection itself) but keeps what belongs to the
//! owner's presence at the app: the owner sessions, the keystore remembered at unlock and the proofs' state. The app
//! then releases the data lock. [`Node::resume`] opens the node again with the device slot and the session comes back
//! under the same owner sessions; a held session waits for it rather than ending. A node without a device slot is not
//! parked: the caller locks it instead, and the owner unlocks it again with the password or Face ID.

use std::sync::{Arc, PoisonError};

use antenna_proto::control::code;

use super::{Node, State};
use crate::{
    error::{Error, Result},
    keystore,
};

/// The longest a park waits for the queues' mailbox copies: inside the app's background task (iOS gives about 30 s),
/// with time left for the app's own wait for a send in progress (at most 8 s) and the park itself.
const PARK_FLUSH: std::time::Duration = std::time::Duration::from_secs(15);

impl super::Session {
    /// Puts every link's queued copies and group frames into the contacts' mailboxes, all links at once, waiting for
    /// puts already on their way (the link's put lock), for at most `within`.
    pub(crate) async fn flush_mailbox_copies(self: &Arc<Self>, within: std::time::Duration) {
        let mut all = tokio::task::JoinSet::new();
        for rt in self.running_links() {
            let l = rt.shared.clone();
            all.spawn(async move {
                l.mbx_put_copies().await;
                if let Err(e) = l.group_flush().await {
                    tracing::debug!("link {}: group mailbox flush: {}", l.short(), e.code);
                }
            });
            // A photo sent a moment ago: its pieces after the copies, within the same time (D-187)
            let (me, link) = (self.clone(), rt.shared.link_id);
            all.spawn(async move { me.mbx_put_files(link).await });
        }
        if tokio::time::timeout(within, all.join_all()).await.is_err() {
            tracing::info!(
                "park: the mailbox copies did not all go within {within:?}; the rest waits in the queue"
            );
        }
    }
}

impl Node {
    /// Parks the node: the session closes and its database with it. `false`, and nothing changed, when the node is not
    /// unlocked or could not be opened again without the password (no device key, no device slot for this keystore).
    pub async fn park(&self) -> Result<bool> {
        self.park_within(PARK_FLUSH).await
    }

    /// [`Self::park`] with the mailbox flush capped at `limit` (at most [`PARK_FLUSH`]): the app passes what is left of
    /// its background task, so the database is closed and the data folder's lock given up before iOS suspends the app
    /// (an app suspended while it holds a file lock in the shared container is ended, `0xdead10cc`, T-14). The flush
    /// also stops at once on [`Self::hurry_park`].
    pub async fn park_within(&self, limit: std::time::Duration) -> Result<bool> {
        let mut state = self.state.lock().await;
        let State::Unlocked(s) = &*state else {
            return Ok(false);
        };
        let s = s.clone();
        // Server first (D-181): what was just sent reaches the contacts' mailboxes before the session closes; the app
        // parks under a background task, so a message sent a moment before the app went away still leaves. Also when
        // the node is then locked rather than parked (no device slot)
        // A session without the history (the phone locked, D-164 as amended 2026-12-06) has nothing of its own to flush
        let limit = if *self.hurry.borrow() || s.receive_only {
            std::time::Duration::ZERO
        } else {
            limit.min(PARK_FLUSH)
        };
        let mut hurry = self.hurry.subscribe();
        tokio::select! {
            () = s.flush_mailbox_copies(limit) => {}
            _ = hurry.wait_for(|h| *h) => {
                tracing::info!("park: iOS is suspending the app: the rest of the copies waits in the queue");
            }
        }
        if !self.can_reopen() {
            return Ok(false);
        }
        // Before the session closes: a held owner session that sees it close must find the node parked
        self.parked.send_replace(true);
        s.shutdown().await;
        s.db.lock().unwrap_or_else(PoisonError::into_inner).close();
        *state = State::Parked;
        tracing::info!("node parked (the app is in the background)");
        Ok(true)
    }

    /// Opens a parked node again with the device slot. A slot that no longer opens the keystore the owner unlocked
    /// leaves the node locked: the owner's sessions end and the password (or Face ID) is asked for.
    pub async fn resume(&self) -> Result<()> {
        self.hurry.send_replace(false);
        let mut state = self.state.lock().await;
        if !matches!(*state, State::Parked) {
            return Ok(());
        }
        let opened = match self.reopen_root() {
            Ok(root) => Box::pin(self.open_session(root, None)).await,
            Err(e) => Err(e),
        };
        match opened {
            Ok(s) => {
                *state = State::Unlocked(s);
                self.parked.send_replace(false);
                tracing::info!("node resumed");
                Ok(())
            }
            Err(e) => {
                tracing::warn!("node could not resume: {}", e.code);
                *state = State::Locked;
                // A slot of another keystore goes; the unlock key not at hand (the phone locked again) takes nothing
                // away: the owner's next unlock or return to the front opens the node
                if e.code != code::LOCKED {
                    self.forget_device_slot();
                }
                *self.pw_ref.lock().unwrap_or_else(PoisonError::into_inner) = None;
                self.proofs
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .clear();
                self.owner_sessions
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .clear();
                self.parked.send_replace(false);
                self.inbox.send_modify(|v| *v += 1);
                Err(e)
            }
        }
    }

    /// iOS is about to suspend the app (its background task expires, T-14): a park on its way stops its flush and
    /// closes the database now; a park that starts later skips the flush. Cleared by [`Self::resume`].
    pub fn hurry_park(&self) {
        self.hurry.send_replace(true);
    }

    /// The last moment before iOS suspends the app, when a park could not finish in time (T-14): closes the open
    /// session's database connection, waiting at most `within` for a request that holds it. `true` when no
    /// connection is open any more. The session stays as it is; the app locks the node when it comes back.
    pub fn close_db_now(&self, within: std::time::Duration) -> bool {
        let Some(db) = self
            .open_db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .upgrade()
        else {
            return true;
        };
        let until = std::time::Instant::now() + within;
        loop {
            match db.try_lock() {
                Ok(mut g) => {
                    g.close();
                    return true;
                }
                Err(std::sync::TryLockError::Poisoned(p)) => {
                    p.into_inner().close();
                    return true;
                }
                Err(std::sync::TryLockError::WouldBlock) => {
                    if std::time::Instant::now() >= until {
                        return false;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
        }
    }

    /// The last moment before iOS suspends the app (T-14), with [`Self::close_db_now`]: closes the open session's file
    /// stores, whatever the session's state. Each link's store is an iroh-blobs database (redb) that holds byte-range
    /// locks on its file in the data folder while open; a park that did not finish never reached the session's own
    /// close of them, and a task still running (a photo's pieces on their way to the mailbox, a download) would open
    /// one again. After this none opens until the next session.
    pub async fn close_files_now(&self) {
        let files = self
            .open_files
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .upgrade();
        if let Some(f) = files {
            f.shutdown().await;
        }
    }

    /// The node is parked.
    pub fn is_parked(&self) -> bool {
        *self.parked.borrow()
    }

    /// Waits until the node is no longer parked (resumed, or locked).
    pub async fn unparked(&self) {
        let mut rx = self.parked.subscribe();
        while *rx.borrow_and_update() {
            if rx.changed().await.is_err() {
                return;
            }
        }
    }

    /// The root key to open a parked node again, only if it is the one the owner unlocked (the fingerprint remembered
    /// at unlock): a slot left from another keystore, or a keystore replaced on disk, does not open the node. From the
    /// unlock slot with the unlock key (a split store, D-164 as amended 2026-12-06), or from the device slot when it
    /// holds the root key (a store that is one file). A split store without the unlock key at hand is `LOCKED`.
    fn reopen_root(&self) -> Result<keystore::RootKey> {
        let dk = self
            .cfg
            .device_key
            .as_ref()
            .ok_or_else(|| Error::new(code::LOCKED, "no device key"))?;
        let fp = {
            let g = self.pw_ref.lock().unwrap_or_else(PoisonError::into_inner);
            match g.as_ref() {
                Some(r) => r.fingerprint.clone(),
                None => return Err(Error::new(code::LOCKED, "keystore is locked")),
            }
        };
        let ks = keystore::read(&self.cfg.data_dir)?;
        let root = match self.cfg.unlock_key.get() {
            Some(uk) if keystore::slots::unlock_exists(&self.cfg.data_dir) => {
                keystore::slots::unlock_open(&self.cfg.data_dir, &uk, &ks)?
            }
            _ => match keystore::slots::device_open_any(&self.cfg.data_dir, dk.bytes(), &ks)? {
                keystore::slots::DeviceOpened::Root(r) => r,
                keystore::slots::DeviceOpened::Receive(_) => {
                    return Err(Error::new(
                        code::LOCKED,
                        "the history opens when the phone is unlocked",
                    ));
                }
            },
        };
        if !crate::crypto::ct_eq(root.fingerprint().as_slice(), fp.as_slice()) {
            return Err(Error::new(
                code::SLOT_INVALID,
                "the device slot belongs to another keystore",
            ));
        }
        Ok(root)
    }

    /// Whether a park can be followed by a resume without the password: the device slot holds the root key, or the
    /// unlock slot exists (its key comes with the app's return to the front).
    fn can_reopen(&self) -> bool {
        if self.cfg.device_key.is_none() {
            return false;
        }
        keystore::slots::unlock_exists(&self.cfg.data_dir) || self.reopen_root().is_ok()
    }

    /// After an unlock (the database opened with `root`): the phone's slots get it (D-164). A store that is one file:
    /// the device slot seals the root key. A split one (D-164 as amended 2026-12-06): the unlock slot seals the root key
    /// under the unlock key, and the device slot only the receive store's keys. A failure only means the extension
    /// shows "New message" and the app asks for the PIN or Face ID after the background.
    pub(super) fn keep_device_slot(
        &self,
        root: &zeroize::Zeroizing<[u8; 32]>,
        mode: crate::store::split::Mode,
    ) {
        let Some(dk) = &self.cfg.device_key else {
            return;
        };
        let root = keystore::RootKey::from_handover(root);
        let dir = &self.cfg.data_dir;
        let r = keystore::read(dir).and_then(|ks| match mode {
            crate::store::split::Mode::Split => {
                if let Some(uk) = self.cfg.unlock_key.get() {
                    keystore::slots::unlock_set(dir, &uk, &root, &ks)?;
                }
                keystore::slots::device_set_receive(dir, dk.bytes(), &root, &ks)
            }
            _ => keystore::slots::device_set(dir, dk.bytes(), &root, &ks),
        });
        if let Err(e) = r {
            tracing::warn!("device slot: {}", e.code);
        }
    }

    /// A phone app launched in the background for a call (D-217): a locked node opens from the device slot, as the
    /// notification extension's run does (D-164), so the call connects before the owner unlocks; a parked one resumes.
    /// What it opened locks again in [`Self::close_after_call`]. The keystore and root fingerprint are remembered as
    /// at an unlock, so the owner's password or PIN is checked against them when the owner unlocks during the call.
    pub async fn open_for_call(&self) -> Result<()> {
        let mut state = self.state.lock().await;
        let was_parked = match *state {
            State::Unlocked(_) => return Ok(()),
            State::Parked => {
                // The phone unlocked: the node resumes with its history as on a return to the front
                if self.cfg.unlock_key.get().is_some() || !self.split_slots() {
                    drop(state);
                    return self.resume().await;
                }
                true
            }
            State::Uninitialized => {
                return Err(Error::new(
                    code::NOT_INITIALIZED,
                    "run `antenna init` first",
                ));
            }
            State::Locked => false,
        };
        let dk = self
            .cfg
            .device_key
            .as_ref()
            .ok_or_else(|| Error::new(code::LOCKED, "no device key"))?;
        let bytes = keystore::read(&self.cfg.data_dir)?;
        let opened = keystore::slots::device_open_any(&self.cfg.data_dir, dk.bytes(), &bytes)?;
        let unlocked = match opened {
            keystore::slots::DeviceOpened::Root(root) => Ok(root),
            keystore::slots::DeviceOpened::Receive(keys) => match self.cfg.unlock_key.get() {
                Some(uk) => {
                    keystore::slots::unlock_open(&self.cfg.data_dir, &uk, &bytes).map_err(|_| keys)
                }
                None => Err(keys),
            },
        };
        let (s, fingerprint) = match unlocked {
            Ok(root) => {
                let fingerprint = root.fingerprint();
                (Box::pin(self.open_session(root, None)).await?, fingerprint)
            }
            // The phone is locked: the receive store alone, the history waits (D-164 as amended 2026-12-06)
            Err(keys) => (
                Box::pin(self.open_receive_session(&keys)).await?,
                keys.fingerprint.clone(),
            ),
        };
        if !was_parked {
            *self.pw_ref.lock().unwrap_or_else(PoisonError::into_inner) = Some(super::PwRef {
                keystore: bytes,
                fingerprint,
            });
        }
        *state = State::Unlocked(s);
        self.parked.send_replace(false);
        self.call_was_parked
            .store(was_parked, std::sync::atomic::Ordering::SeqCst);
        self.opened_for_call
            .store(true, std::sync::atomic::Ordering::SeqCst);
        tracing::info!("node opened for a call");
        Ok(())
    }

    /// The device slot holds only the receive store's keys (a split store, D-164 as amended 2026-12-06).
    fn split_slots(&self) -> bool {
        let Some(dk) = &self.cfg.device_key else {
            return false;
        };
        keystore::read(&self.cfg.data_dir)
            .and_then(|ks| keystore::slots::device_open_any(&self.cfg.data_dir, dk.bytes(), &ks))
            .is_ok_and(|o| matches!(o, keystore::slots::DeviceOpened::Receive(_)))
    }

    /// The call's session ended (D-217): a node [`Self::open_for_call`] opened locks again, the device slot kept,
    /// unless the owner logged in meanwhile.
    pub async fn close_after_call(&self) {
        let owner = self
            .owner_sessions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .has_owner_session(crate::now_ms());
        // A session without the history ends with the call whoever logged in meanwhile (D-164 as amended 2026-12-06)
        if self.reopen_after_call(owner).await {
            return;
        }
        if !self
            .opened_for_call
            .load(std::sync::atomic::Ordering::SeqCst)
        {
            return;
        }
        if owner {
            self.opened_for_call
                .store(false, std::sync::atomic::Ordering::SeqCst);
            return;
        }
        if let Err(e) = self.lock_as(false).await {
            tracing::warn!("lock after a call: {}", e.code);
        }
        tracing::info!("node locked again after the call");
    }

    /// A call's session that ran without the history (D-164 as amended 2026-12-06) is over: the node is parked, as the
    /// app's background has it, when it was parked before the call or the owner logged in during it; and opens again
    /// with the history at once when the phone is unlocked (the unlock key at hand). `false`: the session had the
    /// history, nothing done here.
    async fn reopen_after_call(&self, owner: bool) -> bool {
        let was_parked = self
            .call_was_parked
            .swap(false, std::sync::atomic::Ordering::SeqCst);
        let mut state = self.state.lock().await;
        let State::Unlocked(s) = &*state else {
            return false;
        };
        if !s.receive_only {
            return false;
        }
        let s = s.clone();
        self.opened_for_call
            .store(false, std::sync::atomic::Ordering::SeqCst);
        if !(owner || was_parked) {
            drop(state);
            if let Err(e) = self.lock_as(false).await {
                tracing::warn!("lock after a call: {}", e.code);
            }
            return true;
        }
        self.parked.send_replace(true);
        s.shutdown().await;
        s.db.lock().unwrap_or_else(PoisonError::into_inner).close();
        *state = State::Parked;
        drop(state);
        tracing::info!(
            "the call is over: the node waits for the phone's unlock to open with the history"
        );
        if self.cfg.unlock_key.get().is_some()
            && let Err(e) = self.resume().await
        {
            tracing::warn!("open with the history after a call: {}", e.code);
        }
        true
    }

    /// Whether this is a phone's core with a device key (D-164): the only kind that opens for a call (D-217).
    pub fn has_device_key(&self) -> bool {
        self.cfg.device_key.is_some()
    }

    /// The owner logged in: a node opened for a call stays open when the call ends (D-217).
    pub fn owner_present(&self) {
        self.opened_for_call
            .store(false, std::sync::atomic::Ordering::SeqCst);
    }

    /// The owner locked the node: the device slot and the unlock slot go (D-164).
    pub(super) fn forget_device_slot(&self) {
        if self.cfg.device_key.is_none() {
            return;
        }
        for r in [
            keystore::slots::device_remove(&self.cfg.data_dir),
            keystore::slots::unlock_remove(&self.cfg.data_dir),
        ] {
            if let Err(e) = r {
                tracing::warn!("device slot: {}", e.code);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::*;
    use crate::{
        node::NodeConfig,
        transport::{NetConfig, RelayConfig},
    };
    use antenna_proto::LinkId;

    /// What this process holds open under `dir` (Linux: `/proc/self/fd`; elsewhere nothing is seen).
    fn open_under(dir: &Path) -> Vec<String> {
        if !cfg!(target_os = "linux") {
            return Vec::new();
        }
        let prefix = dir.display().to_string();
        std::fs::read_dir("/proc/self/fd")
            .unwrap()
            .flatten()
            .filter_map(|e| std::fs::read_link(e.path()).ok())
            .map(|p| p.display().to_string())
            .filter(|p| p.starts_with(&prefix))
            .collect()
    }

    /// T-14: iOS's expiry comes while a park cannot finish (it holds the node's state while it stops the links), and a
    /// link's file store is open: an iroh-blobs database whose redb file in the data folder carries file locks
    /// (the app group's container on a phone, `0xdead10cc` if the app is suspended so). The last-moment close shuts
    /// the store without the node's state, and a task still at work (a photo's pieces on their way to the mailbox, a
    /// download) opens none again. Negative controls (each seen failing once): `close_files_now` doing nothing left
    /// `blobs.db` open; `Files::store` without its `closed` check opened a new store after the close.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_release_closes_the_file_stores_and_none_opens_again() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("data");
        std::fs::create_dir_all(&data).unwrap();
        let mut nc = NodeConfig::new(
            data.clone(),
            NetConfig {
                relay: RelayConfig::parse("disabled").unwrap(),
                bind_ip: Some([127, 0, 0, 1].into()),
            },
        );
        nc.files.links_dir = tmp.path().join("links");
        let node = Node::new(nc);
        node.init(zeroize::Zeroizing::new(
            "correct horse battery staple".into(),
        ))
        .await
        .unwrap();
        let files = node.session_opt().await.unwrap().files.clone().unwrap();
        let peer = iroh::SecretKey::from_bytes(&[6; 32]).public();
        let quarantine = data.join("quarantine");
        let store = files.store(&LinkId([5; 32]), peer).await.unwrap();
        if cfg!(target_os = "linux") {
            assert!(
                open_under(&quarantine)
                    .iter()
                    .any(|p| p.ends_with("blobs.db")),
                "the store holds its database open: {:?}",
                open_under(&quarantine)
            );
        }

        let stuck_park = node.state.lock().await;
        node.close_files_now().await;
        assert_eq!(
            open_under(&quarantine),
            Vec::<String>::new(),
            "still open after the release"
        );
        for link in [LinkId([5; 32]), LinkId([7; 32])] {
            let e = files.store(&link, peer).await.err().expect("refused");
            assert_eq!(e.code, code::LOCKED, "{e}");
        }
        assert_eq!(
            open_under(&quarantine),
            Vec::<String>::new(),
            "a store opened again after the release"
        );
        drop(stuck_park);
        drop(store);
        node.lock().await.unwrap();
    }
}

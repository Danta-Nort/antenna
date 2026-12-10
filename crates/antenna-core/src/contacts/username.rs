// SPDX-License-Identifier: AGPL-3.0-only
//! The owner's `@name` and adding a contact by name (CONTACTS §4.1 "address", §7; D-171, experimental).
//!
//! A name is an address: the directory publishes the address invite's endpoint key `ek_U` and its secret `s_U`, and
//! anyone who looks the name up can pair with it (v2 only). The address invite is never burned by use; it holds one
//! session at a time, takes at most 30 pairing attempts an hour and stops taking new ones while 20 requests wait for
//! the owner.

use std::{
    collections::VecDeque,
    sync::{Arc, PoisonError},
    time::{Duration, Instant},
};

use antenna_proto::{
    LinkId,
    contact::{ContactMsg, ContactRequest},
    control::{Event, Input, LinkedReply, Reply, UsernameInfo, code},
    directory::{self, DirRecord},
    invite::InviteLink,
};
use ed25519_dalek::{Signer, SigningKey};
use rusqlite::{OptionalExtension, params};
use tokio::sync::mpsc;
use zeroize::Zeroizing;

use super::{
    ContactState,
    directory::{Directory, PutError, check_record},
};
use crate::{
    crypto::{self, Secret32},
    error::{Error, Result},
    node::Session,
    now_ms,
    pairing::{self, JoinOpts, Ui},
    store::Db,
};

/// Pairing attempts the address invite takes in an hour (CONTACTS §4.1).
pub const ATTEMPTS_PER_HOUR: usize = 30;
/// Requests waiting for the owner beyond which the address invite takes no new sessions.
pub const MAX_PENDING_REQUESTS: usize = 20;
/// How long a removed name stays held for this key (CONTACTS §7.1).
pub const HOLD_MS: u64 = directory::HOLD_S * 1000;

/// The owner's name as kept here.
#[derive(Clone)]
pub struct OwnName {
    /// As typed.
    pub shown: String,
    /// Canonical (lower case).
    pub name: String,
    /// `shown`, `hidden` or `none`.
    pub state: String,
    /// `ek_U` seed.
    pub ek: Secret32,
    /// `s_U`.
    pub secret: Secret32,
    /// The record's `seq`, increasing forever for this key.
    pub seq: u64,
    /// After a removal: the end of the hold.
    pub held_until_ms: Option<u64>,
    /// The `seq` of the record the directory confirmed (0: none yet).
    pub published_seq: u64,
}

impl OwnName {
    /// Shown here, but the directory has not confirmed the current record: published again with backoff.
    pub fn pending(&self) -> bool {
        self.state == "shown" && self.published_seq != self.seq
    }
}

/// The first wait before an unconfirmed @name is published again, and the longest.
const REPUBLISH_FIRST: std::time::Duration = std::time::Duration::from_secs(30);
const REPUBLISH_MAX: std::time::Duration = std::time::Duration::from_secs(30 * 60);

impl Db {
    pub(super) fn own_name(&self) -> Result<Option<OwnName>> {
        let r = self
            .conn()
            .query_row(
                "SELECT shown, name, state, ek, secret, seq, held_until_ms, published_seq FROM username WHERE id = 1",
                [],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, Vec<u8>>(3)?,
                        r.get::<_, Vec<u8>>(4)?,
                        r.get::<_, i64>(5)?,
                        r.get::<_, Option<i64>>(6)?,
                        r.get::<_, i64>(7)?,
                    ))
                },
            )
            .optional()?;
        let Some((shown, name, state, ek, s, seq, held, published)) = r else {
            return Ok(None);
        };
        let k = |v: Vec<u8>| -> Result<Secret32> {
            Ok(Zeroizing::new(v.try_into().map_err(|_| {
                Error::internal("db: name key is not 32 bytes")
            })?))
        };
        Ok(Some(OwnName {
            shown,
            name,
            state,
            ek: k(ek)?,
            secret: k(s)?,
            seq: seq.max(0) as u64,
            held_until_ms: held.map(|h| h.max(0) as u64),
            published_seq: published.max(0) as u64,
        }))
    }

    pub(super) fn own_name_save(&self, n: &OwnName) -> Result<()> {
        self.conn().execute(
            "INSERT OR REPLACE INTO username(id, shown, name, state, ek, secret, seq, held_until_ms, published_seq)
             VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                n.shown,
                n.name,
                n.state,
                &n.ek[..],
                &n.secret[..],
                n.seq as i64,
                n.held_until_ms.map(|h| h as i64),
                n.published_seq as i64
            ],
        )?;
        Ok(())
    }
}

pub(super) fn bad_name(e: impl std::fmt::Display) -> Error {
    Error::new(
        code::BAD_NAME,
        format!("{e}: 5–32 of a–z, 0–9 and _, starting with a letter, no __, not ending in _"),
    )
}

impl Session {
    pub(super) fn directory(&self) -> Result<Directory> {
        Directory::new(&*self.mbx.client()?, &self.cfg.directory)
    }

    pub(super) fn own_name(&self) -> Result<Option<OwnName>> {
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .own_name()
    }

    fn name_info(&self, n: Option<&OwnName>) -> UsernameInfo {
        match n {
            Some(n) if n.state != "none" => UsernameInfo {
                name: Some(n.shown.clone()),
                state: n.state.clone(),
                held_until_ms: None,
                directory: Some(self.cfg.directory.clone()),
                pending: n.pending(),
                profile_shared: Some(self.profile_shared()),
            },
            Some(n) => UsernameInfo {
                name: None,
                state: "none".into(),
                held_until_ms: n.held_until_ms.filter(|h| *h > now_ms()),
                directory: None,
                pending: false,
                profile_shared: Some(self.profile_shared()),
            },
            None => UsernameInfo {
                name: None,
                state: "none".into(),
                held_until_ms: None,
                directory: None,
                pending: false,
                profile_shared: Some(self.profile_shared()),
            },
        }
    }

    /// `username_get`.
    pub fn username_get(&self) -> Result<UsernameInfo> {
        Ok(self.name_info(self.own_name()?.as_ref()))
    }

    /// Publishes the record of `n` (with a fresh `seq` and the address endpoint's relay).
    async fn publish(self: &Arc<Self>, n: &mut OwnName) -> Result<()> {
        let relay = self.address_relay(n).await?;
        n.seq = n.seq.saturating_add(1);
        let key = SigningKey::from_bytes(&n.ek);
        let rec = DirRecord {
            v: directory::RECORD_VERSION,
            name: n.name.clone(),
            endpoint: key.verifying_key().to_bytes(),
            secret: *n.secret,
            relay,
            seq: n.seq,
            created: now_ms() / 1000,
        };
        // The `seq` is spent whatever the answer: it only grows
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .own_name_save(n)?;
        match self.directory()?.put(&key, &rec).await {
            Ok(()) => {
                n.published_seq = n.seq;
                self.db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .own_name_save(n)?;
                // The card that lets people write first through the server (PROTOCOL §29.8): its failure leaves the
                // name working the live way
                if let Err(e) = self.card_publish(n, true).await {
                    tracing::info!("@name: the address card is not published: {}", e.code);
                }
                // The public profile (D-207): a new key or name starts with none in the directory
                self.dir_profile_spawn(true);
                Ok(())
            }
            Err(PutError::Taken) => Err(if n.held_until_ms.is_some_and(|h| h > now_ms()) {
                Error::new(
                    code::NAME_HELD,
                    "this name is still held for its previous owner",
                )
            } else {
                Error::new(code::NAME_TAKEN, "this name belongs to someone else")
            }),
            Err(PutError::Other(e)) => Err(e),
        }
    }

    /// `username_set`: takes a name (a new name gets a new `ek_U`, `s_U`, CONTACTS §4.1) and publishes it.
    pub async fn username_set(self: &Arc<Self>, name: &str) -> Result<UsernameInfo> {
        let canonical = directory::normalize_name(name).map_err(bad_name)?;
        let shown = name.trim().trim_start_matches('@').to_string();
        let old = self.own_name()?;
        let mut n = match old.clone() {
            // The same name (shown again, or its case changed): the same address
            Some(o) if o.name == canonical => OwnName {
                shown,
                state: "shown".into(),
                ..o
            },
            other => OwnName {
                shown,
                name: canonical,
                state: "shown".into(),
                ek: crypto::random_secret(),
                secret: crypto::random_secret(),
                seq: 0,
                held_until_ms: other.and_then(|o| o.held_until_ms),
                published_seq: 0,
            },
        };
        // A different name of an old key: the old record goes first (the directory then holds it for that key)
        let mut old_removed = false;
        if let Some(o) = &old
            && o.name != n.name
            && o.state == "shown"
        {
            let key = SigningKey::from_bytes(&o.ek);
            match self.directory()?.delete(&key, &o.name, o.seq + 1).await {
                Ok(()) => old_removed = true,
                Err(e) => tracing::info!("username: the old name was not removed: {}", e.code),
            }
        }
        if let Err(e) = self.publish(&mut n).await {
            if e.code == code::NAME_TAKEN || e.code == code::NAME_HELD {
                // A refusal is final and the directory stored nothing under the new key: this node keeps the name it
                // had, hidden when its record left the directory above (held for this key, as after `username_hide`),
                // or none. Any other error keeps the new name and its key: the record may have reached the directory.
                let back = match old {
                    Some(o) if old_removed => OwnName {
                        state: "hidden".into(),
                        held_until_ms: Some(now_ms() + HOLD_MS),
                        ..o
                    },
                    Some(o) => o,
                    None => OwnName {
                        state: "none".into(),
                        ..n
                    },
                };
                self.db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .own_name_save(&back)?;
                self.address_restart();
            } else {
                // Kept and shown here, not confirmed: published again by itself, so nobody has to type it twice
                self.republish_start();
            }
            return Err(e);
        }
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .own_name_save(&n)?;
        self.address_restart();
        // A service node's address link names the old key: it is written again at the next start
        if self.cfg.service_address.is_some() {
            let _ = std::fs::remove_file(self.cfg.data_dir.join(super::support::SERVICE_LINK_FILE));
        }
        Ok(self.name_info(Some(&n)))
    }

    /// `username_hide`: the record leaves the directory, the name and its keys stay here.
    pub async fn username_hide(self: &Arc<Self>) -> Result<UsernameInfo> {
        let mut n = self
            .own_name()?
            .filter(|n| n.state != "none")
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no @name to hide"))?;
        if n.state == "shown" {
            n.seq += 1;
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .own_name_save(&n)?;
            self.directory()?
                .delete(&SigningKey::from_bytes(&n.ek), &n.name, n.seq)
                .await?;
        }
        n.state = "hidden".into();
        n.held_until_ms = Some(now_ms() + HOLD_MS);
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .own_name_save(&n)?;
        self.address_restart();
        Ok(self.name_info(Some(&n)))
    }

    /// `username_remove`: the record leaves the directory and the name is held for this key for 14 days.
    pub async fn username_remove(self: &Arc<Self>) -> Result<UsernameInfo> {
        let mut n = self
            .own_name()?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no @name to remove"))?;
        if n.state == "shown" {
            n.seq += 1;
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .own_name_save(&n)?;
            self.directory()?
                .delete(&SigningKey::from_bytes(&n.ek), &n.name, n.seq)
                .await?;
        }
        n.state = "none".into();
        n.held_until_ms = Some(now_ms() + HOLD_MS);
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .own_name_save(&n)?;
        self.address_restart();
        Ok(self.name_info(Some(&n)))
    }

    /// The relay of the address endpoint: it is up while the name is shown.
    pub(super) async fn address_relay(self: &Arc<Self>, n: &OwnName) -> Result<String> {
        let ep = pairing::address_endpoint(&self.cfg.net, &n.ek).await?;
        let relay = ep.addr().relay_urls().next().map(|u| u.to_string());
        ep.close().await;
        relay
            .filter(|r| directory::valid_relay(r))
            .ok_or_else(|| Error::new(code::NETWORK, "no relay for the @name's address yet"))
    }

    /// Publishes a shown name the directory has not confirmed (a failed `username_set`, or a name kept before
    /// confirmations were recorded) again: 30 s, then twice as long each time up to 30 min, until it is confirmed,
    /// refused, changed, or the node closes. Restarting replaces a running loop.
    pub(crate) fn republish_start(self: &Arc<Self>) {
        let generation = self
            .contacts
            .republish_gen
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            + 1;
        if !matches!(self.own_name(), Ok(Some(n)) if n.pending()) {
            return;
        }
        let me = self.clone();
        tokio::spawn(async move { me.republish_loop(generation).await });
    }

    async fn republish_loop(self: Arc<Self>, generation: u64) {
        let current = |me: &Self| {
            me.contacts
                .republish_gen
                .load(std::sync::atomic::Ordering::SeqCst)
                == generation
                && !me.is_closed()
        };
        let mut wait = REPUBLISH_FIRST;
        loop {
            tokio::time::sleep(wait).await;
            if !current(&self) {
                return;
            }
            let mut n = match self.own_name() {
                Ok(Some(n)) if n.pending() => n,
                _ => return,
            };
            match self.publish(&mut n).await {
                Ok(()) => {
                    tracing::info!("@name: published");
                    self.address_restart();
                    return;
                }
                Err(e) if e.code == code::NAME_TAKEN || e.code == code::NAME_HELD => {
                    // Someone else has it now: nothing of it stays shown here
                    tracing::info!("@name: refused by the directory: {}", e.code);
                    n.state = "none".into();
                    let saved = self
                        .db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .own_name_save(&n);
                    if let Err(e) = saved {
                        tracing::warn!("@name: {}", e.code);
                    }
                    self.address_restart();
                    return;
                }
                Err(e) => tracing::debug!("@name: not published yet: {}", e.code),
            }
            wait = (wait * 2).min(REPUBLISH_MAX);
        }
    }

    /// Starts (again) the address invite of a shown name; stops it otherwise.
    pub(crate) fn address_restart(self: &Arc<Self>) {
        let generation = self
            .contacts
            .address_gen
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            + 1;
        let n = match self.own_name() {
            Ok(Some(n)) if n.state == "shown" || n.state == super::support::SERVICE_STATE => n,
            _ => return,
        };
        // A card not published yet (a server that took none before, or a failure): tried at every start
        if n.state == "shown" && n.published_seq == n.seq {
            let me = self.clone();
            let n2 = n.clone();
            tokio::spawn(async move {
                if let Err(e) = me.card_publish(&n2, false).await {
                    tracing::info!("@name: the address card is not published: {}", e.code);
                }
                // The public profile (D-207), when the directory does not have the current one yet
                if let Err(e) = me.dir_profile_sync(false).await {
                    tracing::info!("@name: the directory profile is not up to date: {}", e.code);
                }
            });
        }
        let me = self.clone();
        tokio::spawn(async move { me.address_loop(n, generation).await });
    }

    fn address_current(&self, generation: u64) -> bool {
        self.contacts
            .address_gen
            .load(std::sync::atomic::Ordering::SeqCst)
            == generation
            && !self.is_closed()
    }

    async fn address_loop(self: Arc<Self>, n: OwnName, generation: u64) {
        let ep = match pairing::address_endpoint(&self.cfg.net, &n.ek).await {
            Ok(e) => e,
            Err(e) => {
                tracing::warn!("@name address: cannot start: {}", e.code);
                return;
            }
        };
        let mut attempts: VecDeque<Instant> = VecDeque::new();
        let tick = Duration::from_millis(500);
        while self.address_current(generation) {
            let inc = tokio::select! {
                i = ep.accept() => i,
                _ = tokio::time::sleep(tick) => continue,
                _ = self.closed_wait() => break,
            };
            let Some(inc) = inc else { break };
            while attempts
                .front()
                .is_some_and(|t| t.elapsed() > Duration::from_secs(3600))
            {
                attempts.pop_front();
            }
            let waiting = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .links_in_state(ContactState::Request)
                .map(|v| v.len())
                .unwrap_or(0);
            // A service node accepts every request at once (D-180): nothing waits, and many people may come
            let (per_hour, max_waiting) = if n.state == super::support::SERVICE_STATE {
                (super::support::SERVICE_ATTEMPTS_PER_HOUR, usize::MAX)
            } else {
                (ATTEMPTS_PER_HOUR, self.cfg.max_requests)
            };
            if attempts.len() >= per_hour || waiting >= max_waiting {
                inc.refuse();
                continue;
            }
            attempts.push_back(Instant::now());
            let Ok(accepting) = inc.accept() else {
                continue;
            };
            let Ok(Ok(conn)) = tokio::time::timeout(pairing::STEP_TIMEOUT, accepting).await else {
                continue;
            };
            let (ev_tx, _ev_rx) = mpsc::unbounded_channel::<Event>();
            let (in_tx, in_rx) = mpsc::unbounded_channel::<Input>();
            let mut ui = Ui {
                events: ev_tx,
                inputs: in_rx,
            };
            let s2 = self.clone();
            let persist: pairing::Persist<'_> = Box::new(move |rec| s2.persist_link(rec));
            let session =
                pairing::address_once(conn, &ep, &n.secret, &self.cfg.net, &mut ui, persist);
            let mut session = Box::pin(session);
            // One session at a time: the others are refused and retry (`busy`, CONTACTS §4.1)
            let r = loop {
                tokio::select! {
                    r = &mut session => break r,
                    i = ep.accept() => if let Some(i) = i { i.refuse(); },
                }
            };
            drop(in_tx);
            match r {
                Ok(p) => {
                    self.contact_paired(&p, "", None);
                    if let Err(e) = self.start_paired_link(p).await {
                        tracing::warn!("@name address: link: {}", e.code);
                    }
                }
                Err(e) => tracing::info!("@name address: a pairing ended: {}", e.code),
            }
        }
        ep.close().await;
    }

    /// Our request frame's `@name` and its proof, when the owner has a shown name (CONTACTS §6.3).
    pub(crate) fn request_identity(&self, link: &LinkId) -> (Option<String>, Option<[u8; 64]>) {
        let Ok(Some(n)) = self.own_name() else {
            return (None, None);
        };
        if n.state != "shown" {
            return (None, None);
        }
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(link)
            .ok()
            .flatten();
        let Some(c) = c else {
            return (None, None);
        };
        let th = c.th;
        let key = SigningKey::from_bytes(&n.ek);
        let sig = key
            .sign(&antenna_proto::contact::proof_bytes(&link.0, &th))
            .to_bytes();
        let name = match c.req_username {
            // A test adder claims the name it added (someone else's) with its own key
            Some(other) if self.cfg.pairing_tamper == pairing::Tamper::ForgedProof => other,
            _ => n.name,
        };
        (Some(name), Some(sig))
    }

    /// The receiver checks a request's `@name` through the directory (CONTACTS §6.3): shown only when the proof
    /// verifies under the name's published key; a blocked name is declined silently.
    pub(crate) async fn request_check_name(self: &Arc<Self>, link: LinkId, r: ContactRequest) {
        if let Some(user) = self.request_proven_name(&link, &r).await {
            let _ = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .set_request_info(&link, Some(&r.name), Some(&user));
            self.emit_request_pub(&link);
        }
    }

    /// The request's `@name` when the directory confirms it and it is not blocked here; a blocked name's request is
    /// removed (CONTACTS §6.3, §6.4).
    pub(crate) async fn request_proven_name(
        self: &Arc<Self>,
        link: &LinkId,
        r: &ContactRequest,
    ) -> Option<String> {
        let link = *link;
        let (Some(user), Some(proof)) = (r.username.clone(), r.proof) else {
            return None;
        };
        let proven = async {
            let th = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .link_contact(&link)?
                .map(|c| c.th)
                .ok_or_else(|| Error::new(code::NOT_FOUND, "no such contact"))?;
            self.name_proven(&link, &th, &user, &proof).await
        }
        .await;
        match proven {
            Ok(()) => {
                let blocked = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .username_blocked(&user)
                    .unwrap_or(false);
                if blocked {
                    let _ = self.request_remove(&link).await;
                    return None;
                }
                Some(user)
            }
            Err(e) => {
                tracing::info!("a request's @name was not proven: {}", e.code);
                None
            }
        }
    }

    /// Whether `proof` proves `user` for this link: the name's record from the directory, checked, and the proof
    /// verified under its key over the link and `th` (CONTACTS §6.3).
    pub(crate) async fn name_proven(
        &self,
        link: &LinkId,
        th: &[u8; 32],
        user: &str,
        proof: &[u8; 64],
    ) -> Result<()> {
        let dir = self.directory()?;
        let signed = dir
            .lookup(user)
            .await?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such @name"))?;
        let rec = check_record(&signed, user)?;
        let key = ed25519_dalek::VerifyingKey::from_bytes(&rec.endpoint)
            .map_err(|_| Error::new(code::BAD_SIGNATURE, "bad key"))?;
        key.verify_strict(
            &antenna_proto::contact::proof_bytes(&link.0, th),
            &ed25519_dalek::Signature::from_bytes(proof),
        )
        .map_err(|_| Error::new(code::BAD_SIGNATURE, "the @name was not proven"))
    }

    /// `contact_add`: look the name up, check its record, pair with its address invite (v2); `pending` when it cannot
    /// be reached now.
    pub async fn contact_add(
        self: &Arc<Self>,
        username: &str,
        trust: u8,
        label: Option<String>,
        name: String,
    ) -> Result<Reply> {
        if directory::is_support_name(username) {
            // Boxed: these futures are large, and on a runtime worker's stack they overflowed (the Support add)
            return Box::pin(self.support_add(label, name)).await;
        }
        if !(1..=5).contains(&trust) {
            return Err(Error::bad_request("trust must be 1..5"));
        }
        let user = directory::normalize_name(username).map_err(bad_name)?;
        // The same person once (D-193): an ordinary contact or our own unanswered add comes back, and their request
        // to us is accepted instead of a second link being made
        if let Some(r) = Box::pin(self.same_person(&user, trust)).await? {
            return Ok(r);
        }
        let signed =
            self.directory()?.lookup(&user).await?.ok_or_else(|| {
                Error::new(code::NOT_FOUND, format!("no one has the name @{user}"))
            })?;
        let rec = check_record(&signed, &user)?;
        // Through the server when the name has a card (PROTOCOL §29.8): the first message never waits for the person
        let card = match self.directory()?.card(&user).await {
            Ok(Some(c)) => super::directory::check_card(&c, &rec).ok(),
            Ok(None) => None,
            Err(e) => {
                tracing::info!("@name: no card read: {}", e.code);
                None
            }
        };
        if let Some(card) = card.filter(|c| self.card_usable(c))
            && !self.cfg.pairing_v1_only
        {
            return Box::pin(self.add_by_card(&rec, &card, &user, trust, label, name)).await;
        }
        let link = InviteLink {
            endpoint: rec.endpoint,
            secret: rec.secret,
            relay: Some(rec.relay.clone()),
            direct: Vec::new(),
        }
        .encode();
        Box::pin(self.add_by_address(Zeroizing::new(link), &user, trust, label, name)).await
    }

    /// Pairs with an address invite (`link`) as the adder of `@user` (v2): `linked` with the request on its way, or
    /// `pending` when the address cannot be reached now.
    pub(super) async fn add_by_address(
        self: &Arc<Self>,
        link: Zeroizing<String>,
        user: &str,
        trust: u8,
        label: Option<String>,
        name: String,
    ) -> Result<Reply> {
        let opts = JoinOpts {
            trust,
            label: Some(label.unwrap_or_else(|| format!("@{user}"))),
            sas_code: None,
            scanned: false,
            via_username: true,
            v1_only: self.cfg.pairing_v1_only,
            tamper: self.cfg.pairing_tamper,
        };
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel::<Event>();
        let (in_tx, in_rx) = mpsc::unbounded_channel::<Input>();
        drop(in_tx);
        let mut ui = Ui {
            events: ev_tx,
            inputs: in_rx,
        };
        let s2 = self.clone();
        let persist: pairing::Persist<'_> = Box::new(move |rec| s2.persist_link(rec));
        let r = Box::pin(pairing::run_joiner(
            &self.cfg.net,
            &link,
            opts.clone(),
            Duration::from_secs(20),
            &mut ui,
            persist,
        ))
        .await;
        match r {
            Ok(p) => {
                let reply: LinkedReply = p.reply();
                let id = p.link_id;
                // The name it came from is shown with the contact (a key from the directory: still not verified)
                self.db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .set_request_info(&id, None, Some(user))?;
                self.contact_paired(&p, &name, None);
                self.start_paired_link(p).await?;
                Ok(Reply::Linked(reply))
            }
            Err(e) if e.code == code::INVITE_UNAVAILABLE => {
                let p = self.pending_add(&opts, &link, &name)?;
                self.db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .pending_set_username(&p.id, user)?;
                Ok(Reply::Pending(self.pending_info(&p)))
            }
            Err(e) => Err(e),
        }
    }
}

/// The request frame of a fresh link: the name, and the `@name` with its proof when the owner has one.
pub(crate) fn request_frame(s: &Session, link: &LinkId, name: &str) -> ContactMsg {
    let (username, proof) = s.request_identity(link);
    // At most 64 bytes, cut on a character (a name in Cyrillic is two bytes a letter)
    let mut cut = name.len().min(antenna_proto::contact::MAX_NAME);
    while !name.is_char_boundary(cut) {
        cut -= 1;
    }
    ContactMsg::Request(ContactRequest {
        name: name[..cut].to_string(),
        username,
        proof,
    })
}

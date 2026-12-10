// SPDX-License-Identifier: AGPL-3.0-only
//! Offline mailboxes, the client in the daemon (`docs/MAILBOX.md` stage M2; experimental, D-144).
//!
//! The recipient of a direction keeps mailboxes for each contact on the servers its owner chose, one epoch at a time
//! (§4.1–§4.3): it creates them with a proof of work, announces the epoch's write seed inside the end-to-end encrypted
//! history (`control`/`mailbox`, only to a node with `mbx/1`), long-polls them, hands every blob to the same `deliver`
//! processing as a direct delivery and acknowledges it only after the commit (§4.8). The sender, when the contact is
//! not reachable directly, puts a copy of each queued message into the contact's current mailbox under the outer layer
//! of §4.5; the message stays in its queue until it is delivered directly or the contact's history shows it, so the
//! server is never the only copy (§4.9). At levels 1–2 it writes only to servers of its own or that its owner trusts:
//! there is no forwarding yet (§4.10, M2).
//!
//! Off by default (MAILBOX Q-M1 is the maintainer's): the owner turns it on with `antenna mailbox on --server …`; while
//! it is off the node does not list `mbx/1`, reads nothing and writes nothing to any mailbox.

pub(crate) mod caps;
pub(crate) mod client;
pub(crate) mod db;
pub(crate) mod first;
pub(crate) mod frame;
pub(crate) mod kept;
pub(crate) mod push;
pub(crate) mod spool;
pub(crate) mod sync;
pub(crate) mod tls;

use std::{
    collections::HashMap,
    sync::{Arc, Mutex as StdMutex, OnceLock, PoisonError, Weak},
    time::Duration,
};

use antenna_proto::{
    Body, LinkId, MessageType, ProtocolVersion, RoutingBlob,
    control::{MailboxFetchReply, MailboxLink, MailboxReply, code},
    link::LinkResponse,
    mailbox::{
        FEATURE_MBX, FEATURE_MBX_CALL, FEATURE_MBX_FILE, FEATURE_MBX_SYNC, MAX_EPOCH, MAX_SERVERS,
    },
};
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;

use crate::{
    error::{Error, Result},
    node::{LinkShared, Session},
    now_ms,
    store::Db,
};
use client::{Client, Fail, Origin};

/// The settings' key in the node's `meta` table.
pub const META_KEY: &str = "mailbox";
/// How long an old epoch's mailboxes are still read (§4.3: the blob lifetime).
pub const GRACE: Duration = Duration::from_secs(30 * 86_400);
/// An epoch older than this is replaced (§4.3).
pub const MAX_AGE: Duration = Duration::from_secs(7 * 86_400);
/// An epoch that received this many blobs is replaced (§4.3).
pub const MAX_BLOBS: u64 = 1000;
/// At most one rotation for age or count per link in this time (§4.3, the announcement storm).
pub const AUTO_EVERY: Duration = Duration::from_secs(3600);
/// At most this many rotations because a server lost a mailbox, per link and hour: a server that loses mailboxes over
/// and over does not make the link announce over and over.
pub const GONE_PER_HOUR: u64 = 3;
/// How often the node looks at every link's epochs.
const MAINTAIN_EVERY: Duration = Duration::from_secs(60);
/// The most further servers the owner trusts (§4.10).
const MAX_TRUSTED: usize = 8;
/// Mailboxes in one `get` (§4.6, `get_boxes ≤ 64`).
pub const GET_BOXES: usize = 64;
/// Long polls a reader keeps open on one server at once (each over [`GET_BOXES`] mailboxes); the server allows 64
/// an address.
const POLLS: usize = 8;
/// The longest pause of a reader whose server failed while a call runs (its steps come through the mailboxes).
const CALL_READ_RETRY: Duration = Duration::from_secs(1);
/// Blobs asked for in one `get`.
pub(crate) const GET_MAX: u64 = 64;

/// The daemon's mailbox settings that are not the owner's.
#[derive(Debug, Clone)]
pub struct MailboxConfig {
    /// Long-poll seconds (§4.8: 25 for an online daemon).
    pub wait: Duration,
    /// TESTS ONLY (debug builds, `antennad --test-mailbox-http`): plain `http://` to a loopback address, for the local
    /// test server of the integration tests (D-144). Release builds refuse the switch.
    pub http_loopback: bool,
    /// Mailboxes in one long poll ([`GET_BOXES`]; tests narrow it, `antennad --test-mailbox-get-boxes`).
    pub get_boxes: usize,
    /// TESTS ONLY (debug builds, `antennad --test-mailbox-via`): plain `http://` mailbox requests go to this
    /// loopback `host:port` instead, a proxy that plays this node's network (`calls-check impair --tcp-to`).
    pub test_via: Option<String>,
}

impl Default for MailboxConfig {
    fn default() -> Self {
        Self {
            wait: Duration::from_secs(25),
            http_loopback: false,
            get_boxes: GET_BOXES,
            test_via: None,
        }
    }
}

/// The owner's settings (`antenna mailbox …`), kept in `meta`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Settings {
    /// On.
    pub enabled: bool,
    /// Own servers, in order, in their text form (the URL, and the pins of a self-signed server, D-148).
    pub servers: Vec<String>,
    /// Further servers trusted for levels 1–2 (compared by URL, pins aside).
    pub trusted: Vec<String>,
}

/// The session's mailbox state, shared with its links.
pub(crate) struct MbxShared {
    pub(crate) cfg: MailboxConfig,
    settings: StdMutex<Settings>,
    /// Something changed (settings, a new epoch, a server lost a mailbox, the session closed): the loops look again.
    pub(crate) changed: Notify,
    client: OnceLock<std::result::Result<Arc<Client>, String>>,
    /// One epoch change at a time in the session: the epochs loop, a features exchange and the owner's `rotate` must
    /// not create the same epoch twice or announce it twice.
    maintain: tokio::sync::Mutex<()>,
    /// The links that owe the contact a history summary through its mailbox (D-146).
    pub(crate) sync_due: sync::SyncDue,
    /// `mailbox_fetch` (D-163): the read asked for; each server's reader reads once without waiting when it is newer
    /// than the last it did.
    fetch_gen: std::sync::atomic::AtomicU64,
    /// Per server: the newest read asked for that its reader finished, and the messages it took then.
    fetched: StdMutex<HashMap<String, (u64, u64)>>,
    /// A reader finished a read asked for.
    fetched_note: Notify,
}

impl MbxShared {
    /// The state with the settings stored in the database.
    pub(crate) fn load(db: &Db, cfg: MailboxConfig) -> Arc<Self> {
        let settings = db
            .meta_get(META_KEY)
            .ok()
            .flatten()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        Arc::new(Self {
            cfg,
            settings: StdMutex::new(settings),
            changed: Notify::new(),
            client: OnceLock::new(),
            maintain: tokio::sync::Mutex::new(()),
            sync_due: sync::SyncDue::default(),
            fetch_gen: std::sync::atomic::AtomicU64::new(0),
            fetched: StdMutex::new(HashMap::new()),
            fetched_note: Notify::new(),
        })
    }

    /// The owner turned it on.
    pub(crate) fn enabled(&self) -> bool {
        self.settings().enabled
    }

    pub(crate) fn settings(&self) -> Settings {
        self.settings
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// The experimental features this node lists now ([`antenna_proto::link::advertised`]).
    pub(crate) fn experimental(&self) -> Vec<&'static str> {
        if self.enabled() {
            vec![
                FEATURE_MBX,
                FEATURE_MBX_SYNC,
                FEATURE_MBX_FILE,
                FEATURE_MBX_CALL,
            ]
        } else {
            vec![]
        }
    }

    fn note_fetched(&self, url: &str, generation: u64, got: u64) {
        self.fetched
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(url.to_string(), (generation, got));
        self.fetched_note.notify_waiters();
    }

    pub(crate) fn client(&self) -> Result<Arc<Client>> {
        self.client
            .get_or_init(|| {
                Client::new(self.cfg.test_via.clone())
                    .map(Arc::new)
                    .map_err(|e| e.message)
            })
            .clone()
            .map_err(Error::internal)
    }
}

fn check_urls(urls: &[String], max: usize, http_loopback: bool) -> Result<Vec<String>> {
    if urls.len() > max {
        return Err(Error::bad_request(format!("at most {max} servers")));
    }
    let mut out: Vec<String> = Vec::new();
    for u in urls {
        let u = u.trim();
        // The pins of a self-signed server follow the URL as a fragment (D-148); the final `/` belongs to the URL
        let (url, pins) = match u.find('#') {
            Some(i) => (&u[..i], &u[i..]),
            None => (u, ""),
        };
        let u = if url.ends_with('/') {
            format!("{url}{pins}")
        } else {
            format!("{url}/{pins}")
        };
        if !client::url_allowed(&u, Origin::Own, http_loopback) {
            return Err(Error::bad_request(format!(
                "not a mailbox server address: {u} (https://host[:port]/, a self-signed one with \
                 #pin-sha256=… as the server prints it)"
            )));
        }
        // One text form for one server, so a changed pin is a changed server (a new epoch announces it)
        let u = antenna_proto::mailbox::MbxServer::from_spec(&u)
            .map(|s| s.to_spec())
            .unwrap_or(u);
        if !out.contains(&u) {
            out.push(u);
        }
    }
    Ok(out)
}

impl Session {
    /// `mailbox_set`: the owner's settings (the password for turning on was checked by the dispatcher).
    pub(crate) async fn mailbox_set(
        self: &Arc<Self>,
        enabled: bool,
        servers: Option<Vec<String>>,
        trusted: Option<Vec<String>>,
    ) -> Result<MailboxReply> {
        let mut next = self.mbx.settings();
        if let Some(s) = servers {
            next.servers = check_urls(&s, MAX_SERVERS, self.mbx.cfg.http_loopback)?;
        }
        if let Some(t) = trusted {
            next.trusted = check_urls(&t, MAX_TRUSTED, self.mbx.cfg.http_loopback)?;
        }
        if enabled && next.servers.is_empty() && next.trusted.is_empty() {
            return Err(Error::bad_request(
                "name at least one server: antenna mailbox on --server https://…/",
            ));
        }
        next.enabled = enabled;
        let was = self.mbx.settings();
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .meta_set(
                META_KEY,
                &serde_json::to_string(&next).map_err(|e| Error::internal(e.to_string()))?,
            )?;
        *self
            .mbx
            .settings
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = next.clone();
        // The contacts learn of `mbx/1` from the next `features` exchange: ask it again on live connections now
        if was.enabled != next.enabled {
            for rt in self.running_links() {
                rt.shared.refresh_features();
            }
        }
        self.mbx.changed.notify_waiters();
        self.mailbox_status()
    }

    /// `mailbox_rotate`: a new epoch for the contact now.
    pub(crate) async fn mailbox_rotate(self: &Arc<Self>, link: &LinkId) -> Result<MailboxReply> {
        let rt = self.rt(link)?;
        if !self.mbx.enabled() {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the mailbox is off: antenna mailbox on --server …",
            ));
        }
        if !rt.shared.peer_supports_mbx() {
            return Err(Error::new(
                code::BAD_REQUEST,
                "the contact's node does not take mailboxes (mbx/1)",
            ));
        }
        rt.shared.mbx_maintain(Some("rotate")).await?;
        self.mbx.changed.notify_waiters();
        self.mailbox_status()
    }

    /// `mailbox_status`.
    pub(crate) fn mailbox_status(&self) -> Result<MailboxReply> {
        let s = self.mbx.settings();
        let mut links = Vec::new();
        for rt in self.running_links() {
            let l = &rt.shared;
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let cur = db::current(db.conn(), &l.link_id)?;
            let peer = db::peer(db.conn(), &l.link_id)?;
            let in_mailbox = db::in_mailbox(db.conn(), &l.link_id)?;
            let old_epochs = db::old_epochs(db.conn(), &l.link_id)? as u32;
            drop(db);
            let peer_servers = peer
                .as_ref()
                .map(|p| if p.seed.is_some() { p.servers.len() } else { 0 })
                .unwrap_or(0);
            let writes = if !s.enabled || !l.peer_supports_mbx() {
                "off"
            } else if l.writable_servers(peer.as_ref(), &s).is_empty() {
                "outbox"
            } else {
                "mailbox"
            };
            links.push(MailboxLink {
                contact: l.label.clone(),
                peer_feature: l.peer_supports_mbx(),
                epoch: cur.as_ref().map(|c| u64::from(c.epoch)),
                servers: cur
                    .as_ref()
                    .map(|c| if c.bs.is_some() { c.boxes.len() } else { 0 })
                    .unwrap_or(0) as u32,
                lost: cur
                    .as_ref()
                    .map(|c| c.boxes.iter().filter(|(_, g)| *g).count())
                    .unwrap_or(0) as u32,
                announced: cur.as_ref().is_some_and(|c| c.announced),
                received: cur.as_ref().map(|c| c.got).unwrap_or(0),
                old_epochs,
                peer_epoch: peer.as_ref().map(|p| u64::from(p.epoch)),
                peer_servers: peer_servers as u32,
                writes: writes.into(),
                in_mailbox,
                sleeping: l.asleep(),
            });
        }
        links.sort_by(|a, b| a.contact.cmp(&b.contact));
        let failing = match self.mbx.client.get() {
            Some(Ok(c)) => c.failing(),
            _ => vec![],
        };
        Ok(MailboxReply {
            enabled: s.enabled,
            servers: s.servers,
            trusted: s.trusted,
            links,
            failing,
            push: self.push_status(),
        })
    }

    /// `mailbox_fetch` (D-163): every server with mailboxes of this node is read once now, without the long poll's
    /// wait; answers when all were read or at the deadline. What the app does when it is opened or a push woke it: the
    /// readers' long polls may have died while the phone slept.
    pub(crate) async fn mailbox_fetch(&self, timeout: Duration) -> Result<MailboxFetchReply> {
        if !self.mbx.enabled() {
            return Ok(MailboxFetchReply {
                done: false,
                received: 0,
            });
        }
        let urls = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::servers(db.conn())?
        };
        // On fresh connections: the app asks after the phone slept, came to the front or lost a call's media path,
        // when the kept-alive connections may belong to a network that is gone and would hang the read
        if let Ok(c) = self.mbx.client()
            && let Err(e) = c.fresh_connections()
        {
            tracing::debug!("mailbox: {e}");
        }
        let generation = self
            .mbx
            .fetch_gen
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            + 1;
        // The readers drop their long polls and read again at once
        self.mbx.changed.notify_waiters();
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let note = self.mbx.fetched_note.notified();
            tokio::pin!(note);
            note.as_mut().enable();
            let (done, received) = {
                let f = self
                    .mbx
                    .fetched
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                let done = urls
                    .iter()
                    .all(|u| f.get(u).is_some_and(|(g, _)| *g >= generation));
                let received = urls
                    .iter()
                    .filter_map(|u| f.get(u))
                    .filter(|(g, _)| *g >= generation)
                    .map(|(_, n)| n)
                    .sum();
                (done, received)
            };
            if done || tokio::time::Instant::now() >= deadline {
                return Ok(MailboxFetchReply { done, received });
            }
            if tokio::time::timeout_at(deadline, note).await.is_err() {
                continue;
            }
        }
    }

    /// Before a link is revoked: delete its mailboxes on the servers (best effort; the rows go with the link).
    pub(crate) async fn mailbox_forget(&self, link: &LinkId) {
        let boxes = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::all_boxes(db.conn(), link).unwrap_or_default()
        };
        if boxes.is_empty() {
            return;
        }
        let Ok(client) = self.mbx.client() else {
            return;
        };
        for (url, rcap) in boxes {
            if let Err(e) = client.delete(&url, &rcap).await {
                tracing::debug!("mailbox: delete on revoke: {}", e.code());
            }
        }
    }
}

impl LinkShared {
    /// The servers of the contact's announcement this node writes to: allowed addresses (`client::url_allowed`), and
    /// at levels 1–2 only its own or trusted servers (§4.10). Positions as in the announcement.
    pub(crate) fn writable_servers(
        &self,
        peer: Option<&db::Peer>,
        s: &Settings,
    ) -> Vec<(usize, String)> {
        let Some(peer) = peer.filter(|p| p.seed.is_some()) else {
            return vec![];
        };
        let low = self.trust.load(std::sync::atomic::Ordering::SeqCst) <= 2;
        // §4.10 is about who learns this node's address: the host decides it, so own and trusted servers match by
        // URL; the contact's pins still decide whether the connection is made
        let own = |u: &str| {
            s.servers
                .iter()
                .chain(&s.trusted)
                .any(|o| client::base(o) == client::base(u))
        };
        peer.servers
            .iter()
            .enumerate()
            .filter(|(_, u)| client::url_allowed(u, Origin::Contact, self.mbx.cfg.http_loopback))
            .filter(|(_, u)| !low || own(u))
            .map(|(i, u)| (i, u.clone()))
            .collect()
    }

    /// Bring this side's epoch for the contact up to date (§4.3): the first epoch, a new one when the servers changed,
    /// a server lost a mailbox, the epoch is old or full, or the owner asked (`force`); an epoch without mailboxes when
    /// the owner turned the mailbox off; the announcement of an epoch that has none in the history yet; old epochs past
    /// their grace deleted on the servers.
    pub(crate) async fn mbx_maintain(self: &Arc<Self>, force: Option<&'static str>) -> Result<()> {
        if !self.peer_supports_mbx() || self.send_block().is_some() {
            return Ok(());
        }
        let _one = self.mbx.maintain.lock().await;
        let s = self.mbx.settings();
        let want: Vec<String> = if s.enabled { s.servers.clone() } else { vec![] };
        let now = now_ms();
        let (cur, gone_recent, auto_recent) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let c = db.conn();
            let hour = now.saturating_sub(AUTO_EVERY.as_millis() as u64);
            (
                db::current(c, &self.link_id)?,
                db::started_since(c, &self.link_id, "gone", hour)?,
                db::started_since(c, &self.link_id, "age", hour)?
                    + db::started_since(c, &self.link_id, "count", hour)?,
            )
        };
        let cause = match &cur {
            None if want.is_empty() => None,
            None => Some("first"),
            Some(c) if u64::from(c.epoch) >= MAX_EPOCH => None,
            Some(c) => {
                let have: Vec<String> = if c.bs.is_some() {
                    c.boxes.iter().map(|(u, _)| u.clone()).collect()
                } else {
                    vec![]
                };
                if force.is_some() && !want.is_empty() {
                    force
                } else if have != want {
                    Some("servers")
                } else if c.boxes.iter().any(|(_, g)| *g) && gone_recent < GONE_PER_HOUR {
                    Some("gone")
                } else if !want.is_empty()
                    && auto_recent == 0
                    && now.saturating_sub(c.created_ms) > MAX_AGE.as_millis() as u64
                {
                    Some("age")
                } else if !want.is_empty() && auto_recent == 0 && c.got >= MAX_BLOBS {
                    Some("count")
                } else {
                    None
                }
            }
        };
        if let Some(cause) = cause {
            let epoch = cur.as_ref().map(|c| c.epoch + 1).unwrap_or(0);
            self.mbx_new_epoch(epoch, &want, cause).await?;
            self.mbx.changed.notify_waiters();
        }
        self.mbx_announce().await?;
        self.mbx_expire().await;
        Ok(())
    }

    async fn mbx_new_epoch(&self, epoch: u32, servers: &[String], cause: &str) -> Result<()> {
        let bs = (!servers.is_empty()).then(crate::crypto::random_secret);
        if let Some(bs) = &bs {
            let client = self.mbx.client()?;
            let keys = caps::read_keys(bs, &self.link_id, epoch, servers.len());
            for (i, url) in servers.iter().enumerate() {
                let rid = caps::read_id(&keys.rcaps[i]);
                let wid = caps::write_id(&keys.write.wcaps[i]);
                client.create(url, &rid, &wid).await.map_err(|f| {
                    tracing::info!(
                        "link {}: mailbox: cannot create on a server: {}",
                        self.short(),
                        f.code()
                    );
                    Error::from(f)
                })?;
            }
        }
        let now = now_ms();
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db::insert_epoch(
            db.conn(),
            &db::NewEpoch {
                link: &self.link_id,
                epoch,
                bs: bs.as_deref(),
                servers,
                cause,
                now_ms: now,
                grace_until: now.saturating_add(GRACE.as_millis() as u64),
            },
        )?;
        tracing::info!(
            "link {}: mailbox epoch {epoch} ({cause}, {} server(s))",
            self.short(),
            servers.len()
        );
        Ok(())
    }

    /// The current epoch's announcement into the history, once (it goes like any message: directly, or into the
    /// contact's mailbox, or waits in the queue).
    async fn mbx_announce(self: &Arc<Self>) -> Result<()> {
        let cur = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::current(db.conn(), &self.link_id)?
        };
        let Some(cur) = cur.filter(|c| !c.announced) else {
            return Ok(());
        };
        let cap = cur.cap(
            &self.link_id,
            cur.created_ms.saturating_add(GRACE.as_millis() as u64),
        );
        let me = self.clone();
        let epoch = cur.epoch;
        tokio::task::spawn_blocking(move || -> Result<()> {
            me.append(MessageType::Control, Body::Mailbox(cap))?;
            let db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::set_announced(db.conn(), &me.link_id, epoch)
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        self.kick.notify_one();
        Ok(())
    }

    async fn mbx_expire(&self) {
        let expired = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::expired(db.conn(), &self.link_id, now_ms()).unwrap_or_default()
        };
        if expired.is_empty() {
            return;
        }
        let Ok(client) = self.mbx.client() else {
            return;
        };
        for (epoch, i, url, rcap) in expired {
            match client.delete(&url, &rcap).await {
                Ok(()) | Err(Fail::Unknown) => {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let _ = db::drop_box(db.conn(), &self.link_id, epoch, i);
                }
                Err(e) => tracing::debug!("mailbox: delete after grace: {}", e.code()),
            }
        }
    }

    /// The contact is not reachable directly (§9.2 step 2): put a copy of every queued message that has none into the
    /// contact's current mailbox. The messages stay queued.
    /// The summary an own action owes goes after the copies (D-146).
    pub(crate) async fn mbx_put_pending(self: &Arc<Self>) {
        self.mbx_put_copies().await;
        if self.mbx.enabled() && self.peer_takes_mailbox() && !self.delivery_paused() {
            self.mbx_summary_if_due().await;
        }
    }

    /// The copies of [`Self::mbx_put_pending`] without the summary: what every new message gets at once, whatever the
    /// connection (server first, D-181).
    pub(crate) async fn mbx_put_copies(self: &Arc<Self>) {
        if !self.mbx.enabled() || !self.peer_takes_mailbox() || self.delivery_paused() {
            return;
        }
        let _one = self.mbx_put_lock.lock().await;
        if let Err(e) = self.mbx_put_inner().await {
            tracing::debug!("link {}: mailbox put: {e}", self.short());
        }
    }

    /// The contact's node takes copies in its mailbox: it lists `mbx/1`, or it announced a mailbox to this side (its
    /// signed `mailbox` message, MAILBOX §4.4), which only a node that takes them does. The second holds when the
    /// feature list is from before the contact turned its mailbox on and the links sleep, so no live exchange told
    /// this side (the owner's phones, 2026-12-01: nothing was ever put).
    pub(crate) fn peer_takes_mailbox(&self) -> bool {
        if self.peer_supports_mbx() {
            return true;
        }
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db::peer(db.conn(), &self.link_id)
            .ok()
            .flatten()
            .is_some_and(|p| p.seed.is_some())
    }

    async fn mbx_put_inner(&self) -> Result<()> {
        let (peer, items) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (
                db::peer(db.conn(), &self.link_id)?,
                db::unput(db.conn(), &self.link_id)?,
            )
        };
        if items.is_empty() {
            return Ok(());
        }
        let servers = self.writable_servers(peer.as_ref(), &self.mbx.settings());
        let (Some(peer), false) = (peer, servers.is_empty()) else {
            tracing::debug!(
                "link {}: no mailbox to write to (none announced, or §4.10 at this level): the queue waits",
                self.short()
            );
            return Ok(());
        };
        let Some(ws) = peer.seed.as_ref() else {
            return Ok(());
        };
        // The contact's mailbox is gone: the queue delivers directly until its next announcement (`server_only`)
        if self.mbx_peer_lost(peer.epoch) {
            return Ok(());
        }
        let keys = caps::write_keys(ws, &self.link_id, peer.epoch, peer.servers.len());
        let client = self.mbx.client()?;
        let mut stored = 0;
        for item in items {
            let rb: RoutingBlob = antenna_proto::from_cbor(&item.blob)?;
            let sealed = caps::seal(&keys.kbox, &self.link_id, peer.epoch, &rb.ct);
            let mut ok = false;
            let mut unknown = 0;
            for (i, url) in &servers {
                match client
                    .put(url, &keys.wcaps[*i], &sealed, item.notify, item.call)
                    .await
                {
                    Ok(()) => {
                        ok = true;
                        break;
                    }
                    Err(e) => {
                        unknown += usize::from(matches!(e, Fail::Unknown));
                        tracing::debug!("link {}: mailbox put: {}", self.short(), e.code());
                    }
                }
            }
            // Every server says the mailbox does not exist (a wiped server, §4.9; a deleted epoch, §4.3): nothing
            // put there can arrive, and the contact's new announcement may be in a mailbox of ours the same wipe
            // took. The queue delivers directly, the only way left, until the contact announces a newer epoch
            if !ok && unknown == servers.len() {
                self.mbx_peer_gone.store(
                    u64::from(peer.epoch) + 1,
                    std::sync::atomic::Ordering::SeqCst,
                );
                tracing::info!(
                    "link {}: the contact's mailbox (epoch {}) is gone: direct delivery until a new one",
                    self.short(),
                    peer.epoch
                );
                self.kick.notify_one();
            }
            if !ok {
                break;
            }
            let queued = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                db::set_put(db.conn(), item.seq, peer.epoch)?
            };
            stored += 1;
            // Delivered directly while the copy was on its way (D-181): `delivered` was said already
            if !queued {
                continue;
            }
            // The window's "on the server" (D-147); a copy put again into a newer epoch repeats it, which a client
            // that only moves a status forward ignores
            self.emit_status(&item.id, antenna_proto::control::STATUS_IN_MAILBOX);
        }
        if stored > 0 {
            tracing::debug!(
                "link {}: {stored} message(s) in the contact's mailbox",
                self.short()
            );
        }
        Ok(())
    }
}

/// Refusals of `deliver` that mean "not now" (§4.8 item 5): stop reading the mailbox and do not acknowledge.
pub(crate) fn temporary(reason: &str) -> bool {
    matches!(
        reason,
        code::INTERNAL
            | code::LOCKED
            | code::REKEY_REQUIRED
            | code::READ_ONLY
            | code::RECOVERING
            | code::RATE_LIMITED
    )
}

/// The session's mailbox loop: the epochs of every link every minute and on every change, and one reading task per
/// server while the mailbox is on. Ends with the session.
pub(crate) async fn run(session: Weak<Session>) {
    let mut readers: HashMap<String, tokio::task::JoinHandle<()>> = HashMap::new();
    loop {
        let Some(s) = session.upgrade() else { break };
        if s.is_closed() {
            break;
        }
        let mbx = s.mbx.clone();
        let changed = mbx.changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        // While the phone is locked (D-164 as amended 2026-12-06, D-217) the mailboxes are only read: a new epoch, an
        // announcement or a push target would each write a history message
        let links = if s.receive_only {
            vec![]
        } else {
            s.running_links()
        };
        for rt in links {
            if let Err(e) = rt.shared.mbx_maintain(None).await {
                tracing::debug!("link {}: mailbox: {e}", rt.shared.short());
            }
            // Pieces of sent files a pass left (no network, a full mailbox, the app parked) go on (D-187)
            if let Ok(f) = s.files() {
                let _ = f.jobs.send(crate::files::Job::PutPieces {
                    link: rt.shared.link_id,
                });
            }
            // This node's feature list the contact has not got, through its mailbox (D-211)
            rt.shared.mbx_tell_features().await;
            // A change of this node's features the contact missed while offline (D-162)
            if rt
                .shared
                .features_due
                .load(std::sync::atomic::Ordering::SeqCst)
            {
                rt.shared.refresh_features();
            }
        }
        // The mailboxes' push targets (D-163): a new epoch's mailboxes get theirs in the same pass
        if !s.receive_only {
            s.push_maintain().await;
        }
        let urls = if mbx.enabled() {
            let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::servers(db.conn()).unwrap_or_default()
        } else {
            vec![]
        };
        readers.retain(|url, h| {
            let keep = urls.contains(url) && !h.is_finished();
            if !keep {
                h.abort();
            }
            keep
        });
        for url in urls {
            readers
                .entry(url.clone())
                .or_insert_with(|| tokio::spawn(read_server(session.clone(), url)));
        }
        drop(s);
        tokio::select! {
            _ = changed => {}
            _ = tokio::time::sleep(MAINTAIN_EVERY) => {}
        }
    }
    for (_, h) in readers {
        h.abort();
    }
}

/// Reading one server: a long poll over every mailbox there that is still read, then each blob through `deliver`.
async fn read_server(session: Weak<Session>, url: String) {
    let mut backoff = Duration::from_secs(1);
    // More mailboxes than one `get` takes: each round starts further on, so none waits forever
    let mut offset = 0usize;
    // The newest `mailbox_fetch` this reader has done (D-163)
    let mut fetched = 0u64;
    loop {
        let (mbx, boxes, calling) = {
            let Some(s) = session.upgrade() else { return };
            if s.is_closed() {
                return;
            }
            let mut links: Vec<LinkId> =
                s.running_links().iter().map(|r| r.shared.link_id).collect();
            let calling = s.call_links();
            let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
            // The request inbox and the answer mailboxes of requests sent (PROTOCOL §29.8); the inbox waits on the
            // server, unread, while the requests held back are full (CONTACTS §4.1 as amended 2026-12-05)
            let paused = crate::contacts::held::held_full(db.conn())
                .then(|| {
                    crate::contacts::inbox::current_inbox(db.conn())
                        .ok()
                        .flatten()
                })
                .flatten()
                .map(|(id, _)| id);
            links.extend(
                crate::contacts::inbox::extra_ids(db.conn())
                    .into_iter()
                    .filter(|l| Some(*l) != paused),
            );
            (
                s.mbx.clone(),
                db::readable(db.conn(), &url, &links).unwrap_or_default(),
                calling,
            )
        };
        if !mbx.enabled() {
            return;
        }
        let changed = mbx.changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        let asked = mbx.fetch_gen.load(std::sync::atomic::Ordering::SeqCst);
        if boxes.is_empty() {
            if asked > fetched {
                fetched = asked;
                mbx.note_fetched(&url, asked, 0);
            }
            tokio::select! {
                _ = &mut changed => {}
                _ = tokio::time::sleep(MAINTAIN_EVERY) => {}
            }
            continue;
        }
        let Ok(client) = mbx.client() else { return };
        // Quiet frames (MAILBOX §4.11, D-231): only for a session that shows them (not a locked phone's), from a
        // server that relays them (an older one refuses the field)
        let quiet =
            session.upgrade().is_some_and(|s| !s.receive_only) && client.takes_quiet(&url).await;
        // A call's steps come through its link's mailboxes (D-201): those are in every poll, the rest take turns
        let (mut boxes, mut rest): (Vec<db::Readable>, Vec<db::Readable>) =
            boxes.into_iter().partition(|b| calling.contains(&b.link));
        if !rest.is_empty() {
            let start = offset % rest.len();
            rest.rotate_left(start);
        }
        boxes.append(&mut rest);
        // Every mailbox is in an open long poll at once, up to POLLS of them (one `get` takes GET_BOXES): a message for
        // any of them wakes this reader within the server's latency, not after the other polls' 25 s (D-206: agents
        // receive at once, and a service node holds many contacts). Past that the rest take turns.
        let all = boxes.len();
        let per = mbx.cfg.get_boxes.clamp(1, GET_BOXES);
        boxes.truncate(per * POLLS);
        offset = offset.wrapping_add(per * POLLS);
        let polled = boxes.len();
        let mut chunks: Vec<Vec<db::Readable>> = Vec::new();
        let mut left = boxes.into_iter();
        loop {
            let c: Vec<db::Readable> = left.by_ref().take(per).collect();
            if c.is_empty() {
                break;
            }
            chunks.push(c);
        }
        if all > polled {
            tracing::debug!("mailbox: {all} mailboxes on one server: some take turns");
        }
        // A read the app asked for does not wait: it answers with what is there now
        let wait = if asked > fetched {
            0
        } else {
            mbx.cfg.wait.as_secs()
        };
        let polls = chunks.iter().map(|c| {
            let req: Vec<([u8; 32], u64)> = c.iter().map(|b| (*b.rcap, b.after)).collect();
            let client = &client;
            let url = &url;
            Box::pin(async move { client.get(url, &req, GET_MAX, wait, quiet).await })
        });
        // The first poll that answers (with a blob, or at the end of its wait) is read; the others are cancelled and
        // start again with the next round. A read the app asked for takes every answer.
        let answered: Vec<(usize, _)> = if wait == 0 {
            tokio::select! {
                a = futures::future::join_all(polls) => a.into_iter().enumerate().collect(),
                _ = &mut changed => continue,
            }
        } else {
            tokio::select! {
                (a, i, _) = futures::future::select_all(polls) => vec![(i, a)],
                _ = &mut changed => continue,
            }
        };
        let mut stalled = false;
        let mut got = 0;
        for (i, answer) in answered {
            let Some(boxes) = chunks.get(i) else { continue };
            match answer {
                Ok(answers) => {
                    backoff = Duration::from_secs(1);
                    for a in answers {
                        let (s, n) = read_answer(&session, &client, &url, boxes, a).await;
                        stalled |= s;
                        got += n;
                    }
                }
                Err(e) => {
                    tracing::debug!("mailbox: get: {}", e.code());
                    stalled = true;
                }
            }
        }
        if asked > fetched {
            fetched = asked;
            mbx.note_fetched(&url, asked, got);
        }
        if stalled {
            // While a call runs its steps come through here (D-201): no growing pause, so a network that comes back
            // after an outage carries the call's ICE restart within a second, not after a minute's backoff
            let pause = if calling.is_empty() {
                backoff
            } else {
                backoff.min(CALL_READ_RETRY)
            };
            tokio::select! {
                _ = &mut changed => {}
                _ = tokio::time::sleep(pause) => {}
            }
            backoff = (backoff * 2).min(MAINTAIN_EVERY);
        }
    }
}

/// One mailbox of a `get` answer. Returns whether reading stopped for now (a temporary refusal, the level's limit),
/// and how many of the contact's messages it took.
async fn read_answer(
    session: &Weak<Session>,
    client: &Client,
    url: &str,
    boxes: &[db::Readable],
    a: client::BoxAnswer,
) -> (bool, u64) {
    let (i, items, more, quiet) = match a {
        client::BoxAnswer::Items {
            i,
            items,
            more,
            quiet,
        } => (i, items, more, quiet),
        // `gone: false` is not an answer of §4.6
        client::BoxAnswer::Gone { gone: false, .. } => return (false, 0),
        client::BoxAnswer::Gone { i, gone: true } => {
            let Some(b) = boxes.get(i as usize) else {
                return (false, 0);
            };
            let Some(s) = session.upgrade() else {
                return (false, 0);
            };
            tracing::info!(
                "link {}: mailbox: the server lost epoch {}'s mailbox",
                &b.link.to_hex()[..8],
                b.epoch
            );
            let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
            let _ = if b.old {
                db::drop_box(db.conn(), &b.link, b.epoch, b.i)
            } else {
                db::mark_gone(db.conn(), &b.link, b.epoch, b.i)
            };
            let inbox = crate::contacts::inbox::is_own_inbox(db.conn(), &b.link);
            drop(db);
            if inbox {
                // The request inbox has no epochs loop: a new one and the name's card again (PROTOCOL §29.8)
                s.inbox_renew();
            }
            // The epochs loop starts a new epoch (§4.3: `unknown` from one's own server)
            s.mbx.changed.notify_waiters();
            return (false, 0);
        }
    };
    let Some(b) = boxes.get(i as usize) else {
        return (false, 0);
    };
    let Some(s) = session.upgrade() else {
        return (false, 0);
    };
    let mut link = s.rt(&b.link).ok().map(|rt| rt.shared.clone());
    // The contact's quiet frames first (D-231): a message read below then turns its typing off
    if let Some(l) = &link
        && !s.receive_only
    {
        for f in &quiet {
            l.typing_frame(&b.kbox, b.epoch, f);
        }
    }
    let mut through = b.after;
    let mut got = 0;
    // The contact's messages among them, not its summaries or call steps (the count `mailbox_fetch` reports)
    let mut messages = 0;
    // What owes the summary that answers reading (D-199): a history message new to this side, or repeated ones only
    let (mut new, mut repeated) = (false, false);
    let mut stalled = false;
    for item in &items {
        // `antenna lock` while reading: nothing more goes into the database
        if session.upgrade().is_none_or(|s| s.is_closed()) {
            stalled = true;
            break;
        }
        if item.seq <= through {
            continue;
        }
        // While the phone is locked the blob goes into the spool first, as the extension's do: what the session
        // cannot keep without the history waits there, and the mailbox is acknowledged all the same
        let spooled = if s.receive_only {
            let entry = spool::Entry::new(url, &b.rcap, item.seq, item.blob.clone());
            let dir = s.cfg.data_dir.clone();
            let name = entry.file_name();
            match tokio::task::spawn_blocking(move || spool::put(&dir, &entry)).await {
                Ok(Ok(_)) => Some(spool::dir(&s.cfg.data_dir).join(name)),
                _ => {
                    stalled = true;
                    break;
                }
            }
        } else {
            None
        };
        // A blob that belongs to no running link: the request inbox, or the answer that makes a link (PROTOCOL
        // §29.8); after that answer the rest of this mailbox is the new link's
        let Some(l) = link.clone() else {
            if spooled.is_some() {
                // A request is the history's: it waits in the spool
                through = item.seq;
                continue;
            }
            match s.inbox_take(b, &item.blob).await {
                crate::contacts::inbox::InboxTaken::Stop => {
                    stalled = true;
                    break;
                }
                _ => {
                    link = s.rt(&b.link).ok().map(|rt| rt.shared.clone());
                }
            }
            through = item.seq;
            continue;
        };
        let via = if s.receive_only {
            crate::linksync::Via::Locked
        } else {
            crate::linksync::Via::Mailbox
        };
        // Read now, never shown before: its notification is told (D-164 as amended 2026-12-07)
        let notice = match (s.notice_preview, &spooled) {
            (Some(preview), Some(entry)) => Some(Tell {
                session: &s,
                preview,
                entry,
            }),
            _ => None,
        };
        let taken = deliver_one(&l, b, &item.blob, via, notice).await;
        if let Some(path) = &spooled
            && !matches!(taken, Taken::Deferred | Taken::Stop)
        {
            spool::remove(path);
        }
        match taken {
            // Spooled or kept, for the session that has the history
            Taken::Deferred | Taken::Kept => {}
            // The level's limit (SPEC §9, §4.7) or a temporary refusal: the rest waits in the mailbox (or, spooled,
            // in the spool)
            Taken::Stop if spooled.is_some() => {}
            Taken::Stop => {
                stalled = true;
                break;
            }
            // Not under this mailbox's key, or refused for good (§4.8 item 5): acknowledged
            Taken::Garbage | Taken::Refused => {}
            Taken::Done(read) => {
                got += 1;
                messages += u64::from(read.message());
                new |= read == sync::Read::New;
                repeated |= read == sync::Read::Repeated;
            }
        }
        through = item.seq;
    }
    // The call steps of this read, together (D-201)
    s.calls_flush();
    if (new || repeated)
        && let Some(l) = &link
    {
        l.mbx_after_read(new);
    }
    if through > b.after {
        match client.ack(url, &b.rcap, through).await {
            Ok(()) => {
                let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = db::set_after(db.conn(), b, through, got);
            }
            // Not acknowledged: the blobs come again and are duplicates (§4.8 item 3)
            Err(e) => tracing::debug!("mailbox: ack: {}", e.code()),
        }
    }
    // An old epoch whose mailbox is empty, once the contact writes to the current one (§4.3 (a))
    if b.old && items.is_empty() && !more && b.current_got {
        match client.delete(url, &b.rcap).await {
            Ok(()) | Err(Fail::Unknown) => {
                let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = db::drop_box(db.conn(), &b.link, b.epoch, b.i);
                tracing::info!(
                    "link {}: mailbox epoch {} deleted",
                    &b.link.to_hex()[..8],
                    b.epoch
                );
            }
            Err(e) => tracing::debug!("mailbox: delete: {}", e.code()),
        }
    }
    // The count rule of §4.3 waits for the epochs loop's next minute: waking every reader for each message would cut
    // their long polls short
    (stalled, messages)
}

/// What became of one blob of this node's mailbox.
enum Taken {
    /// Not now (the level's limit, a temporary refusal): it and what follows wait.
    Stop,
    /// Not under the mailbox's key: planted or damaged (§4.5), the ratchet untouched.
    Garbage,
    /// Refused for good (§4.8 item 5): the sender learns of it at the next verification.
    Refused,
    /// Delivered (or a duplicate), and what it was.
    Done(sync::Read),
    /// Not kept: it needs the history, which is closed while the phone is locked (D-164, amended 2026-12-06).
    Deferred,
    /// Decrypted while the phone is locked and kept for the history ([`kept`]): the blob is done.
    Kept,
}

/// Who to tell a locked phone's notification ([`Session::tell_notice`]), what it may show, and the blob's spool entry,
/// marked shown once told.
#[derive(Clone, Copy)]
struct Tell<'a> {
    session: &'a Session,
    preview: crate::extension::Preview,
    entry: &'a std::path::Path,
}

/// One blob of `b` through the same `deliver` processing as a direct delivery.
async fn deliver_one(
    link: &Arc<LinkShared>,
    b: &db::Readable,
    blob: &[u8],
    via: crate::linksync::Via,
    notice: Option<Tell<'_>>,
) -> Taken {
    // While the phone is locked nothing reaches the person: the level's limit counts what the history takes, when it
    // takes it from [`kept`]. A blob held back here would wait undecrypted while the call's turns move the ratchet on
    let locked = via == crate::linksync::Via::Locked;
    if !locked && !link.admit_incoming_now() {
        return Taken::Stop;
    }
    let Some(ct) = caps::open(&b.kbox, &b.link, b.epoch, blob) else {
        tracing::warn!(
            "link {}: mbx_garbage: a blob that does not open",
            link.short()
        );
        return Taken::Garbage;
    };
    let blob = RoutingBlob {
        v: ProtocolVersion::CURRENT,
        link: b.link,
        ct,
    };
    // The phone is locked: the notification the extension would have shown, once (D-164 as amended 2026-12-07). Read
    // first, from the ratchet as it is before this blob's step, as the extension reads it
    if locked && let Some(n) = notice {
        let (me, read) = (link.clone(), blob.clone());
        let preview = n.preview;
        let told = tokio::task::spawn_blocking(move || {
            crate::extension::locked_notice(&me, &read, preview)
        })
        .await
        .ok()
        .flatten();
        if let Some(t) = told {
            n.session.tell_notice(t);
            spool::mark_shown(n.entry);
        }
    }
    let me = link.clone();
    let r = tokio::task::spawn_blocking(move || me.receive_deliver_via(&blob, via)).await;
    if matches!(&r, Ok(Ok(rcv)) if rcv.kept) {
        return Taken::Kept;
    }
    if matches!(&r, Ok(Ok(rcv)) if rcv.deferred) {
        if !locked {
            link.refund_incoming();
        }
        return Taken::Deferred;
    }
    if locked && !matches!(&r, Ok(Ok(_))) {
        // Not decrypted (or failed before its ratchet step): it waits in the spool, the ratchet untouched
        return Taken::Deferred;
    }
    settle(link, r, !locked)
}

/// A message a session kept while the phone was locked (row `id` of [`kept`]), through the same processing as a blob
/// of the mailbox, now that the history is open.
async fn deliver_kept(link: &Arc<LinkShared>, id: i64) -> Taken {
    if !link.admit_incoming_now() {
        return Taken::Stop;
    }
    let me = link.clone();
    let r = tokio::task::spawn_blocking(move || me.receive_kept(id)).await;
    settle(link, r, true)
}

/// What became of a received blob or kept message: the session's work after it, and the answer. `counted`: the level's
/// limit counted it.
fn settle(
    link: &Arc<LinkShared>,
    r: std::result::Result<Result<crate::linksync::Received>, tokio::task::JoinError>,
    counted: bool,
) -> Taken {
    let read = match &r {
        Ok(Ok(rcv)) => sync::Read::of(rcv),
        _ => sync::Read::Frame,
    };
    // A piece of a file or a call's step does not count as one of the minute's messages (D-187, D-201)
    if counted && matches!(&r, Ok(Ok(rcv)) if rcv.file_piece.is_some() || rcv.call.is_some()) {
        link.refund_incoming();
    }
    match link.after_receive(r, None, true) {
        LinkResponse::Rejected { reason } if temporary(&reason) => Taken::Stop,
        LinkResponse::Rejected { reason } => {
            tracing::warn!("link {}: a mailbox message refused: {reason}", link.short());
            Taken::Refused
        }
        _ => Taken::Done(read),
    }
}

impl Session {
    /// Blobs the phone's extension read from the mailboxes and left for the app (D-164, §6.5): processed when the
    /// session opens, before any mailbox is read over the network, each through the same `deliver` as a blob read
    /// here. An entry leaves the spool once its blob is done; one that waits (the level's limit, a temporary refusal,
    /// a link that did not start) stays for the next time.
    pub(crate) async fn mbx_drain_spool(self: &Arc<Self>) {
        let dir = self.cfg.data_dir.clone();
        // The read marks owe a summary of the history: not while it is closed (D-164, amended 2026-12-06)
        let marks_too = !self.receive_only;
        let (entries, marks) = tokio::task::spawn_blocking(move || {
            let marks = if marks_too {
                spool::take_read(&dir)
            } else {
                vec![]
            };
            (spool::list(&dir), marks)
        })
        .await
        .unwrap_or_default();
        // What a session kept while the phone was locked, for the history (D-164, amended 2026-12-07)
        let kept = if self.receive_only {
            vec![]
        } else {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            kept::waiting(db.conn()).unwrap_or_else(|e| {
                tracing::warn!("mailbox: kept messages: {}", e.code);
                vec![]
            })
        };
        if entries.is_empty() && marks.is_empty() && kept.is_empty() {
            return;
        }
        let (boxes, marked) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            (
                spool_boxes(db.conn(), &entries),
                spool_boxes(db.conn(), &marks),
            )
        };
        let mut waiting: std::collections::HashSet<LinkId> = Default::default();
        // The links whose messages the extension committed (`spool::mark_read`) owe the summary that answers reading,
        // as those this session reads now do (D-199; the level's rule decides in `mbx_after_read`)
        let mut read: std::collections::HashSet<LinkId> = marks
            .iter()
            .filter_map(|(path, e)| {
                spool::remove(path);
                marked.get(&(e.url.clone(), e.tag)).map(|b| b.link)
            })
            .collect();
        let mut repeated: std::collections::HashSet<LinkId> = Default::default();
        let (mut done, mut left) = (0usize, 0usize);
        // The kept messages first: each was decrypted before anything of its link that is still in the spool
        for (id, l) in kept {
            if waiting.contains(&l) {
                left += 1;
                continue;
            }
            let Ok(rt) = self.rt(&l) else {
                left += 1;
                continue;
            };
            match deliver_kept(&rt.shared, id).await {
                Taken::Stop | Taken::Deferred | Taken::Kept => {
                    waiting.insert(l);
                    left += 1;
                }
                taken => {
                    // Taken (its row went with it) or refused for good
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    if let Err(e) = kept::remove(db.conn(), id) {
                        tracing::warn!("mailbox: a kept message: {}", e.code);
                    }
                    drop(db);
                    if let Taken::Done(r) = taken {
                        done += 1;
                        match r {
                            sync::Read::New => {
                                read.insert(l);
                            }
                            sync::Read::Repeated => {
                                repeated.insert(l);
                            }
                            sync::Read::Frame | sync::Read::Other => {}
                        }
                    }
                }
            }
        }
        for (path, e) in entries {
            let Some(b) = boxes.get(&(e.url.clone(), e.tag)) else {
                // No mailbox of this node: nothing here can open it
                spool::remove(&path);
                continue;
            };
            if waiting.contains(&b.link) {
                left += 1;
                continue;
            }
            let link = match self.rt(&b.link) {
                Ok(rt) => rt.shared.clone(),
                // The request inbox or a request's answer (PROTOCOL §29.8), for the session with the history
                Err(_) if self.receive_only => {
                    left += 1;
                    continue;
                }
                Err(_) => {
                    match self.inbox_take(b, &e.blob).await {
                        crate::contacts::inbox::InboxTaken::Stop => {
                            waiting.insert(b.link);
                            left += 1;
                        }
                        _ => {
                            spool::remove(&path);
                            done += 1;
                        }
                    }
                    continue;
                }
            };
            let via = if self.receive_only {
                crate::linksync::Via::Locked
            } else {
                crate::linksync::Via::Mailbox
            };
            // Not shown before (by the extension or an earlier read): its notification is told
            let notice = match self.notice_preview {
                Some(preview) if !spool::shown(&path) => Some(Tell {
                    session: self,
                    preview,
                    entry: &path,
                }),
                _ => None,
            };
            match deliver_one(&link, b, &e.blob, via, notice).await {
                Taken::Deferred => left += 1,
                Taken::Kept => {
                    spool::remove(&path);
                    done += 1;
                }
                Taken::Stop => {
                    waiting.insert(b.link);
                    left += 1;
                }
                Taken::Garbage | Taken::Refused => spool::remove(&path),
                Taken::Done(r) => {
                    spool::remove(&path);
                    done += 1;
                    match r {
                        sync::Read::New => {
                            read.insert(b.link);
                        }
                        sync::Read::Repeated => {
                            repeated.insert(b.link);
                        }
                        sync::Read::Frame | sync::Read::Other => {}
                    }
                }
            }
        }
        // The call steps the extension left wait for the app's subscription, then go together: an offer and its
        // hang-up end as one missed call, and no candidate is lost (D-201)
        self.calls_hold_for_app();
        for l in &repeated {
            if !read.contains(l)
                && let Ok(rt) = self.rt(l)
            {
                rt.shared.mbx_after_read(false);
            }
        }
        for l in read {
            if let Ok(rt) = self.rt(&l) {
                rt.shared.mbx_after_read(true);
            }
        }
        tracing::info!("mailbox spool: {done} delivered, {left} waiting");
    }
}

/// The mailboxes the spool's entries name, by (server, tag), among those this node still reads.
pub(crate) fn spool_boxes(
    conn: &rusqlite::Connection,
    entries: &[(std::path::PathBuf, spool::Entry)],
) -> HashMap<(String, [u8; 32]), db::Readable> {
    let links: Vec<LinkId> = db::links_with_boxes(conn).unwrap_or_default();
    let mut urls: Vec<&str> = entries.iter().map(|(_, e)| e.url.as_str()).collect();
    urls.dedup();
    let mut out = HashMap::new();
    for url in urls {
        for b in db::readable(conn, url, &links).unwrap_or_default() {
            out.insert((url.to_string(), spool::tag(&b.rcap)), b);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn server_lists_are_checked_and_normalized() {
        let ok = check_urls(
            &[
                "https://mbx.example.com".into(),
                "https://mbx.example.com/".into(),
                " https://b.example.com/x/ ".into(),
            ],
            3,
            false,
        )
        .unwrap();
        assert_eq!(ok, ["https://mbx.example.com/", "https://b.example.com/x/"]);
        assert!(check_urls(&["http://mbx.example.com/".into()], 3, false).is_err());
        assert!(check_urls(&["http://127.0.0.1:9/".into()], 3, false).is_err());
        assert!(check_urls(&["http://127.0.0.1:9/".into()], 3, true).is_ok());
        assert!(check_urls(&vec!["https://a.example.com/".into(); 4], 3, false).is_err());
        // A self-signed server's pins follow its URL; the final `/` is added before them
        let pin = data_encoding::BASE64.encode(&[9; 32]);
        let ok = check_urls(
            &[format!("https://203.0.113.7:8443#pin-sha256={pin}")],
            3,
            false,
        )
        .unwrap();
        assert_eq!(ok, [format!("https://203.0.113.7:8443/#pin-sha256={pin}")]);
        assert!(check_urls(&["https://203.0.113.7/#pin-sha256=AAAA".into()], 3, false).is_err());
        assert!(check_urls(&["https://203.0.113.7/#other".into()], 3, false).is_err());
    }

    #[test]
    fn temporary_refusals_are_not_acknowledged() {
        for r in [
            "internal",
            "locked",
            "rekey_required",
            "read_only",
            "recovering",
            "rate_limited",
        ] {
            assert!(temporary(r), "{r}");
        }
        for r in [
            "bad_request",
            "history_conflict",
            "unexpected_prekey",
            "bad_signature",
        ] {
            assert!(!temporary(r), "{r}");
        }
    }
}

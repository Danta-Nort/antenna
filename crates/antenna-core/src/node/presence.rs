// SPDX-License-Identifier: AGPL-3.0-only
//! Presence of a link's endpoint (SPEC §4, Q-8, D-33; MAILBOX §9.5, D-145; experimental like the mailbox).
//!
//! At levels 1–2 a link connection closes after `presence_idle` without activity (D-33). That alone still lets such a
//! contact learn that the node is online by trying to deliver: the connection is accepted. With the owner's mailbox on
//! and the contact able to write to it, the link **sleeps**: its endpoint is closed, so it holds no relay connection
//! and nothing can reach it; for the contact it is the same as a node that is off. It wakes only on this side's
//! initiative: a message of its owner or agents (one direct attempt), history verification, downloading a file the
//! owner accepted, and, for as long as a file of ours waits for the contact's answer, to serve it (the blob ALPN
//! only; the contact sees presence then, as a consequence of the owner's own "send a file"), and while a call with
//! the contact is set up or rings here (PROTOCOL §26.9: the callee's node dials the caller back when the call rings,
//! the caller's takes that connection). What the contact sends
//! meanwhile goes into this side's mailbox, read over HTTP without the endpoint, so the times of those reads are not
//! visible to it; what this side sends in reaction (an announcement, a re-encryption) goes into the contact's mailbox
//! rather than dialing it.
//!
//! Anything uncertain keeps the endpoint up, as before the mailbox: a link sleeps only while the contact provably can
//! reach it through the mailbox (the current epoch's announcement left the queue).

use std::sync::{
    Arc, Mutex as StdMutex, PoisonError,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};
use std::time::Duration;

use antenna_proto::link::ALPN_LINK;
use iroh::{
    Endpoint, SecretKey,
    endpoint::{Connection, Incoming},
    protocol::{IncomingFilter, IncomingFilterOutcome, Router},
};

use super::{LinkHandler, LinkShared};
use crate::{
    error::{Error, Result},
    pairing::{PeerSlot, SlotGuard},
    transport::{self, EpParams},
};

/// A link's endpoint: up with its router, or asleep.
pub(super) struct LinkEp {
    secret: SecretKey,
    slot: PeerSlot,
    up: StdMutex<Option<Up>>,
    /// One bind or close at a time: a wake waits for the previous endpoint to be closed before it binds the same key.
    waking: tokio::sync::Mutex<()>,
    /// Dials and downloads in progress: the endpoint does not fall asleep under them.
    holds: Arc<AtomicUsize>,
    /// This side's owner or agent sent something: a sleeping link may try the contact directly once.
    dial: AtomicBool,
    /// The link is stopped (lock, revoke, a new network mode): never bind again.
    stopped: AtomicBool,
}

struct Up {
    endpoint: Endpoint,
    router: Router,
}

impl LinkEp {
    pub(super) fn new(secret: SecretKey, slot: PeerSlot) -> Self {
        Self {
            secret,
            slot,
            up: StdMutex::new(None),
            waking: tokio::sync::Mutex::new(()),
            holds: Arc::new(AtomicUsize::new(0)),
            dial: AtomicBool::new(false),
            stopped: AtomicBool::new(false),
        }
    }
}

/// Keeps a woken endpoint up while it lives.
pub(super) struct Hold(Arc<AtomicUsize>);

impl Hold {
    fn new(n: &Arc<AtomicUsize>) -> Self {
        n.fetch_add(1, Ordering::SeqCst);
        Self(n.clone())
    }

    /// Keep the endpoint up until this connection closes (a file download).
    pub(super) fn until_closed(self, conn: &Connection) {
        let conn = conn.clone();
        tokio::spawn(async move {
            conn.closed().await;
            drop(self);
        });
    }
}

impl Drop for Hold {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

impl LinkShared {
    /// The endpoint if it is up.
    pub(crate) fn endpoint(&self) -> Option<Endpoint> {
        let g = self.ep.up.lock().unwrap_or_else(PoisonError::into_inner);
        g.as_ref()
            .map(|u| u.endpoint.clone())
            .filter(|e| !e.is_closed())
    }

    /// The link sleeps now (no endpoint).
    pub(crate) fn asleep(&self) -> bool {
        self.endpoint().is_none()
    }

    /// The link should sleep (MAILBOX §9.5): this side's level for the contact is 1–2, its owner has the mailbox on,
    /// the contact's node takes mailboxes and already has this side's current epoch, and nothing blocks sending (a
    /// rolled-back or recovering link needs the contact directly). Any doubt, a database error included, is "no".
    pub(crate) fn sleepy(&self) -> bool {
        // A close or family contact at level 1–2 sees presence (PROTOCOL §30.1): the endpoint stays up for it
        if self.trust.load(Ordering::SeqCst) > 2
            || self.shares_presence()
            || !self.mbx.enabled()
            || !self.peer_supports_mbx()
            || self.send_block().is_some()
        {
            return false;
        }
        // Before the lock: `server_only` takes it too
        let server_only = self.server_only();
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        crate::mailbox::db::reachable_by_mailbox(db.conn(), &self.link_id, server_only)
            .unwrap_or(false)
    }

    /// A file of ours waits for the contact's answer: it is served, so the endpoint stays up for the blob ALPN.
    fn serving(&self) -> bool {
        self.files
            .as_ref()
            .is_some_and(|f| f.serving(&self.link_id))
    }

    /// A call with the contact whose signalling goes over the link is set up, ringing or running (PROTOCOL §26.9,
    /// D-178): the endpoint stays up and takes the contact's connection, so the call's steps reach this side. The
    /// owner's own act (a call) or the contact's call that rings here, as serving a file is. A call whose steps go
    /// through the mailboxes (D-201) needs no endpoint: the link sleeps through it.
    pub(crate) fn in_call(&self) -> bool {
        let live: Vec<[u8; 16]> = self
            .calls
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .live()
            .filter(|c| c.link == self.link_id)
            .map(|c| c.id)
            .collect();
        if live.is_empty() {
            return false;
        }
        if !self.calls_by_mailbox() {
            return true;
        }
        let by_link = self
            .calls
            .by_link
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        live.iter().any(|id| by_link.contains(id))
    }

    /// Connections the contact opens are ignored, before any reply, exactly as for a node that is off.
    fn refuses_incoming(&self) -> bool {
        self.sleepy() && !self.serving() && !self.in_call()
    }

    /// This side's owner or an agent sent a message.
    pub(crate) fn want_dial(&self) {
        self.ep.dial.store(true, Ordering::SeqCst);
    }

    /// The queue may try the contact directly: always when the link does not sleep or a connection is up; a sleeping
    /// link once per message of its own side (the copies are in the contact's mailbox, and the next own message or
    /// verification brings the rest).
    pub(super) fn may_dial(&self) -> bool {
        if self.live_conn().is_some() || !self.sleepy() {
            return true;
        }
        self.ep.dial.swap(false, Ordering::SeqCst)
    }

    /// Put an endpoint to work: the link and blob ALPNs behind the accept-list (D-7) and the sleeping link's refusal.
    pub(super) fn install(self: &Arc<Self>, endpoint: Endpoint) {
        let weak = Arc::downgrade(self);
        let base = transport::link_filter(self.peer);
        let filter: IncomingFilter = Arc::new(move |inc: &Incoming| {
            let out = base(inc);
            if matches!(out, IncomingFilterOutcome::Accept)
                && weak.upgrade().is_some_and(|l| l.refuses_incoming())
            {
                return IncomingFilterOutcome::Ignore;
            }
            out
        });
        let mut router = Router::builder(endpoint.clone())
            .incoming_filter(filter)
            .accept(ALPN_LINK, LinkHandler(self.clone()));
        // Link files: ciphertext blobs are served only to this link's contact and only those sent in it (SPEC §10)
        if let Some(f) = &self.files {
            router = router.accept(
                iroh_blobs::ALPN,
                crate::files::BlobsHandler {
                    files: f.clone(),
                    link: self.link_id,
                    peer: self.peer,
                },
            );
        }
        let router = router.spawn();
        *self.ep.up.lock().unwrap_or_else(PoisonError::into_inner) = Some(Up { endpoint, router });
    }

    /// The endpoint, woken if it sleeps, and a hold that keeps it up.
    pub(super) async fn awake(self: &Arc<Self>) -> Result<(Endpoint, Hold)> {
        let hold = Hold::new(&self.ep.holds);
        if let Some(ep) = self.endpoint() {
            return Ok((ep, hold));
        }
        let _one = self.ep.waking.lock().await;
        if let Some(ep) = self.endpoint() {
            return Ok((ep, hold));
        }
        if self.ep.stopped.load(Ordering::SeqCst) {
            return Err(Error::network("the link is stopped"));
        }
        let ep = self.bind().await?;
        self.install(ep.clone());
        tracing::debug!("link {}: endpoint up", self.short());
        Ok((ep, hold))
    }

    async fn bind(&self) -> Result<Endpoint> {
        let saved = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link(&self.link_id)?
            .local_port;
        let params = |port| EpParams {
            secret: self.ep.secret.clone(),
            mode: self.mode,
            port,
            hooks: SlotGuard(self.ep.slot.clone()),
            alpns: vec![ALPN_LINK.to_vec()],
        };
        let ep = match transport::bind_saved(&self.cfg.net, params(saved)).await {
            Ok(ep) => ep,
            Err(e) if saved.is_some() => {
                tracing::warn!("saved port unavailable ({e}); binding a random port");
                transport::bind_saved(&self.cfg.net, params(None)).await?
            }
            Err(e) => return Err(e),
        };
        if let Some(port) = transport::bound_port(&ep)
            && Some(port) != saved
        {
            let _ = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .set_local_port(&self.link_id, port);
        }
        Ok(ep)
    }

    /// Close the connection and the endpoint (`stopped`: for good).
    async fn close_ep(&self, stopped: bool) {
        let _one = self.ep.waking.lock().await;
        if stopped {
            self.ep.stopped.store(true, Ordering::SeqCst);
        } else if self.ep.holds.load(Ordering::SeqCst) > 0 || self.live_conn().is_some() {
            return;
        }
        let conn = self
            .conn
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(c) = conn {
            c.close(0u32.into(), b"");
        }
        let up = self
            .ep
            .up
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(up) = up {
            let _ = up.router.shutdown().await;
            if !stopped {
                tracing::debug!(
                    "link {}: endpoint asleep (mailbox, trust ≤ 2)",
                    self.short()
                );
                self.emit_contact();
            }
        }
    }

    /// The link is stopped: its endpoint closes and never comes back.
    pub(super) async fn stop_ep(&self) {
        self.close_ep(true).await;
    }

    /// Sleep once nothing needs the endpoint; wake when the link should not sleep any more (the mailbox turned off,
    /// the level raised, the contact lost this side's epoch): presence is then as before (D-33).
    async fn sleep_or_wake(self: &Arc<Self>) {
        let sleepy = self.sleepy();
        let up = self.endpoint().is_some();
        if sleepy && up {
            if self.live_conn().is_none()
                && self.ep.holds.load(Ordering::SeqCst) == 0
                && !self.serving()
                && !self.in_call()
            {
                self.close_ep(false).await;
            }
        } else if (!sleepy || self.in_call()) && !up && !self.ep.stopped.load(Ordering::SeqCst) {
            // A call wakes a sleeping link's endpoint for its duration, so the callee's node can dial this one back
            // when its ring arrives (PROTOCOL §26.9)
            match self.awake().await {
                Ok(_) => self.emit_contact(),
                Err(e) => tracing::debug!("link {}: endpoint: {e}", self.short()),
            }
        }
    }
}

/// Presence of levels 1–2 (SPEC §4, Q-8): the link connection is closed after `presence_idle` without application
/// activity, so that the contact does not see "online" from a live keep-alive; a contact this side shows presence to
/// (levels 3+, or close and family at any level; never blocked or limited, PROTOCOL §30.1) keeps the connection. Then a
/// link that should sleep closes its endpoint, and one that should not any more wakes (MAILBOX §9.5).
pub(super) async fn idle_watcher(link: Arc<LinkShared>) {
    let idle_max = link.cfg.presence_idle;
    let tick = (idle_max / 30).clamp(Duration::from_millis(50), Duration::from_secs(1));
    loop {
        tokio::time::sleep(tick).await;
        // A call keeps its connection: its signalling may be quiet for longer than the idle time (D-178)
        if !link.shares_presence() && !link.in_call() {
            close_idle(&link, idle_max);
        }
        link.sleep_or_wake().await;
    }
}

fn close_idle(link: &LinkShared, idle_max: Duration) {
    let idle = link
        .last_active
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .elapsed();
    if idle < idle_max {
        return;
    }
    let conn = link
        .conn
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take();
    if let Some(c) = conn
        && c.close_reason().is_none()
    {
        tracing::debug!(
            "link {}: closing idle connection (no presence for this contact)",
            link.short()
        );
        c.close(0u32.into(), b"idle");
        link.emit_contact();
    }
}

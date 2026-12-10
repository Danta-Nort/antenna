// SPDX-License-Identifier: AGPL-3.0-only
//! The daemon's side of adding contacts at run time (CONTACTS §4.1, §6): invites and pending contacts brought back
//! after a restart or a phone's return (D-164), the joiner's retries with backoff, the request frames, and the
//! waiting messages that go once the pairing and the acceptance allow.

use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex as StdMutex, PoisonError},
    time::Duration,
};

use antenna_proto::{
    LinkId,
    contact::{ContactMsg, ContactRequest, MAX_WAITING},
    control::{Event, Input, RequestInfo, code},
};
use tokio::sync::{Notify, mpsc};

use super::{ContactState, saved::PendingJoin};
use crate::{
    addressing::AddrReq,
    error::{Error, Result},
    events::NodeEvent,
    node::Session,
    now_ms,
    pairing::{self, JoinOpts, Paired, Ui},
};

/// The first pause of a pending contact's retries (CONTACTS §4.1: 30 s doubling to 15 min).
pub const JOIN_RETRY_MIN: Duration = Duration::from_secs(30);
/// The longest pause.
pub const JOIN_RETRY_MAX: Duration = Duration::from_secs(15 * 60);
/// How long a pending contact keeps trying: a link lives at most 7 days.
pub const PENDING_LIFE: Duration = super::LINK_TTL_MAX;

/// What a link worker hands to the session.
#[derive(Debug)]
pub(crate) enum Job {
    /// The contact's request frame.
    Request(LinkId, ContactRequest),
    /// The contact accepted our request.
    Accepted(LinkId),
    /// The contact says it verified us (a courtesy).
    Verified(LinkId),
    /// A request link took a message.
    RequestMessage(LinkId),
    /// An app's error report (D-183): kept only by a Support node, without the link it came on.
    Diag(Box<antenna_proto::contact::DiagReport>),
}

/// The session's state of adding contacts.
pub(crate) struct ContactsState {
    /// Links that are not ordinary contacts yet, by state; shared with the link workers.
    pub held: Arc<StdMutex<HashMap<LinkId, ContactState>>>,
    /// Wakes the loop (a new pending contact, a frame due, a message waiting).
    pub kick: Arc<Notify>,
    /// The link workers' jobs.
    pub jobs: mpsc::UnboundedSender<Job>,
    jobs_rx: StdMutex<Option<mpsc::UnboundedReceiver<Job>>>,
    /// Pending contacts with a try in flight.
    trying: StdMutex<HashSet<String>>,
    /// When a frame may be tried again on a link (in memory: backoff for an offline contact).
    frame_backoff: StdMutex<HashMap<LinkId, (u64, u64)>>,
    /// The generation of the address invite's task: a newer one stops the older.
    pub address_gen: std::sync::atomic::AtomicU64,
    /// Generation of the loop that publishes an unconfirmed @name again (`Session::republish_start`).
    pub republish_gen: std::sync::atomic::AtomicU64,
    /// One pass at a time over the requests made through cards (D-190): a text sent now and the loop's round must
    /// not put the same item twice.
    pub async_one: tokio::sync::Mutex<()>,
    /// Requests through cards still waiting for their answer: when this session puts each one's request again, the
    /// pause, and how many times it did (D-206). In memory: every session starts again.
    pub async_again: StdMutex<HashMap<String, (u64, u64, u32)>>,
    /// Requests through cards whose inbox was gone: when this session may fetch the name's card again, the pause (the
    /// pending contacts' backoff) and whether a write found the inbox gone (in memory: a new session writes once more).
    pub card_again: StdMutex<HashMap<String, (u64, u64, bool)>>,
    /// One pass at a time over this node's own address card and its request inbox: a start and a lost inbox must not
    /// make two inboxes.
    pub card_one: tokio::sync::Mutex<()>,
    /// Making a new request inbox after the server lost the old one: whether a task does it now, when the next try
    /// may start and the pause after it (in memory, the pending contacts' backoff).
    pub inbox_renew: StdMutex<(bool, u64, u64)>,
    /// The agent catalog last fetched (CONTROL §48).
    pub catalog: super::catalog::CatalogCache,
}

impl ContactsState {
    /// Empty.
    pub fn new() -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        Self {
            held: Arc::default(),
            kick: Arc::default(),
            jobs: tx,
            jobs_rx: StdMutex::new(Some(rx)),
            trying: StdMutex::default(),
            frame_backoff: StdMutex::default(),
            address_gen: std::sync::atomic::AtomicU64::new(0),
            republish_gen: std::sync::atomic::AtomicU64::new(0),
            async_one: tokio::sync::Mutex::new(()),
            async_again: StdMutex::default(),
            card_again: StdMutex::default(),
            card_one: tokio::sync::Mutex::new(()),
            inbox_renew: StdMutex::default(),
            catalog: super::catalog::CatalogCache::default(),
        }
    }
}

impl Default for ContactsState {
    fn default() -> Self {
        Self::new()
    }
}

/// A link's contact state as the link worker sees it.
pub(crate) fn state_of(
    held: &StdMutex<HashMap<LinkId, ContactState>>,
    link: &LinkId,
) -> ContactState {
    held.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(link)
        .copied()
        .unwrap_or(ContactState::Active)
}

impl Session {
    /// The link is not an ordinary contact yet: agents never see it (CONTACTS §6.4, SPEC §9).
    pub(crate) fn link_held(&self, link: &LinkId) -> bool {
        self.contacts
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains_key(link)
    }

    /// The link's contact state.
    pub(crate) fn contact_state(&self, link: &LinkId) -> ContactState {
        state_of(&self.contacts.held, link)
    }

    fn set_state(&self, link: &LinkId, state: ContactState) -> Result<()> {
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set_contact_state(link, state)?;
        let mut h = self
            .contacts
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if state == ContactState::Active {
            h.remove(link);
        } else {
            h.insert(*link, state);
        }
        Ok(())
    }

    /// Starts the contacts loop: the held links, the saved invites and the pending contacts come back.
    pub(crate) fn contacts_start(self: &Arc<Self>) {
        let held = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contacts();
        match held {
            Ok(all) => {
                let mut h = self
                    .contacts
                    .held
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                for (id, c) in all {
                    if c.state != ContactState::Active {
                        h.insert(LinkId(id), c.state);
                    }
                }
            }
            Err(e) => tracing::warn!("contacts: {e}"),
        }
        let rx = self
            .contacts
            .jobs_rx
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(rx) = rx {
            tokio::spawn(self.clone().contacts_loop(rx));
        }
        let me = self.clone();
        tokio::spawn(async move { me.invites_restore().await });
        // A service node starts its address once its link is written (D-180)
        if !self.service_start() {
            self.address_restart();
        }
        self.republish_start();
    }

    /// A pairing finished on this node (either side): the request frame, the held state, the waiting messages.
    pub(crate) fn contact_paired(self: &Arc<Self>, p: &Paired, name: &str, join: Option<&str>) {
        let link = p.link_id;
        if p.state != ContactState::Active {
            self.contacts
                .held
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(link, p.state);
        }
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(j) = join
            && let Err(e) = db.waiting_move(j, &link)
        {
            tracing::warn!("contacts: waiting messages: {e}");
        }
        drop(db);
        let frame = match p.state {
            ContactState::Requested => Some(super::username::request_frame(self, &link, name)),
            // An invite the owner shared (`link`, `qr`) adds the contact at once: the joiner learns it from `accepted`
            // (CONTACTS §4.1, D-206). The test switch `drop_accepted` loses it, so the joiner must take the inviter's
            // first message as its acceptance (D-171, later 2026-12-02)
            ContactState::Active
                if matches!(p.via, super::Via::Qr | super::Via::Link)
                    && p.version == antenna_proto::pairing::V2
                    && self.cfg.pairing_tamper != pairing::Tamper::DropAccepted =>
            {
                Some(ContactMsg::Accepted {})
            }
            _ => None,
        };
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(f) = frame
            && let Ok(b) = antenna_proto::to_cbor(&f)
            && let Err(e) = db.due_set(&link, &b)
        {
            tracing::warn!("contacts: frame: {e}");
        }
        drop(db);
        if p.state == ContactState::Request {
            self.emit_request(&link);
        }
        self.contacts.kick.notify_one();
    }

    pub(crate) fn request_info(&self, link: &LinkId) -> Option<RequestInfo> {
        // Before the database lock below: it takes the lock itself
        let group = self.group_link_of(link).map(Box::new);
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let c = db.link_contact(link).ok().flatten()?;
        if c.state != ContactState::Request {
            return None;
        }
        let name = c.req_name.unwrap_or_default();
        let name_like_contact =
            super::requests::name_like_contact(db.conn(), link, &name).unwrap_or(false);
        Some(RequestInfo {
            id: link.to_hex()[..16].to_string(),
            contact: c.label,
            name,
            username: c.req_username,
            via: c.via.as_str().into(),
            created_ms: c.created_ms,
            messages: db.peer_texts(link).unwrap_or(0)
                + super::inbox::request_items(db.conn(), link).len() as u64,
            group,
            name_like_contact,
        })
    }

    /// One quiet "New message request" per request, never the text (CONTACTS §6.4).
    pub(crate) fn emit_request_pub(&self, link: &LinkId) {
        self.emit_request(link);
    }

    fn emit_request(&self, link: &LinkId) {
        if let Some(i) = self.request_info(link) {
            let _ = self.events.send(NodeEvent::ContactRequest(Box::new(i)));
        }
    }

    fn emit_state(&self, link: &LinkId) {
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(link);
        if let Ok(Some(c)) = c {
            let _ = self.events.send(NodeEvent::ContactState {
                link: Some(*link),
                contact: c.label,
                state: c.state.as_str(),
                verified: c.verified,
            });
        }
    }

    async fn contacts_loop(self: Arc<Self>, mut jobs: mpsc::UnboundedReceiver<Job>) {
        let tick = self.cfg.contacts_tick;
        loop {
            if self.is_closed() {
                return;
            }
            self.contacts_round().await;
            Box::pin(self.duplicates_round()).await;
            Box::pin(self.held_round()).await;
            tokio::select! {
                _ = tokio::time::sleep(tick) => {}
                _ = self.contacts.kick.notified() => {}
                j = jobs.recv() => match j {
                    Some(j) => self.contact_job(j).await,
                    None => return,
                },
                _ = self.closed_wait() => return,
            }
        }
    }

    async fn contact_job(self: &Arc<Self>, j: Job) {
        match j {
            Job::Request(link, r) => {
                // A person who joined an invite this node shared is a contact already (D-206); a service node still
                // labels them by the name they give
                if self.contact_state(&link) == ContactState::Active {
                    self.service_name_joiner(&link, &r).await;
                } else if self.contact_state(&link) == ContactState::Request {
                    let _ = self
                        .db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .set_request_info(&link, Some(&r.name), None);
                    // A service node takes every request at once (D-180)
                    if self.service_accept(&link, &r).await {
                        return;
                    }
                    self.emit_request(&link);
                    // The @name shows only once the directory confirms it (CONTACTS §6.3)
                    if r.username.is_some() {
                        let me = self.clone();
                        tokio::spawn(async move { me.request_check_name(link, r).await });
                    }
                }
            }
            Job::Accepted(link) => {
                if self.contact_state(&link) == ContactState::Requested
                    && let Err(e) = self.become_active(&link).await
                {
                    tracing::warn!("contacts: accepted: {e}");
                }
                if self.contact_state(&link) == ContactState::Active {
                    let label = self.label_of(&link);
                    let _ = self.events.send(NodeEvent::ContactAccepted {
                        link,
                        contact: label,
                    });
                    // What the contact wrote before this side knew (refused for now) is in this node's mailbox: read
                    // it again at once
                    self.mbx.changed.notify_waiters();
                }
            }
            Job::Verified(link) => self.emit_state(&link),
            Job::Diag(report) => {
                if self.cfg.service_address.is_some() {
                    let _ = self.events.send(NodeEvent::Diagnostic(report));
                }
            }
            Job::RequestMessage(link) => self.emit_request(&link),
        }
    }

    fn label_of(&self, link: &LinkId) -> String {
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(link)
            .ok()
            .flatten()
            .map(|c| c.label)
            .unwrap_or_default()
    }

    /// A requested or request link becomes an ordinary contact at the level chosen for it.
    pub(crate) async fn become_active(self: &Arc<Self>, link: &LinkId) -> Result<()> {
        let c = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .link_contact(link)?
            .ok_or_else(|| Error::new(code::NOT_FOUND, "no such contact"))?;
        self.set_state(link, ContactState::Active)?;
        let level = c.accept_trust.unwrap_or(2);
        // The level the owner chose; a change of network mode restarts the link, which then serves as a contact
        let row = self.find_link(&link.to_hex())?;
        if row.trust != level {
            self.set_trust(&link.to_hex(), level).await?;
        }
        self.after_active(link).await;
        self.emit_state(link);
        self.contacts.kick.notify_one();
        Ok(())
    }

    /// What an ordinary contact does that a request did not: pictures, mailboxes.
    pub(crate) async fn after_active(&self, link: &LinkId) {
        if let Ok(rt) = self.rt(link) {
            rt.shared.mbx_after_pairing().await;
            rt.shared.spawn_learn_after_pairing();
            // A request held the name back (CONTACTS §6.2): an accepted contact hears it now (PROTOCOL §31.1)
            rt.shared.spawn_name_sync();
            // ...and the picture, refused while it was a request: without this it came only with the next connection
            // (the person saw it after reopening the app)
            rt.shared.spawn_picture_sync();
            rt.shared.emit_contact();
        }
    }

    async fn contacts_round(self: &Arc<Self>) {
        let now = now_ms();
        // Frames due
        let due = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .due_links()
            .unwrap_or_default();
        for link in due {
            let wait = self
                .contacts
                .frame_backoff
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&link)
                .copied();
            if wait.is_some_and(|(next, _)| next > now) {
                continue;
            }
            let frame = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .due_of(&link)
                .ok()
                .flatten();
            let Some(frame) = frame else { continue };
            let Ok(msg) = antenna_proto::from_cbor::<ContactMsg>(&frame) else {
                continue;
            };
            let Ok(rt) = self.rt(&link) else { continue };
            match rt.shared.contact_send(&msg).await {
                Ok(()) => {
                    let _ = self
                        .db
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .due_done(&link, &frame);
                    self.contacts
                        .frame_backoff
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .remove(&link);
                }
                Err(e) => {
                    tracing::debug!("contacts: frame not delivered yet: {}", e.code);
                    let mut b = self
                        .contacts
                        .frame_backoff
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner);
                    let pause = b
                        .get(&link)
                        .map(|(_, p)| (p * 2).min(300_000))
                        .unwrap_or(1000);
                    b.insert(link, (now + pause, pause));
                }
            }
        }
        self.flush_waiting().await;
        self.async_round().await;
        self.pending_round(now);
    }

    /// Waiting messages go: on a requested link after the request frame, at most 3 (CONTACTS §6.2); on an active link
    /// all of them.
    async fn flush_waiting(self: &Arc<Self>) {
        let links: Vec<LinkId> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.waiting_links().unwrap_or_default()
        };
        for link in links {
            let state = self.contact_state(&link);
            let (msgs, frame_due, sent) = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                (
                    db.waiting_of(None, Some(&link)).unwrap_or_default(),
                    db.due_of(&link).ok().flatten().is_some(),
                    db.own_texts(&link).unwrap_or(0),
                )
            };
            let room = match state {
                ContactState::Active => u64::MAX,
                ContactState::Requested if !frame_due => MAX_WAITING.saturating_sub(sent),
                _ => 0,
            };
            let label = self.label_of(&link);
            for m in msgs.into_iter().take(room.min(1024) as usize) {
                let r = self.owner_send_now(&label, &m.text).await;
                match r {
                    Ok(()) => {
                        let _ = self
                            .db
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .waiting_done(m.seq);
                    }
                    Err(e) if e.code == code::NOT_ACCEPTED => break,
                    Err(e) => {
                        // A message the scanner or the policy stops is the owner's to see: it stays in the
                        // owner's waiting list no more; the reason is in the daemon's log
                        tracing::warn!("contacts: a waiting message was not sent: {}", e.code);
                        let _ = self
                            .db
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .waiting_done(m.seq);
                    }
                }
            }
        }
    }

    async fn owner_send_now(&self, label: &str, text: &str) -> Result<()> {
        self.owner_send(
            label,
            text,
            Duration::ZERO,
            None,
            &AddrReq::default(),
            false,
        )
        .await
        .map(|_| ())
    }

    /// Decline: the link and its messages go locally, nothing is sent (CONTACTS §6.4).
    pub(crate) async fn request_remove(&self, link: &LinkId) -> Result<()> {
        let row = self.find_link(&link.to_hex())?;
        self.revoke(&row, true).await?;
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .waiting_forget_link(link)?;
        super::inbox::forget_link(
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn(),
            link,
        )?;
        self.contacts
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(link);
        Ok(())
    }

    fn pending_round(self: &Arc<Self>, now: u64) {
        let all = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_all()
            .unwrap_or_default();
        for p in all {
            // A request through a card is on the server already and waits for the person as long as it takes, like a
            // message request on the other side: it never expires (D-206). A live join ends with its invite.
            if p.expires_ms <= now && !super::inbox::is_async(&p) {
                {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let _ = super::inbox::forget_join(db.conn(), &p.id);
                    let _ = db.pending_forget(&p.id);
                }
                let _ = self.events.send(NodeEvent::ContactState {
                    link: None,
                    contact: p.label.clone(),
                    state: "expired",
                    verified: false,
                });
                continue;
            }
            // A request through a card waits for the person's answer in its mailbox, not for a live address
            if p.next_ms > now || super::inbox::is_async(&p) {
                continue;
            }
            let fresh = self
                .contacts
                .trying
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(p.id.clone());
            if fresh {
                let me = self.clone();
                tokio::spawn(async move { me.pending_try(p).await });
            }
        }
    }

    /// Keeps a pending contact for a join that could not reach the inviter (CONTACTS §4.1).
    pub(crate) fn pending_add(
        self: &Arc<Self>,
        opts: &JoinOpts,
        link: &str,
        name: &str,
    ) -> Result<PendingJoin> {
        let now = now_ms();
        let retry = self.cfg.contacts_retry_min;
        let p = PendingJoin {
            id: data_encoding::BASE32_NOPAD
                .encode(&crate::crypto::random::<5>())
                .to_ascii_lowercase(),
            link: zeroize::Zeroizing::new(link.to_string()),
            trust: opts.trust,
            label: opts
                .label
                .clone()
                .filter(|l| !l.trim().is_empty())
                .unwrap_or_else(|| "new contact".into()),
            name: name.to_string(),
            scanned: opts.scanned,
            username: None,
            created_ms: now,
            next_ms: now + retry.as_millis() as u64,
            backoff_ms: retry.as_millis() as u64,
            expires_ms: now + PENDING_LIFE.as_millis() as u64,
        };
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_save(&p)?;
        let _ = self.events.send(NodeEvent::ContactState {
            link: None,
            contact: p.label.clone(),
            state: "pending",
            verified: false,
        });
        self.contacts.kick.notify_one();
        Ok(p)
    }

    /// A pending contact as the control socket shows it.
    pub(crate) fn pending_info(&self, p: &PendingJoin) -> antenna_proto::control::PendingInfo {
        let waiting = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .waiting_of(Some(&p.id), None)
            .map(|w| w.len() as u64)
            .unwrap_or(0);
        antenna_proto::control::PendingInfo {
            id: p.id.clone(),
            contact: p.label.clone(),
            trust: p.trust,
            created_ms: p.created_ms,
            next_ms: p.next_ms,
            expires_ms: p.expires_ms,
            waiting,
        }
    }

    /// The waiting messages of a pending contact or a link, as history items of status `waiting` (ID
    /// `waiting-<n>`: they have no message ID until they are sent).
    pub(crate) fn waiting_items(
        &self,
        join: Option<&str>,
        link: Option<&LinkId>,
    ) -> Vec<antenna_proto::control::HistoryItem> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let w = db.waiting_of(join, link).unwrap_or_default();
        // A pending contact made through a card: what its request carried comes first (PROTOCOL §29.8)
        let carried = match (join, link) {
            (Some(j), None) => super::inbox::pending_link(db.conn(), j)
                .map(|l| super::inbox::request_items(db.conn(), &l))
                .unwrap_or_default(),
            _ => vec![],
        };
        drop(db);
        carried
            .into_iter()
            .chain(w.into_iter().map(|m| antenna_proto::control::HistoryItem {
                seq: 0,
                id: format!("waiting-{}", m.seq),
                direction: "out".into(),
                kind: "text".into(),
                text: m.text,
                ts: m.created_ms,
                local_ms: m.created_ms,
                lamport: 0,
                status: "waiting".into(),
                receipt: None,
                via_agent: None,
                to: None,
                to_agent: None,
                topic: None,
                unread: false,
                no_agent: false,
                urgent: false,
                wake: None,
                silent: false,
                read_ms: None,
                reactions: vec![],
                reply: None,
                forwarded: false,
                edited_ms: None,
                deleted: false,
            }))
            .collect()
    }

    /// What a request through the inbox carried, for the link's history (PROTOCOL §29.8).
    pub(crate) fn request_items(&self, link: &LinkId) -> Vec<antenna_proto::control::HistoryItem> {
        super::inbox::request_items(
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .conn(),
            link,
        )
    }

    /// `history` of a pending contact (by its ID or label): the messages written to it, all `waiting`.
    pub(crate) fn pending_history(
        &self,
        q: &str,
    ) -> Result<Option<antenna_proto::control::HistoryReply>> {
        let p = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_find(q)?;
        Ok(p.map(|p| antenna_proto::control::HistoryReply {
            contact: p.label.clone(),
            link_id: String::new(),
            messages: self.waiting_items(Some(&p.id), None),
            next_before: None,
        }))
    }

    /// `pending_cancel`: the pending contact stops trying and its waiting messages go.
    pub(crate) fn pending_cancel(&self, q: &str) -> Result<()> {
        let p = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_find(q)?
            .ok_or_else(|| Error::new(code::NOT_FOUND, format!("no pending contact {q:?}")))?;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            super::inbox::forget_join(db.conn(), &p.id)?;
            db.pending_forget(&p.id)?;
        }
        let _ = self.events.send(NodeEvent::ContactState {
            link: None,
            contact: p.label,
            state: "cancelled",
            verified: false,
        });
        Ok(())
    }

    /// Every pending contact.
    pub(crate) fn pending_list(&self) -> Vec<antenna_proto::control::PendingInfo> {
        let all = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_all()
            .unwrap_or_default();
        all.iter().map(|p| self.pending_info(p)).collect()
    }

    async fn pending_try(self: Arc<Self>, mut p: PendingJoin) {
        let r = self.pending_join_once(&p).await;
        let now = now_ms();
        match r {
            Ok(()) => {}
            Err(e)
                if e.code == code::INVITE_UNAVAILABLE
                    || e.code == code::NETWORK
                    || e.code == code::TIMEOUT =>
            {
                p.backoff_ms = (p.backoff_ms.saturating_mul(2))
                    .min(self.cfg.contacts_retry_max.as_millis() as u64)
                    .max(1);
                p.next_ms = now + p.backoff_ms;
                let _ = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .pending_save(&p);
            }
            Err(e) => {
                // The inviter answered and refused (a used link, the code wanted, a wrong secret): no point trying
                tracing::info!("pending contact {}: given up: {}", p.id, e.code);
                let _ = self
                    .db
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .pending_forget(&p.id);
                let _ = self.events.send(NodeEvent::ContactState {
                    link: None,
                    contact: p.label.clone(),
                    state: "failed",
                    verified: false,
                });
            }
        }
        self.contacts
            .trying
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&p.id);
    }

    async fn pending_join_once(self: &Arc<Self>, p: &PendingJoin) -> Result<()> {
        let opts = JoinOpts {
            trust: p.trust,
            label: Some(p.label.clone()),
            sas_code: None,
            scanned: p.scanned,
            via_username: p.username.is_some(),
            v1_only: self.cfg.pairing_v1_only,
            tamper: pairing::Tamper::None,
        };
        // Nobody types a code here: a `code` invite fails with `rejected` and the contact is given up
        let (ev_tx, _ev_rx) = mpsc::unbounded_channel::<Event>();
        let (_in_tx, in_rx) = mpsc::unbounded_channel::<Input>();
        drop(_in_tx);
        let mut ui = Ui {
            events: ev_tx,
            inputs: in_rx,
        };
        let s2 = self.clone();
        let persist: pairing::Persist<'_> = Box::new(move |rec| s2.persist_link(rec));
        let paired = pairing::run_joiner(
            &self.cfg.net,
            &p.link,
            opts,
            self.cfg.dial_timeout.max(Duration::from_secs(5)),
            &mut ui,
            persist,
        )
        .await?;
        // Cancelled while this try ran: the link it made goes too, silently
        let still = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_find(&p.id)?
            .is_some();
        if !still {
            let link = paired.link_id;
            paired.endpoint.close().await;
            let row = self
                .db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .link(&link)?;
            self.revoke(&row, true).await?;
            return Ok(());
        }
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .waiting_move(&p.id, &paired.link_id)?;
        if let Some(u) = &p.username {
            self.db
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .set_request_info(&paired.link_id, None, Some(u))?;
        }
        let link = paired.link_id;
        let state = paired.state;
        let label = paired.label.clone();
        self.contact_paired(&paired, &p.name, None);
        self.start_paired_link(paired).await?;
        self.db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pending_forget(&p.id)?;
        tracing::info!("pending contact {}: paired", p.id);
        let _ = self.events.send(NodeEvent::ContactState {
            link: Some(link),
            contact: label,
            state: state.as_str(),
            verified: p.scanned,
        });
        Ok(())
    }
}

/// Whether the owner's `send` to `contact` waits instead (a pending contact, or a requested link that has used its
/// three messages or has not delivered its request yet): `Some(true)` when it was kept.
pub(crate) fn hold_send(s: &Session, contact: &str, text: &str) -> Result<bool> {
    let db = s.db.lock().unwrap_or_else(PoisonError::into_inner);
    if let Ok(row) = db.find_link(contact) {
        let flood = s.cfg.pairing_tamper == pairing::Tamper::RequestFlood;
        if state_of(&s.contacts.held, &row.link_id) != ContactState::Requested || flood {
            return Ok(false);
        }
        if text.len() > antenna_proto::contact::MAX_WAITING_TEXT {
            return Err(Error::new(
                code::TEXT_TOO_LONG,
                "until the contact accepts, a message is at most 4 KB",
            ));
        }
        let queued = !db.waiting_of(None, Some(&row.link_id))?.is_empty();
        if db.due_of(&row.link_id)?.is_some()
            || queued
            || db.own_texts(&row.link_id)? >= MAX_WAITING
        {
            db.waiting_add(None, Some(&row.link_id), text, now_ms())?;
            drop(db);
            s.contacts.kick.notify_one();
            return Ok(true);
        }
        return Ok(false);
    }
    if let Some(p) = db.pending_find(contact)? {
        if text.len() > antenna_proto::contact::MAX_WAITING_TEXT {
            return Err(Error::new(
                code::TEXT_TOO_LONG,
                "until the contact accepts, a message is at most 4 KB",
            ));
        }
        db.waiting_add(Some(&p.id), None, text, now_ms())?;
        drop(db);
        // A request through a card takes its texts at once (PROTOCOL §29.8)
        s.contacts.kick.notify_one();
        return Ok(true);
    }
    Ok(false)
}

// SPDX-License-Identifier: AGPL-3.0-only
//! Group delivery that survives sleep and restarts (PROTOCOL §28.7, D-177; GROUPS.md §2.4, stage G2; experimental).
//!
//! One worker per member link delivers that link's group outbox (`groups::outbox`) in order, choosing the path the way
//! a link's own queue does (MAILBOX §9.2): directly when the contact answers, otherwise a copy of each frame into the
//! contact's current mailbox, inside the link's ratchet (`{"group": group-item}`). A frame leaves the outbox only when
//! the contact acknowledged it: a direct `ok`/`duplicate`, or the `ack` of a later item from the contact. A link
//! that sleeps (D-145) never dials for it; the mailbox carries it.
//!
//! What comes in, directly or from this node's mailbox, is stored first and processed strictly in the sender's
//! numbering; a frame of an epoch this node has not reached waits among the held frames (D-167), and when it keeps
//! waiting this node asks the sequencer for its commits (`want`, at most every [`WANT_EVERY`]).
//!
//! Acknowledgements ride on this node's own items to the contact. At levels 3+, where the contact sees presence
//! anyway, a bare acknowledgement also follows reading its items from the mailbox; at levels 1–2 never (the contact
//! would learn when the mailbox was read, D-145), so there the contact's outbox empties when this node next writes to
//! the group, or after 30 days.
//!
//! The members' files are not in the mailbox: their bytes stay one ciphertext served by the sender (D-172) and are
//! fetched once the source is online; the mailbox carries the message with the key and the manifest.

use std::sync::{Arc, PoisonError, Weak, atomic::Ordering};
use std::time::{Duration, Instant};

use antenna_proto::control::code;
use antenna_proto::envelope::LinkId;
use antenna_proto::group::{GroupId, GroupItem, GroupWant};
use antenna_proto::link::{LinkRequest, LinkResponse};
use antenna_proto::mailbox::MbxGroup;
use tokio::sync::Notify;
use zeroize::Zeroizing;

use super::groups::GroupWork;
use super::{LinkShared, Session, request};
use crate::error::{Error, Result};
use crate::groups::{self, outbox};
use crate::mailbox::{caps, db as mbx_db};
use crate::store::Db;
use crate::{e2e, history};

/// How long a direct attempt may take before the mailbox carries the frames (MAILBOX §9.2 `T_direct`).
const T_DIRECT: Duration = Duration::from_secs(3);
/// The longest pause between two passes of a worker whose contact is away.
const RETRY_MAX: Duration = Duration::from_secs(60);
/// Frames taken per pass.
const PASS_ROWS: u32 = 64;
/// At levels 3+, the bare acknowledgement after reading waits this long for the rest of a burst.
const AFTER_READ: Duration = Duration::from_millis(1500);
/// The least time between two `want`s for one group.
pub(super) const WANT_EVERY: Duration = Duration::from_secs(600);

/// The contact's mailbox announcement and the servers of it this node writes to.
type Writable = (mbx_db::Peer, Vec<(usize, String)>);

/// What a pass over a link's outbox did.
enum Pass {
    /// Nothing waits.
    Empty,
    /// Some frames were delivered and more may wait.
    More,
    /// Every waiting frame has a copy in the contact's current mailbox: wait for an acknowledgement or a connection.
    Parked,
    /// Nothing could go: try again later.
    Wait,
}

impl Session {
    /// The link's outbox worker: started on the first kick, woken by every later one.
    pub(super) fn group_kick_link(self: &Arc<Self>, link: LinkId) {
        let mut w = self
            .groups
            .workers
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(n) = w.get(&link) {
            n.notify_one();
            return;
        }
        let n = Arc::new(Notify::new());
        w.insert(link, n.clone());
        tokio::spawn(outbox_worker(Arc::downgrade(self), link, n));
    }

    /// After the session opens: old frames expire, every outbox with frames gets its worker, stored items are
    /// processed.
    pub(super) async fn group_start(self: &Arc<Self>) {
        let (out, inn) = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            if let Ok(n) = outbox::expire(db.conn(), crate::now_ms())
                && n > 0
            {
                tracing::info!("group: {n} frame(s) older than 30 days left the outboxes");
            }
            (
                outbox::links_out(db.conn()).unwrap_or_default(),
                outbox::links_in(db.conn()).unwrap_or_default(),
            )
        };
        for l in out {
            self.group_kick_link(l);
        }
        for l in inn {
            self.group_drain(l).await;
        }
    }

    /// Processes the contact's stored items in its order, until one is missing or the database fails. Whether any
    /// applied. An item whose group must wait (its held frames are at their bound) holds up only that group's later
    /// items of a later epoch; the other groups' items go on (D-167 as amended 2026-12-07). When something applied
    /// past a waiting item, the pass starts again from the first one waiting: the group may have moved on.
    async fn group_drain(self: &Arc<Self>, link: LinkId) -> bool {
        let Ok(rt) = self.rt(&link) else {
            return false;
        };
        let shared = rt.shared.clone();
        let mut applied = false;
        loop {
            let (any, again) = self.group_drain_pass(&shared, link).await;
            applied |= any;
            if !again {
                return applied;
            }
        }
    }

    /// One pass of [`Self::group_drain`]: whether any item applied, and whether to pass again.
    async fn group_drain_pass(
        self: &Arc<Self>,
        shared: &Arc<LinkShared>,
        link: LinkId,
    ) -> (bool, bool) {
        let mut applied = false;
        // The groups whose item waits, each with its epoch then: their later items wait too, except those of an epoch
        // this node has reached (a commit resent on `want` among them), which cannot depend on the waiting ones
        let mut waiting: Vec<(GroupId, Option<u64>)> = Vec::new();
        let mut after_wait = false;
        let mut after = 0;
        loop {
            let next = {
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                outbox::next_in(db.conn(), &link, after, |f| groups::waits(&waiting, f))
            };
            let (seq, frame) = match next {
                Ok(Some(n)) => n,
                Ok(None) => return (applied, after_wait),
                Err(e) => {
                    tracing::warn!("group: link {}: inbox: {}", shared.short(), e.code);
                    return (applied, false);
                }
            };
            after = seq;
            let g = frame.group;
            match shared.group_process(frame, Some(seq)).await {
                Ok(_) => {
                    applied = true;
                    after_wait |= !waiting.is_empty();
                }
                Err(e) if e.code == code::TOO_LARGE => {
                    tracing::debug!(
                        "group: link {}: item {seq} waits for its group: {}",
                        shared.short(),
                        e.code
                    );
                    let epoch = {
                        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                        groups::epoch_of(&db, &g).ok()
                    };
                    waiting.retain(|(w, _)| *w != g);
                    waiting.push((g, epoch));
                }
                Err(e) if groups::temporary(&e) => {
                    tracing::debug!(
                        "group: link {}: item {seq} waits: {}",
                        shared.short(),
                        e.code
                    );
                    return (applied, false);
                }
                // Refused for good: marked processed, the next one goes
                Err(e) => tracing::warn!(
                    "group: link {}: item {seq} refused: {}",
                    shared.short(),
                    e.code
                ),
            }
        }
    }

    /// [`Self::group_drain`] for `link`, and when that changed something, for the other links whose items waited.
    pub(super) async fn group_drain_from(self: &Arc<Self>, link: LinkId) {
        if !self.group_drain(link).await {
            return;
        }
        let others = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            outbox::links_in(db.conn()).unwrap_or_default()
        };
        for l in others.into_iter().filter(|l| *l != link) {
            self.group_drain(l).await;
        }
    }

    /// A member asks this node, the sequencer, for its commits.
    pub(super) async fn group_want_in(self: &Arc<Self>, link: LinkId, want: GroupWant) {
        let outs = {
            let mut db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            groups::on_want(&mut db, &link, &want)
        };
        match outs {
            Ok(outs) => {
                if !outs.is_empty() {
                    tracing::info!(
                        "group: {} commit(s) again for a member who lacked them",
                        outs.len()
                    );
                }
                self.group_out(outs);
            }
            Err(e) => tracing::debug!("group: a want refused: {}", e.code),
        }
    }

    /// Frames of `g` wait for a commit this node has not got: ask the sequencer for its commits from the next epoch,
    /// at most once per [`WANT_EVERY`].
    pub(super) async fn group_want_out(self: &Arc<Self>, g: GroupId) {
        {
            let mut w = self
                .groups
                .wanted
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if w.get(&g).is_some_and(|t| t.elapsed() < WANT_EVERY) {
                return;
            }
            w.insert(g, Instant::now());
        }
        let target = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            match (groups::sequencer_link(&db, &g), groups::epoch_of(&db, &g)) {
                (Ok(Some(l)), Ok(e)) => Some((l, e)),
                _ => None,
            }
        };
        let Some((link, epoch)) = target else { return };
        let Ok(rt) = self.rt(&link) else { return };
        let shared = rt.shared.clone();
        if !shared.peer_supports_groups_mbx() {
            return;
        }
        let want = GroupWant {
            group: g,
            epoch: epoch.saturating_add(1),
        };
        tokio::spawn(async move {
            match shared.group_bare(Some(want)).await {
                Ok(true) => tracing::info!(
                    "group: link {}: asked the sequencer for its commits",
                    shared.short()
                ),
                Ok(false) => {}
                Err(e) => tracing::debug!("group: link {}: want: {}", shared.short(), e.code),
            }
        });
    }

    /// Items were read from the contact's mailbox at levels 3+: after the burst, a bare acknowledgement into its
    /// mailbox unless a connection is up or one of this node's own items carries it first.
    pub(super) fn group_ack_soon(self: &Arc<Self>, link: LinkId) {
        if !self
            .groups
            .ack_soon
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(link)
        {
            return;
        }
        let weak = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(AFTER_READ).await;
            let Some(s) = weak.upgrade() else { return };
            s.groups
                .ack_soon
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&link);
            let Ok(rt) = s.rt(&link) else { return };
            let shared = rt.shared.clone();
            drop(s);
            let owed = {
                let db = shared.db.lock().unwrap_or_else(PoisonError::into_inner);
                outbox::ack_due(db.conn(), &link).map(|(told, now)| now > told)
            };
            if matches!(owed, Ok(true))
                && let Err(e) = shared.group_bare(None).await
            {
                tracing::debug!(
                    "group: link {}: acknowledgement: {}",
                    shared.short(),
                    e.code
                );
            }
        });
    }
}

/// One link's outbox, delivered in order until it is empty; woken by a kick (a new frame, a connection, an
/// acknowledgement), and every [`RETRY_MAX`] at the latest while frames wait.
async fn outbox_worker(session: Weak<Session>, link: LinkId, kick: Arc<Notify>) {
    let mut pause = Duration::from_secs(1);
    loop {
        let shared = match session.upgrade().map(|s| s.rt(&link)) {
            Some(Ok(rt)) => rt.shared.clone(),
            // The link was removed or the session closed: the frames stay in the database for the next session
            Some(Err(_)) | None => {
                if let Some(s) = session.upgrade() {
                    s.groups
                        .workers
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .remove(&link);
                }
                return;
            }
        };
        let pass = shared.group_outbox_pass().await;
        drop(shared);
        let wait = match pass {
            Ok(Pass::More) => {
                pause = Duration::from_secs(1);
                continue;
            }
            Ok(Pass::Empty) => None,
            Ok(Pass::Parked) => Some(RETRY_MAX),
            Ok(Pass::Wait) => {
                let p = pause;
                pause = (pause * 2).min(RETRY_MAX);
                Some(p)
            }
            Err(e) => {
                tracing::debug!("group: link {}: outbox: {}", &link.to_hex()[..8], e.code);
                let p = pause;
                pause = (pause * 2).min(RETRY_MAX);
                Some(p)
            }
        };
        match wait {
            None => kick.notified().await,
            Some(d) => {
                tokio::select! {
                    _ = kick.notified() => {}
                    _ = tokio::time::sleep(d) => {}
                }
            }
        }
    }
}

impl LinkShared {
    /// The session's outbox worker for this link has something to try.
    pub(super) fn group_kick(&self) {
        let _ = self.groups_tx.send(GroupWork::Kick(self.link_id));
    }

    /// Items from the contact were read from this side's mailbox and stored: process them, answer a `want`, and at
    /// levels 3+ acknowledge after the burst.
    pub(super) fn group_item_read(&self, new: bool, want: Option<GroupWant>) {
        if new {
            let _ = self.groups_tx.send(GroupWork::Drain(self.link_id));
        }
        if let Some(w) = want {
            let _ = self.groups_tx.send(GroupWork::WantIn(self.link_id, w));
        }
        // The contact's frames left in this node's outbox may have been released by its acknowledgement
        self.group_kick();
        if new && self.trust.load(Ordering::SeqCst) > 2 && self.live_conn().is_none() {
            let _ = self.groups_tx.send(GroupWork::AckSoon(self.link_id));
        }
    }

    /// `group_item` from the contact, directly: stored, then processed in its order by the session.
    pub(super) async fn on_group_item(self: &Arc<Self>, item: GroupItem) -> LinkResponse {
        if !item.valid() {
            return LinkResponse::Rejected {
                reason: "malformed".into(),
            };
        }
        let me = self.clone();
        let want = item.want.clone();
        let has_frame = item.frame.is_some();
        let r = tokio::task::spawn_blocking(move || {
            let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            let tx = db.tx()?;
            let r = outbox::take_in(&tx, &me.link_id, &item)?;
            tx.commit()?;
            Ok::<_, Error>(r)
        })
        .await;
        let (taken, released) = match r {
            Ok(Ok(t)) => t,
            Ok(Err(e)) => {
                return LinkResponse::Rejected {
                    reason: e.code.into(),
                };
            }
            Err(_) => {
                return LinkResponse::Rejected {
                    reason: code::INTERNAL.into(),
                };
            }
        };
        if released > 0 {
            self.group_kick();
        }
        if let Some(w) = want {
            let _ = self.groups_tx.send(GroupWork::WantIn(self.link_id, w));
        }
        match taken {
            outbox::Taken::New => {
                let _ = self.groups_tx.send(GroupWork::Drain(self.link_id));
                LinkResponse::Ok
            }
            outbox::Taken::Duplicate if has_frame => LinkResponse::Duplicate,
            outbox::Taken::Duplicate => LinkResponse::Ok,
            // Not now: the sender keeps it and tries again
            outbox::Taken::Full => LinkResponse::Rejected {
                reason: code::RATE_LIMITED.into(),
            },
        }
    }

    /// The contact's mailbox can take this node's group items: the owner has the mailbox on, the contact's node takes
    /// mailboxes and group items, and it announced a writable server.
    fn group_mbx_servers(&self) -> Result<Option<Writable>> {
        if !self.mbx.enabled() || !self.peer_supports_mbx() || !self.peer_supports_groups_mbx() {
            return Ok(None);
        }
        let peer = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            mbx_db::peer(db.conn(), &self.link_id)?
        };
        let servers = self.writable_servers(peer.as_ref(), &self.mbx.settings());
        Ok(match peer {
            Some(p) if p.seed.is_some() && !servers.is_empty() => Some((p, servers)),
            _ => None,
        })
    }

    /// The item for an outbox row, carrying this node's current acknowledgement of the contact's items.
    fn group_item_for(
        &self,
        row: Option<&outbox::OutRow>,
        want: Option<GroupWant>,
    ) -> Result<GroupItem> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let ack = outbox::in_through(db.conn(), &self.link_id)?;
        let from = outbox::lowest(db.conn(), &self.link_id)?;
        Ok(match row {
            Some(r) => GroupItem {
                seq: r.seq,
                from: from.min(r.seq),
                frame: Some(r.frame.clone()),
                ack,
                want,
            },
            None => GroupItem {
                seq: 0,
                from: 0,
                frame: None,
                ack,
                want,
            },
        })
    }

    /// Whether a row goes to this contact: a frame that needs a feature the contact's node lacks is dropped for it
    /// (an older member keeps the old name, D-175), and waits while the features are not known.
    fn group_fate(&self, r: &outbox::OutRow) -> outbox::Fate {
        outbox::fate(r.need.as_deref(), self.peer_features_known(), |f| {
            self.peer_has_feature(f)
        })
    }

    fn group_told(&self, item: &GroupItem) {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = outbox::set_ack_told(db.conn(), &self.link_id, item.ack);
    }

    /// One pass over the link's outbox.
    async fn group_outbox_pass(self: &Arc<Self>) -> Result<Pass> {
        let rows = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            expire_now(db.conn());
            outbox::pending(db.conn(), &self.link_id, PASS_ROWS)?
        };
        if rows.is_empty() {
            return Ok(Pass::Empty);
        }
        // The contact's node takes no group frames at all: nothing of the group can reach it (as before D-177, a
        // refusal drops the frame)
        if self.peer_features_known() && !self.peer_supports_groups() {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            let n = outbox::drop_link(db.conn(), &self.link_id)?;
            tracing::warn!(
                "group: link {}: {n} frame(s) dropped: the contact's node does not take group conversations",
                self.short()
            );
            return Ok(Pass::Empty);
        }
        let mailbox = self.group_mbx_servers()?;
        // Server first (MAILBOX §9.2, D-181): the copies go into the contact's mailbox at once, then the direct path
        // runs; the contact takes whichever arrives second as a duplicate by the sender's numbering
        let put = match &mailbox {
            Some((peer, servers)) => Some(self.group_put(&rows, peer, servers).await?),
            None => None,
        };
        // A sleeping link does not dial for group frames (MAILBOX §9.5): its contact's mailbox carries them
        let dial = self.live_conn().is_some() || !self.sleepy() || mailbox.is_none();
        if dial {
            let conn = if mailbox.is_some() {
                tokio::time::timeout(T_DIRECT, self.connect_raw())
                    .await
                    .unwrap_or_else(|_| Err(Error::network("connect: timeout")))
            } else {
                self.connect_raw().await
            };
            if let Ok(conn) = conn
                && self.peer_supports_groups()
            {
                match self.group_direct(&conn, &rows).await {
                    Ok(()) => return Ok(Pass::More),
                    Err(e) if e.code == code::RATE_LIMITED => return Ok(Pass::Wait),
                    Err(e) => tracing::debug!("group: link {}: direct: {}", self.short(), e.code),
                }
            }
        }
        Ok(put.unwrap_or(Pass::Wait))
    }

    /// The copies of the link's pending group frames go into the contact's mailbox now (the app goes to the
    /// background, D-181); false when the link writes to no mailbox.
    pub(super) async fn group_flush(self: &Arc<Self>) -> Result<bool> {
        let rows = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            outbox::pending(db.conn(), &self.link_id, PASS_ROWS)?
        };
        if rows.is_empty() {
            return Ok(true);
        }
        let Some((peer, servers)) = self.group_mbx_servers()? else {
            return Ok(false);
        };
        self.group_put(&rows, &peer, &servers).await?;
        Ok(true)
    }

    /// Sends the rows in order over `conn`; each one answered leaves the outbox.
    async fn group_direct(
        self: &Arc<Self>,
        conn: &super::Connection,
        rows: &[outbox::OutRow],
    ) -> Result<()> {
        let items = self.peer_supports_groups_mbx();
        for r in rows {
            match self.group_fate(r) {
                outbox::Fate::Send => {}
                outbox::Fate::Drop => {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    outbox::sent(db.conn(), &self.link_id, r.seq)?;
                    continue;
                }
                outbox::Fate::Wait => {
                    return Err(Error::network("the contact's features are not known yet"));
                }
            }
            let req = if items {
                let item = self.group_item_for(Some(r), None)?;
                self.group_told(&item);
                LinkRequest::GroupItem(item)
            } else {
                LinkRequest::GroupFrame(r.frame.clone())
            };
            self.touch();
            let resp = request(conn, &req).await?;
            match resp {
                LinkResponse::Ok | LinkResponse::Duplicate => {}
                LinkResponse::Rejected { reason } if reason == code::RATE_LIMITED => {
                    return Err(Error::new(
                        code::RATE_LIMITED,
                        "the contact's node asks to slow down",
                    ));
                }
                LinkResponse::Rejected { reason } => tracing::warn!(
                    "group: link {}: a frame was refused: {reason}",
                    self.short()
                ),
                _ => tracing::warn!("group: link {}: unexpected answer", self.short()),
            }
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            outbox::sent(db.conn(), &self.link_id, r.seq)?;
        }
        Ok(())
    }

    /// Copies of the rows without one in the contact's current epoch go into its mailbox, in order; they stay in the
    /// outbox until acknowledged.
    async fn group_put(
        self: &Arc<Self>,
        rows: &[outbox::OutRow],
        peer: &mbx_db::Peer,
        servers: &[(usize, String)],
    ) -> Result<Pass> {
        let mut stored = 0;
        for r in rows {
            if r.mbx_epoch.is_some_and(|e| e >= peer.epoch) {
                continue;
            }
            match self.group_fate(r) {
                outbox::Fate::Send => {}
                outbox::Fate::Drop => {
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    outbox::sent(db.conn(), &self.link_id, r.seq)?;
                    continue;
                }
                outbox::Fate::Wait => return Ok(Pass::Wait),
            }
            let item = self.group_item_for(Some(r), None)?;
            if !self.group_mbx_put(&item, peer, servers, true).await? {
                // Too large for a mailbox, or no server took it: it waits for the contact directly
                return Ok(if stored > 0 { Pass::More } else { Pass::Wait });
            }
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            outbox::set_put(db.conn(), &self.link_id, r.seq, peer.epoch)?;
            stored += 1;
        }
        if stored > 0 {
            tracing::debug!(
                "group: link {}: {stored} frame(s) in the contact's mailbox",
                self.short()
            );
        }
        Ok(Pass::Parked)
    }

    /// A bare item (an acknowledgement, and a `want`): directly over a live connection, else into the contact's
    /// mailbox. Whether it went.
    async fn group_bare(self: &Arc<Self>, want: Option<GroupWant>) -> Result<bool> {
        let item = self.group_item_for(None, want)?;
        if let Some(conn) = self.live_conn()
            && matches!(
                request(&conn, &LinkRequest::GroupItem(item.clone())).await,
                Ok(LinkResponse::Ok | LinkResponse::Duplicate)
            )
        {
            self.group_told(&item);
            return Ok(true);
        }
        let Some((peer, servers)) = self.group_mbx_servers()? else {
            return Ok(false);
        };
        // A want asks the sequencer to act: it wakes its phone; an acknowledgement does not
        let notify = item.want.is_some();
        self.group_mbx_put(&item, &peer, &servers, notify).await
    }

    /// One item into the contact's mailbox inside the link's ratchet, with the padding of SPEC §7. `false`: it is
    /// larger than a mailbox blob, or sending is blocked.
    async fn group_mbx_put(
        self: &Arc<Self>,
        item: &GroupItem,
        peer: &mbx_db::Peer,
        servers: &[(usize, String)],
        notify: bool,
    ) -> Result<bool> {
        let Some(ws) = peer.seed.as_ref() else {
            return Ok(false);
        };
        let pt = Zeroizing::new(antenna_proto::to_cbor(&MbxGroup {
            group: item.clone(),
        })?);
        // The server's blob limit (MAILBOX §4.7) less the outer layer and the padding's next bucket: larger frames
        // wait for the contact directly rather than move the ratchet for a blob no server takes
        if pt.len() > MAX_MBX_PLAINTEXT {
            return Ok(false);
        }
        let me = self.clone();
        let ct = tokio::task::spawn_blocking(move || -> Result<Vec<u8>> {
            if let Some(e) = me.send_block() {
                return Err(e);
            }
            let mut db = me.db.lock().unwrap_or_else(PoisonError::into_inner);
            let tx = db.tx()?;
            let enc = e2e::encrypt(&tx, &me.link_id, &me.sig_local, &me.sig_remote, &pt)?;
            let blob = history::seal_blob(&me.link_id, &enc)?;
            let counter = Db::bump_state(&tx, &me.link_id)?;
            tx.commit()?;
            me.after_commit(counter);
            Ok(blob.ct)
        })
        .await
        .map_err(|e| Error::internal(e.to_string()))??;
        let keys = caps::write_keys(ws, &self.link_id, peer.epoch, peer.servers.len());
        let sealed = caps::seal(&keys.kbox, &self.link_id, peer.epoch, &ct);
        let client = self.mbx.client()?;
        for (i, url) in servers {
            match client
                .put(url, &keys.wcaps[*i], &sealed, notify, false)
                .await
            {
                Ok(()) => {
                    self.group_told(item);
                    return Ok(true);
                }
                Err(e) => {
                    tracing::debug!("group: link {}: mailbox put: {}", self.short(), e.code())
                }
            }
        }
        Ok(false)
    }
}

/// Frames older than 30 days leave the outboxes, at most once an hour.
fn expire_now(conn: &rusqlite::Connection) {
    static LAST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let now = crate::now_ms();
    let last = LAST.load(Ordering::Relaxed);
    if now.saturating_sub(last) < 3_600_000 || LAST.swap(now, Ordering::Relaxed) != last {
        return;
    }
    match outbox::expire(conn, now) {
        Ok(n) if n > 0 => {
            tracing::info!("group: {n} frame(s) older than 30 days left the outboxes")
        }
        Ok(_) => {}
        Err(e) => tracing::debug!("group: expiry: {}", e.code),
    }
}

/// The largest item plaintext put into a mailbox: the 64 KiB text bucket of SPEC §7 (81,920 bytes padded, 98,304 with
/// the outer layer is the server's default `blob_max`) less room for the ratchet's header.
const MAX_MBX_PLAINTEXT: usize = 80 * 1024;
